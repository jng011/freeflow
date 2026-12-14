import UIKit

// MARK: - Waveform (spec §6)

/// Ten 5 pt capsule bars on a 13 pt pitch, drawn with ten CALayers (no redraws).
/// `.live` runs a 60 fps display link that smooths the app's level (published at ~20 Hz) with a
/// frame-rate independent one-pole filter, so bars move every frame even between level updates.
final class KBWaveformView: UIView {
    enum Mode: Equatable { case hidden, dots, live, frozen, loading }

    static let barCount = 10
    static let barWidth: CGFloat = 5
    static let pitch: CGFloat = 13
    static let minHeight: CGFloat = 5
    static let envelope: [CGFloat] = [0.52, 0.72, 0.86, 0.94, 1.00, 1.00, 0.94, 0.86, 0.72, 0.52]
    static let attack: CGFloat = 0.05
    static let release: CGFloat = 0.15
    static let floorLevel: CGFloat = 0.05
    static let sweepPeriod: CFTimeInterval = 1.2

    var maxHeight: CGFloat = 80 { didSet { if maxHeight != oldValue { layoutBars() } } }
    private(set) var mode: Mode = .hidden

    private let bars: [CALayer]
    private var heights: [CGFloat]
    private var target: CGFloat = 0
    private var smoothed: CGFloat = 0
    private var releasing = false
    private var rippleClock: CGFloat = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var sweepStart: CFTimeInterval = 0
    private var link: CADisplayLink?

    override init(frame: CGRect) {
        bars = (0..<Self.barCount).map { _ in CALayer() }
        heights = Array(repeating: Self.minHeight, count: Self.barCount)
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        for bar in bars {
            bar.cornerRadius = Self.barWidth / 2
            layer.addSublayer(bar)
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBWaveformView, _) in self.applyColors() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setMode(_ next: Mode) {
        guard next != mode else { return }
        let old = mode
        mode = next
        isHidden = next == .hidden
        switch next {
        case .hidden, .dots:
            heights = Array(repeating: Self.minHeight, count: Self.barCount)
        case .live:
            // Dots become bars at floor height and follow the level at once (spec §6.4).
            if old != .live {
                smoothed = 0
                target = 0
                releasing = false
            }
        case .frozen, .loading:
            // Keep the last rendered heights (spec §6.3).
            sweepStart = CACurrentMediaTime()
        }
        lastTimestamp = 0
        applyColors()
        if next == .live { renderLive(dt: 0) } else { layoutBars() }
        updateLink()
    }

    /// The app's mic level, 0…1.
    func push(_ level: Float) {
        guard !releasing else { return }
        target = CGFloat(max(0, min(1, level)))
    }

    /// Confirm touch-down: the bars fall toward the floor until processing freezes them.
    func releaseToFloor() {
        releasing = true
        target = 0
    }

    /// Confirm touch left the button: follow the level again.
    func resumeLive() { releasing = false }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutBars()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLink()
    }

    override var isHidden: Bool { didSet { if isHidden != oldValue { updateLink() } } }

    private func updateLink() {
        let reduce = UIAccessibility.isReduceMotionEnabled
        let wants = window != nil && !isHidden && (mode == .live || (mode == .loading && !reduce))
        if wants {
            let range =
                mode == .live
                ? CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                : CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            if link == nil {
                let l = CADisplayLink(target: KBDisplayLinkProxy(self), selector: #selector(KBDisplayLinkProxy.tick(_:)))
                l.add(to: .main, forMode: .common)
                link = l
            }
            link?.preferredFrameRateRange = range
        } else {
            link?.invalidate()
            link = nil
        }
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTimestamp == 0 ? 1.0 / 60 : min(0.1, max(0, now - lastTimestamp))
        lastTimestamp = now
        switch mode {
        case .live: renderLive(dt: CGFloat(dt))
        case .loading: applyColors()
        default: break
        }
    }

    private func renderLive(dt: CGFloat) {
        if dt > 0 {
            let tau = target > smoothed ? Self.attack : Self.release
            smoothed += (target - smoothed) * (1 - exp(-dt / tau))
            rippleClock += dt
        }
        let reduce = UIAccessibility.isReduceMotionEnabled
        // The level is already mapped to height (FFLevelMeter); only smooth and ripple it here.
        let s = max(smoothed, Self.floorLevel)
        for i in 0..<Self.barCount {
            let ripple = reduce ? 1 : 0.82 + 0.18 * sin(2 * .pi * (rippleClock / 0.5 + CGFloat(i) / 5))
            let v = min(1, max(0, s * Self.envelope[i] * ripple))
            heights[i] = Self.minHeight + (maxHeight - Self.minHeight) * v
        }
        layoutBars()
    }

    private func layoutBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let total = Self.pitch * CGFloat(Self.barCount - 1) + Self.barWidth
        let x0 = bounds.midX - total / 2
        for (i, bar) in bars.enumerated() {
            let h = min(heights[i], maxHeight)
            bar.frame = CGRect(x: x0 + CGFloat(i) * Self.pitch, y: bounds.midY - h / 2, width: Self.barWidth, height: h)
        }
        CATransaction.commit()
    }

    private func applyColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let t = traitCollection
        switch mode {
        case .hidden, .dots:
            let c = FlowColor.kbWaveIdle.resolvedColor(with: t).cgColor
            bars.forEach { $0.backgroundColor = c }
        case .live:
            let c = FlowColor.kbWave.resolvedColor(with: t).cgColor
            bars.forEach { $0.backgroundColor = c }
        case .frozen:
            let c = FlowColor.kbWaveBusy.resolvedColor(with: t).cgColor
            bars.forEach { $0.backgroundColor = c }
        case .loading:
            let busy = FlowColor.kbWaveBusy.resolvedColor(with: t)
            let full = FlowColor.kbWave.resolvedColor(with: t)
            guard !UIAccessibility.isReduceMotionEnabled else {
                bars.forEach { $0.backgroundColor = busy.cgColor }
                break
            }
            let mid = Self.mix(busy, full, 0.5)
            // One left-to-right sweep per 1.2 s; the highlight enters and leaves past the ends.
            let phase = (CACurrentMediaTime() - sweepStart).truncatingRemainder(dividingBy: Self.sweepPeriod) / Self.sweepPeriod
            let pos = Int((phase * Double(Self.barCount + 2)).rounded(.down)) - 1
            for (i, bar) in bars.enumerated() {
                let d = abs(i - pos)
                bar.backgroundColor = (d == 0 ? full : d == 1 ? mid : busy).cgColor
            }
        }
        CATransaction.commit()
    }

    private static func mix(_ a: UIColor, _ b: UIColor, _ t: CGFloat) -> UIColor {
        var (ar, ag, ab, aa): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (br, bg, bb, ba): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return UIColor(red: ar + (br - ar) * t, green: ag + (bg - ag) * t, blue: ab + (bb - ab) * t, alpha: aa + (ba - aa) * t)
    }
}

/// Holds the waveform weakly so the display link doesn't retain it.
@MainActor
private final class KBDisplayLinkProxy: NSObject {
    weak var target: KBWaveformView?
    init(_ target: KBWaveformView) { self.target = target }
    @objc func tick(_ link: CADisplayLink) {
        guard let target else {
            link.invalidate()
            return
        }
        target.tick(link)
    }
}

// MARK: - Logo

/// The Free Flow five-bar mark from the shared FlowLogoBarsShape.
final class KBLogoView: UIView {
    var color: UIColor = .white { didSet { updateColor() } }
    private let shape = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(shape)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBLogoView, _) in self.updateColor() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColor() { shape.fillColor = color.resolvedColor(with: traitCollection).cgColor }

    override func layoutSubviews() {
        super.layoutSubviews()
        shape.frame = bounds
        shape.path = FlowLogoBarsShape().path(in: bounds).cgPath
    }
}

// MARK: - Press fill helper

@MainActor
private func kbSetFill(_ view: UIView, _ color: UIColor, fadeBack: Bool) {
    if fadeBack, !UIAccessibility.isReduceMotionEnabled {
        // Touch-up: fade back over 0.27 s, ease-out (spec §7).
        UIView.animate(
            withDuration: 0.27, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
        ) { view.backgroundColor = color }
    } else {
        view.layer.removeAllAnimations()
        view.backgroundColor = color
    }
}

// MARK: - Right-slot action button

/// The right slot is one control whose look follows the state, so a hold that started on the mic keeps
/// tracking the same touch while the slot turns into the confirm button.
final class KBActionButton: UIControl {
    enum Mode: Equatable { case start, mic, micDisabled, confirm, busy }

    private(set) var mode: Mode = .start
    var diameter: CGFloat = 46 { didSet { setNeedsLayout() } }

    private let fill = UIView()
    private let label = UILabel()
    private let logo = KBLogoView()
    private let glyph = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        fill.isUserInteractionEnabled = false
        fill.layer.cornerCurve = .continuous
        addSubview(fill)
        label.text = "Start"
        label.font = FlowFonts.uiFont(.sans, size: 17, weight: 600)
        label.textColor = FlowColor.kbPrimaryGlyph
        addSubview(label)
        logo.color = FlowColor.kbPrimaryGlyph
        addSubview(logo)
        glyph.contentMode = .center
        glyph.isUserInteractionEnabled = false
        addSubview(glyph)
        spinner.color = FlowColor.kbBusySpokes
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        addSubview(spinner)
        isAccessibilityElement = true
        apply()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setMode(_ next: Mode) {
        guard next != mode else { return }
        let old = mode
        mode = next
        apply()
        if next == .busy, old != .busy, !UIAccessibility.isReduceMotionEnabled {
            // Busy circle fades in from ~55 % over 0.35 s, ease-out (spec §3.2).
            fill.alpha = 0.55
            spinner.alpha = 0.55
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.fill.alpha = 1
                self.spinner.alpha = 1
            }
        }
        setNeedsLayout()
    }

    /// Start capsule: hugs its content but at least 105 pt; otherwise a circle.
    var preferredWidth: CGFloat {
        guard mode == .start else { return diameter }
        let textW = ceil(label.intrinsicContentSize.width)
        return max(105, 21 + textW + 17 + 19 + 14)
    }

    private func apply() {
        let isStart = mode == .start
        label.isHidden = !isStart
        logo.isHidden = !isStart
        glyph.isHidden = isStart || mode == .busy
        switch mode {
        case .mic, .micDisabled:
            glyph.image = UIImage(
                systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
            glyph.tintColor = mode == .mic ? FlowColor.kbPrimaryGlyph : FlowColor.kbPrimaryGlyphDisabled
        case .confirm:
            glyph.image = UIImage(
                systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
            glyph.tintColor = FlowColor.kbPrimaryGlyph
        default:
            break
        }
        if mode == .busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        if mode != .busy {
            fill.layer.removeAllAnimations()
            fill.alpha = 1
        }
        // A press shows only on the control it started on: a mic touch still held when the slot turns into
        // the confirm button (hold-to-talk, or a quick ack) must not paint the checkmark pressed.
        kbSetFill(fill, restingFill, fadeBack: false)
        if showsPress { kbSetFill(fill, FlowColor.kbPrimaryPressed, fadeBack: false) }

        accessibilityTraits = .button
        accessibilityHint = nil
        switch mode {
        case .start:
            accessibilityLabel = "Start dictation"
            accessibilityHint = "Opens Free Flow to start a session."
        case .mic:
            accessibilityLabel = "Dictate"
            accessibilityHint = "Double-tap to start. Double-tap and hold to talk."
        case .micDisabled:
            accessibilityLabel = "Starting dictation"
            accessibilityTraits = [.button, .notEnabled]
        case .confirm:
            accessibilityLabel = "Finish and insert"
        case .busy:
            accessibilityTraits = [.notEnabled, .updatesFrequently]
        }
    }

    /// For the busy state: "Transcribing" or "Loading speech model".
    func setBusyLabel(_ text: String) {
        if mode == .busy { accessibilityLabel = text }
    }

    private var restingFill: UIColor { mode == .busy ? FlowColor.kbBusyFill : FlowColor.kbPrimary }
    private var pressable: Bool { mode == .start || mode == .mic || mode == .confirm }
    /// The mode the current touch began in (nil when no touch).
    private var pressMode: Mode?
    private var showsPress: Bool { isHighlighted && pressable && pressMode == mode }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        pressMode = mode
        let tracking = super.beginTracking(touch, with: event)
        // UIControl highlights before tracking begins, so the pressed fill is painted here, for this touch only.
        if tracking, pressable { kbSetFill(fill, FlowColor.kbPrimaryPressed, fadeBack: false) }
        return tracking
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        pressMode = nil
    }

    override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        pressMode = nil
    }

    /// Pressed only while a touch that began in this same mode is down (a mic touch never paints the checkmark,
    /// and a highlight with no tracked touch paints nothing); un-highlighting always fades back to resting.
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted {
                guard pressable, pressMode == mode else { return }
                kbSetFill(fill, FlowColor.kbPrimaryPressed, fadeBack: false)
            } else {
                kbSetFill(fill, restingFill, fadeBack: pressable)
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = bounds
        fill.layer.cornerRadius = bounds.height / 2
        let midY = bounds.midY
        if mode == .start {
            let textW = ceil(label.intrinsicContentSize.width)
            let textH = ceil(label.intrinsicContentSize.height)
            label.frame = CGRect(x: 21, y: midY - textH / 2, width: textW, height: textH)
            logo.frame = CGRect(x: bounds.width - 14 - 19, y: midY - 9, width: 19, height: 18)
        }
        glyph.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: midY)
    }

    /// Hit box 4 pt beyond the visible edge (spec §9).
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -4, dy: -4).contains(point)
    }
}

// MARK: - Circle buttons (cancel, warning)

final class KBCircleButton: UIControl {
    enum Kind { case cancel, warning }
    let kind: Kind
    private let fill = UIView()
    private let glyph = UIImageView()

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        fill.isUserInteractionEnabled = false
        fill.layer.shadowOffset = CGSize(width: 0, height: 1)
        fill.layer.shadowRadius = 0
        fill.layer.shadowOpacity = 1
        addSubview(fill)
        glyph.contentMode = .center
        glyph.isUserInteractionEnabled = false
        addSubview(glyph)
        switch kind {
        case .cancel:
            glyph.image = UIImage(
                systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
            glyph.tintColor = FlowColor.kbNeutralGlyph
            accessibilityLabel = "Cancel dictation"
        case .warning:
            glyph.image = UIImage(
                systemName: "exclamationmark.triangle.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular))
            glyph.tintColor = FlowColor.uiWarning
            accessibilityLabel = "Dictation failed, options"
        }
        fill.backgroundColor = restingFill
        isAccessibilityElement = true
        accessibilityTraits = .button
        updateShadow()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBCircleButton, _) in self.updateShadow() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var restingFill: UIColor { kind == .cancel ? FlowColor.kbNeutralCircle : FlowColor.kbKey }

    private func updateShadow() {
        fill.layer.shadowColor = FlowColor.kbKeyShadow.resolvedColor(with: traitCollection).cgColor
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            kbSetFill(fill, isHighlighted ? FlowColor.kbKeyPressed : restingFill, fadeBack: !isHighlighted)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = bounds
        fill.layer.cornerRadius = bounds.height / 2
        fill.layer.shadowPath = UIBezierPath(ovalIn: bounds).cgPath
        glyph.frame = bounds
    }

    /// At least a 44 pt hit box, 4 pt beyond the visible edge.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let grow = max(4, (44 - bounds.width) / 2)
        return bounds.insetBy(dx: -grow, dy: -grow).contains(point)
    }
}

// MARK: - Menu (hamburger) button

final class KBMenuButton: UIControl {
    private let lines = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        lines.lineWidth = 2
        lines.lineCap = .round
        lines.fillColor = nil
        layer.addSublayer(lines)
        isAccessibilityElement = true
        accessibilityLabel = "Keyboard menu"
        accessibilityTraits = .button
        updateColor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBMenuButton, _) in self.updateColor() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColor() { lines.strokeColor = FlowColor.kbLegend.resolvedColor(with: traitCollection).cgColor }

    override func layoutSubviews() {
        super.layoutSubviews()
        lines.frame = bounds
        // Three 2 pt lines, 20 pt wide, 6 pt pitch (14 pt tall glyph box).
        let p = UIBezierPath()
        let cx = bounds.midX, cy = bounds.midY
        for dy: CGFloat in [-6, 0, 6] {
            p.move(to: CGPoint(x: cx - 9, y: cy + dy))
            p.addLine(to: CGPoint(x: cx + 9, y: cy + dy))
        }
        lines.path = p.cgPath
    }

    override var isHighlighted: Bool { didSet { lines.opacity = isHighlighted ? 0.45 : 1 } }
}

// MARK: - Menu overlay (spec §5.13)

/// A small panel over the keyboard; tapping outside closes it. Never changes the keyboard height.
final class KBMenuOverlay: UIView {
    struct Item {
        let title: String
        let action: @MainActor () -> Void
    }

    var onDismiss: (@MainActor () -> Void)?
    private let panel = UIView()
    private let clip = UIView()
    private let anchor: CGPoint
    private let alignRight: Bool
    private let items: [Item]
    static let width: CGFloat = 220
    static let rowHeight: CGFloat = 44

    init(items: [Item], anchor: CGPoint, alignRight: Bool) {
        self.items = items
        self.anchor = anchor
        self.alignRight = alignRight
        super.init(frame: .zero)
        backgroundColor = .clear
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowRadius = 6
        panel.layer.shadowOffset = CGSize(width: 0, height: 4)
        clip.backgroundColor = FlowColor.kbMenuPanel
        clip.layer.cornerRadius = FlowRadius.md
        clip.layer.cornerCurve = .continuous
        clip.layer.borderWidth = 1
        clip.clipsToBounds = true
        applyElevation()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBMenuOverlay, _) in self.applyElevation() }
        panel.addSubview(clip)
        addSubview(panel)
        for (i, item) in items.enumerated() {
            var config = UIButton.Configuration.plain()
            var title = AttributedString(item.title)
            title.font = FlowFonts.uiFont(.sans, size: 15, weight: 500)
            config.attributedTitle = title
            config.baseForegroundColor = FlowColor.uiForeground
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
            config.background.cornerRadius = 0
            let button = UIButton(configuration: config)
            button.contentHorizontalAlignment = .leading
            button.tag = i
            button.addTarget(self, action: #selector(itemTapped(_:)), for: .touchUpInside)
            clip.addSubview(button)
            if i > 0 {
                let sep = UIView()
                sep.backgroundColor = FlowColor.kbMenuBorder
                sep.tag = 1000 + i
                clip.addSubview(sep)
            }
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        accessibilityViewIsModal = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Dark mode: a lighter panel, a faint light rim and a deeper shadow so it lifts off the keyboard.
    private func applyElevation() {
        let dark = traitCollection.userInterfaceStyle == .dark
        panel.layer.shadowOpacity = dark ? 0.5 : 0.18
        panel.layer.shadowRadius = dark ? 10 : 6
        clip.layer.borderColor = FlowColor.kbMenuBorder.resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = CGFloat(items.count) * Self.rowHeight
        var x = alignRight ? anchor.x - Self.width : anchor.x
        x = min(max(4, x), bounds.width - Self.width - 4)
        var y = anchor.y
        if y + h > bounds.height - 4 { y = max(4, bounds.height - 4 - h) }
        panel.frame = CGRect(x: x, y: y, width: Self.width, height: h)
        panel.layer.shadowPath = UIBezierPath(roundedRect: panel.bounds, cornerRadius: FlowRadius.md).cgPath
        clip.frame = panel.bounds
        for sub in clip.subviews {
            if let b = sub as? UIButton {
                b.frame = CGRect(x: 0, y: CGFloat(b.tag) * Self.rowHeight, width: Self.width, height: Self.rowHeight)
            } else if sub.tag >= 1000 {
                let i = CGFloat(sub.tag - 1000)
                sub.frame = CGRect(x: 16, y: i * Self.rowHeight, width: Self.width - 16, height: 1 / max(1, traitCollection.displayScale))
            }
        }
    }

    @objc private func itemTapped(_ sender: UIButton) {
        let action = items[sender.tag].action
        dismiss()
        action()
    }

    @objc private func backgroundTapped(_ g: UITapGestureRecognizer) {
        if !panel.frame.contains(g.location(in: self)) { dismiss() }
    }

    func dismiss() {
        removeFromSuperview()
        onDismiss?()
        onDismiss = nil
    }

    override func accessibilityPerformEscape() -> Bool {
        dismiss()
        return true
    }
}

// MARK: - Mic unavailable row (spec 5.12)

final class KBUnavailableRow: UIView {
    let icon = UIImageView()
    let label = UILabel()
    let action = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.image = UIImage(
            systemName: "exclamationmark.triangle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        icon.tintColor = FlowColor.uiWarning
        icon.contentMode = .center
        label.font = FlowFonts.uiFont(.sans, size: 13, weight: 600)
        label.textColor = FlowColor.kbLegend
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.85
        // A long message ("Microphone is off for Free Flow" + "Open Free Flow") wraps to two lines, never "…".
        label.numberOfLines = 2
        label.lineBreakMode = .byWordWrapping
        var config = UIButton.Configuration.plain()
        config.baseForegroundColor = FlowColor.kbLegend
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        action.configuration = config
        addSubview(icon)
        addSubview(label)
        addSubview(action)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(message: String, actionTitle: String) {
        label.text = message
        var title = AttributedString(actionTitle)
        title.font = FlowFonts.uiFont(.sans, size: 13, weight: 600)
        title.underlineStyle = .single
        action.configuration?.attributedTitle = title
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let iconW: CGFloat = 16
        let actionW = ceil(action.intrinsicContentSize.width)
        let maxLabel = max(0, bounds.width - iconW - 6 - actionW - 4)
        let labelW = min(ceil(label.intrinsicContentSize.width), maxLabel)
        let total = iconW + 6 + labelW + 4 + actionW
        var x = (bounds.width - total) / 2
        icon.frame = CGRect(x: x, y: 0, width: iconW, height: bounds.height)
        x += iconW + 6
        label.frame = CGRect(x: x, y: 0, width: labelW, height: bounds.height)
        x += labelW + 4
        action.frame = CGRect(x: x, y: 0, width: actionW, height: bounds.height)
    }
}

// MARK: - Full Access card (spec 5.11)

final class KBFullAccessCard: UIView {
    let openAppButton = UIButton(type: .system)
    let closeButton = UIButton(type: .system)
    /// The visible card. The view itself is an opaque keyboard-coloured backing across the full width down to
    /// the middle of the gap above row 4, so no slivers of the keys behind show at the sides or through the
    /// card's rounded corners.
    private let panel = UIView()
    /// Where the card sits inside the backing (set by the controller's layout).
    var panelInsets = UIEdgeInsets(top: 8, left: 8, bottom: 5, right: 8) {
        didSet { setNeedsLayout() }
    }
    /// Landscape: the card has about two key rows less height, so it uses a shorter body, tighter spacing and a
    /// smaller button (the full text was cut off with an ellipsis).
    var compact = false {
        didSet {
            guard compact != oldValue else { return }
            body.text = compact ? Self.compactBody : Self.fullBody
            stack.spacing = compact ? 4 : 8
            stack.setCustomSpacing(compact ? 8 : 12, after: path)
            stackTop.constant = compact ? 10 : 16
            buttonHeight.constant = compact ? 32 : 40
        }
    }
    private static let fullBody =
        "The keyboard needs it to talk to the Free Flow app, which listens and transcribes. Your audio stays on this iPhone."
    private static let compactBody = "The keyboard needs it to talk to the Free Flow app. Your audio stays on this iPhone."
    private let body = UILabel()
    private let path = UILabel()
    private var stack = UIStackView()
    private var stackTop = NSLayoutConstraint()
    private var buttonHeight = NSLayoutConstraint()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = FlowColor.kbBackground
        panel.backgroundColor = FlowColor.uiBackground
        panel.layer.cornerRadius = FlowRadius.lg
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 1
        addSubview(panel)

        let icon = UIImageView(
            image: UIImage(
                systemName: "exclamationmark.triangle.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)))
        icon.tintColor = FlowColor.uiWarning
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let title = UILabel()
        title.text = "Almost there: turn on Full Access"
        title.font = FlowFonts.uiFont(.sans, size: 16, weight: 600)
        title.textColor = FlowColor.uiForeground
        title.numberOfLines = 2
        title.adjustsFontSizeToFitWidth = true
        title.minimumScaleFactor = 0.85

        body.text = Self.fullBody
        body.font = FlowFonts.uiFont(.sans, size: 13, weight: 400)
        body.textColor = FlowColor.uiForegroundTertiary
        body.numberOfLines = 0

        path.text = "Settings › General › Keyboard › Keyboards › Free Flow › Allow Full Access"
        path.font = FlowFonts.uiFont(.sans, size: 12.5, weight: 550)
        path.textColor = FlowColor.uiForeground
        path.numberOfLines = 0

        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = FlowColor.kbPrimary
        config.baseForegroundColor = FlowColor.kbPrimaryGlyph
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 18)
        var attr = AttributedString("Open Free Flow")
        attr.font = FlowFonts.uiFont(.sans, size: 15, weight: 600)
        config.attributedTitle = attr
        openAppButton.configuration = config

        var close = UIButton.Configuration.plain()
        close.image = UIImage(
            systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        close.baseForegroundColor = FlowColor.uiForegroundTertiary
        closeButton.configuration = close
        closeButton.accessibilityLabel = "Close"

        let header = UIStackView(arrangedSubviews: [icon, title])
        header.spacing = 8
        header.alignment = .center
        let buttonRow = UIStackView(arrangedSubviews: [openAppButton, UIView()])
        stack = UIStackView(arrangedSubviews: [header, body, path, buttonRow])
        stack.axis = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(12, after: path)
        stack.translatesAutoresizingMaskIntoConstraints = false
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        panel.addSubview(closeButton)
        stackTop = stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 16)
        buttonHeight = openAppButton.heightAnchor.constraint(equalToConstant: 40)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -40),
            stackTop,
            stack.bottomAnchor.constraint(lessThanOrEqualTo: panel.bottomAnchor, constant: -10),
            buttonHeight,
            closeButton.topAnchor.constraint(equalTo: panel.topAnchor, constant: 4),
            closeButton.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -4),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44),
        ])
        updateBorder()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBFullAccessCard, _) in self.updateBorder() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        panel.frame = bounds.inset(by: panelInsets)
    }

    private func updateBorder() {
        panel.layer.borderColor = FlowColor.kbDivider.resolvedColor(with: traitCollection).cgColor
    }
}
