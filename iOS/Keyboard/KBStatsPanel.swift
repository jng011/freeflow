import UIKit

/// The keyboard menu (spec §5.13, extended): the hamburger opens a panel over the keyboard with this
/// iPhone's dictation stats (words per minute, day streak, total words dictated, fixes made, time saved,
/// today) and the menu actions. Stats come from the App Group stats file the app writes (FFStatsStore; merged
/// iPhone + Mac totals when stats sync is on). Never changes the keyboard height; tapping outside closes it.
final class KBStatsPanel: UIView {
    struct Action {
        let title: String
        let symbol: String
        let handler: @MainActor () -> Void
    }

    var onDismiss: (@MainActor () -> Void)?
    private let panel = UIView()
    private let clip = UIView()
    private let title = UILabel()
    private let subtitle = UILabel()
    private let close = UIButton(type: .system)
    private var tiles: [KBStatTile] = []
    private var buttons: [UIButton] = []
    private let actions: [Action]
    private let note = UILabel()

    init(summary: FFStatsSummary?, actions: [Action]) {
        self.actions = actions
        super.init(frame: .zero)
        // Opaque keyboard background: the keys don't show through around or behind the panel; outside taps close it.
        backgroundColor = FlowColor.kbBackground
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOffset = CGSize(width: 0, height: 4)
        clip.backgroundColor = FlowColor.kbMenuPanel
        clip.layer.cornerRadius = FlowRadius.lg
        clip.layer.cornerCurve = .continuous
        clip.layer.borderWidth = 1
        clip.clipsToBounds = true
        panel.addSubview(clip)
        addSubview(panel)

        title.text = "Your Flow"
        title.font = FlowFonts.uiFont(.sans, size: 16, weight: 600)
        title.textColor = FlowColor.uiForeground
        clip.addSubview(title)
        subtitle.font = FlowFonts.uiFont(.sans, size: 12, weight: 500)
        subtitle.textColor = FlowColor.uiForegroundTertiary
        subtitle.adjustsFontSizeToFitWidth = true
        subtitle.minimumScaleFactor = 0.8
        clip.addSubview(subtitle)

        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        c.baseForegroundColor = FlowColor.uiForegroundTertiary
        close.configuration = c
        close.accessibilityLabel = "Close menu"
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        clip.addSubview(close)

        let s = summary ?? .zero
        let wpm = s.wordsPerMinute > 0 ? "\(Int(s.wordsPerMinute.rounded()))" : "–"
        let values: [(String, String, String)] = [
            (wpm, "Words per minute", "speedometer"),
            ("\(s.streakDays)", s.streakDays == 1 ? "Day streak" : "Day streak", "flame.fill"),
            (Self.compact(s.totalWords), "Words dictated", "text.word.spacing"),
            (Self.compact(s.fixesMade), "Fixes made", "wand.and.sparkles"),
            (s.timeSavedSeconds > 0 ? FFStatsMath.durationLabel(s.timeSavedSeconds) : "0 min", "Time saved", "clock.fill"),
            (Self.compact(s.todayWords), "Words today", "sun.max.fill"),
        ]
        for (value, caption, symbol) in values {
            let tile = KBStatTile(value: value, caption: caption, symbol: symbol)
            tiles.append(tile)
            clip.addSubview(tile)
        }
        if summary == nil {
            note.text = "Turn on Full Access to see your stats here."
        } else if s.totalDictations == 0 {
            note.text = "Dictate with Free Flow to start your stats."
        }
        subtitle.text = summary == nil ? "Stats unavailable" : (s.deviceCount > 1 ? "All your devices" : "This iPhone")
        note.font = FlowFonts.uiFont(.sans, size: 12, weight: 500)
        note.textColor = FlowColor.uiForegroundTertiary
        note.textAlignment = .center
        note.isHidden = note.text == nil
        clip.addSubview(note)

        for (i, action) in actions.enumerated() {
            var bc = UIButton.Configuration.filled()
            bc.baseBackgroundColor = FlowColor.kbMenuTile
            bc.baseForegroundColor = FlowColor.uiForeground
            bc.cornerStyle = .capsule
            bc.image = UIImage(systemName: action.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
            bc.imagePadding = 4
            bc.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
            bc.titleLineBreakMode = .byTruncatingTail
            var t = AttributedString(action.title)
            t.font = FlowFonts.uiFont(.sans, size: 13, weight: 600)
            bc.attributedTitle = t
            let b = UIButton(configuration: bc)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.tag = i
            b.addTarget(self, action: #selector(actionTapped(_:)), for: .touchUpInside)
            buttons.append(b)
            clip.addSubview(b)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        accessibilityViewIsModal = true
        applyElevation()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBStatsPanel, _) in self.applyElevation() }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// "1,234" up to 9,999, then "12.3K", "1.2M".
    static func compact(_ n: Int) -> String {
        if n < 10_000 {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            return f.string(from: NSNumber(value: n)) ?? "\(n)"
        }
        if n < 1_000_000 { return String(format: "%.1fK", Double(n) / 1000).replacingOccurrences(of: ".0K", with: "K") }
        return String(format: "%.1fM", Double(n) / 1_000_000).replacingOccurrences(of: ".0M", with: "M")
    }

    private func applyElevation() {
        let dark = traitCollection.userInterfaceStyle == .dark
        panel.layer.shadowOpacity = dark ? 0.6 : 0.18
        panel.layer.shadowRadius = dark ? 14 : 12
        clip.layer.borderColor = FlowColor.kbMenuBorder.resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset: CGFloat = 8
        let compact = bounds.height < 240
        let f = CGRect(x: max(inset, safeAreaInsets.left + inset), y: inset,
                       width: bounds.width - max(inset, safeAreaInsets.left + inset) - max(inset, safeAreaInsets.right + inset),
                       height: bounds.height - 2 * inset)
        panel.frame = f
        panel.layer.shadowPath = UIBezierPath(roundedRect: panel.bounds, cornerRadius: FlowRadius.lg).cgPath
        clip.frame = panel.bounds
        let pad: CGFloat = 14
        let w = clip.bounds.width
        title.frame = CGRect(x: pad, y: 10, width: w * 0.5, height: 22)
        subtitle.frame = CGRect(x: pad, y: 31, width: w * 0.6, height: 16)
        close.frame = CGRect(x: w - 44 - 2, y: 2, width: 44, height: 44)
        let top: CGFloat = compact ? 50 : 54
        let actionH: CGFloat = 40
        let actionsTop = clip.bounds.height - pad - actionH
        let cols = compact ? 6 : 3
        let rows = Int(ceil(Double(tiles.count) / Double(cols)))
        let gap: CGFloat = 8
        let noteH: CGFloat = note.isHidden ? 0 : 20
        let gridH = actionsTop - 10 - noteH - top
        let tileW = (w - 2 * pad - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let tileH = (gridH - CGFloat(rows - 1) * gap) / CGFloat(rows)
        for (i, tile) in tiles.enumerated() {
            let r = i / cols, c = i % cols
            tile.frame = CGRect(x: pad + CGFloat(c) * (tileW + gap), y: top + CGFloat(r) * (tileH + gap), width: tileW, height: tileH)
            tile.compact = compact
        }
        if !note.isHidden {
            note.frame = CGRect(x: pad, y: actionsTop - 8 - 16, width: w - 2 * pad, height: 16)
        }
        let n = CGFloat(max(1, buttons.count))
        let bw = (w - 2 * pad - (n - 1) * gap) / n
        for (i, b) in buttons.enumerated() {
            b.frame = CGRect(x: pad + CGFloat(i) * (bw + gap), y: actionsTop, width: bw, height: actionH)
        }
    }

    @objc private func actionTapped(_ sender: UIButton) {
        let handler = actions[sender.tag].handler
        dismiss()
        handler()
    }

    @objc private func closeTapped() { dismiss() }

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

/// One stat: value (Figtree 22 / 650) over a caption (12 / 500, tertiary), with a small glyph.
final class KBStatTile: UIView {
    private let value = UILabel()
    private let caption = UILabel()
    private let icon = UIImageView()
    var compact = false { didSet { if compact != oldValue { setNeedsLayout() } } }

    init(value v: String, caption c: String, symbol: String) {
        super.init(frame: .zero)
        backgroundColor = FlowColor.kbMenuTile
        layer.cornerRadius = FlowRadius.md
        layer.cornerCurve = .continuous
        value.text = v
        value.font = FlowFonts.uiFont(.sans, size: 22, weight: 650)
        value.textColor = FlowColor.uiForeground
        value.adjustsFontSizeToFitWidth = true
        value.minimumScaleFactor = 0.6
        caption.text = c
        caption.font = FlowFonts.uiFont(.sans, size: 12, weight: 500)
        caption.textColor = FlowColor.uiForegroundTertiary
        caption.adjustsFontSizeToFitWidth = true
        caption.minimumScaleFactor = 0.75
        icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        icon.tintColor = FlowColor.uiForegroundTertiary
        icon.contentMode = .center
        addSubview(value)
        addSubview(caption)
        addSubview(icon)
        isAccessibilityElement = true
        accessibilityLabel = "\(c), \(v)"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let pad: CGFloat = compact ? 6 : 10
        icon.frame = CGRect(x: bounds.width - pad - 14, y: pad - 1, width: 14, height: 14)
        icon.isHidden = compact
        let valueH: CGFloat = compact ? 20 : 26
        let capH: CGFloat = 15
        let total = valueH + capH
        let y0 = (bounds.height - total) / 2
        value.frame = CGRect(x: pad, y: y0, width: bounds.width - 2 * pad - (compact ? 0 : 14), height: valueH)
        value.font = FlowFonts.uiFont(.sans, size: compact ? 17 : 22, weight: 650)
        caption.frame = CGRect(x: pad, y: y0 + valueH, width: bounds.width - 2 * pad, height: capH)
    }
}
