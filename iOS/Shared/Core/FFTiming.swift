import Foundation

/// Where the time went in one dictation, measured by the app on every stop (Release too). Stored on the
/// FFDictation history record (optional, so older records still decode) and appended as one line to
/// `FFTimingLog` (Library/Caches/ff-timing.log in the App Group container).
///
/// All durations are milliseconds. "Stop" is the moment the app handled the stop command.
public struct FFTiming: Codable, Sendable, Hashable {
    /// How the final text was cleaned.
    public enum Cleanup: String, Codable, Sendable {
        /// Foundation Models cleaned the whole text at stop.
        case fm
        /// Most of it was cleaned while the person talked (live cleanup); only the tail at stop.
        case fmLive = "fm-live"
        /// S1-mini (local llama.cpp model) cleaned the whole text at stop.
        case s1
        /// S1-mini cleaned most of it while the person talked; only the tail at stop.
        case s1Live = "s1-live"
        /// The AI model did not answer within the budget; the deterministic text was inserted.
        case timeout
        /// Foundation Models answered with something the guard rejected, or failed.
        case rejected
        /// Deterministic passes only (cleanup off, Apple Intelligence unavailable, or nothing to clean).
        case deterministic
    }

    /// Length of the segment's audio, seconds.
    public var audioSeconds: Double
    /// Parakeet model id ("ultra" / "small").
    public var model: String
    /// Core ML compute units the model was loaded with ("ane" = cpuAndNeuralEngine, "cpu", "all", "default").
    public var computeUnits: String
    /// Stop -> model in memory (0 when it was already loaded).
    public var modelWaitMs: Int
    /// Streaming passes run while the person talked.
    public var streamPasses: Int
    /// Total time of those passes.
    public var streamMs: Int
    /// Time spent waiting at stop for a streaming pass that was still running.
    public var streamDrainMs: Int
    /// The pass at stop (whole segment, or the unconfirmed tail).
    public var finalPassMs: Int
    /// True when the final pass covered the whole segment (no streaming finalization).
    public var finalWholeSegment: Bool
    /// Cleanup at stop (FM and deterministic passes together).
    public var cleanupMs: Int
    public var cleanup: Cleanup
    /// Stop -> result written for the keyboard to insert.
    public var totalMs: Int
    /// Words in the final text.
    public var words: Int
    /// Error shown to the person, if any.
    public var error: String?
    public var date: Date

    public init(
        audioSeconds: Double = 0, model: String = "", computeUnits: String = "", modelWaitMs: Int = 0,
        streamPasses: Int = 0, streamMs: Int = 0, streamDrainMs: Int = 0, finalPassMs: Int = 0,
        finalWholeSegment: Bool = true, cleanupMs: Int = 0, cleanup: Cleanup = .deterministic, totalMs: Int = 0,
        words: Int = 0, error: String? = nil, date: Date = Date()
    ) {
        self.audioSeconds = audioSeconds
        self.model = model
        self.computeUnits = computeUnits
        self.modelWaitMs = modelWaitMs
        self.streamPasses = streamPasses
        self.streamMs = streamMs
        self.streamDrainMs = streamDrainMs
        self.finalPassMs = finalPassMs
        self.finalWholeSegment = finalWholeSegment
        self.cleanupMs = cleanupMs
        self.cleanup = cleanup
        self.totalMs = totalMs
        self.words = words
        self.error = error
        self.date = date
    }

    /// Milliseconds between two dates (never negative).
    public static func ms(_ from: Date, _ to: Date = Date()) -> Int {
        max(0, Int((to.timeIntervalSince(from) * 1000).rounded()))
    }

    /// One log line: ISO date, then key=value pairs (stable order, easy to grep and parse).
    public var logLine: String {
        var parts = [
            date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            "audio=\(String(format: "%.2f", audioSeconds))s",
            "model=\(model)",
            "cu=\(computeUnits)",
            "wait=\(modelWaitMs)",
            "passes=\(streamPasses)",
            "stream=\(streamMs)",
            "drain=\(streamDrainMs)",
            "final=\(finalPassMs)\(finalWholeSegment ? "(whole)" : "(tail)")",
            "cleanup=\(cleanupMs)(\(cleanup.rawValue))",
            "total=\(totalMs)",
            "words=\(words)",
        ]
        if let error { parts.append("error=\(error.replacingOccurrences(of: " ", with: "_"))") }
        return parts.joined(separator: " ")
    }

    /// Rows for a details view: (label, value).
    public var rows: [(String, String)] {
        var r: [(String, String)] = [
            ("Audio", String(format: "%.1f s", audioSeconds)),
            ("Model", model.isEmpty ? "-" : "\(model) (\(computeUnits))"),
            ("Model load wait", "\(modelWaitMs) ms"),
            ("Streaming passes", streamPasses == 0 ? "none" : "\(streamPasses), \(streamMs) ms total"),
        ]
        if streamDrainMs > 0 { r.append(("Pass still running at stop", "\(streamDrainMs) ms")) }
        r.append(("Final pass", "\(finalPassMs) ms (\(finalWholeSegment ? "whole segment" : "tail"))"))
        r.append(("Cleanup", "\(cleanupMs) ms (\(cleanup.label))"))
        r.append(("Stop to insert", "\(totalMs) ms"))
        if let error { r.append(("Error", error)) }
        return r
    }
}

extension FFTiming.Cleanup {
    public var label: String {
        switch self {
        case .fm: return "Apple Intelligence"
        case .fmLive: return "Apple Intelligence, live"
        case .s1: return "S1-mini"
        case .s1Live: return "S1-mini, live"
        case .timeout: return "AI too slow, basic cleanup used"
        case .rejected: return "AI output rejected, basic cleanup used"
        case .deterministic: return "basic cleanup only"
        }
    }
}

/// Rolling plain-text log of dictation timings in the App Group container
/// (Library/Caches/ff-timing.log, newest last, capped at `maxLines`). Pull it off a phone with
/// `xcrun devicectl device copy from --domain-type appGroupDataContainer --domain-identifier
/// group.com.jaydenghiyam.FreeFlow --source Library/Caches/ff-timing.log ...`.
public enum FFTimingLog {
    public static let maxLines = 200
    private static let queue = DispatchQueue(label: "ff.timing.log", qos: .utility)

    public static var url: URL {
        FFGroup.containerURL.appendingPathComponent("Library/Caches", isDirectory: true)
            .appendingPathComponent("ff-timing.log")
    }

    /// Appends one line (off the caller's thread).
    public static func append(_ line: String) {
        let url = self.url
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var lines = (try? String(contentsOf: url, encoding: .utf8))?
                .split(separator: "\n", omittingEmptySubsequences: true).map(String.init) ?? []
            lines.append(line.replacingOccurrences(of: "\n", with: " "))
            if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    public static func append(_ timing: FFTiming) { append(timing.logLine) }

    /// Last `count` lines, newest first.
    public static func recent(_ count: Int = 20) -> [String] {
        queue.sync {
            let lines = (try? String(contentsOf: url, encoding: .utf8))?
                .split(separator: "\n", omittingEmptySubsequences: true).map(String.init) ?? []
            return Array(lines.suffix(count).reversed())
        }
    }
}
