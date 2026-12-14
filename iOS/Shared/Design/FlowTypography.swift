import CoreText
import SwiftUI
import UIKit

// MARK: - Resource lookup

/// Finds bundled resources whether XcodeGen copied them flat or kept their folder.
public enum FlowResources {
    public static func url(_ name: String, ext: String, folder: String? = nil) -> URL? {
        let bundles = [Bundle.main, Bundle(for: FlowBundleToken.self)]
        for bundle in bundles {
            if let url = bundle.url(forResource: name, withExtension: ext) { return url }
            if let folder {
                if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: folder) { return url }
                if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: "Resources/\(folder)") {
                    return url
                }
            }
        }
        return nil
    }
}

private final class FlowBundleToken {}

// MARK: - Font registration

public enum FlowFonts {
    public enum Face: String, CaseIterable, Sendable {
        case sans = "Figtree-Variable"
        case sansItalic = "Figtree-Italic-Variable"
        case serif = "EBGaramond-Variable"
        case serifItalic = "EBGaramond-Italic-Variable"
        case mono = "GoogleSansCode-Variable"
    }

    nonisolated(unsafe) private static var didRegister = false
    nonisolated(unsafe) private static var baseDescriptors: [Face: CTFontDescriptor] = [:]
    nonisolated(unsafe) private static var missingFaces: Set<Face> = []
    nonisolated(unsafe) private static var fontCache: [String: CTFont] = [:]
    private static let lock = NSLock()

    /// Registers the bundled fonts for this process (.process scope). Idempotent; missing files are skipped.
    /// Call once at launch (app) or in viewDidLoad (keyboard).
    public static func registerAll() {
        lock.lock()
        defer { lock.unlock() }
        guard !didRegister else { return }
        didRegister = true
        for face in Face.allCases {
            guard let url = FlowResources.url(face.rawValue, ext: "ttf", folder: "Fonts") else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    private static func baseDescriptor(for face: Face) -> CTFontDescriptor? {
        if let cached = baseDescriptors[face] { return cached }
        if missingFaces.contains(face) { return nil }
        guard let url = FlowResources.url(face.rawValue, ext: "ttf", folder: "Fonts"),
            let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
            let first = descriptors.first
        else {
            missingFaces.insert(face)
            return nil
        }
        baseDescriptors[face] = first
        return first
    }

    /// A CTFont for the face at size and 'wght' axis value, or nil when the file is missing.
    public static func ctFont(_ face: Face, size: CGFloat, weight: CGFloat, stylisticAlternates: Bool) -> CTFont? {
        let key = "\(face.rawValue)|\(size)|\(weight)|\(stylisticAlternates)"
        lock.lock()
        defer { lock.unlock() }
        if let cached = fontCache[key] { return cached }
        guard let base = baseDescriptor(for: face) else { return nil }
        let wghtTag: UInt32 = 0x7767_6874  // 'wght'
        var attributes: [CFString: Any] = [
            kCTFontVariationAttribute: [NSNumber(value: wghtTag): NSNumber(value: Double(weight))]
        ]
        if stylisticAlternates {
            attributes[kCTFontFeatureSettingsAttribute] = [
                [kCTFontOpenTypeFeatureTag: "salt", kCTFontOpenTypeFeatureValue: NSNumber(value: 1)] as [CFString: Any]
            ]
        }
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(base, attributes as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        fontCache[key] = font
        return font
    }

    /// UIFont variant for UIKit (keyboard keys). Falls back to the system font.
    public static func uiFont(_ face: Face = .sans, size: CGFloat, weight: CGFloat = 400) -> UIFont {
        if let ct = ctFont(face, size: size, weight: weight, stylisticAlternates: face == .sans) {
            return ct as UIFont
        }
        return .systemFont(ofSize: size, weight: FlowFont.uiWeight(weight))
    }
}

// MARK: - Fonts

public enum FlowFont {
    /// Figtree with the 'wght' axis and stylistic alternates on.
    public static func sans(_ size: CGFloat, weight: CGFloat = 400) -> Font {
        if let font = FlowFonts.ctFont(.sans, size: size, weight: weight, stylisticAlternates: true) {
            return Font(font)
        }
        return .system(size: size, weight: systemWeight(weight))
    }

    /// EB Garamond.
    public static func serif(_ size: CGFloat, italic: Bool = false, weight: CGFloat = 400) -> Font {
        if let font = FlowFonts.ctFont(italic ? .serifItalic : .serif, size: size, weight: weight, stylisticAlternates: false) {
            return Font(font)
        }
        let base = Font.system(size: size, weight: systemWeight(weight), design: .serif)
        return italic ? base.italic() : base
    }

    /// Google Sans Code.
    public static func mono(_ size: CGFloat, weight: CGFloat = 400) -> Font {
        if let font = FlowFonts.ctFont(.mono, size: size, weight: weight, stylisticAlternates: false) {
            return Font(font)
        }
        return .system(size: size, weight: systemWeight(weight), design: .monospaced)
    }

    public static func systemWeight(_ weight: CGFloat) -> Font.Weight {
        switch weight {
        case ..<250: return .thin
        case ..<350: return .light
        case ..<450: return .regular
        case ..<540: return .medium
        case ..<650: return .semibold
        case ..<750: return .bold
        default: return .heavy
        }
    }

    public static func uiWeight(_ weight: CGFloat) -> UIFont.Weight {
        switch weight {
        case ..<250: return .thin
        case ..<350: return .light
        case ..<450: return .regular
        case ..<540: return .medium
        case ..<650: return .semibold
        case ..<750: return .bold
        default: return .heavy
        }
    }
}

// MARK: - Text styles

public enum FlowTextStyle: CaseIterable, Sendable {
    case lg, lgEmph
    case md, mdEmph, mdStrong
    case sm, smEmph, smStrong
    case xs, xsEmph, xsStrong
    case xxs
    case time
    case h1, h2, h3, h4
    case label
    case serif28, serif36, serif48, serif65, serif72

    public var size: CGFloat {
        switch self {
        case .lg, .lgEmph: return 18
        case .md, .mdEmph, .mdStrong: return 16
        case .sm, .smEmph, .smStrong: return 15
        case .xs, .xsEmph, .xsStrong: return 12
        case .xxs: return 10
        case .time: return 13
        case .h1: return 24
        case .h2: return 28
        case .h3: return 20
        case .h4: return 18
        case .label: return 12
        case .serif28: return 28
        case .serif36: return 36
        case .serif48: return 48
        case .serif65: return 65
        case .serif72: return 72
        }
    }

    public var lineHeight: CGFloat {
        switch self {
        case .lg, .lgEmph: return 28
        case .md, .mdEmph, .mdStrong: return 24
        case .sm, .smEmph, .smStrong: return 20
        case .xs, .xsEmph, .xsStrong: return 20
        case .xxs: return 18
        case .time: return 20
        case .h1: return 32
        case .h2: return 34
        case .h3: return 28
        case .h4: return 24
        case .label: return 20
        case .serif28: return 28
        case .serif36: return 40
        case .serif48: return 48
        case .serif65: return 65
        case .serif72: return 72
        }
    }

    public var weight: CGFloat {
        switch self {
        case .lgEmph, .mdEmph, .smEmph, .xsEmph: return 550
        case .mdStrong, .smStrong, .xsStrong: return 600
        case .h1, .h2, .h3, .h4, .label: return 600
        default: return 400
        }
    }

    public var isSerif: Bool {
        switch self {
        case .serif28, .serif36, .serif48, .serif65, .serif72: return true
        default: return false
        }
    }

    public var isUppercase: Bool { self == .label }

    /// Letter spacing in points.
    public var tracking: CGFloat {
        switch self {
        case .label: return 0.9
        case .serif28, .serif36, .serif48, .serif65, .serif72: return -0.04 * size
        default: return 0
        }
    }

    public var font: Font { isSerif ? FlowFont.serif(size) : FlowFont.sans(size, weight: weight) }

    public var italicFont: Font {
        isSerif ? FlowFont.serif(size, italic: true) : FlowFont.sans(size, weight: weight).italic()
    }

    /// Extra spacing so the line box matches the CSS line height.
    public var lineSpacing: CGFloat { max(0, lineHeight - size * 1.2) }
}

private struct FlowTextModifier: ViewModifier {
    let style: FlowTextStyle
    func body(content: Content) -> some View {
        content
            .font(style.font)
            .lineSpacing(style.lineSpacing)
            .tracking(style.tracking)
            .textCase(style.isUppercase ? .uppercase : nil)
    }
}

extension View {
    /// Applies a Flow text style: font, line spacing, tracking and (for labels) uppercase.
    public func flowText(_ style: FlowTextStyle) -> some View {
        modifier(FlowTextModifier(style: style))
    }
}
