import Foundation
import os

#if canImport(UIKit)
    import UIKit
#endif

/// S1-mini by Superwhisper (superwhisper/s1-mini-GGUF, Apache-2.0): a Qwen3 0.6B fine-tune that only
/// normalises speech-to-text transcripts. Runs through llama.cpp on 2 CPU cores (never the GPU, so it works
/// while Free Flow is in the background), memory-mapped, 1,024-token context.
///
/// - Download: in-app, ~462 MB, to Application Support (excluded from backup), progress in `progress`.
/// - Prompt: the model's own fixed system prompt + control line, ChatML with an empty think block, greedy,
///   stop at `<|im_end|>`, at most 1.5x the input tokens + 32. Input over 80 words is cleaned in chunks split
///   at sentence boundaries, one after the other.
/// - One generation at a time (serial queue); `cancel()` aborts the running one; a deadline aborts it too.
/// - Freed on memory warnings and when the session ends; reloads (memory-mapped, fast) on the next use.
///
/// Registered as `FFCleanup.localEngine` at launch; `FFCleanup.clean` calls it after the deterministic pre-pass.
@MainActor
final class FFS1Mini: ObservableObject, FFLocalCleanupEngine {
    static let shared = FFS1Mini()

    nonisolated static let fileName = "s1-mini-q4_k_m.gguf"
    nonisolated static let expectedBytes: Int64 = 484_219_808
    nonisolated static let downloadURL = URL(string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/main/s1-mini-q4_k_m.gguf")!
    nonisolated static let credit = "S1-mini by Superwhisper"

    nonisolated static let systemPrompt =
        "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."
    nonisolated static let controlLine = "[Styling: semi-formal] [Structure: prose] [Context: general]"
    nonisolated static let chunkWords = 80

    enum Status: Equatable {
        case notDownloaded
        case downloading(Double)
        case downloaded
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var status: Status = .notDownloaded
    /// Last generation's numbers, for Diagnostics and the self-test.
    @Published private(set) var lastStats: String = "-"
    private(set) var lastResponseTimedOut = false

    nonisolated private let log = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "S1Mini")
    nonisolated private let runner = FFS1Runner()
    private var downloader: FFFileDownloader?
    private var loadRequested = false
    private var memoryObserver: NSObjectProtocol?

    private init() {
        status = Self.fileIsComplete(Self.modelURL) ? .downloaded : .notDownloaded
        #if canImport(UIKit)
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { FFS1Mini.shared.handleMemoryWarning() }
            }
        #endif
    }

    // MARK: Files

    static var modelDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models/S1", isDirectory: true)
    }

    static var modelURL: URL { modelDirectory.appendingPathComponent(fileName) }

    nonisolated static func fileIsComplete(_ url: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return size == expectedBytes
    }

    var isDownloaded: Bool {
        switch status {
        case .downloaded, .loading, .ready: return true
        case .failed: return Self.fileIsComplete(Self.modelURL)
        default: return false
        }
    }

    var isDownloading: Bool {
        if case .downloading = status { return true }
        return false
    }

    var progress: Double {
        if case .downloading(let p) = status { return p }
        return isDownloaded ? 1 : 0
    }

    /// "462 MB"
    static var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: expectedBytes, countStyle: .file)
    }

    /// Downloads the model (resumes nothing: a failed download starts over). Throws on failure.
    func download() async throws {
        guard !isDownloaded, !isDownloading else { return }
        status = .downloading(0)
        let downloader = FFFileDownloader()
        self.downloader = downloader
        defer { self.downloader = nil }
        do {
            let temp = try await downloader.download(Self.downloadURL) { fraction in
                Task { @MainActor in
                    if case .downloading = FFS1Mini.shared.status { FFS1Mini.shared.status = .downloading(fraction) }
                }
            }
            try install(temp)
            status = .downloaded
            log.info("S1-mini downloaded")
        } catch {
            status = Self.fileIsComplete(Self.modelURL) ? .downloaded : .failed(error.localizedDescription)
            throw error
        }
    }

    func cancelDownload() {
        downloader?.cancel()
    }

    /// Moves a downloaded (or, in DEBUG, seeded) file into place after checking its size.
    func install(_ file: URL) throws {
        guard Self.fileIsComplete(file) else {
            try? FileManager.default.removeItem(at: file)
            throw NSError(
                domain: "FreeFlow", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The S1-mini download was incomplete. Try again."])
        }
        let fm = FileManager.default
        var dir = Self.modelDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        try? fm.removeItem(at: Self.modelURL)
        try fm.moveItem(at: file, to: Self.modelURL)
    }

    /// After `install` outside `download` (DEBUG seeding).
    func markInstalled() {
        if Self.fileIsComplete(Self.modelURL) { status = .downloaded }
    }

    func delete() throws {
        release()
        try? FileManager.default.removeItem(at: Self.modelURL)
        status = .notDownloaded
    }

    // MARK: FFLocalCleanupEngine

    func prewarm() {
        guard isDownloaded else { return }
        loadRequested = true
        switch status {
        case .downloaded, .failed: status = .loading
        default: break
        }
        let path = Self.modelURL.path
        runner.load(path: path) { ok, ms in
            Task { @MainActor in
                let s1 = FFS1Mini.shared
                guard s1.loadRequested else { return }
                s1.status = ok ? .ready : .failed("S1-mini could not be loaded.")
                s1.log.info("S1-mini load ok=\(ok, privacy: .public) in \(Int(ms), privacy: .public) ms")
            }
        }
    }

    func release() {
        loadRequested = false
        runner.cancelCurrent()
        runner.unload()
        if isDownloaded { status = .downloaded }
    }

    func cancel() {
        runner.cancelCurrent()
    }

    private func handleMemoryWarning() {
        log.info("memory warning: freeing S1-mini")
        let wanted = loadRequested
        release()
        // Keep it wanted: it reloads (memory-mapped) on the next clean.
        loadRequested = wanted
    }

    func clean(_ text: String, timeout: TimeInterval) async -> String? {
        lastResponseTimedOut = false
        guard isDownloaded else { return nil }
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        loadRequested = true
        let deadline = DispatchTime.now() + timeout
        let path = Self.modelURL.path
        let chunks = Self.chunks(input)
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<FFS1Runner.Outcome, Never>) in
            runner.clean(chunks: chunks, path: path, deadline: deadline) { continuation.resume(returning: $0) }
        }
        if status == .loading || status == .downloaded { status = result.loaded ? .ready : status }
        lastStats = result.stats
        log.info("S1-mini \(result.stats, privacy: .public)")
        switch result.result {
        case .success(let text): return text
        case .failure(let failure):
            lastResponseTimedOut = failure == .timeout
            log.error("S1-mini failed: \(String(describing: failure), privacy: .public)")
            return nil
        }
    }

    // MARK: Prompt

    /// The exact S1-mini prompt (ChatML, empty think block so it answers directly).
    nonisolated static func prompt(for transcript: String) -> String {
        // A transcript can't contain chat-template control tokens.
        let safe = transcript.replacingOccurrences(of: "<|", with: "<")
        return "<|im_start|>system\n\(systemPrompt)<|im_end|>\n<|im_start|>user\n\(controlLine)\n\(safe)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    /// Splits text over `chunkWords` words at sentence boundaries (paragraphs first). A single sentence
    /// longer than the limit stays whole (it still fits the context).
    nonisolated static func chunks(_ text: String, maxWords: Int = chunkWords) -> [(text: String, separator: String)] {
        var result: [(String, String)] = []
        for (index, paragraph) in text.components(separatedBy: "\n\n").enumerated() {
            let separator = index == 0 ? "" : "\n\n"
            let trimmedParagraph = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedParagraph.isEmpty else { continue }
            if wordCount(trimmedParagraph) <= maxWords {
                result.append((trimmedParagraph, separator))
                continue
            }
            var current = ""
            var count = 0
            var first = true
            for sentence in sentences(trimmedParagraph).flatMap({ splitRunOn($0, maxWords: maxWords * 2) }) {
                let n = wordCount(sentence)
                if count + n > maxWords, !current.isEmpty {
                    result.append((current.trimmingCharacters(in: .whitespacesAndNewlines), first ? separator : " "))
                    first = false
                    current = ""
                    count = 0
                }
                current += sentence
                count += n
            }
            if !current.isEmpty {
                result.append((current.trimmingCharacters(in: .whitespacesAndNewlines), first ? separator : " "))
            }
        }
        return result.map { (text: $0.0, separator: $0.1) }.filter { !$0.text.isEmpty }
    }

    /// A sentence longer than `maxWords` (unpunctuated dictation) is cut into `maxWords`-word pieces so a
    /// chunk always fits the 1,024-token context with room for the answer.
    nonisolated static func splitRunOn(_ sentence: String, maxWords: Int) -> [String] {
        let words = sentence.split(separator: " ", omittingEmptySubsequences: false)
        guard words.filter({ !$0.isEmpty }).count > maxWords else { return [sentence] }
        var pieces: [String] = []
        var start = 0
        while start < words.count {
            let end = min(words.count, start + maxWords)
            pieces.append(words[start..<end].joined(separator: " ") + (end < words.count ? " " : ""))
            start = end
        }
        return pieces
    }

    nonisolated static func wordCount(_ s: String) -> Int {
        s.split(whereSeparator: { $0.isWhitespace }).count
    }

    /// Sentences including their trailing punctuation and spaces (". ", "? ", "! ").
    nonisolated static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            current.append(chars[i])
            if ".!?…".contains(chars[i]), i + 1 == chars.count || chars[i + 1].isWhitespace {
                while i + 1 < chars.count, chars[i + 1].isWhitespace {
                    i += 1
                    current.append(chars[i])
                }
                out.append(current)
                current = ""
            }
            i += 1
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Strips what the model sometimes adds around the text.
    nonisolated static func sanitize(_ output: String) -> String {
        var t = output
        if let r = t.range(of: "</think>") { t = String(t[r.upperBound...]) }
        for token in ["<|im_end|>", "<|im_start|>", "<|endoftext|>", "<think>"] {
            t = t.replacingOccurrences(of: token, with: "")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Owns the llama.cpp model on one serial queue: loads, generates (one at a time), unloads.
final class FFS1Runner: @unchecked Sendable {
    enum Failure: Error, Equatable { case timeout, cancelled, load, model, empty }

    struct Outcome: Sendable {
        var result: Swift.Result<String, Failure>
        var stats: String
        var loaded: Bool
    }

    private let queue = DispatchQueue(label: "com.jaydenghiyam.FreeFlow.s1mini", qos: .userInitiated)
    private let lock = NSLock()
    /// The running generation's abort flag (guarded by `lock`).
    private var current: FFLlamaAbort?
    /// Only touched on `queue`.
    private var model: FFLlamaModel?
    private var generation = 0

    var options = FFLlamaModel.Options(threads: 2, contextTokens: 1024, repackWeights: false)

    private func ensureLoaded(path: String) -> (ok: Bool, ms: Double) {
        if model != nil { return (true, 0) }
        let start = DispatchTime.now().uptimeNanoseconds
        model = try? FFLlamaModel(path: path, options: options)
        return (model != nil, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }

    func load(path: String, completion: @escaping @Sendable (Bool, Double) -> Void) {
        queue.async {
            let r = self.ensureLoaded(path: path)
            completion(r.ok, r.ms)
        }
    }

    func unload() {
        queue.async { self.model = nil }
    }

    func cancelCurrent() {
        lock.lock()
        current?.abort()
        lock.unlock()
    }

    /// Cleans the chunks in order and joins them. Calls `completion` on the runner queue.
    func clean(
        chunks: [(text: String, separator: String)], path: String, deadline: DispatchTime,
        completion: @escaping @Sendable (Outcome) -> Void
    ) {
        let chunkTexts = chunks.map(\.text)
        let separators = chunks.map(\.separator)
        let abort = FFLlamaAbort(deadline: deadline)
        lock.lock()
        current = abort
        lock.unlock()
        queue.async {
            defer {
                self.lock.lock()
                if self.current === abort { self.current = nil }
                self.lock.unlock()
            }
            var stats: [String] = []
            if abort.isAborted {
                completion(Outcome(result: .failure(abort.hitDeadline ? .timeout : .cancelled), stats: "skipped", loaded: self.model != nil))
                return
            }
            let load = self.ensureLoaded(path: path)
            if load.ms > 0 { stats.append("load=\(Int(load.ms))ms") }
            guard load.ok, let model = self.model else {
                completion(Outcome(result: .failure(.load), stats: stats.joined(separator: " "), loaded: false))
                return
            }
            var output = ""
            for (index, chunk) in chunkTexts.enumerated() {
                let inputTokens = (try? model.tokenize(chunk, special: false).count) ?? FFS1Mini.wordCount(chunk) * 2
                let maxTokens = Int(Double(inputTokens) * 1.5) + 32
                do {
                    let r = try model.generate(
                        prompt: FFS1Mini.prompt(for: chunk), maxTokens: maxTokens, stops: ["<|im_end|>", "<|im_start|>"],
                        abort: abort)
                    stats.append(
                        "c\(index): prompt=\(r.promptTokens)(cached \(r.cachedTokens)) \(Int(r.promptMs))ms gen=\(r.generatedTokens) \(Int(r.generateMs))ms\(r.hitLimit ? " LIMIT" : "")"
                    )
                    let cleaned = FFS1Mini.sanitize(r.text)
                    // A chunk that hit the token limit is not trustworthy (the model ran on).
                    if r.hitLimit {
                        completion(Outcome(result: .failure(.model), stats: stats.joined(separator: " "), loaded: true))
                        return
                    }
                    if !cleaned.isEmpty { output += (output.isEmpty ? "" : separators[index]) + cleaned }
                } catch FFLlamaModel.Failure.aborted {
                    stats.append("c\(index): aborted")
                    completion(
                        Outcome(result: .failure(abort.hitDeadline ? .timeout : .cancelled), stats: stats.joined(separator: " "), loaded: true))
                    return
                } catch {
                    stats.append("c\(index): \(error)")
                    completion(Outcome(result: .failure(.model), stats: stats.joined(separator: " "), loaded: true))
                    return
                }
            }
            completion(Outcome(result: .success(output), stats: stats.joined(separator: " "), loaded: true))
        }
    }
}

/// One-file URLSession download with progress (delegate based, so progress works for large files).
final class FFFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<URL, Error>?
    private var progress: (@Sendable (Double) -> Void)?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private let lock = NSLock()

    func download(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            self.progress = progress
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 60 * 60
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.downloadTask(with: url)
            self.task = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        let s = session
        session = nil
        lock.unlock()
        s?.finishTasksAndInvalidate()
        c?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : FFS1Mini.expectedBytes
        lock.lock()
        let p = progress
        lock.unlock()
        p?(min(1, Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file at `location` is deleted when this returns: move it somewhere we own first.
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(NSError(
                domain: "FreeFlow", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."])))
            return
        }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("s1-mini-\(UUID().uuidString).gguf")
        do {
            try FileManager.default.moveItem(at: location, to: target)
            finish(.success(target))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}
