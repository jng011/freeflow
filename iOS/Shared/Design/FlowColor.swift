import SwiftUI
import UIKit

/// Flow color tokens (ported from the Mac app). Semantic tokens follow light/dark
/// via UIColor dynamic providers; palette ramps are fixed in both modes.
public enum FlowColor {
    // MARK: - Builders

    public static func uiHex(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    public static func uiDynamic(light: UInt32, dark: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor { traits in
            uiHex(traits.userInterfaceStyle == .dark ? dark : light, alpha: alpha)
        }
    }

    /// A fixed sRGB color.
    public static func hex(_ hex: UInt32, alpha: Double = 1) -> Color {
        Color(uiColor: uiHex(hex, alpha: CGFloat(alpha)))
    }

    /// A color that resolves per appearance.
    public static func dynamic(light: UInt32, dark: UInt32, alpha: Double = 1) -> Color {
        Color(uiColor: uiDynamic(light: light, dark: dark, alpha: CGFloat(alpha)))
    }

    // MARK: - Semantic tokens

    public static let background = dynamic(light: 0xFCFCFB, dark: 0x1A1A1A)
    public static let backgroundSecondary = dynamic(light: 0xEEEBE3, dark: 0x30302F)
    public static let backgroundTertiary = dynamic(light: 0xF5F4F0, dark: 0x202020)
    public static let card = dynamic(light: 0xFFFFFF, dark: 0x000000)
    public static let primary = dynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let primaryForeground = dynamic(light: 0xFCFCFB, dark: 0x1A1A1A)
    /// Switch "on" track. `primary` in dark is near-white, which hides the white thumb; dark mode uses a
    /// mid gray so the thumb stays visible.
    public static let toggleOn = dynamic(light: 0x1A1A1A, dark: 0x7A7A78)
    public static let foreground = dynamic(light: 0x1A1A1A, dark: 0xE9E8E1)
    public static let foregroundSecondary = dynamic(light: 0x1A1A1A, dark: 0xDEDDD7)
    public static let foregroundTertiary = dynamic(light: 0x71716E, dark: 0x9D9C98)
    public static let border = dynamic(light: 0xEEEBE3, dark: 0x30302F)
    public static let ring = dynamic(light: 0x4D4A42, dark: 0xEEEBE3)
    public static let neutral200 = dynamic(light: 0xEEEBE3, dark: 0x30302F)
    public static let neutral300 = dynamic(light: 0xEEEBE3, dark: 0x30302F)
    public static let neutral500 = dynamic(light: 0x4D4A42, dark: 0x9D9C98)
    public static let neutral600 = dynamic(light: 0x30302F, dark: 0xDEDDD7)
    public static let neutral800 = dynamic(light: 0x1A1A1A, dark: 0xE9E8E1)
    public static let shadeWhite = dynamic(light: 0xFFFFFF, dark: 0x1A1A1A)
    public static let shadeBlack = dynamic(light: 0x000000, dark: 0xE9E8E1)
    public static let mutedHover = dynamic(light: 0xF1EBE1, dark: 0x30302F)
    public static let destructive = dynamic(light: 0xDC2626, dark: 0xFF5757)
    public static let success = dynamic(light: 0x059669, dark: 0x34D399)
    public static let warning = dynamic(light: 0xEA580C, dark: 0xF97316)
    public static let info = dynamic(light: 0x2563EB, dark: 0x60A5FA)
    public static let switchOff = dynamic(light: 0xC5C0B3, dark: 0x5B5B59)
    public static let heatEmpty = dynamic(light: 0xC5C0B3, dark: 0x5B5B59)
    public static let heatPreAccount = dynamic(light: 0xEEEBE3, dark: 0x464544)
    public static let gaugeTrack = dynamic(light: 0xC5C0B3, dark: 0x464544)
    public static let chipBorder = dynamic(light: 0xC5C0B3, dark: 0x5B5B59)
    public static let chipActiveFill = dynamic(light: 0xF7EBFF, dark: 0x502B66)
    public static let dictSelected = dynamic(light: 0xFCF7FF, dark: 0x3C2947)
    public static let logoFill = dynamic(light: 0x312D37, dark: 0xE9E8E1)
    public static let keycapFill = dynamic(light: 0xFFFFFF, dark: 0x464544)
    public static let keycapEdge = dynamic(light: 0xD3CED6, dark: 0x5B5B59)
    /// Modal scrim: rgba(26,26,26,0.30).
    public static let scrim = hex(0x1A1A1A, alpha: 0.30)

    // UIKit variants (keyboard extension chrome).
    public static let uiBackground = uiDynamic(light: 0xFCFCFB, dark: 0x1A1A1A)
    public static let uiBackgroundTertiary = uiDynamic(light: 0xF5F4F0, dark: 0x202020)
    public static let uiForeground = uiDynamic(light: 0x1A1A1A, dark: 0xE9E8E1)
    public static let uiForegroundTertiary = uiDynamic(light: 0x71716E, dark: 0x9D9C98)
    public static let uiKeycapFill = uiDynamic(light: 0xFFFFFF, dark: 0x464544)
    public static let uiKeycapEdge = uiDynamic(light: 0xD3CED6, dark: 0x5B5B59)
    public static let uiPrimary = uiDynamic(light: 0x1A1A1A, dark: 0xFCFCFB)
    public static let uiPrimaryForeground = uiDynamic(light: 0xFCFCFB, dark: 0x1A1A1A)

    // MARK: - Sand
    public static let sand50 = hex(0xFCFCFB)
    public static let sand100 = hex(0xFAF9F7)
    public static let sand200 = hex(0xF8F7F3)
    public static let sand300 = hex(0xF7F6F2)
    public static let sand500 = hex(0xF5F4F0)
    public static let sand600 = hex(0xEEEBE3)
    public static let sand700 = hex(0xC5C0B3)
    public static let sand800 = hex(0xA39D8E)
    public static let sand900 = hex(0x736E62)
    public static let sand950 = hex(0x4D4A42)

    // MARK: - Vast
    public static let vast50 = hex(0xE9E8E1)
    public static let vast100 = hex(0xDEDDD7)
    public static let vast300 = hex(0xB3B2AD)
    public static let vast400 = hex(0x9D9C98)
    public static let vast600 = hex(0x71716E)
    public static let vast700 = hex(0x5B5B59)
    public static let vast800 = hex(0x464544)
    public static let vast900 = hex(0x30302F)
    public static let vast925 = hex(0x202020)
    public static let vast950 = hex(0x1A1A1A)

    // MARK: - Dawn
    public static let dawn100 = hex(0xFCF7FF)
    public static let dawn200 = hex(0xFAF1FF)
    public static let dawn300 = hex(0xF7EBFF)
    public static let dawn400 = hex(0xF4E1FF)
    public static let dawn500 = hex(0xF0D7FF)
    public static let dawn600 = hex(0xD2ACE9)
    public static let dawn700 = hex(0xA26EC1)
    public static let dawn800 = hex(0x6C358C)
    public static let dawn900 = hex(0x502B66)
    public static let dawn950 = hex(0x3C2947)

    // MARK: - Fathom
    public static let fathom100 = hex(0xCEEDEA)
    public static let fathom300 = hex(0x9FD9CF)
    public static let fathom400 = hex(0x84CDC1)
    public static let fathom500 = hex(0x68BDB0)
    public static let fathom700 = hex(0x369489)
    public static let fathom800 = hex(0x247872)
    public static let fathom900 = hex(0x1A5C5C)
    public static let fathom950 = hex(0x034F46)

    // MARK: - Accents
    public static let chord300 = hex(0xCEA8F8)
    public static let chord600 = hex(0x7232A6)
    public static let glow300 = hex(0xFFA946)
    public static let lumen = hex(0xFFFFEB)
    public static let signal500 = hex(0xFFBCF2)
    public static let pulse700 = hex(0x7F1C34)
    public static let flare400 = hex(0xFF6C4C)
    public static let searchHighlight = hex(0xFFE788)
    public static let destructive500 = hex(0xEE6A6A)
    public static let destructiveHover = hex(0xF87171)
    public static let green100 = hex(0xD1FAE5)
    public static let green800 = hex(0x065F46)
    public static let warning400 = hex(0xFFD467)
    public static let badgeRed = hex(0xEF4444)
    /// Ghost button pressed: rgba(197,192,179,0.2).
    public static let ghostHover = hex(0xC5C0B3, alpha: 0.2)
}
