import SwiftUI

// MARK: - Buttons

public enum FlowButtonKind: Sendable {
    case primary, secondary, ghost, outline, destructive
}

public enum FlowButtonSize: Sendable {
    case small, regular, large

    var height: CGFloat {
        switch self {
        case .small: return 32
        case .regular: return 40
        case .large: return 52
        }
    }

    var textStyle: FlowTextStyle {
        switch self {
        case .small: return .xsEmph
        case .regular: return .smEmph
        case .large: return .mdEmph
        }
    }
}

/// Flow button: `.buttonStyle(FlowButtonStyle(.primary))`.
public struct FlowButtonStyle: ButtonStyle {
    public var kind: FlowButtonKind
    public var size: FlowButtonSize
    public var fullWidth: Bool

    public init(_ kind: FlowButtonKind = .primary, size: FlowButtonSize = .regular, fullWidth: Bool = false) {
        self.kind = kind
        self.size = size
        self.fullWidth = fullWidth
    }

    public func makeBody(configuration: Configuration) -> some View {
        FlowButtonBody(configuration: configuration, kind: kind, size: size, fullWidth: fullWidth)
    }
}

private struct FlowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: FlowButtonKind
    let size: FlowButtonSize
    let fullWidth: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let pressed = configuration.isPressed
        configuration.label
            .flowText(size.textStyle)
            .lineLimit(1)
            .padding(.horizontal, size == .small ? 12 : 16)
            .frame(height: size.height)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .foregroundStyle(foreground)
            .background(
                RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous)
                    .fill(fill(pressed: pressed))
            )
            .overlay(
                RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous)
                    .strokeBorder(kind == .outline ? FlowColor.chipBorder : .clear, lineWidth: 1)
            )
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(pressed ? 0.98 : 1)
            .animation(FlowMotion.standard, value: pressed)
            .contentShape(Rectangle())
    }

    private var foreground: Color {
        switch kind {
        case .primary: return FlowColor.primaryForeground
        case .destructive: return .white
        default: return FlowColor.foreground
        }
    }

    private func fill(pressed: Bool) -> Color {
        switch kind {
        case .primary: return FlowColor.primary.opacity(pressed ? 0.85 : 1)
        case .secondary: return pressed ? FlowColor.mutedHover : FlowColor.backgroundSecondary
        case .ghost, .outline: return pressed ? FlowColor.ghostHover : .clear
        case .destructive: return FlowColor.destructive.opacity(pressed ? 0.85 : 1)
        }
    }
}

// MARK: - Card

/// Flow card surface: card fill, 1pt border, md radius, xs shadow.
public struct FlowCard<Content: View>: View {
    private let padding: CGFloat
    private let radius: CGFloat
    private let content: Content

    public init(padding: CGFloat = FlowSpacing.s16, radius: CGFloat = FlowRadius.lg, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.radius = radius
        self.content = content()
    }

    public var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous).fill(FlowColor.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(FlowColor.border, lineWidth: 1)
            )
            .flowShadow(.xs)
    }
}

extension View {
    /// Wraps the view in a Flow card surface.
    public func flowCard(padding: CGFloat = FlowSpacing.s16, radius: CGFloat = FlowRadius.lg) -> some View {
        FlowCard(padding: padding, radius: radius) { self }
    }
}

// MARK: - Logo

/// Original five-bar waveform mark, 21x20 design box.
public struct FlowLogoBarsShape: Shape {
    public static let designSize = CGSize(width: 21, height: 20)
    public static let barWidth: CGFloat = 2.6
    public static let barXs: [CGFloat] = [1, 5.4, 9.2, 13, 17.4]
    public static let barHeights: [CGFloat] = [9, 14, 19, 12, 16]
    public static let centerY: CGFloat = 10

    public init() {}

    public func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / Self.designSize.width, rect.height / Self.designSize.height)
        let offsetX = rect.minX + (rect.width - Self.designSize.width * scale) / 2
        let offsetY = rect.minY + (rect.height - Self.designSize.height * scale) / 2
        let radius = Self.barWidth / 2 * scale
        var path = Path()
        for (x, height) in zip(Self.barXs, Self.barHeights) {
            let bar = CGRect(
                x: offsetX + x * scale, y: offsetY + (Self.centerY - height / 2) * scale,
                width: Self.barWidth * scale, height: height * scale)
            path.addRoundedRect(in: bar, cornerSize: CGSize(width: radius, height: radius))
        }
        return path
    }
}

/// The Flow logo mark.
public struct FlowLogoMark: View {
    public var height: CGFloat
    public var color: Color

    public init(height: CGFloat = 20, color: Color = FlowColor.logoFill) {
        self.height = height
        self.color = color
    }

    public var body: some View {
        FlowLogoBarsShape()
            .fill(color)
            .frame(width: height * FlowLogoBarsShape.designSize.width / FlowLogoBarsShape.designSize.height, height: height)
            .accessibilityLabel("Free Flow")
    }
}

/// The "Flow" wordmark: Figtree 22 weight 650, tracking -0.4.
public struct FlowWordmark: View {
    public var color: Color
    public init(color: Color = FlowColor.logoFill) { self.color = color }
    public var body: some View {
        Text("Flow")
            .font(FlowFont.sans(22, weight: 650))
            .tracking(-0.4)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
    }
}
