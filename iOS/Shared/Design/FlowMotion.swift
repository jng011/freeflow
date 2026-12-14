import SwiftUI
import UIKit

// MARK: - Motion

public enum FlowMotion {
    /// Presses, background changes, switch thumb.
    public static let standard = Animation.spring(duration: 0.15, bounce: 0)
    public static let theme = Animation.easeInOut(duration: 0.2)
    public static let dialogIn = Animation.spring(duration: 0.15, bounce: 0)
    public static let toastIn = Animation.spring(duration: 0.15, bounce: 0.1)
    public static let toastOut = Animation.easeOut(duration: 0.8)
    public static let menuIn = Animation.easeOut(duration: 0.08)
    /// Flow mic/bar morph: 100 ms, cubic-bezier(0.05, 0.6, 0.4, 0.95).
    public static let barMorph = Animation.timingCurve(0.05, 0.6, 0.4, 0.95, duration: 0.1)
    /// Toast morph: 420 ms spring, no overshoot.
    public static let toastMorph = Animation.spring(duration: 0.42, bounce: 0)

    @MainActor public static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    /// `animation` unless Reduce Motion is on.
    @MainActor public static func respecting(_ animation: Animation) -> Animation? {
        reduceMotion ? nil : animation
    }
}

// MARK: - Shadows

public enum FlowShadow: Sendable {
    case xs, sm, md, lg, xl

    fileprivate struct Layer {
        let y: CGFloat
        let blur: CGFloat
        let opacity: Double
    }

    fileprivate var layers: (Layer, Layer?) {
        switch self {
        case .xs: return (Layer(y: 1, blur: 2, opacity: 0.05), nil)
        case .sm: return (Layer(y: 1, blur: 3, opacity: 0.1), Layer(y: 1, blur: 2, opacity: 0.1))
        case .md: return (Layer(y: 4, blur: 6, opacity: 0.1), Layer(y: 2, blur: 4, opacity: 0.1))
        case .lg: return (Layer(y: 10, blur: 15, opacity: 0.1), Layer(y: 4, blur: 6, opacity: 0.1))
        case .xl: return (Layer(y: 20, blur: 25, opacity: 0.1), Layer(y: 8, blur: 10, opacity: 0.1))
        }
    }
}

private struct FlowShadowModifier: ViewModifier {
    let shadow: FlowShadow
    func body(content: Content) -> some View {
        let (first, second) = shadow.layers
        content
            .shadow(color: FlowColor.hex(0x1A1A1A, alpha: first.opacity), radius: first.blur / 2, x: 0, y: first.y)
            .shadow(
                color: FlowColor.hex(0x1A1A1A, alpha: second?.opacity ?? 0),
                radius: (second?.blur ?? 0) / 2, x: 0, y: second?.y ?? 0)
    }
}

extension View {
    public func flowShadow(_ shadow: FlowShadow) -> some View { modifier(FlowShadowModifier(shadow: shadow)) }
}

// MARK: - Radii and spacing

public enum FlowRadius {
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 6
    /// Buttons, inputs, tiles.
    public static let sm: CGFloat = 8
    public static let menu: CGFloat = 10
    /// Cards, modals.
    public static let md: CGFloat = 12
    /// List containers, banners, card stacks.
    public static let lg: CGFloat = 16
    public static let pill: CGFloat = 18
    public static let page: CGFloat = 24
}

public enum FlowSpacing {
    public static let s2: CGFloat = 2
    public static let s4: CGFloat = 4
    public static let s8: CGFloat = 8
    public static let s12: CGFloat = 12
    public static let s16: CGFloat = 16
    public static let s20: CGFloat = 20
    public static let s24: CGFloat = 24
    public static let s32: CGFloat = 32
    public static let s40: CGFloat = 40
    public static let s48: CGFloat = 48
}
