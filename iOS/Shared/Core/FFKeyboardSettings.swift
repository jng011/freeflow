import Foundation

/// Keyboard typing settings, in the App Group defaults so the app's Settings and the keyboard share them.
/// A keyboard that can't read the group (no Full Access) falls back to the defaults below.
public enum FFKeyboardSettings {
    public static let autocorrectKey = "ff.keyboard.autocorrect"
    public static let doubleSpacePeriodKey = "ff.keyboard.doubleSpacePeriod"
    public static let autoCapitalizeKey = "ff.keyboard.autoCapitalize"
    public static let keyClicksKey = "ff.keyboard.haptics"

    private static var d: UserDefaults { FFGroup.defaults }

    /// Auto-correction (system-keyboard style). Default on.
    public static var autocorrect: Bool {
        get { d.object(forKey: autocorrectKey) as? Bool ?? true }
        set { d.set(newValue, forKey: autocorrectKey); changed() }
    }

    /// Two spaces type ". ". Default on.
    public static var doubleSpacePeriod: Bool {
        get { d.object(forKey: doubleSpacePeriodKey) as? Bool ?? true }
        set { d.set(newValue, forKey: doubleSpacePeriodKey); changed() }
    }

    /// Capital letter at the start of a sentence. Default on.
    public static var autoCapitalize: Bool {
        get { d.object(forKey: autoCapitalizeKey) as? Bool ?? true }
        set { d.set(newValue, forKey: autoCapitalizeKey); changed() }
    }

    /// Key haptics (needs Full Access). Default on.
    public static var keyHaptics: Bool {
        get { d.object(forKey: keyClicksKey) as? Bool ?? true }
        set { d.set(newValue, forKey: keyClicksKey); changed() }
    }

    private static func changed() { FFDarwin.post(FFConstants.Note.settingsChanged) }
}
