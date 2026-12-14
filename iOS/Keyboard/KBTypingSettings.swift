import Foundation

/// The typing engine's switches (Hex's, under Hex's own App Group keys, so the copied engine reads them as it
/// does in Hex): Learn how I type, Adaptive touch and its reset, and Swipe typing. Shared by the keyboard and the
/// app's Settings (this file is in both targets; the engine itself is keyboard-only). All on until turned off.
/// Everything they learn stays in the App Group on this iPhone: per-key tap averages, word-level corrections and
/// Adaptive touch's quantized key centres (`adaptive-touch-v2.bin`). Nothing is sent anywhere.
enum KBTypingSettings {
    static let appGroup = "group.com.jaydenghiyam.FreeFlow"
    /// Hex `TypingJournalSettings.Key.enabled`.
    static let learnKey = "experiments.typingJournal"
    /// Hex `AdaptiveTouchSettings.Key.enabled` / `.resetAt` / summary.
    static let adaptiveKey = "experiments.adaptiveTouch"
    static let adaptiveResetKey = "adaptiveTouch.resetAt"
    static let adaptiveSummaryTapsKey = "adaptiveTouch.summary.taps"
    static let adaptiveSummaryActiveKey = "adaptiveTouch.summary.active"
    static let adaptiveFileName = "adaptive-touch-v2.bin"
    /// Free Flow's own key.
    static let swipeKey = "ff.keyboard.swipeTyping"
    /// Taps Adaptive touch needs before it moves any key (Hex `AdaptiveTouchModel.activeTaps`).
    static let adaptiveActiveTaps = 150

    nonisolated(unsafe) private static let defaults = UserDefaults(suiteName: appGroup)

    /// Learn how I type: typos you make, corrections you turn down, where you tap each key, your own words.
    static var learnHowIType: Bool {
        get { defaults?.object(forKey: learnKey) as? Bool ?? true }
        set { defaults?.set(newValue, forKey: learnKey) }
    }

    /// Adaptive touch: per-key centres learned from your taps. Until set, it follows Learn how I type (Hex).
    static var adaptiveTouch: Bool {
        get { defaults?.object(forKey: adaptiveKey) as? Bool ?? learnHowIType }
        set { defaults?.set(newValue, forKey: adaptiveKey) }
    }

    static var swipeTyping: Bool {
        get { defaults?.object(forKey: swipeKey) as? Bool ?? true }
        set { defaults?.set(newValue, forKey: swipeKey) }
    }

    /// What Adaptive touch has learned so far: taps on the busiest key plane, and whether centres are in use.
    static var adaptiveSummary: (taps: Int, active: Bool)? {
        guard let defaults, defaults.object(forKey: adaptiveSummaryTapsKey) != nil else { return nil }
        return (defaults.integer(forKey: adaptiveSummaryTapsKey), defaults.bool(forKey: adaptiveSummaryActiveKey))
    }

    /// Reset touch learning (Hex `AdaptiveTouchSettings.requestReset`): every keyboard drops its key centres at
    /// once, and the stored file goes.
    static func resetAdaptiveTouch(now: TimeInterval = Date().timeIntervalSince1970) {
        let previous = defaults?.double(forKey: adaptiveResetKey) ?? 0
        defaults?.set(max(now, previous + 0.001), forKey: adaptiveResetKey)
        defaults?.removeObject(forKey: adaptiveSummaryTapsKey)
        defaults?.removeObject(forKey: adaptiveSummaryActiveKey)
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            try? FileManager.default.removeItem(at: group.appendingPathComponent(adaptiveFileName))
        }
    }
}
