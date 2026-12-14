import UIKit

/// Typing behaviour (spec §4.3, §4.4): layers, shift / caps lock, auto-capitalization, the double-space
/// period, delete repeat, return, and autocorrect (KBHexTypist on Hex's engine). Works on the host's
/// `textDocumentProxy`.
///
/// Autocorrect follows the system keyboard: a finished word (space, return or sentence punctuation) that the
/// engine corrects goes in fixed with its boundary, and the next backspace puts back exactly what was typed
/// (once) and teaches the engine never to change that word again. Only words typed here are corrected (a shadow
/// of the letters typed since the last boundary must match the word before the cursor), so dictated, pasted or
/// tapped-in text is never touched.
@MainActor
final class KBTyping {
    weak var host: UIInputViewController?
    /// Called after the layer or shift state changes (the keyboard view redraws).
    var onChange: (() -> Void)?
    /// Called after every edit this class makes to the document (suggestions refresh).
    var onEdit: (() -> Void)?
    /// A typed word was finished: (word before it or "" at a sentence start, the word). Next-word learning.
    var onWordFinished: ((String, String) -> Void)?
    /// Delete took back the word a swipe typed (the next swipe there prefers another reading).
    var onSwipeTakenBack: ((String) -> Void)?
    /// The typing engine (Hex's, through Free Flow's glue). Text replacements go in on space with autocorrect
    /// off too, as on the system keyboard.
    let hex: KBHexTypist
    /// Swipe typing: the word a swipe just typed, which delete takes back whole and a letter typed next gets a
    /// space before (set and cleared by KBSwipeController).
    var swipedWord: (inserted: String, word: String)?

    private(set) var layer: KBLayer = .letters
    private(set) var shift: KBShiftState = .off
    private var shiftIsAuto = false
    private var lastShiftTap: CFTimeInterval = 0
    private var shiftHeld = false
    private var typedWhileShiftHeld = false
    private var symbolTypedSinceLayerChange = false
    private var lastSpaceAt: CFTimeInterval = 0
    private var deleteTimer: Timer?
    private var deleteStartedAt: CFTimeInterval = 0
    private var deletingWords = false
    private var deleteTicks = 0

    /// Letters typed through the keys since the last boundary.
    private(set) var typedWord = ""

    var doubleSpacePeriod = true
    var autoCapitalize = true

    static let shiftDoubleTap: CFTimeInterval = 0.35
    static let doubleSpaceWindow: CFTimeInterval = 0.4
    static let deleteRepeatDelay: TimeInterval = 0.45
    static let deleteRepeatInterval: TimeInterval = 0.09
    static let deleteFastInterval: TimeInterval = 0.05
    static let deleteWordsAfter: CFTimeInterval = 1.6
    static let deleteWordInterval: TimeInterval = 0.16

    init(host: UIInputViewController) {
        self.host = host
        hex = KBHexTypist(target: KBProxyTextTarget { [weak host] in host?.textDocumentProxy })
    }

    /// The original of the latest autocorrection while backspace (or the quoted word on the bar) would put it back.
    var revertOriginal: String? { hex.revertible?.correction.original }

    /// The word before the cursor was typed on these keys (and the cursor is at its end), so it may be corrected.
    var wordTypedHere: Bool {
        guard let proxy, proxy.isSecureTextEntry != true, (proxy.selectedText ?? "").isEmpty else { return false }
        if let next = proxy.documentContextAfterInput?.first, next.isLetter || next.isNumber { return false }
        guard let token = AutocorrectEngine.currentToken(in: proxy.documentContextBeforeInput), !token.isEmpty else {
            return false
        }
        return typedWord.hasSuffix(token) && !typedWord.dropLast(token.count).contains(where: \.isLetter)
    }

    private var proxy: UITextDocumentProxy? { host?.textDocumentProxy }

    /// While shift is held, letters typed with another finger stay capital (shift isn't released).
    var uppercase: Bool { layer == .letters && shift != .off }

    // MARK: Layers

    func setLayer(_ next: KBLayer) {
        guard next != layer else { return }
        layer = next
        symbolTypedSinceLayerChange = false
        if next == .letters { evaluateAutoCap(notify: false) }
        onChange?()
    }

    /// Back to letters when the keyboard reappears, like the system keyboard. Number fields open on "123".
    func reset() {
        stopDelete()
        shiftHeld = false
        typedWord = ""
        swipedWord = nil
        hex.field = KBProxyTextTarget.fieldKind(proxy)
        hex.beginField()
        switch proxy?.keyboardType {
        case .numberPad, .phonePad, .decimalPad, .numbersAndPunctuation, .asciiCapableNumberPad: layer = .numbers
        default: layer = .letters
        }
        symbolTypedSinceLayerChange = false
        evaluateAutoCap(notify: false)
        onChange?()
    }

    /// The host's text or cursor changed: drop the typed-word shadow when it no longer matches the word before
    /// the cursor, and tell the engine (a correction the cursor left is no longer revertible).
    func syncWithHost() {
        guard let proxy else { return }
        hex.field = KBProxyTextTarget.fieldKind(proxy)
        if proxy.isSecureTextEntry == true {
            typedWord = ""
            return
        }
        if !typedWord.isEmpty, !wordTypedHere { typedWord = "" }
        if let swiped = swipedWord, proxy.documentContextBeforeInput?.hasSuffix(swiped.inserted) != true { swipedWord = nil }
        hex.hostChanged()
    }

    /// Free Flow inserted text (a dictation): nothing before it is a pending correction.
    func noteExternalInsertion() {
        typedWord = ""
        swipedWord = nil
        hex.externalInsertion()
        lastSpaceAt = 0
    }

    // MARK: Characters

    /// A character key. `tap`: where a letter key was touched (spatial autocorrect, Adaptive touch, Learn how I
    /// type); nil for keys typed another way (VoiceOver, a rescued swipe without a point).
    func insertCharacter(_ c: String, tap: KBTap? = nil) {
        guard proxy != nil else { return }
        let text = uppercase ? c.uppercased() : c
        let isLetter = text.count == 1 && text.first?.isLetter == true
        // After a swiped word, the next word's first letter gets its space (system behaviour).
        if isLetter, swipedWord != nil {
            hex.type(" ")
        }
        swipedWord = nil
        if let ch = text.first, text.count == 1, KBTyping.endsWord(ch) {
            // Closing punctuation finishes the word: autocorrect it as the mark goes in.
            let here = wordTypedHere
            let finished = here ? AutocorrectEngine.currentToken(in: proxy?.documentContextBeforeInput) : nil
            let previous = previousWord(beforeDeleting: finished?.count ?? 0)
            if !hex.correctWord(endingWith: text, typedHere: here) { hex.type(text) }
            if ".,!?;:".contains(text), let finished {
                onWordFinished?(previous, KBTyping.lastWord(before: proxy?.documentContextBeforeInput, droppingLast: 1) ?? finished)
            }
            typedWord = ""
        } else {
            typedWord = text.count == 1 ? typedWord + text : ""
            if isLetter, let tap, layer == .letters {
                hex.type(text, at: tap.point, down: tap.down, slid: tap.slid)
            } else {
                hex.type(text)
            }
        }
        lastSpaceAt = 0
        if layer == .letters {
            if shiftHeld {
                typedWhileShiftHeld = true
            } else if shift == .once {
                shift = .off
                shiftIsAuto = false
            }
        } else {
            symbolTypedSinceLayerChange = true
            // An apostrophe from "123" goes straight back to letters (system behaviour).
            if layer == .numbers, c == "'" {
                layer = .letters
                symbolTypedSinceLayerChange = false
            }
        }
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// Types text from an accent strip or another alternate (no autocorrect boundary, joins the word).
    func insertAlternate(_ text: String) {
        guard proxy != nil else { return }
        swipedWord = nil
        typedWord = text.count == 1 && text.first?.isLetter == true ? typedWord + text : ""
        hex.type(text)
        lastSpaceAt = 0
        if layer == .letters, shift == .once, !shiftHeld {
            shift = .off
            shiftIsAuto = false
        }
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// A tapped suggestion: delete the partial word, insert the word and a space (unless one follows).
    func insertSuggestion(_ word: String, deleting count: Int) {
        guard let proxy else { return }
        let previous = previousWord(beforeDeleting: count)
        let token = String((proxy.documentContextBeforeInput ?? "").suffix(max(0, count)))
        hex.picked(word, for: token)
        for _ in 0..<max(0, count) { proxy.deleteBackward() }
        let after = proxy.documentContextAfterInput ?? ""
        let needsSpace = !(after.first?.isWhitespace ?? false)
        proxy.insertText(needsSpace ? word + " " : word)
        typedWord = ""
        swipedWord = nil
        if let last = word.split(separator: " ").last { onWordFinished?(previous, String(last)) }
        // A later space must not turn this into ". " (the double-space shortcut is for typed spaces).
        lastSpaceAt = 0
        if layer == .letters, shift == .once, !shiftHeld {
            shift = .off
            shiftIsAuto = false
        }
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// A swipe's word goes in (KBSwipeController): delete right after takes it back whole.
    func insertSwiped(_ inserted: String, word: String) {
        guard proxy != nil else { return }
        hex.insertSwiped(inserted)
        typedWord = ""
        swipedWord = (inserted, word)
        lastSpaceAt = 0
        if layer == .letters, shift == .once, !shiftHeld {
            shift = .off
            shiftIsAuto = false
        }
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// Another reading of the swipe from the bar takes the swiped word's place.
    func replaceSwiped(with inserted: String, word: String) {
        guard let proxy, let swiped = swipedWord, proxy.documentContextBeforeInput?.hasSuffix(swiped.inserted) == true else { return }
        hex.externalInsertion()
        for _ in 0..<swiped.inserted.count { proxy.deleteBackward() }
        proxy.insertText(inserted)
        swipedWord = (inserted, word)
        onEdit?()
    }

    /// The quoted typed word: keep it as typed, add the space, and never autocorrect it again.
    func keepTyped(_ word: String, overFix fix: String? = nil) {
        guard let proxy else { return }
        hex.keep(word, overFix: fix)
        let previous = previousWord(beforeDeleting: word.count)
        let after = proxy.documentContextAfterInput ?? ""
        if !(after.first?.isWhitespace ?? false) { proxy.insertText(" ") }
        typedWord = ""
        swipedWord = nil
        onWordFinished?(previous, word)
        lastSpaceAt = 0
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// Replace the end of the text before the cursor (grammar fix): only while it still ends with `wrong`.
    func replaceSuffix(_ wrong: String, with right: String) {
        guard let proxy, (proxy.documentContextBeforeInput ?? "").hasSuffix(wrong) else { return }
        hex.externalInsertion()
        for _ in 0..<wrong.count { proxy.deleteBackward() }
        proxy.insertText(right)
        typedWord = ""
        swipedWord = nil
        lastSpaceAt = 0
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// Insert a next-word prediction (it may carry a leading space) plus a trailing space.
    func insertNextWord(_ text: String) {
        guard let proxy else { return }
        let previous = previousWord(beforeDeleting: 0)
        let after = proxy.documentContextAfterInput ?? ""
        let needsSpace = !(after.first?.isWhitespace ?? false)
        hex.picked(text.trimmingCharacters(in: .whitespaces), for: "")
        proxy.insertText(needsSpace ? text + " " : text)
        typedWord = ""
        swipedWord = nil
        onWordFinished?(previous, text.trimmingCharacters(in: .whitespaces))
        lastSpaceAt = 0
        if layer == .letters, shift == .once, !shiftHeld {
            shift = .off
            shiftIsAuto = false
        }
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// `point`: where the space bar was tapped (the split-word join reads it).
    func space(at point: CGPoint? = nil) {
        guard let proxy else { return }
        let now = CACurrentMediaTime()
        let before = proxy.documentContextBeforeInput ?? ""
        // Two spaces within 0.4 s after a letter or digit become ". ".
        if doubleSpacePeriod, now - lastSpaceAt < Self.doubleSpaceWindow, before.hasSuffix(" "),
            let prev = before.dropLast().last, prev.isLetter || prev.isNumber
        {
            hex.externalInsertion()
            proxy.deleteBackward()
            proxy.insertText(". ")
            lastSpaceAt = 0
        } else {
            let typedHere = swipedWord == nil && wordTypedHere
            let finished = typedHere ? AutocorrectEngine.currentToken(in: before) : nil
            let previous = finished.map { previousWord(beforeDeleting: $0.count) }
            hex.space(at: point, typedHere: typedHere)
            if let previous, let word = KBTyping.lastWord(before: proxy.documentContextBeforeInput, droppingLast: 1) {
                onWordFinished?(previous, word)
            }
            lastSpaceAt = now
        }
        swipedWord = nil
        typedWord = ""
        if layer != .letters, symbolTypedSinceLayerChange {
            layer = .letters
            symbolTypedSinceLayerChange = false
        }
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    func returnKey() {
        hex.returnKey(typedHere: swipedWord == nil && wordTypedHere)
        swipedWord = nil
        typedWord = ""
        lastSpaceAt = 0
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    /// The word before the one that ends `count` characters before the cursor ("" at a sentence start).
    private func previousWord(beforeDeleting count: Int) -> String {
        let before = proxy?.documentContextBeforeInput ?? ""
        let head = String(before.dropLast(count))
        guard head.last == " ", !KBTyping.isSentenceStart(head) else { return "" }
        return String(KBSuggestionEngine.partialWord(String(head.dropLast())))
    }

    /// The last word before the cursor after dropping `count` trailing characters (the boundary just typed).
    static func lastWord(before: String?, droppingLast count: Int) -> String? {
        guard let before else { return nil }
        let word = String(KBSuggestionEngine.partialWord(String(before.dropLast(count))))
        return word.isEmpty ? nil : word
    }

    /// Closing punctuation that finishes a word (Hex `SmartPunctuation.wordEnders`, and "/").
    static func endsWord(_ c: Character) -> Bool { SmartPunctuation.wordEnders.contains(c) || c == "/" }

    /// Backspace (or a tap on the quoted original) right after an autocorrection: put back what was typed.
    @discardableResult
    func revertCorrection(learnNow: Bool = true) -> Bool {
        guard let proxy, (proxy.selectedText ?? "").isEmpty, hex.revertCorrection(learnNow: learnNow) else { return false }
        typedWord = ""
        swipedWord = nil
        lastSpaceAt = 0
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
        return true
    }

    // MARK: Cursor (space-bar drag)

    func moveCursor(by offset: Int) {
        guard offset != 0, let proxy else { return }
        if offset < 0 {
            let available = (proxy.documentContextBeforeInput ?? "").count
            let step = max(offset, -max(available, 1))
            proxy.adjustTextPosition(byCharacterOffset: step)
        } else {
            let available = (proxy.documentContextAfterInput ?? "").count
            let step = min(offset, max(available, 1))
            proxy.adjustTextPosition(byCharacterOffset: step)
        }
        typedWord = ""
        swipedWord = nil
        hex.externalInsertion()
        lastSpaceAt = 0
    }

    func cursorMoveEnded() {
        evaluateAutoCap(notify: false)
        onChange?()
        onEdit?()
    }

    // MARK: Shift

    func shiftDown() {
        let now = CACurrentMediaTime()
        if shift == .locked {
            shift = .off
        } else if now - lastShiftTap < Self.shiftDoubleTap {
            shift = .locked
        } else {
            shift = shift == .once ? .off : .once
        }
        shiftIsAuto = false
        lastShiftTap = now
        shiftHeld = true
        typedWhileShiftHeld = false
        onChange?()
    }

    func shiftUp() {
        shiftHeld = false
        if typedWhileShiftHeld, shift == .once { shift = .off }
        typedWhileShiftHeld = false
        onChange?()
    }

    /// A shift touch slid onto a letter: type that letter as a capital, release on lift.
    func shiftSlide() {
        shiftHeld = false
        typedWhileShiftHeld = false
        if shift == .off {
            shift = .once
            shiftIsAuto = false
        }
        lastShiftTap = 0
        onChange?()
    }

    // MARK: Auto-capitalization

    /// Engages shift at the start of the document, after ". ", "! ", "? " and after a newline,
    /// following the field's `autocapitalizationType`. Never overrides a lock the user set.
    func evaluateAutoCap(notify: Bool = true) {
        guard let proxy else { return }
        let type = autoCapitalize ? Self.effectiveAutocapitalization(proxy) : .none
        let before = proxy.documentContextBeforeInput ?? ""
        let previous = shift
        switch type {
        case .none:
            if shiftIsAuto { shift = .off; shiftIsAuto = false }
        case .allCharacters:
            if shift != .locked, shiftIsAuto || shift == .off {
                shift = .locked
                shiftIsAuto = true
            }
        case .words:
            apply(want: before.isEmpty || (before.last?.isWhitespace ?? true))
        default:
            apply(want: Self.isSentenceStart(before))
        }
        if notify, shift != previous { onChange?() }
    }

    /// The field's autocapitalization, like the system keyboard: URL, web-search and email fields (and username /
    /// password / URL / email content types) never auto-capitalize, even when the trait is missing or arrives late
    /// (Safari's address bar reported nil, which used to mean "sentences" and gave "Abc").
    static func effectiveAutocapitalization(_ proxy: UITextDocumentProxy) -> UITextAutocapitalizationType {
        switch proxy.keyboardType ?? .default {
        case .URL, .webSearch, .emailAddress: return .none
        default: break
        }
        if let content = proxy.textContentType ?? nil,
            [.URL, .emailAddress, .username, .password, .newPassword, .oneTimeCode].contains(content)
        {
            return .none
        }
        if proxy.isSecureTextEntry ?? false { return .none }
        return proxy.autocapitalizationType ?? .sentences
    }

    private func apply(want: Bool) {
        if want {
            if shift == .off {
                shift = .once
                shiftIsAuto = true
            }
        } else if shift == .once, shiftIsAuto {
            shift = .off
            shiftIsAuto = false
        }
    }

    static func isSentenceStart(_ before: String) -> Bool {
        AutoCapitalization.shouldCapitalize(mode: .sentences, before: before, hasText: true)
    }

    // MARK: Return key

    var returnLabel: String? {
        switch proxy?.returnKeyType ?? .default {
        case .go: return "go"
        case .google, .yahoo, .search: return "search"
        case .send: return "send"
        case .done: return "done"
        case .next: return "next"
        case .join: return "join"
        case .route: return "route"
        case .continue: return "continue"
        case .emergencyCall: return "SOS"
        default: return nil
        }
    }

    /// Action return types (send, go, search, …) are drawn prominent, like the system keyboard.
    var returnProminent: Bool {
        switch proxy?.returnKeyType ?? .default {
        case .default, .next, .continue: return false
        default: return true
        }
    }

    var returnEnabled: Bool {
        guard let proxy, proxy.enablesReturnKeyAutomatically == true else { return true }
        return proxy.hasText
    }

    // MARK: Delete

    func deleteDown() {
        stopDelete()
        lastSpaceAt = 0
        deleteStartedAt = CACurrentMediaTime()
        deletingWords = false
        deleteTicks = 0
        if !revertCorrection(learnNow: false), !deleteSwipedWord() {
            deleteOne()
        }
        deleteTimer = Timer.scheduledTimer(withTimeInterval: Self.deleteRepeatDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginRepeat() }
        }
    }

    func deleteUp() {
        stopDelete()
        evaluateAutoCap()
    }

    func stopDelete() {
        deleteTimer?.invalidate()
        deleteTimer = nil
    }

    private func deleteOne() {
        swipedWord = nil
        if !(proxy?.selectedText ?? "").isEmpty {
            typedWord = ""
        } else if !typedWord.isEmpty {
            typedWord.removeLast()
        }
        // Always forwarded, even when the context looks empty: some hosts never show their text.
        hex.deleteBackward()
        onEdit?()
    }

    /// Right after a swipe, delete takes back its whole word and the space it added (Hex, Apple).
    private func deleteSwipedWord() -> Bool {
        guard let swiped = swipedWord, let proxy, (proxy.selectedText ?? "").isEmpty,
              proxy.documentContextBeforeInput?.hasSuffix(swiped.inserted) == true else { return false }
        swipedWord = nil
        hex.willDeleteWords()
        for _ in 0..<swiped.inserted.count { proxy.deleteBackward() }
        typedWord = ""
        onSwipeTakenBack?(swiped.word)
        onEdit?()
        return true
    }

    private func beginRepeat() {
        deleteOne()
        deleteTimer = Timer.scheduledTimer(withTimeInterval: Self.deleteRepeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.repeatTick() }
        }
    }

    /// Character repeat speeds up after ~0.9 s, then whole words go at a time (system behaviour).
    private func repeatTick() {
        deleteTicks += 1
        let held = CACurrentMediaTime() - deleteStartedAt
        if !deletingWords, held >= Self.deleteWordsAfter {
            deletingWords = true
            deleteTimer?.invalidate()
            deleteWordBackward()
            deleteTimer = Timer.scheduledTimer(withTimeInterval: Self.deleteWordInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.deleteWordBackward() }
            }
            return
        }
        if deleteTicks == 5 {
            deleteTimer?.invalidate()
            deleteTimer = Timer.scheduledTimer(withTimeInterval: Self.deleteFastInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.repeatTick() }
            }
        }
        deleteOne()
    }

    private func deleteWordBackward() {
        guard let proxy else { return }
        typedWord = ""
        swipedWord = nil
        hex.willDeleteWords()
        guard let before = proxy.documentContextBeforeInput, !before.isEmpty else {
            proxy.deleteBackward()
            onEdit?()
            return
        }
        var count = 0
        var sawWord = false
        for ch in before.reversed() {
            if ch.isWhitespace {
                if sawWord { break }
            } else {
                sawWord = true
            }
            count += 1
        }
        for _ in 0..<max(1, count) { proxy.deleteBackward() }
        onEdit?()
    }
}
