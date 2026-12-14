import Foundation

// Stats math shared by the iPhone app, its keyboard and the Mac app (the Mac target compiles this exact file,
// see FreeFlow.xcodeproj "SharedStats" group). Foundation only: no App Group, no CloudKit, no UI.
//
// Definitions match the Mac's Insights (FreeFlow/Flow/Insights/FlowStatsCalculator.swift):
// - a dictation counts when it completed with at least one word;
// - total words / dictations / fixes are plain sums of counted dictations;
// - fixes = the Mac's "Fixes made by Free Flow": words corrected (ASR tokens deleted or substituted on the way
//   to the final text, LCS alignment) + dictionary fixes. The iPhone doesn't count dictionary replacements
//   separately, so its LCS count (with no replacement discount) already includes them;
// - day streak = consecutive active days ending today, with a one day grace (yesterday still counts);
// - words per minute = words / minutes of speech over the most recent ~100 dictations shorter than 400 s,
//   at least 3 of them. Daily aggregates can't keep per-dictation order, so the window is taken in whole
//   days, newest first, until it holds 100 dictations (the Mac's own tile uses exactly the last 100).
// - time saved = what typing the same words at `typingWPM` would have taken, minus the time spent talking.

/// One device's totals for one local calendar day. This is the unit that syncs (CloudKit record
/// "DailyStats"); nothing in it can reconstruct a transcript.
public struct FFStatsDay: Codable, Hashable, Sendable {
    /// Local calendar day, "yyyy-MM-dd".
    public var date: String
    public var words: Int
    public var dictations: Int
    public var fixes: Int
    /// Audio seconds of counted dictations.
    public var seconds: Double
    /// WPM inputs: words, speech seconds and count of counted dictations shorter than 400 s.
    public var wpmWords: Int
    public var wpmSeconds: Double
    public var wpmDictations: Int

    public init(
        date: String, words: Int = 0, dictations: Int = 0, fixes: Int = 0, seconds: Double = 0,
        wpmWords: Int = 0, wpmSeconds: Double = 0, wpmDictations: Int = 0
    ) {
        self.date = date
        self.words = words
        self.dictations = dictations
        self.fixes = fixes
        self.seconds = seconds
        self.wpmWords = wpmWords
        self.wpmSeconds = wpmSeconds
        self.wpmDictations = wpmDictations
    }

    public var isActive: Bool { dictations > 0 && words > 0 }

    /// Adds one dictation. `speechSeconds` falls back to the audio length when unknown.
    public mutating func add(words: Int, audioSeconds: Double, speechSeconds: Double? = nil, fixes: Int) {
        guard words > 0 else { return }
        self.words += words
        dictations += 1
        self.fixes += max(0, fixes)
        seconds += max(0, audioSeconds)
        if audioSeconds < FFStatsMath.wpmMaxAudioSeconds {
            wpmWords += words
            wpmSeconds += max(0, speechSeconds ?? audioSeconds)
            wpmDictations += 1
        }
    }

    public static func + (lhs: FFStatsDay, rhs: FFStatsDay) -> FFStatsDay {
        FFStatsDay(
            date: lhs.date, words: lhs.words + rhs.words, dictations: lhs.dictations + rhs.dictations,
            fixes: lhs.fixes + rhs.fixes, seconds: lhs.seconds + rhs.seconds, wpmWords: lhs.wpmWords + rhs.wpmWords,
            wpmSeconds: lhs.wpmSeconds + rhs.wpmSeconds, wpmDictations: lhs.wpmDictations + rhs.wpmDictations)
    }
}

/// Another device's daily totals as last fetched from iCloud.
public struct FFStatsDevice: Codable, Hashable, Sendable {
    public var deviceID: String
    public var name: String
    /// "ios" | "mac"
    public var platform: String
    public var days: [String: FFStatsDay]

    public init(deviceID: String, name: String, platform: String, days: [String: FFStatsDay] = [:]) {
        self.deviceID = deviceID
        self.name = name
        self.platform = platform
        self.days = days
    }

    public var totalWords: Int { days.values.reduce(0) { $0 + $1.words } }
}

/// The numbers the keyboard's stats panel and the app's Insights show.
public struct FFStatsSummary: Codable, Equatable, Sendable {
    /// 0 when there isn't enough data yet (fewer than 3 timed dictations).
    public var wordsPerMinute: Double
    public var streakDays: Int
    public var totalWords: Int
    public var fixesMade: Int
    public var timeSavedSeconds: Double
    public var todayWords: Int
    public var totalDictations: Int
    public var longestStreakDays: Int
    /// Devices whose totals are included (1 = this device only).
    public var deviceCount: Int

    public init(
        wordsPerMinute: Double = 0, streakDays: Int = 0, totalWords: Int = 0, fixesMade: Int = 0,
        timeSavedSeconds: Double = 0, todayWords: Int = 0, totalDictations: Int = 0, longestStreakDays: Int = 0,
        deviceCount: Int = 1
    ) {
        self.wordsPerMinute = wordsPerMinute
        self.streakDays = streakDays
        self.totalWords = totalWords
        self.fixesMade = fixesMade
        self.timeSavedSeconds = timeSavedSeconds
        self.todayWords = todayWords
        self.totalDictations = totalDictations
        self.longestStreakDays = longestStreakDays
        self.deviceCount = deviceCount
    }

    public static let zero = FFStatsSummary()
}

public enum FFStatsMath {
    /// Typing speed the "time saved" figure compares against (median keyboard typist, the 52nd percentile
    /// in the Mac's FlowTypingPercentile table).
    public static let typingWPM: Double = 40
    /// Dictations this long or longer are left out of words per minute (the Mac's rule).
    public static let wpmMaxAudioSeconds: Double = 400
    /// Dictations in the words-per-minute window, and the minimum before a value is shown.
    public static let wpmWindow = 100
    public static let wpmMinimumDictations = 3

    // MARK: Days

    /// "yyyy-MM-dd" for `date` in `calendar`'s time zone.
    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public static func date(fromDayKey key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Sums several devices' days into one map (same day on two devices adds up).
    public static func merge(_ devices: [[String: FFStatsDay]]) -> [String: FFStatsDay] {
        var merged: [String: FFStatsDay] = [:]
        for days in devices {
            for (key, day) in days {
                var copy = day
                copy.date = key
                merged[key] = merged[key].map { $0 + copy } ?? copy
            }
        }
        return merged
    }

    // MARK: Summary

    public static func summary(
        days: [String: FFStatsDay], deviceCount: Int = 1, now: Date = Date(), calendar: Calendar = .current
    ) -> FFStatsSummary {
        let active = days.filter { $0.value.isActive }
        guard !active.isEmpty else { return FFStatsSummary(deviceCount: max(1, deviceCount)) }
        let totalWords = active.values.reduce(0) { $0 + $1.words }
        let totalSeconds = active.values.reduce(0.0) { $0 + $1.seconds }
        let streaks = dayStreaks(activeDays: Set(active.keys), today: now, calendar: calendar)
        let typingSeconds = Double(totalWords) / typingWPM * 60
        return FFStatsSummary(
            wordsPerMinute: wpm(days: active) ?? 0,
            streakDays: streaks.current,
            totalWords: totalWords,
            fixesMade: active.values.reduce(0) { $0 + $1.fixes },
            timeSavedSeconds: max(0, typingSeconds - totalSeconds),
            todayWords: active[dayKey(now, calendar: calendar)]?.words ?? 0,
            totalDictations: active.values.reduce(0) { $0 + $1.dictations },
            longestStreakDays: streaks.longest,
            deviceCount: max(1, deviceCount))
    }

    /// Words per minute over whole days, newest first, until the window holds `wpmWindow` dictations.
    public static func wpm(days: [String: FFStatsDay]) -> Double? {
        var words = 0
        var seconds = 0.0
        var count = 0
        // "yyyy-MM-dd" sorts chronologically as a string.
        for key in days.keys.sorted(by: >) {
            guard let day = days[key], day.wpmDictations > 0 else { continue }
            words += day.wpmWords
            seconds += day.wpmSeconds
            count += day.wpmDictations
            if count >= wpmWindow { break }
        }
        guard count >= wpmMinimumDictations, seconds > 0 else { return nil }
        return (Double(words) / (seconds / 60)).rounded()
    }

    /// Current streak (consecutive active days ending today, or yesterday as a one day grace) and the
    /// longest run. Days are "yyyy-MM-dd" keys.
    public static func dayStreaks(activeDays: Set<String>, today: Date, calendar: Calendar = .current)
        -> (current: Int, longest: Int)
    {
        let dates = Set(activeDays.compactMap { date(fromDayKey: $0, calendar: calendar) })
        guard !dates.isEmpty else { return (0, 0) }
        let sorted = dates.sorted()
        var longest = 1
        var run = 1
        for index in sorted.indices.dropFirst() {
            let gap = calendar.dateComponents([.day], from: sorted[index - 1], to: sorted[index]).day ?? 0
            run = gap == 1 ? run + 1 : 1
            longest = max(longest, run)
        }
        let todayStart = calendar.startOfDay(for: today)
        guard let latest = sorted.last else { return (0, longest) }
        let sinceLatest = calendar.dateComponents([.day], from: latest, to: todayStart).day ?? Int.max
        guard sinceLatest <= 1 else { return (0, longest) }
        var current = 1
        var cursor = latest
        while let previous = calendar.date(byAdding: .day, value: -1, to: cursor), dates.contains(previous) {
            current += 1
            cursor = previous
        }
        return (current, max(longest, current))
    }

    // MARK: Words and fixes (ports of FlowStatsCalculator.tokens / corrections)

    /// Word tokens: runs of letters/digits with inner apostrophes or hyphens; each CJK character is a token.
    public static func tokens(in text: String) -> [String] {
        var result: [String] = []
        var current = String.UnicodeScalarView()
        func flush() {
            if !current.isEmpty {
                result.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                flush()
                result.append(String(scalar))
            } else if isWordScalar(scalar) {
                current.append(scalar)
            } else if !current.isEmpty, scalar == "'" || scalar == "\u{2019}" || scalar == "-" {
                current.append(scalar)
            } else {
                flush()
            }
        }
        flush()
        return result
    }

    public static func wordCount(_ text: String) -> Int { tokens(in: text).count }

    static func normalizedTokens(_ text: String) -> [String] {
        let strip = CharacterSet(charactersIn: "'\u{2019}-")
        return tokens(in: text.lowercased()).compactMap { token in
            let trimmed = token.trimmingCharacters(in: strip)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// ASR tokens deleted or substituted on the way to `final` (LCS alignment), minus the tokens consumed by
    /// dictionary replacements. 0 for texts over `maxTokens` tokens (the Mac's limit).
    public static func fixes(asr: String, final: String, dictionaryReplacements: Int = 0, maxTokens: Int = 600) -> Int {
        let a = normalizedTokens(asr)
        let b = normalizedTokens(final)
        guard !a.isEmpty, a.count <= maxTokens, b.count <= maxTokens else { return 0 }
        let n = a.count
        let m = b.count
        let width = m + 1
        var dp = [UInt16](repeating: 0, count: (n + 1) * width)
        if m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if a[i] == b[j] {
                        dp[i * width + j] = dp[(i + 1) * width + j + 1] + 1
                    } else {
                        dp[i * width + j] = max(dp[(i + 1) * width + j], dp[i * width + j + 1])
                    }
                }
            }
        }
        var deletions = 0
        var i = 0
        var j = 0
        while i < n {
            if j < m, a[i] == b[j] {
                i += 1
                j += 1
            } else if j < m, dp[i * width + j + 1] >= dp[(i + 1) * width + j] {
                j += 1
            } else {
                deletions += 1
                i += 1
            }
        }
        return max(0, deletions - min(max(0, dictionaryReplacements), deletions))
    }

    private static func isWordScalar(_ s: Unicode.Scalar) -> Bool {
        let p = s.properties
        if p.isAlphabetic { return true }
        switch p.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    private static func isCJK(_ s: Unicode.Scalar) -> Bool {
        if s.properties.isIdeographic { return true }
        switch s.value {
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D: return true
        default: return false
        }
    }

    // MARK: Formatting

    /// "42 min", "3.4 hr", "12 sec".
    public static func durationLabel(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded())) sec" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min" }
        let hours = seconds / 3600
        return hours < 10 ? String(format: "%.1f hr", hours) : "\(Int(hours.rounded())) hr"
    }
}
