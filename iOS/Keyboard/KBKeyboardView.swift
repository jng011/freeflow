import UIKit

@MainActor
protocol KBKeyboardViewDelegate: AnyObject {
    /// Touch-down on a key (feedback, delete start, shift toggle).
    func keyboardKeyDown(_ kind: KBKeyKind)
    /// The key's action: characters, space, return and layer keys commit on lift. `tap`: where the touch was
    /// (nil when the key was activated another way, such as VoiceOver).
    func keyboardKeyCommit(_ kind: KBKeyKind, tap: KBTap?)
    /// The letter a touch going down at `point` types when the next-letter odds move it off `stock`, the letter
    /// under the finger (Hex's letter odds); nil keeps `stock`.
    func keyboardLetter(at point: CGPoint, stock: String) -> String?
    /// Swipe typing: a new touch is about to go down (a swipe under way ends first).
    func keyboardTouchWillBegin()
    /// Swipe typing: a letter touch went down; it may become a swipe.
    func keyboardSwipeBegan(id: Int, at point: CGPoint, letter: String)
    /// Swipe typing: the touch moved. True when it is a swipe (now or already): the keys leave it alone.
    func keyboardSwipeMoved(id: Int, to point: CGPoint) -> Bool
    /// Swipe typing: the touch lifted (`point`) or was cancelled (nil).
    func keyboardSwipeEnded(id: Int, at point: CGPoint?)
    /// Touch-up on a key that was pressed (delete stop, shift release).
    func keyboardKeyUp(_ kind: KBKeyKind)
    /// A shift touch slid onto a letter: that letter is typed as a capital.
    func keyboardShiftSlide()
    /// Show the popup balloon for `text` over `keyFrame` (keyboard-view coordinates), or hide it (nil).
    func keyboardPopup(_ text: String?, keyFrame: CGRect)
    /// Show the long-press accent strip (`frame` in keyboard-view coordinates, may start above the view), or
    /// hide it (nil options).
    func keyboardAccents(_ options: [String]?, selected: Int, frame: CGRect, keyFrame: CGRect)
    /// Commit an alternate character chosen from the accent strip.
    func keyboardCommitAlternate(_ text: String)
    /// Space-bar trackpad: began / ended.
    func keyboardCursorMode(_ active: Bool)
    /// Space-bar trackpad: move the cursor by this many characters.
    func keyboardMoveCursor(_ offset: Int)
}

/// Where a key was touched, for the typing engine (spatial autocorrect, Adaptive touch, Learn how I type).
struct KBTap: Equatable {
    /// Where the touch was read for the key that typed (after any slide onto it).
    var point: CGPoint
    /// Where the finger went down.
    var down: CGPoint
    /// The finger slid onto this key from another.
    var slid = false
    /// The next-letter odds moved the touch off the key under the finger.
    var claimed = false
}

struct KBKeyboardConfig: Equatable {
    var layer: KBLayer = .letters
    var shift: KBShiftState = .off
    /// Letter legends uppercase (shift once/locked/held).
    var uppercase = false
    /// nil: the return glyph; otherwise the return key's text ("go", "search", …).
    var returnLabel: String?
    var returnEnabled = true
    /// Send / go / search / done …: drawn in the accent colour like the system keyboard.
    var returnProminent = false
    var showGlobe = false
}

/// All typing keys in one view: drawn in `draw(_:)` (no per-key views or images, cheap on memory),
/// with its own multi-touch tracking, nearest-key hit areas, slide-between-keys popups, long-press accent
/// strips and the space-bar trackpad.
final class KBKeyboardView: UIView {
    weak var delegate: KBKeyboardViewDelegate?
    /// The globe is a real control so the system input-mode list (long press) works.
    let globeKey = KBGlobeKey()

    private(set) var keys: [KBKey] = []
    private var metrics = KBMetrics(width: 402)
    private var config = KBKeyboardConfig()
    private var pressed = Set<Int>()
    /// Space-bar trackpad: legends blank while the finger moves the cursor (system behaviour).
    private(set) var cursorMode = false

    private struct Track {
        var index: Int
        let startKind: KBKeyKind
        var slidFromShift = false
        var order: Int
        /// Long-press accent strip, once shown.
        var accents: [String]?
        var accentSelected = 0
        var accentFrame = CGRect.zero
        var cellWidth: CGFloat = 0
        /// Space-bar trackpad.
        var trackpad = false
        var lastX: CGFloat = 0
        var carry: CGFloat = 0
        /// Swipe typing: the touch's id for the swipe controller, and whether it became a swipe.
        var id = 0
        var down = CGPoint.zero
        var point = CGPoint.zero
        var slid = false
        var claimed = false
        var swiping = false
    }
    private var tracks: [ObjectIdentifier: Track] = [:]
    private var holdTimers: [ObjectIdentifier: Timer] = [:]
    private var trackCounter = 0
    private var imageCache: [String: UIImage] = [:]

    static let accentDelay: TimeInterval = 0.42
    static let trackpadDelay: TimeInterval = 0.35
    /// Points of finger travel per character in trackpad mode.
    static let trackpadStep: CGFloat = 9

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isMultipleTouchEnabled = true
        addSubview(globeKey)
        globeKey.isHidden = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBKeyboardView, _) in
            self.imageCache.removeAll()
            self.setNeedsDisplay()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(metrics: KBMetrics, config: KBKeyboardConfig) {
        let rebuild =
            keys.isEmpty || metrics != self.metrics || config.layer != self.config.layer
            || config.showGlobe != self.config.showGlobe
        let changed = rebuild || config != self.config
        self.metrics = metrics
        self.config = config
        if rebuild {
            cancelTracking()
            keys = KBKeyLayout.keys(layer: config.layer, metrics: metrics, showGlobe: config.showGlobe)
            if let globe = keys.first(where: { $0.kind == .globe }) {
                globeKey.frame = globe.frame
                globeKey.isHidden = false
            } else {
                globeKey.isHidden = true
            }
        }
        if changed {
            setNeedsDisplay()
            buildAccessibility()
        }
    }

    /// Ends every touch without committing (keys hidden, layer rebuilt, keyboard going away).
    func cancelTracking() {
        let ids = Array(tracks.keys)
        for id in ids { finish(id, commit: false) }
    }

    // MARK: Hit testing

    /// Nearest key: pick the row band by y (gaps split halfway; the last row extends to the bottom),
    /// then the key in that row closest in x.
    private func keyIndex(at p: CGPoint) -> Int? {
        guard !keys.isEmpty else { return nil }
        let half = metrics.rowGap / 2
        var row = 3
        for r in 0..<4 {
            let top = metrics.rowTop(r) - metrics.keysOriginY
            let bottom = top + metrics.rowHeight + half
            if p.y < bottom || r == 3 {
                row = r
                break
            }
        }
        var best: Int?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (i, k) in keys.enumerated() where k.row == row {
            let d = p.x < k.frame.minX ? k.frame.minX - p.x : (p.x > k.frame.maxX ? p.x - k.frame.maxX : 0)
            if d < bestDist {
                bestDist = d
                best = i
            }
        }
        return best
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let p = touch.location(in: self)
            guard keyIndex(at: p) != nil else { continue }
            delegate?.keyboardTouchWillBegin()
            // Rollover typing: a new touch commits any character still held by another finger.
            let held = tracks.filter {
                keys.indices.contains($0.value.index) && keys[$0.value.index].kind.isChar && $0.value.accents == nil
                    && !$0.value.swiping
            }
            for id in held.keys { finish(id, commit: true) }
            // Read after the rollover, so the next-letter odds see the letter it typed.
            guard var idx = keyIndex(at: p) else { continue }
            var kind = keys[idx].kind
            if kind == .globe { continue }
            var claimed = false
            if config.layer == .letters, case .char(let stock) = kind, stock.first?.isLetter == true,
                let other = delegate?.keyboardLetter(at: p, stock: stock), other != stock,
                let otherIndex = keys.firstIndex(where: { $0.kind == .char(other) })
            {
                idx = otherIndex
                kind = keys[idx].kind
                claimed = true
            }
            trackCounter += 1
            let id = ObjectIdentifier(touch)
            var track = Track(index: idx, startKind: kind, order: trackCounter, lastX: p.x)
            track.id = trackCounter
            track.down = p
            track.point = p
            track.claimed = claimed
            tracks[id] = track
            setPressed(idx, true)
            delegate?.keyboardKeyDown(kind)
            updatePopup()
            scheduleHold(for: id, kind: kind)
            if config.layer == .letters, case .char(let c) = kind, c.first?.isLetter == true {
                delegate?.keyboardSwipeBegan(id: track.id, at: p, letter: c)
            }
        }
    }

    /// Long-press: accents on a character key, the trackpad on space.
    private func scheduleHold(for id: ObjectIdentifier, kind: KBKeyKind) {
        holdTimers[id]?.invalidate()
        holdTimers[id] = nil
        let delay: TimeInterval
        switch kind {
        case .char(let c):
            guard KBAccents.options(for: c, layer: config.layer) != nil else { return }
            delay = Self.accentDelay
        case .space:
            delay = Self.trackpadDelay
        default:
            return
        }
        holdTimers[id] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdFired(id) }
        }
    }

    private func holdFired(_ id: ObjectIdentifier) {
        holdTimers[id] = nil
        guard var t = tracks[id], keys.indices.contains(t.index) else { return }
        let key = keys[t.index]
        switch key.kind {
        case .char(let c):
            guard var options = KBAccents.options(for: c, layer: config.layer) else { return }
            if config.layer == .letters, config.uppercase { options = options.map { $0.uppercased() } }
            let cellW = max(30, key.frame.width + 4)
            let width = CGFloat(options.count) * cellW + 8
            // Start with the first cell over the key; shift inward to stay in the view.
            var x = key.frame.minX - 4
            if x + width > bounds.width - 2 { x = max(2, key.frame.maxX + 4 - width) }
            x = max(2, min(x, bounds.width - 2 - width))
            let frame = CGRect(x: x, y: key.frame.minY - 56, width: width, height: 50)
            let selected = max(0, min(options.count - 1, Int((key.frame.midX - x - 4) / cellW)))
            t.accents = options
            t.accentFrame = frame
            t.cellWidth = cellW
            t.accentSelected = selected
            tracks[id] = t
            delegate?.keyboardPopup(nil, keyFrame: .zero)
            delegate?.keyboardAccents(options, selected: selected, frame: frame, keyFrame: key.frame)
        case .space:
            t.trackpad = true
            tracks[id] = t
            cursorMode = true
            setNeedsDisplay()
            delegate?.keyboardCursorMode(true)
        default:
            break
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var popupDirty = false
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard var t = tracks[id] else { continue }
            let p = touch.location(in: self)
            if let options = t.accents {
                let sel = max(0, min(options.count - 1, Int((p.x - t.accentFrame.minX - 4) / max(1, t.cellWidth))))
                if sel != t.accentSelected {
                    t.accentSelected = sel
                    tracks[id] = t
                    delegate?.keyboardAccents(options, selected: sel, frame: t.accentFrame, keyFrame: keys[t.index].frame)
                }
                continue
            }
            if t.swiping || (!t.trackpad && delegate?.keyboardSwipeMoved(id: t.id, to: p) == true) {
                if !t.swiping {
                    // The touch became a swipe: its key no longer types.
                    t.swiping = true
                    holdTimers.removeValue(forKey: id)?.invalidate()
                    setPressed(t.index, false)
                    tracks[id] = t
                    popupDirty = true
                }
                continue
            }
            if t.trackpad {
                t.carry += p.x - t.lastX
                t.lastX = p.x
                let steps = Int(t.carry / Self.trackpadStep)
                if steps != 0 {
                    t.carry -= CGFloat(steps) * Self.trackpadStep
                    delegate?.keyboardMoveCursor(steps)
                }
                tracks[id] = t
                continue
            }
            guard let idx = keyIndex(at: p), idx != t.index, keys.indices.contains(idx) else { continue }
            let current = keys[t.index].kind
            let next = keys[idx].kind
            // Characters follow the finger among character keys; a shift touch may slide onto a letter.
            guard next.isChar, current.isChar || (t.startKind == .shift && !t.slidFromShift) else { continue }
            if t.startKind == .shift, !t.slidFromShift {
                t.slidFromShift = true
                delegate?.keyboardShiftSlide()
            }
            setPressed(t.index, false)
            t.index = idx
            t.point = p
            t.slid = true
            t.claimed = false
            tracks[id] = t
            setPressed(idx, true)
            popupDirty = true
            scheduleHold(for: id, kind: next)
        }
        if popupDirty { updatePopup() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { finish(ObjectIdentifier(touch), commit: true, at: touch.location(in: self)) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { finish(ObjectIdentifier(touch), commit: false) }
    }

    private func finish(_ id: ObjectIdentifier, commit: Bool, at point: CGPoint? = nil) {
        holdTimers.removeValue(forKey: id)?.invalidate()
        guard let t = tracks.removeValue(forKey: id), keys.indices.contains(t.index) else { return }
        setPressed(t.index, false)
        // A swipe's word goes in when it lifts (nothing when cancelled); any other letter touch forgets its stroke.
        if t.id > 0 { delegate?.keyboardSwipeEnded(id: t.id, at: commit ? (point ?? t.point) : nil) }
        if t.swiping {
            updatePopup()
            return
        }
        let kind = keys[t.index].kind
        updatePopup()
        if let options = t.accents {
            delegate?.keyboardAccents(nil, selected: 0, frame: .zero, keyFrame: .zero)
            if commit, options.indices.contains(t.accentSelected) {
                delegate?.keyboardCommitAlternate(options[t.accentSelected])
            }
            return
        }
        if t.trackpad {
            cursorMode = false
            setNeedsDisplay()
            delegate?.keyboardCursorMode(false)
            return
        }
        if commit {
            switch kind {
            case .char, .space, .ret, .layer:
                delegate?.keyboardKeyCommit(kind, tap: KBTap(point: t.point, down: t.down, slid: t.slid, claimed: t.claimed))
            default: break
            }
        }
        if t.slidFromShift {
            delegate?.keyboardKeyUp(.shift)
        } else if t.startKind == .delete || t.startKind == .shift {
            delegate?.keyboardKeyUp(t.startKind)
        }
    }

    private func setPressed(_ idx: Int, _ on: Bool) {
        let changed = on ? pressed.insert(idx).inserted : pressed.remove(idx) != nil
        if changed, keys.indices.contains(idx) { setNeedsDisplay(keys[idx].frame.insetBy(dx: -3, dy: -3)) }
    }

    /// The popup shows for the most recent character touch in rows 1–3.
    private func updatePopup() {
        let latest = tracks.values
            .filter {
                keys.indices.contains($0.index) && keys[$0.index].kind.isChar && keys[$0.index].row < 3 && $0.accents == nil
                    && !$0.swiping
            }
            .max { $0.order < $1.order }
        guard let t = latest, case .char(let c) = keys[t.index].kind else {
            delegate?.keyboardPopup(nil, keyFrame: .zero)
            return
        }
        delegate?.keyboardPopup(legend(for: c), keyFrame: keys[t.index].frame)
    }

    private func legend(for c: String) -> String {
        config.layer == .letters && config.uppercase ? c.uppercased() : c
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let dark = traitCollection.userInterfaceStyle == .dark
        let shadow = FlowColor.kbKeyShadow.resolvedColor(with: traitCollection).cgColor
        for (i, key) in keys.enumerated() where key.kind != .globe {
            guard key.frame.insetBy(dx: -3, dy: -3).intersects(rect) else { continue }
            let isPressed = pressed.contains(i)
            // Letters and space are letter-style keys; the rest are function keys.
            let letterStyle = key.kind.isChar || key.kind == .space
            var fill = letterStyle ? FlowColor.kbKey : FlowColor.kbKeyFunction
            if key.kind == .shift {
                switch config.shift {
                case .off: break
                case .once: fill = FlowColor.kbKeyActive
                case .locked: fill = FlowColor.kbCapsLock
                }
            }
            if key.kind == .ret, config.returnProminent, config.returnEnabled { fill = FlowColor.kbReturnProminent }
            // Character keys in rows 1–3 show the balloon instead of a pressed fill.
            if isPressed, !(key.kind.isChar && key.row < 3), !(key.kind == .space && cursorMode) {
                fill = letterStyle ? FlowColor.kbKeyPressed : FlowColor.kbKeyFunctionPressed
            }
            let path = UIBezierPath(roundedRect: key.frame, cornerRadius: 8.5)
            ctx.saveGState()
            if !dark { ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 0, color: shadow) }
            fill.setFill()
            path.fill()
            ctx.restoreGState()
            if !cursorMode { drawLegend(key) }
        }
    }

    private func drawLegend(_ key: KBKey) {
        switch key.kind {
        case .char(let c):
            drawText(legend(for: c), size: 23, weight: 400, in: key.frame, dy: -1)
        case .shift:
            switch config.shift {
            case .off: drawSymbol("shift", size: 18, in: key.frame)
            case .once: drawSymbol("shift.fill", size: 18, in: key.frame)
            case .locked: drawSymbol("capslock.fill", size: 18, in: key.frame, color: FlowColor.kbCapsLockGlyph)
            }
        case .delete:
            drawSymbol("delete.left", size: 18, in: key.frame)
        case .layer(let target):
            let text: String
            switch target {
            case .letters: text = "ABC"
            case .numbers: text = "123"
            case .symbols: text = "#+="
            }
            drawText(text, size: 17, weight: 400, in: key.frame)
        case .space:
            drawText("Free Flow", size: 17, weight: 450, in: key.frame)
        case .ret:
            let alpha: CGFloat = config.returnEnabled ? 1 : 0.4
            let prominent = config.returnProminent && config.returnEnabled
            let color = prominent ? UIColor.white : FlowColor.kbLegend
            if let label = config.returnLabel {
                drawText(label, size: 17, weight: prominent ? 500 : 450, in: key.frame, alpha: alpha, color: color)
            } else {
                drawSymbol("return.left", size: 18, in: key.frame, alpha: alpha, color: color)
            }
        case .globe:
            break
        }
    }

    private func drawText(
        _ text: String, size: CGFloat, weight: CGFloat, in frame: CGRect, dy: CGFloat = 0, alpha: CGFloat = 1,
        color: UIColor = FlowColor.kbLegend
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: FlowFonts.uiFont(.sans, size: size, weight: weight),
            .foregroundColor: color.resolvedColor(with: traitCollection).withAlphaComponent(alpha),
        ]
        let s = text as NSString
        let sz = s.size(withAttributes: attrs)
        let w = min(sz.width, frame.width - 4)
        s.draw(
            in: CGRect(x: frame.midX - w / 2, y: frame.midY - sz.height / 2 + dy, width: w, height: sz.height),
            withAttributes: attrs)
    }

    private func drawSymbol(
        _ name: String, size: CGFloat, in frame: CGRect, alpha: CGFloat = 1, color: UIColor = FlowColor.kbLegend
    ) {
        let resolved = color.resolvedColor(with: traitCollection).withAlphaComponent(alpha)
        let key = "\(name)|\(size)|\(resolved.description)"
        let image: UIImage?
        if let cached = imageCache[key] {
            image = cached
        } else {
            image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .regular))?
                .withTintColor(resolved, renderingMode: .alwaysOriginal)
            imageCache[key] = image
        }
        guard let image else { return }
        let sz = image.size
        image.draw(in: CGRect(x: frame.midX - sz.width / 2, y: frame.midY - sz.height / 2, width: sz.width, height: sz.height))
    }

    // MARK: Accessibility

    private func buildAccessibility() {
        var elements: [Any] = []
        for (i, key) in keys.enumerated() {
            if key.kind == .globe {
                elements.append(globeKey)
                continue
            }
            let el = KBKeyElement(accessibilityContainer: self)
            el.accessibilityFrameInContainerSpace = key.frame
            el.accessibilityTraits = .keyboardKey
            switch key.kind {
            case .char(let c):
                if config.layer == .letters {
                    el.accessibilityLabel = config.uppercase ? "capital \(c.uppercased())" : c
                } else {
                    el.accessibilityLabel = c
                }
            case .shift:
                el.accessibilityLabel = config.shift == .locked ? "Caps lock" : "Shift"
                if config.shift != .off { el.accessibilityTraits.insert(.selected) }
            case .delete: el.accessibilityLabel = "Delete"
            case .layer(.numbers): el.accessibilityLabel = "More, numbers"
            case .layer(.symbols): el.accessibilityLabel = "More, symbols"
            case .layer(.letters): el.accessibilityLabel = "Letters"
            case .space: el.accessibilityLabel = "Space"
            case .ret:
                el.accessibilityLabel = config.returnLabel ?? "Return"
                if !config.returnEnabled { el.accessibilityTraits.insert(.notEnabled) }
            case .globe: break
            }
            let kind = key.kind
            el.onActivate = { [weak self] in
                guard let self, self.keys.indices.contains(i) else { return }
                self.delegate?.keyboardKeyDown(kind)
                self.delegate?.keyboardKeyCommit(kind, tap: nil)
                if kind == .delete || kind == .shift { self.delegate?.keyboardKeyUp(kind) }
            }
            elements.append(el)
        }
        accessibilityElements = elements
    }
}

private final class KBKeyElement: UIAccessibilityElement {
    var onActivate: (@MainActor () -> Void)?
    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}

// MARK: - Accents

/// Long-press alternates (spec §4.4: a, e, i, o, u, n, c, s and more, plus common symbol alternates).
enum KBAccents {
    static let letters: [String: [String]] = [
        "a": ["à", "á", "â", "ä", "æ", "ã", "å", "ā"],
        "e": ["è", "é", "ê", "ë", "ē", "ė", "ę"],
        "i": ["î", "ï", "í", "ī", "į", "ì"],
        "o": ["ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"],
        "u": ["û", "ü", "ù", "ú", "ū"],
        "n": ["ñ", "ń"],
        "c": ["ç", "ć", "č"],
        "s": ["ß", "ś", "š"],
        "y": ["ÿ"],
        "z": ["ž", "ź", "ż"],
        "l": ["ł"],
    ]
    static let symbols: [String: [String]] = [
        "-": ["–", "—", "•"], "/": ["\\"], "$": ["¢", "£", "€", "¥", "₩", "₽"], "&": ["§"],
        ".": ["…"], "?": ["¿"], "!": ["¡"], "'": ["‘", "’", "`"], "\"": ["„", "“", "”", "«", "»"],
        "0": ["°"], "%": ["‰"], "=": ["≠", "≈"],
    ]

    static func options(for c: String, layer: KBLayer) -> [String]? {
        layer == .letters ? letters[c] : symbols[c]
    }
}

/// The strip of alternates over a long-pressed key, with the selected one highlighted.
final class KBAccentStripView: UIView {
    private let shape = CAShapeLayer()
    private let selection = UIView()
    private var labels: [UILabel] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        layer.addSublayer(shape)
        shape.shadowOffset = CGSize(width: 0, height: 2)
        shape.shadowRadius = 6
        shape.shadowOpacity = 0.22
        shape.shadowColor = UIColor.black.cgColor
        selection.layer.cornerRadius = 8
        selection.layer.cornerCurve = .continuous
        addSubview(selection)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBAccentStripView, _) in self.updateColors() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() {
        shape.fillColor = FlowColor.kbKey.resolvedColor(with: traitCollection).cgColor
        selection.backgroundColor = FlowColor.kbReturnProminent
    }

    /// `frame` and `key` in the superview's coordinates.
    func show(_ options: [String], selected: Int, frame f: CGRect, key: CGRect) {
        if labels.count != options.count || zip(labels, options).contains(where: { $0.text != $1 }) {
            labels.forEach { $0.removeFromSuperview() }
            labels = options.map { text in
                let l = UILabel()
                l.text = text
                l.font = FlowFonts.uiFont(.sans, size: 26, weight: 400)
                l.textAlignment = .center
                addSubview(l)
                return l
            }
        }
        let top = max(0, f.minY)
        let union = CGRect(x: f.minX, y: top, width: f.width, height: key.maxY - top)
        frame = union
        shape.frame = bounds
        let strip = CGRect(x: 0, y: 0, width: f.width, height: f.maxY - top)
        let k = key.offsetBy(dx: -union.minX, dy: -union.minY)
        let p = UIBezierPath(roundedRect: strip, cornerRadius: FlowRadius.md)
        p.append(UIBezierPath(roundedRect: CGRect(x: k.minX, y: strip.maxY - 8, width: k.width, height: k.maxY - strip.maxY + 8), cornerRadius: 8.5))
        shape.path = p.cgPath
        shape.shadowPath = p.cgPath
        let cell = (f.width - 8) / CGFloat(max(1, options.count))
        for (i, l) in labels.enumerated() {
            l.frame = CGRect(x: 4 + CGFloat(i) * cell, y: 2, width: cell, height: strip.height - 4)
            l.textColor = i == selected ? .white : FlowColor.kbLegend
        }
        selection.frame = CGRect(x: 4 + CGFloat(selected) * cell + 1, y: 5, width: cell - 2, height: strip.height - 10)
        isHidden = false
    }

    func hide() { isHidden = true }
}

// MARK: - Globe key

/// Only shown when `needsInputModeSwitchKey` (Home-button iPhones). The controller wires it to
/// `handleInputModeList(from:with:)` for all touch events.
final class KBGlobeKey: UIControl {
    private let glyph = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = FlowColor.kbKeyFunction
        layer.cornerRadius = 8.5
        layer.cornerCurve = .continuous
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowRadius = 0
        layer.shadowOpacity = 1
        glyph.image = UIImage(
            systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
        glyph.tintColor = FlowColor.kbLegend
        glyph.contentMode = .center
        glyph.isUserInteractionEnabled = false
        addSubview(glyph)
        isAccessibilityElement = true
        accessibilityLabel = "Next keyboard"
        accessibilityTraits = .keyboardKey
        updateShadow()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBGlobeKey, _) in self.updateShadow() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        glyph.frame = bounds
    }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? FlowColor.kbKeyFunctionPressed : FlowColor.kbKeyFunction }
    }

    private func updateShadow() {
        layer.shadowColor = FlowColor.kbKeyShadow.resolvedColor(with: traitCollection).cgColor
    }
}

// MARK: - Key popup

/// The balloon over a pressed character key (spec §4.4): the key widened by 12 pt, rising 58 pt above
/// the key, clipped at the top of the keyboard and shifted inward at the edges.
final class KBKeyPopupView: UIView {
    private let shape = CAShapeLayer()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        layer.addSublayer(shape)
        shape.shadowOffset = CGSize(width: 0, height: 1)
        shape.shadowRadius = 0
        shape.shadowOpacity = 1
        label.font = FlowFonts.uiFont(.sans, size: 34, weight: 400)
        label.textColor = FlowColor.kbLegend
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        addSubview(label)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBKeyPopupView, _) in self.updateColors() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() {
        shape.fillColor = FlowColor.kbKey.resolvedColor(with: traitCollection).cgColor
        shape.shadowColor = FlowColor.kbKeyShadow.resolvedColor(with: traitCollection).cgColor
    }

    /// `key` and `container` in the popup's superview coordinates.
    func show(_ text: String, key kf: CGRect, container: CGRect) {
        let wide = kf.width + 12
        let top = max(container.minY, kf.minY - 58)
        let wx = min(max(container.minX + 2, kf.midX - wide / 2), container.maxX - 2 - wide)
        let minX = min(wx, kf.minX)
        let maxX = max(wx + wide, kf.maxX)
        let f = CGRect(x: minX, y: top, width: maxX - minX, height: kf.maxY - top)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = f
        shape.frame = bounds
        let k = kf.offsetBy(dx: -f.minX, dy: -f.minY)
        let wl = wx - f.minX
        let wr = wl + wide
        let r: CGFloat = min(FlowRadius.md, max(4, (k.minY - 6) / 2))
        let kr: CGFloat = 8.5
        let neckTop = max(r, k.minY - 6)
        let neckBottom = k.minY + 10
        let p = UIBezierPath()
        p.move(to: CGPoint(x: wl + r, y: 0))
        p.addLine(to: CGPoint(x: wr - r, y: 0))
        p.addArc(withCenter: CGPoint(x: wr - r, y: r), radius: r, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: wr, y: neckTop))
        p.addCurve(
            to: CGPoint(x: k.maxX, y: neckBottom), controlPoint1: CGPoint(x: wr, y: neckTop + 8),
            controlPoint2: CGPoint(x: k.maxX, y: neckBottom - 8))
        p.addLine(to: CGPoint(x: k.maxX, y: k.maxY - kr))
        p.addArc(
            withCenter: CGPoint(x: k.maxX - kr, y: k.maxY - kr), radius: kr, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: k.minX + kr, y: k.maxY))
        p.addArc(
            withCenter: CGPoint(x: k.minX + kr, y: k.maxY - kr), radius: kr, startAngle: .pi / 2, endAngle: .pi,
            clockwise: true)
        p.addLine(to: CGPoint(x: k.minX, y: neckBottom))
        p.addCurve(
            to: CGPoint(x: wl, y: neckTop), controlPoint1: CGPoint(x: k.minX, y: neckBottom - 8),
            controlPoint2: CGPoint(x: wl, y: neckTop + 8))
        p.addLine(to: CGPoint(x: wl, y: r))
        p.addArc(withCenter: CGPoint(x: wl + r, y: r), radius: r, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
        p.close()
        shape.path = p.cgPath
        shape.shadowPath = p.cgPath
        CATransaction.commit()

        label.text = text
        label.frame = CGRect(x: wl + 2, y: 0, width: wide - 4, height: neckTop)
        isHidden = false
    }

    func hide() { isHidden = true }
}
