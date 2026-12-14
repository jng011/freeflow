import Foundation

/// User settings stored in the App Group defaults so both targets see them.
/// Setters post FFConstants.Note.settingsChanged.
public enum FFSettings {
    private typealias K = FFConstants.Keys
    private static var d: UserDefaults { FFGroup.defaults }

    /// "Keep Free Flow ready for" choices, in idle minutes: 1 hour, 8 hours, always (0). The ready session
    /// holds no microphone (only Parakeet in memory and a silent audio session), so "always" is the default.
    public static let alwaysReady = 0
    public static let sessionMinuteOptions = [60, 480, alwaysReady]
    public static let defaultSessionMinutes = alwaysReady

    /// Idle minutes before the ready session ends, `alwaysReady` (0) = never. Always one of
    /// `sessionMinuteOptions`: an older stored value (5 / 15 min from the mic-holding sessions) becomes 1 hour.
    public static var sessionMinutes: Int {
        get {
            guard let stored = d.object(forKey: K.sessionMinutes) as? Int else { return defaultSessionMinutes }
            return nearestOption(stored)
        }
        set { d.set(nearestOption(newValue), forKey: K.sessionMinutes); changed() }
    }

    /// True when the ready session never ends on its own.
    public static var keepsReadyAlways: Bool { sessionMinutes == alwaysReady }

    /// "1 hour" / "8 hours" / "Always".
    public static func sessionLengthLabel(_ minutes: Int) -> String {
        if minutes <= alwaysReady { return "Always" }
        if minutes % 60 == 0 { return minutes == 60 ? "1 hour" : "\(minutes / 60) hours" }
        return "\(minutes) min"
    }

    private static func nearestOption(_ minutes: Int) -> Int {
        if minutes <= alwaysReady { return alwaysReady }
        let timed = sessionMinuteOptions.filter { $0 != alwaysReady }
        return timed.min(by: { abs($0 - minutes) < abs($1 - minutes) }) ?? defaultSessionMinutes
    }

    /// AI cleanup with Apple's on-device model. Default true.
    public static var cleanupEnabled: Bool {
        get { d.object(forKey: K.cleanupEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: K.cleanupEnabled); changed() }
    }

    /// Start/stop/error sounds. Default true.
    public static var soundsEnabled: Bool {
        get { d.object(forKey: K.soundsEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: K.soundsEnabled); changed() }
    }

    /// Parakeet model id the app's sessions use: "ultra" (default, most accurate) or "small"
    /// (parakeet-tdt-ctc-110m). Only the app reads it (the keyboard never runs speech recognition).
    public static var parakeetModel: String {
        get { d.string(forKey: K.parakeetModel) ?? "ultra" }
        set { d.set(newValue, forKey: K.parakeetModel); changed() }
    }

    /// App onboarding finished. Default false.
    public static var onboardingDone: Bool {
        get { d.bool(forKey: K.onboardingDone) }
        set { d.set(newValue, forKey: K.onboardingDone); changed() }
    }

    private static func changed() { FFDarwin.post(FFConstants.Note.settingsChanged) }
}
