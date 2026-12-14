import Foundation

/// Stats file in the App Group (`stats.json`): this iPhone's daily totals plus the other devices' totals
/// last fetched from iCloud (the app's FFCloudSync writes `remote`; the keyboard only reads).
public struct FFStatsFile: Codable, Sendable, Equatable {
    public var version: Int = 1
    /// Stable id of this iPhone in the synced records.
    public var deviceID: String
    /// This iPhone's daily totals, keyed "yyyy-MM-dd". Never trimmed.
    public var local: [String: FFStatsDay] = [:]
    /// Other devices (Macs, other iPhones) keyed by device id.
    public var remote: [String: FFStatsDevice] = [:]
    /// The one time import of history.json recorded before stats existed has run.
    public var backfilled = false
    /// Last successful iCloud sync, epoch seconds; nil = never.
    public var lastSyncAt: Double?
    /// Short, person-readable sync status ("Synced", "No iCloud account", ...); nil = never tried.
    public var syncStatus: String?

    public init(deviceID: String = UUID().uuidString) {
        self.deviceID = deviceID
    }
}

/// Insights numbers for the app and the keyboard's stats panel.
///
///     FFStatsStore.shared.summary()        // all devices (this iPhone + iCloud)
///     FFStatsStore.shared.localSummary()   // this iPhone only
///
/// Recording happens in FFHistoryStore.append (every finished dictation), so the engine needs no hook.
/// Reads are cheap (one small JSON file); writes are NSFileCoordinator-guarded read-modify-writes and post
/// FFStatsStore.changedNote.
public final class FFStatsStore: Sendable {
    public static let shared = FFStatsStore()
    public static let fileName = "stats.json"
    /// Darwin note posted after every change (local record, backfill, remote merge).
    public static let changedNote = "com.jaydenghiyam.FreeFlow.stats"

    public let url: URL
    private let historyURL: URL

    public init(
        url: URL = FFGroup.fileURL(FFStatsStore.fileName),
        historyURL: URL = FFGroup.fileURL(FFConstants.Files.history)
    ) {
        self.url = url
        self.historyURL = historyURL
    }

    // MARK: Read

    /// The file as stored; a fresh one (not yet written) when missing or unreadable.
    public func load() -> FFStatsFile {
        guard let data = FFGroup.coordinatedRead(url), let file = Self.decode(data) else {
            return FFStatsFile()
        }
        return file
    }

    /// All devices merged: the keyboard's stats panel and the app's Insights.
    public func summary(now: Date = Date(), calendar: Calendar = .current) -> FFStatsSummary {
        Self.summary(of: load(), now: now, calendar: calendar)
    }

    /// This iPhone only.
    public func localSummary(now: Date = Date(), calendar: Calendar = .current) -> FFStatsSummary {
        FFStatsMath.summary(days: load().local, deviceCount: 1, now: now, calendar: calendar)
    }

    public static func summary(of file: FFStatsFile, now: Date = Date(), calendar: Calendar = .current) -> FFStatsSummary {
        let others = file.remote.values.filter { $0.deviceID != file.deviceID }
        let merged = FFStatsMath.merge([file.local] + others.map(\.days))
        let deviceCount = 1 + others.filter { $0.totalWords > 0 }.count
        return FFStatsMath.summary(days: merged, deviceCount: deviceCount, now: now, calendar: calendar)
    }

    // MARK: Write

    /// Adds one finished dictation to today's totals (backfilling history first on the very first call).
    public func record(_ dictation: FFDictation, calendar: Calendar = .current) {
        let historyURL = self.historyURL
        update { file in
            if !file.backfilled {
                // history.json normally already holds this dictation (FFHistoryStore appends before recording).
                let history = FFHistoryStore(url: historyURL).load()
                Self.backfill(&file, from: history, calendar: calendar)
                if history.contains(where: { $0.id == dictation.id }) { return }
            }
            Self.add(dictation, to: &file, calendar: calendar)
        }
    }

    /// Imports history.json once (no-op after the first run). Called on app launch.
    public func backfillIfNeeded(calendar: Calendar = .current) {
        guard !load().backfilled else { return }
        let historyURL = self.historyURL
        update { file in
            guard !file.backfilled else { return }
            Self.backfill(&file, from: FFHistoryStore(url: historyURL).load(), calendar: calendar)
        }
    }

    /// Replaces the other devices' totals with what iCloud returned (never touches `local`).
    public func setRemote(_ devices: [FFStatsDevice], status: String?, syncedAt: Date?) {
        update { file in
            var map: [String: FFStatsDevice] = [:]
            for device in devices where device.deviceID != file.deviceID { map[device.deviceID] = device }
            file.remote = map
            if let status { file.syncStatus = status }
            if let syncedAt { file.lastSyncAt = syncedAt.timeIntervalSince1970 }
        }
    }

    /// Updates only the sync status line.
    public func setSyncStatus(_ status: String) {
        update { file in file.syncStatus = status }
    }

    /// "Clear history" resets this iPhone's stats: every day becomes zero (kept as an empty day so iCloud
    /// gets the zeros too). Other devices are untouched.
    public func resetLocal() {
        update { file in
            for key in file.local.keys { file.local[key] = FFStatsDay(date: key) }
            file.backfilled = true
        }
    }

    // MARK: Internals

    static func add(_ dictation: FFDictation, to file: inout FFStatsFile, calendar: Calendar) {
        let words = FFStatsMath.wordCount(dictation.finalText)
        guard words > 0 else { return }
        let key = FFStatsMath.dayKey(dictation.date, calendar: calendar)
        var day = file.local[key] ?? FFStatsDay(date: key)
        let fixes = dictation.rawText.isEmpty ? 0 : FFStatsMath.fixes(asr: dictation.rawText, final: dictation.finalText)
        day.add(words: words, audioSeconds: dictation.duration, fixes: fixes)
        file.local[key] = day
    }

    static func backfill(_ file: inout FFStatsFile, from records: [FFDictation], calendar: Calendar) {
        for record in records { add(record, to: &file, calendar: calendar) }
        file.backfilled = true
    }

    /// Applies `change`; writes (and posts `changedNote`) only when the file actually changed, so listeners
    /// such as the iCloud sync can't loop on no-op updates.
    private func update(_ change: (inout FFStatsFile) -> Void) {
        var wrote = false
        FFGroup.coordinatedUpdate(url) { data in
            var file = data.flatMap(Self.decode) ?? FFStatsFile()
            let before = file
            change(&file)
            if file == before && data != nil { return nil }
            guard let encoded = Self.encode(file) else { return nil }
            wrote = true
            return encoded
        }
        if wrote { FFDarwin.post(Self.changedNote) }
    }

    static func decode(_ data: Data) -> FFStatsFile? {
        try? JSONDecoder().decode(FFStatsFile.self, from: data)
    }

    static func encode(_ file: FFStatsFile) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(file)
    }
}

/// Stats settings (App Group defaults, so the keyboard could read them too).
public enum FFStatsSettings {
    public static let syncEnabledKey = "ff.settings.statsSync"

    /// iCloud stats sync (daily totals only, never transcripts). Default on.
    public static var syncEnabled: Bool {
        get { FFGroup.defaults.object(forKey: syncEnabledKey) as? Bool ?? true }
        set {
            FFGroup.defaults.set(newValue, forKey: syncEnabledKey)
            FFDarwin.post(FFConstants.Note.settingsChanged)
        }
    }
}
