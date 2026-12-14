import Foundation

/*
 FFAudioStream: the keyboard's microphone audio, streamed to the app through the App Group.

 The keyboard records with its own web mic (Keyboard/Mic/KBWebMic) only while the person talks, so the
 system mic indicator is on only then and the app never needs the mic. Each dictation is one append-only
 file in the group container: `audio/<requestID>.pcm`, 16 kHz mono signed 16-bit little-endian, no header.

   Keyboard: `let w = FFAudioStreamWriter(requestID: id)`; `w.append(pcm)` for every chunk (~33 ms);
             at stop `let bytes = w.finish()` and send `.stop` with `audioBytes: bytes`.
   App:      `let r = FFAudioStreamReader(url: FFAudioStream.url(for: id)) { samples in buffer.append(samples) }`;
             `r.start()` polls the file every 10 ms; at stop `await r.drain(expectedBytes: bytes, timeout: 1)`,
             then `r.stop()` and `FFAudioStream.remove(requestID: id)`.

 The file is the transport; no Darwin doorbell is needed (the reader polls only while a segment is open).
 Stale files (a keyboard that died mid-dictation) are removed by `removeStale()` on both sides.
*/
public enum FFAudioStream {
    public static let sampleRate = 16_000
    public static let bytesPerSample = 2

    /// The stream folder in the group container (created on first use).
    public static var directory: URL {
        let dir = FFGroup.containerURL.appendingPathComponent(FFConstants.Files.audioStreams, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    public static func url(for requestID: String) -> URL {
        directory.appendingPathComponent(sanitized(requestID) + ".pcm")
    }

    public static func remove(requestID: String) {
        try? FileManager.default.removeItem(at: url(for: requestID))
    }

    /// Deletes stream files not modified for `age` seconds.
    /// Files of `keeping` (request ids, e.g. `FFSessionIPC.pendingHandoffIDs`) are never removed.
    public static func removeStale(olderThan age: TimeInterval = 600, keeping: Set<String> = []) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
        else { return }
        let cutoff = Date().addingTimeInterval(-age)
        let kept = Set(keeping.map { sanitized($0) + ".pcm" })
        for file in files where file.pathExtension == "pcm" && !kept.contains(file.lastPathComponent) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (modified ?? .distantPast) < cutoff { try? fm.removeItem(at: file) }
        }
    }

    /// Int16 LE PCM -> Float32 samples in -1...1 (an odd trailing byte is ignored).
    public static func floats(fromPCM16 data: Data) -> [Float] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let v = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                out[i] = Float(v) / 32768
            }
        }
        return out
    }

    /// Float32 samples -> Int16 LE PCM (clipped).
    public static func pcm16(from samples: [Float]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            for (i, s) in samples.enumerated() {
                let v = Int16(max(-1, min(1, s)) * 32767)
                raw.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: Int16.self)
            }
        }
        return data
    }

    private static func sanitized(_ id: String) -> String {
        String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" }.prefix(64))
    }
}

/// Keyboard side: appends PCM chunks to the request's stream file on a private serial queue (the main
/// thread never waits for the disk while recording).
public final class FFAudioStreamWriter: @unchecked Sendable {
    public let requestID: String
    public let url: URL
    private let queue = DispatchQueue(label: "ff.audio.writer", qos: .userInitiated)
    private var handle: FileHandle?  // queue only
    private let lock = NSLock()
    private var bytes = 0
    private var closed = false

    /// Creates (truncates) the stream file. Nil when the group container isn't writable (no Full Access).
    public init?(requestID: String) {
        self.requestID = requestID
        url = FFAudioStream.url(for: requestID)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
            let h = try? FileHandle(forWritingTo: url)
        else { return nil }
        handle = h
    }

    /// Bytes handed to `append` so far.
    public var bytesWritten: Int {
        lock.lock(); defer { lock.unlock() }
        return bytes
    }

    public func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        bytes += pcm.count
        lock.unlock()
        queue.async { [self] in
            try? handle?.write(contentsOf: pcm)
        }
    }

    /// Waits for pending writes, closes the file and returns the total byte count.
    @discardableResult
    public func finish() -> Int {
        lock.lock()
        closed = true
        let total = bytes
        lock.unlock()
        queue.sync {
            try? handle?.close()
            handle = nil
        }
        return total
    }

    /// Closes and deletes the file (a cancelled dictation).
    public func discard() {
        finish()
        try? FileManager.default.removeItem(at: url)
    }
}

/// App side: follows a stream file while the keyboard writes it, handing new samples to `onSamples` on a
/// private queue (never the main actor; the sample buffer it feeds is thread-safe).
public final class FFAudioStreamReader: @unchecked Sendable {
    public let url: URL
    private let onSamples: @Sendable ([Float]) -> Void
    private let queue = DispatchQueue(label: "ff.audio.reader", qos: .userInitiated)
    // queue only
    private var timer: DispatchSourceTimer?
    private var handle: FileHandle?
    private var offset: UInt64 = 0
    // lock
    private let lock = NSLock()
    private var consumed = 0
    private var lastData = Date()
    private var _level: Float = 0

    public init(url: URL, onSamples: @escaping @Sendable ([Float]) -> Void) {
        self.url = url
        self.onSamples = onSamples
    }

    /// Bytes read so far.
    public var consumedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return consumed
    }

    /// Seconds since the file last grew (since `start` when it never did).
    public var secondsSinceLastData: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastData)
    }

    /// True once any audio arrived (before that the keyboard's mic may still be starting, e.g. while the
    /// first-use microphone prompt is up).
    public var hasData: Bool {
        lock.lock(); defer { lock.unlock() }
        return consumed > 0
    }

    /// Smoothed 0...1 level of the latest audio (same curve as the app mic's tap).
    public var level: Float {
        lock.lock(); defer { lock.unlock() }
        return _level
    }

    public func start(interval: TimeInterval = 0.01) {
        lock.lock()
        lastData = Date()
        lock.unlock()
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            timer = t
        }
    }

    /// Reads until `expectedBytes` have arrived (or, when nil, once more) or `timeout` passes.
    /// Returns true when everything expected was read.
    public func drain(expectedBytes: Int?, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            queue.sync { poll() }
            guard let expected = expectedBytes else { return true }
            if consumedBytes >= expected { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            try? handle?.close()
            handle = nil
        }
    }

    /// Queue only.
    private func poll() {
        if handle == nil {
            guard let h = try? FileHandle(forReadingFrom: url) else { return }
            handle = h
        }
        guard let handle else { return }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.readToEnd(), data.count >= 2 else { return }
            let usable = data.count & ~1  // whole samples only; the rest is re-read next time
            let chunk = usable == data.count ? data : data.prefix(usable)
            offset += UInt64(usable)
            let samples = FFAudioStream.floats(fromPCM16: chunk)
            var sum: Float = 0
            for v in samples { sum += v * v }
            let rms = (sum / Float(max(1, samples.count))).squareRoot()
            let height = FFLevelMeter.height(rms: rms)
            lock.lock()
            consumed = Int(offset)
            lastData = Date()
            _level = FFLevelMeter.smooth(_level, toward: height)
            lock.unlock()
            onSamples(samples)
        } catch {
            return
        }
    }
}
