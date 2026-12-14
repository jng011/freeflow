import Foundation

public enum FFEngine: String, Codable, Sendable {
    case parakeet, apple
}

/// One finished dictation.
public struct FFDictation: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var date: Date
    public var rawText: String
    public var finalText: String
    public var words: Int
    public var duration: TimeInterval
    public var engine: FFEngine
    /// Parakeet model id that transcribed it ("ultra" / "small"); nil in records saved before the picker.
    public var model: String?
    /// Where the time went (stop -> insert breakdown); nil in records saved before timings existed.
    public var timing: FFTiming?

    public init(
        id: UUID = UUID(), date: Date = Date(), rawText: String, finalText: String, words: Int? = nil,
        duration: TimeInterval, engine: FFEngine, model: String? = nil, timing: FFTiming? = nil
    ) {
        self.id = id
        self.date = date
        self.rawText = rawText
        self.finalText = finalText
        self.words = words ?? FFWordCounter.count(in: finalText)
        self.duration = duration
        self.engine = engine
        self.model = model
        self.timing = timing
    }
}

/// Insights-style numbers.
public struct FFStats: Sendable, Equatable {
    public var totalWords: Int
    public var totalDictations: Int
    /// Words per minute across dictations with a measurable duration; 0 when none.
    public var averageWPM: Int
    /// Consecutive days with at least one dictation, ending today (or yesterday if none yet today).
    public var dayStreak: Int
    public var todayCount: Int
    public var todayWords: Int

    public static let zero = FFStats(totalWords: 0, totalDictations: 0, averageWPM: 0, dayStreak: 0, todayCount: 0, todayWords: 0)
}

public enum FFWordCounter {
    public static func count(in text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            count += 1
        }
        return count
    }
}

/// Dictation history: every dictation ever made, kept in the group container as JSON Lines
/// (`history.jsonl`, one record per line, oldest first). Appending writes one line (cheap from the keyboard, no
/// matter how long the history is); only delete/clear rewrite the file. No cap: a record is ~0.5-1 KB, so ten
/// thousand dictations are a few MB. The old capped JSON array (`history.json`) is moved into the log once.
/// NSFileCoordinator-guarded; mutations post FFConstants.Note.historyChanged.
public final class FFHistoryStore: Sendable {
    public static let shared = FFHistoryStore(stats: .shared)

    /// The legacy JSON array (migrated into `logURL` on first use).
    public let url: URL
    /// The JSON Lines log next to it.
    public let logURL: URL
    /// Daily stats that every appended dictation is also counted in (they sync to iCloud). nil for scratch stores.
    private let statsStore: FFStatsStore?

    public init(url: URL = FFGroup.fileURL(FFConstants.Files.history), stats: FFStatsStore? = nil) {
        self.url = url
        self.logURL = url.deletingPathExtension().appendingPathExtension("jsonl")
        self.statsStore = stats
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func decodeArray(_ data: Data?) -> [FFDictation] {
        guard let data else { return [] }
        return (try? makeDecoder().decode([FFDictation].self, from: data)) ?? []
    }

    /// Records of a JSON Lines file (a damaged line is skipped, the rest kept).
    private static func decodeLines(_ data: Data?) -> [FFDictation] {
        guard let data, !data.isEmpty else { return [] }
        let decoder = makeDecoder()
        var out: [FFDictation] = []
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if let record = try? decoder.decode(FFDictation.self, from: Data(line)) { out.append(record) }
        }
        return out
    }

    private static func encodeLines(_ records: [FFDictation]) -> Data {
        let encoder = makeEncoder()
        var data = Data()
        for record in records {
            guard let line = try? encoder.encode(record) else { continue }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }

    /// All records, newest first (same id twice: the last written wins).
    public func load() -> [FFDictation] {
        migrateIfNeeded()
        var byID: [UUID: FFDictation] = [:]
        for record in Self.decodeLines(FFGroup.coordinatedRead(logURL)) { byID[record.id] = record }
        return byID.values.sorted { $0.date > $1.date }
    }

    public func append(_ record: FFDictation) {
        migrateIfNeeded()
        guard var line = try? Self.makeEncoder().encode(record) else { return }
        line.append(UInt8(ascii: "\n"))
        let logURL = self.logURL
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: logURL, options: .forMerging, error: &error) {
            writeURL in
            if !FileManager.default.fileExists(atPath: writeURL.path) {
                try? line.write(to: writeURL, options: .atomic)
                return
            }
            guard let handle = try? FileHandle(forUpdating: writeURL) else { return }
            defer { try? handle.close() }
            // A file that doesn't end in a newline (a write cut short) gets one first.
            if let end = try? handle.seekToEnd(), end > 0 {
                try? handle.seek(toOffset: end - 1)
                let last = try? handle.read(upToCount: 1)
                _ = try? handle.seekToEnd()
                if last != Data([UInt8(ascii: "\n")]) { try? handle.write(contentsOf: Data([UInt8(ascii: "\n")])) }
            }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        }
        FFDarwin.post(FFConstants.Note.historyChanged)
        statsStore?.record(record)
    }

    public func delete(id: UUID) {
        rewrite { $0.removeAll { $0.id == id } }
    }

    public func clear() {
        rewrite { $0.removeAll() }
    }

    public func stats(now: Date = Date(), calendar: Calendar = .current) -> FFStats {
        Self.stats(for: load(), now: now, calendar: calendar)
    }

    private func rewrite(_ change: (inout [FFDictation]) -> Void) {
        migrateIfNeeded()
        FFGroup.coordinatedUpdate(logURL) { data in
            var byID: [UUID: FFDictation] = [:]
            for record in Self.decodeLines(data) { byID[record.id] = record }
            var records = byID.values.sorted { $0.date > $1.date }
            change(&records)
            return Self.encodeLines(records.reversed())
        }
        FFDarwin.post(FFConstants.Note.historyChanged)
    }

    /// Moves the legacy JSON array into the log (once; both processes may race, the coordinator serialises it).
    private func migrateIfNeeded() {
        let legacy = url
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        var migrated = false
        FFGroup.coordinatedUpdate(logURL) { current in
            guard FileManager.default.fileExists(atPath: legacy.path) else { return nil }
            let old = Self.decodeArray(FFGroup.coordinatedRead(legacy)).sorted { $0.date < $1.date }
            let known = Set(Self.decodeLines(current).map(\.id))
            var data = Self.encodeLines(old.filter { !known.contains($0.id) })
            if let current { data.append(current) }
            migrated = true
            return data
        }
        // The log now holds the old records: remove the old file (a racing migration dedups by id).
        guard migrated else { return }
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: legacy, options: .forDeleting, error: &error) {
            try? FileManager.default.removeItem(at: $0)
        }
    }

    public static func stats(for records: [FFDictation], now: Date = Date(), calendar: Calendar = .current) -> FFStats {
        guard !records.isEmpty else { return .zero }
        let totalWords = records.reduce(0) { $0 + $1.words }
        let timed = records.filter { $0.duration >= 1 && $0.words > 0 }
        let timedWords = timed.reduce(0) { $0 + $1.words }
        let timedMinutes = timed.reduce(0.0) { $0 + $1.duration } / 60
        let wpm = timedMinutes > 0 ? Int((Double(timedWords) / timedMinutes).rounded()) : 0

        let today = calendar.startOfDay(for: now)
        let todays = records.filter { calendar.isDate($0.date, inSameDayAs: now) }
        let days = Set(records.map { calendar.startOfDay(for: $0.date) })
        var streak = 0
        var day = days.contains(today) ? today : (calendar.date(byAdding: .day, value: -1, to: today) ?? today)
        while days.contains(day) {
            streak += 1
            guard let prev = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = prev
        }
        return FFStats(
            totalWords: totalWords, totalDictations: records.count, averageWPM: wpm, dayStreak: streak,
            todayCount: todays.count, todayWords: todays.reduce(0) { $0 + $1.words })
    }
}
