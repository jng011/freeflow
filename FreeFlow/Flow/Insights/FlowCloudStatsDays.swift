import Foundation

/// The Mac's stats log as the daily totals that sync through iCloud (FFStatsDay, shared with the iPhone).
/// Pure; no I/O. On the first sync this uploads every day of history, because the stats log already holds
/// every past dictation (FlowStatsBackfill imports the SwiftData history on first run).
enum FlowCloudStatsDays {
    /// Counted records only (the Mac's rule), fixes = words corrected + dictionary fixes, as on the
    /// "Fixes made by Free Flow" tile; speech seconds (when known) feed words per minute.
    static func days(from records: [FlowDictationRecord], calendar: Calendar = .current) -> [String: FFStatsDay] {
        var days: [String: FFStatsDay] = [:]
        for record in records where record.isCounted {
            let key = FFStatsMath.dayKey(record.ts, calendar: calendar)
            var day = days[key] ?? FFStatsDay(date: key)
            day.add(
                words: record.words, audioSeconds: record.audio, speechSeconds: record.speech,
                fixes: record.fixesWords + record.fixesDict)
            days[key] = day
        }
        return days
    }
}
