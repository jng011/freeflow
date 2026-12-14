import UIKit

// MARK: - Engine

/// One suggestion-bar slot.
struct KBBarItem: Equatable {
    enum Kind: Equatable {
        /// Completes or corrects the partial word.
        case completion
        /// The partial word as typed: keeps it (in quotes when an autocorrection is pending).
        case typed
        /// The correction a space would make now; shown highlighted in the middle slot.
        case autocorrect
        /// Right after an autocorrection: the original, in quotes; a tap puts it back.
        case revert
        /// A next word after a space or punctuation.
        case next
        /// A grammar fix for the phrase before the cursor ("a apple" -> "an apple").
        case grammar
        /// Swipe typing: another reading of the word just swiped (a tap puts it in that word's place), or while
        /// swiping, what the stroke reads as so far (shown only).
        case swiped
    }

    var kind: Kind
    /// What a tap types (the word, or the fixed phrase for grammar).
    var text: String
    /// What the slot shows.
    var label: String
    var highlighted = false
    /// Grammar: the text before the cursor the fix replaces. Typed: the fix it turns down.
    var wrong = ""
}

/// Word suggestions for the three top-bar slots, QuickType style, from Hex's engine (`AutocorrectEngine
/// .suggestions`: its dictionary model, your own words, text replacements, contacts and the Free Flow Dictionary)
/// laid out as Free Flow always has. While typing a word: `best completion | typed word | next completion`, or
/// with an autocorrection pending `"typed" | correction (highlighted) | completion`. After a space or
/// punctuation: next-word predictions (`second | best | third`, your own learned pairs first), a grammar fix in
/// the middle when one applies, or right after an autocorrection the original word in quotes on the left. After
/// a swipe: its other readings.
@MainActor
final class KBSuggestionEngine {
    struct Result: Equatable {
        /// Left, middle, right. nil = empty slot.
        var slots: [KBBarItem?] = [nil, nil, nil]
        /// The partial word this result was built for ("" after a space). A tap only applies while the text
        /// before the cursor still ends with exactly this (or, for next words, with `context`).
        var typed = ""
        /// The text before the cursor this result was built for (taps re-check it).
        var context = ""
        static let empty = Result()
    }

    /// Lowercased shortcut -> phrase (UILexicon entries whose input differs from the text).
    private(set) var lexiconLoadedAt: Date?
    private(set) var lexiconPairs: [(String, String)] = []
    /// Free Flow Dictionary words (replacement when set, else phrase), single words only.
    private(set) var dictionaryWords: [String] = []
    let nextWords = KBNextWords()

    /// `pairs`: (userInput, documentText) from UILexicon.
    func setLexicon(_ pairs: [(String, String)]) {
        lexiconPairs = pairs
        lexiconLoadedAt = Date()
    }

    func setDictionary(_ entries: [FFDictionaryEntry]) {
        var words: [String] = []
        var seen = Set<String>()
        for word in FFDictionaryStore.vocabulary(for: entries) {
            let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty, !w.contains(" "), seen.insert(w.lowercased()).inserted else { continue }
            words.append(w)
        }
        dictionaryWords = words
    }

    /// - Parameters:
    ///   - hex: the engine's suggestions for the text before the cursor (Hex's slots and kinds).
    ///   - typedHere: the partial word was typed on these keys (only then may a highlighted fix show).
    ///   - revert: the original word, right after an autocorrection replaced it.
    ///   - grammar: a fix for the phrase right before the cursor.
    ///   - allCaps: caps lock or an all-characters field: suggestions in capitals.
    ///   - swipePreview / swipeAlternatives: while swiping, the reading so far; after it, the other readings.
    func suggestions(
        before: String, after: String, hex: [KeyboardSuggestion], typedHere: Bool, revert: String? = nil,
        grammar: KBGrammar.Fix? = nil, allCaps: Bool = false, swipePreview: String? = nil, swipeAlternatives: [String] = []
    ) -> Result {
        if let swipePreview {
            var result = Result(typed: "", context: before)
            result.slots = [nil, KBBarItem(kind: .swiped, text: "", label: swipePreview, highlighted: true), nil]
            return result
        }
        if !swipeAlternatives.isEmpty {
            let items = swipeAlternatives.map { KBBarItem(kind: .swiped, text: $0, label: $0) }
            var result = Result(typed: "", context: before)
            result.slots = [items.count > 1 ? items[1] : nil, items.first, items.count > 2 ? items[2] : nil]
            return result
        }
        // Mid-word: replacing half a word would be surprising; show nothing.
        if let next = after.first, next.isLetter || next.isNumber { return .empty }
        let partial = Self.partialWord(before)
        if partial.isEmpty {
            return afterWord(before: before, hex: hex, revert: revert, grammar: grammar, allCaps: allCaps)
        }
        guard partial.contains(where: { $0.isLetter }) else { return .empty }
        let typed = String(partial)
        func shown(_ w: String) -> String { allCaps ? w.uppercased() : w }
        let fix = typedHere ? hex.first(where: \.willAutoReplace)?.replacement : nil
        var others: [String] = []
        for s in hex where s.kind != .keepLiteral && s.kind != .emoji && s.kind != .revert {
            let w = s.replacement
            guard w.lowercased() != typed.lowercased(), w != fix, !others.contains(w) else { continue }
            others.append(w)
        }
        var result = Result(typed: typed, context: before)
        if let fix, fix != typed {
            result.slots = [
                KBBarItem(kind: .typed, text: typed, label: "\u{201C}\(typed)\u{201D}", wrong: fix),
                KBBarItem(kind: .autocorrect, text: shown(fix), label: shown(fix), highlighted: true),
                others.first.map { KBBarItem(kind: .completion, text: shown($0), label: shown($0)) },
            ]
        } else {
            result.slots = [
                others.first.map { KBBarItem(kind: .completion, text: shown($0), label: shown($0)) },
                KBBarItem(kind: .typed, text: typed, label: typed),
                others.dropFirst().first.map { KBBarItem(kind: .completion, text: shown($0), label: shown($0)) },
            ]
        }
        return result
    }

    // MARK: After a word (space, punctuation, inserted text)

    private func afterWord(
        before: String, hex: [KeyboardSuggestion], revert: String?, grammar: KBGrammar.Fix?, allCaps: Bool
    ) -> Result {
        guard let ctx = Self.nextContext(before) else { return .empty }
        var preds: [String] = []
        var seen = Set<String>()
        func add(_ w: String) {
            if seen.insert(w.lowercased()).inserted { preds.append(w) }
        }
        // Your own pairs (typed twice or more after this word) first, then the engine's predictions.
        if !ctx.sentenceStart { nextWords.learned(after: ctx.previous).forEach(add) }
        for s in hex where s.kind == .nextWord {
            add(s.replacement)
        }
        if preds.isEmpty, ctx.sentenceStart { AutocorrectEngine.sentenceStarters(.english).forEach(add) }
        preds = Array(preds.prefix(3)).map { w in
            if allCaps { return w.uppercased() }
            if ctx.sentenceStart { return w.prefix(1).uppercased() + w.dropFirst() }
            return w
        }
        let lead = ctx.needsSpace ? " " : ""
        let items = preds.map { KBBarItem(kind: .next, text: lead + $0, label: $0) }
        var result = Result(typed: "", context: before)
        if let revert {
            result.slots = [
                KBBarItem(kind: .revert, text: revert, label: "\u{201C}\(revert)\u{201D}"),
                items.first, items.dropFirst().first,
            ]
        } else if let grammar {
            result.slots = [
                items.first,
                KBBarItem(kind: .grammar, text: grammar.right, label: grammar.label, highlighted: true, wrong: grammar.wrong),
                items.dropFirst().first,
            ]
        } else {
            // Like the system: second-best | best | third.
            result.slots = [
                items.count > 1 ? items[1] : nil, items.first, items.count > 2 ? items[2] : nil,
            ]
        }
        return result
    }

    struct NextContext: Equatable {
        /// The word before the cursor ("" at a sentence start).
        var previous: String
        var sentenceStart: Bool
        /// The cursor is right after text (inserted dictation ending in "." or ","): a tap adds a space first.
        var needsSpace: Bool
    }

    /// Where next-word predictions apply: after a space that follows a word or sentence punctuation, at the start
    /// of the document or a line, and right after "." "!" "?" "," ";" ":" with no space yet (dictated text).
    static func nextContext(_ before: String) -> NextContext? {
        guard let last = before.last else { return NextContext(previous: "", sentenceStart: true, needsSpace: false) }
        if last.isNewline { return NextContext(previous: "", sentenceStart: true, needsSpace: false) }
        if ".!?".contains(last) {
            // "3.14" or "e.g" mid-token: nothing.
            let prev = before.dropLast().last
            guard prev.map({ $0.isLetter || $0.isNumber || $0 == ")" || $0 == "\"" }) ?? false else { return nil }
            if last == ".", prev?.isNumber == true { return nil }
            return NextContext(previous: "", sentenceStart: true, needsSpace: true)
        }
        if ",;:".contains(last) {
            let word = String(partialWord(String(before.dropLast())))
            guard !word.isEmpty else { return nil }
            return NextContext(previous: "", sentenceStart: false, needsSpace: true)
        }
        guard last == " " else { return nil }
        if KBTyping.isSentenceStart(before) { return NextContext(previous: "", sentenceStart: true, needsSpace: false) }
        let trimmed = before.dropLast()
        guard let prevChar = trimmed.last else { return nil }
        if prevChar == "," || prevChar == ";" || prevChar == ":" {
            return NextContext(previous: "", sentenceStart: false, needsSpace: false)
        }
        guard prevChar.isLetter || prevChar == "'" || prevChar == "\u{2019}" else { return nil }
        let word = String(partialWord(String(trimmed)))
        guard !word.isEmpty else { return nil }
        return NextContext(previous: word, sentenceStart: false, needsSpace: false)
    }

    // MARK: Helpers

    static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" || c == "\u{2019}" }

    /// The word being typed: the trailing run of letters, digits and apostrophes (leading quotes dropped).
    static func partialWord(_ before: String) -> Substring {
        var i = before.endIndex
        while i > before.startIndex {
            let p = before.index(before: i)
            if isWordChar(before[p]) { i = p } else { break }
        }
        while i < before.endIndex, before[i] == "'" || before[i] == "\u{2019}" { i = before.index(after: i) }
        return before[i...]
    }

    /// Follows what was typed: ALL CAPS stays caps, a capital first letter capitalises the suggestion.
    static func matchCase(_ word: String, to typed: String) -> String {
        let letters = typed.filter { $0.isLetter }
        if letters.count > 1, letters.allSatisfy({ $0.isUppercase }) { return word.uppercased() }
        if typed.first?.isUppercase == true, let f = word.first {
            return f.uppercased() + word.dropFirst()
        }
        return word
    }
}

// MARK: - Bar

/// The three suggestion slots between the corner controls. Text is Figtree 17 / 400 in `kbLegend`,
/// centred in each slot (observed); a touched slot shows a soft rounded highlight, and the pending
/// autocorrection (or a grammar fix) sits on a key-coloured pill like the system's QuickType bar.
final class KBSuggestionBar: UIView {
    var onTap: (@MainActor (Int) -> Void)?
    private let buttons: [KBSuggestionSlot] = (0..<3).map { _ in KBSuggestionSlot() }
    /// Slot boundaries in this view's coordinates: [minX, divider1, divider2, maxX].
    var edges: [CGFloat] = [] { didSet { setNeedsLayout() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        for (i, b) in buttons.enumerated() {
            b.tag = i
            b.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
            addSubview(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ slots: [KBBarItem?]) {
        for (i, b) in buttons.enumerated() {
            b.setItem(i < slots.count ? slots[i] : nil)
        }
    }

    var hasContent: Bool { buttons.contains { $0.text != nil } }
    /// For tests and screenshots: the labels shown.
    var labels: [String?] { buttons.map(\.text) }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard edges.count == 4 else { return }
        for (i, b) in buttons.enumerated() {
            b.frame = CGRect(x: edges[i], y: 0, width: max(0, edges[i + 1] - edges[i]), height: bounds.height)
        }
    }

    @objc private func tapped(_ sender: KBSuggestionSlot) {
        guard sender.text != nil else { return }
        onTap?(sender.tag)
    }
}

final class KBSuggestionSlot: UIControl {
    private let label = UILabel()
    private let highlight = UIView()
    private let pill = UIView()
    private(set) var text: String?
    private var emphasized = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.isUserInteractionEnabled = false
        pill.backgroundColor = FlowColor.kbKey
        pill.layer.cornerRadius = 8.5
        pill.layer.cornerCurve = .continuous
        pill.layer.shadowOffset = CGSize(width: 0, height: 1)
        pill.layer.shadowRadius = 0
        pill.layer.shadowOpacity = 1
        pill.isHidden = true
        addSubview(pill)
        highlight.isUserInteractionEnabled = false
        highlight.backgroundColor = FlowColor.kbSuggestionPressed
        highlight.layer.cornerRadius = 8.5
        highlight.layer.cornerCurve = .continuous
        highlight.alpha = 0
        addSubview(highlight)
        label.font = FlowFonts.uiFont(.sans, size: 17, weight: 400)
        label.textColor = FlowColor.kbLegend
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.65
        label.lineBreakMode = .byTruncatingMiddle
        label.isUserInteractionEnabled = false
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .keyboardKey
        updatePillShadow()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KBSuggestionSlot, _) in self.updatePillShadow() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updatePillShadow() {
        pill.layer.shadowColor = FlowColor.kbKeyShadow.resolvedColor(with: traitCollection).cgColor
    }

    func setItem(_ item: KBBarItem?) {
        let t = item?.label
        let emph = item?.highlighted ?? false
        guard t != text || emph != emphasized else { return }
        text = t
        emphasized = emph
        label.text = t
        label.font = FlowFonts.uiFont(.sans, size: 17, weight: emph ? 500 : 400)
        pill.isHidden = !emph
        isUserInteractionEnabled = t != nil
        accessibilityElementsHidden = t == nil
        accessibilityLabel = t
        switch item?.kind {
        case .autocorrect: accessibilityHint = "Autocorrection. Space accepts it."
        case .revert: accessibilityHint = "Undo autocorrection"
        case .grammar: accessibilityHint = "Grammar fix"
        default: accessibilityHint = "Suggestion"
        }
        if t == nil { highlight.alpha = 0 }
        setNeedsLayout()
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted || UIAccessibility.isReduceMotionEnabled {
                highlight.layer.removeAllAnimations()
                highlight.alpha = isHighlighted ? 1 : 0
            } else {
                UIView.animate(withDuration: 0.27, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.highlight.alpha = 0
                }
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = bounds.insetBy(dx: 3, dy: 2)
        label.frame = bounds.insetBy(dx: 6, dy: 0)
        // The pill hugs the word (at least 60 % of the slot) like the system's autocorrect candidate.
        let textW = min(bounds.width - 10, max(bounds.width * 0.6, ceil(label.intrinsicContentSize.width) + 24))
        let h = min(bounds.height - 6, 34)
        pill.frame = CGRect(x: bounds.midX - textW / 2, y: bounds.midY - h / 2, width: textW, height: h)
        pill.layer.shadowPath = UIBezierPath(roundedRect: pill.bounds, cornerRadius: 8.5).cgPath
    }
}
