import UIKit

/// Keyboard tokens (ios-keyboard-spec §2.1). Every keyboard colour lives here; all are dynamic.
extension FlowColor {
    /// Light mode matches the system keyboard chrome (#E2E3E9, the strip under the keys that holds the globe
    /// and mic, which a keyboard cannot colour) and the reference (reference/ios/keyboard-idle-session-light):
    /// a warm beige here showed as a two-tone seam against that strip.
    public static let kbBackground = uiDynamic(light: 0xE2E3E9, dark: 0x202020)
    /// Letter keys and space.
    public static let kbKey = uiDynamic(light: 0xFFFFFF, dark: 0x464544)
    /// Shift, delete, "123"/"ABC"/"#+=", return: white like the letters in light mode (reference), the same
    /// grey as letters in dark mode (video).
    public static let kbKeyFunction = uiDynamic(light: 0xFFFFFF, dark: 0x464544)
    /// Engaged shift / caps lock: white in light mode (like the system), lighter grey in dark mode.
    public static let kbKeyActive = uiDynamic(light: 0xFFFFFF, dark: 0x5B5B59)
    /// Letter-style keys (space, cancel circle) while touched.
    public static let kbKeyPressed = uiDynamic(light: 0xC6C9D1, dark: 0x5B5B59)
    /// Function keys while touched.
    public static let kbKeyFunctionPressed = uiDynamic(light: 0xC6C9D1, dark: 0x5B5B59)
    /// Key bottom hairline: black 18 % in light mode, none in dark mode.
    public static let kbKeyShadow = UIColor { traits in
        traits.userInterfaceStyle == .dark ? .clear : UIColor(white: 0, alpha: 0.18)
    }
    public static let kbLegend = uiDynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let kbDivider = uiDynamic(light: 0xC2C5CC, dark: 0x30302F)
    public static let kbPrimary = uiDynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let kbPrimaryGlyph = uiDynamic(light: 0xFCFCFB, dark: 0x1A1A1A)
    public static let kbPrimaryPressed = uiDynamic(light: 0x464544, dark: 0xB3B2AD)
    public static let kbPrimaryGlyphDisabled = uiDynamic(light: 0x9D9C98, dark: 0x9D9C98)
    public static let kbNeutralCircle = uiDynamic(light: 0xFFFFFF, dark: 0x5B5B59)
    public static let kbNeutralGlyph = uiDynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let kbBusyFill = uiDynamic(light: 0xC6C9D1, dark: 0x71716E)
    public static let kbBusySpokes = uiDynamic(light: 0xFCFCFB, dark: 0x202020)
    public static let kbWave = uiDynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let kbWaveBusy = uiDynamic(light: 0x736E62, dark: 0x71716E)
    /// Spec values (#A39D8E / #5B5B59) fail the spec's own 3:1 check against kbBackground
    /// (2.3:1 light, 2.4:1 dark), so both are raised per §9: #857F70 (3.1:1 on #E2E3E9) and #71716E (3.3:1).
    public static let kbWaveIdle = uiDynamic(light: 0x857F70, dark: 0x71716E)

    /// Keyboard menu panel: in light mode the off-white card with a warm hairline. Dark mode: #3A3A39 (two steps above the #202020 panel and above the #464544 keys' luminance gap) with a
    /// 16 % white rim and a deep shadow, so it clearly floats over the keys like the system's dark menus.
    public static let kbMenuPanel = uiDynamic(light: 0xFCFCFB, dark: 0x3A3A39)
    public static let kbMenuBorder = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.08)
    }
    /// Stats tiles inside the menu panel.
    public static let kbMenuTile = uiDynamic(light: 0xF1F0EC, dark: 0x464544)
    /// Caps lock: the shift key turns solid (primary fill, inverted glyph) so the lock reads at a glance.
    public static let kbCapsLock = uiDynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let kbCapsLockGlyph = uiDynamic(light: 0xFCFCFB, dark: 0x1A1A1A)
    /// Action return keys (send, go, search, done, join, route) and the accent-strip selection.
    public static let kbReturnProminent = uiDynamic(light: 0x007AFF, dark: 0x0A84FF)
    /// Suggestion slot while touched.
    public static let kbSuggestionPressed = uiDynamic(light: 0xFFFFFF, dark: 0x464544)

    public static let uiWarning = uiDynamic(light: 0xEA580C, dark: 0xF97316)
    public static let uiDestructive = uiDynamic(light: 0xDC2626, dark: 0xFF5757)
}
