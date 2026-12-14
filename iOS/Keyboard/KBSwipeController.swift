import QuartzCore
import UIKit

/// Swipe typing on Free Flow's keys: Hex's `SwipeTyping` and `SwipeDecoder` (HexTyping/Swipe, MIT) read the
/// stroke; this is the host they ask, doing what Hex's `FullKeyboardEngine+SwipeTyping` does with the result
/// (the first reading goes in after a space when one is needed, cased for the sentence; the others wait on the
/// bar; delete right after takes the word back whole and the next swipe there prefers another reading).
/// The trail is drawn in Free Flow's own colours.
@MainActor
final class KBSwipeController: SwipeTypingHost {
    private let typing: KBTyping
    private var swipe: SwipeTyping?
    /// Settings: Swipe typing (on until turned off).
    var isEnabled = true
    /// Whether the keys show the letters page right now.
    var lettersShown: () -> Bool = { true }
    /// The bar shows what the swipe reads as so far, then its other readings.
    var onSuggestionsChanged: (() -> Void)?

    private(set) var touches: [Int: SwipeHostTouch] = [:]
    private(set) var isSwiping = false
    private(set) var preview: String?
    /// The other readings of the word a swipe just typed, best first, cased as it was typed.
    private(set) var alternatives: [String] = []
    /// Words taken back right after a swipe typed them, at one place in the text (Hex `SwipeRetries`).
    private var retries: (place: String, words: [String])?

    init(typing: KBTyping) {
        self.typing = typing
        // SwipeTyping holds its host unowned; this controller lives as long as the keyboard.
        if let model = typing.hex.letterOdds { swipe = SwipeTyping(engine: self, model: model) }
        typing.onSwipeTakenBack = { [weak self] word in self?.tookBack(word) }
    }

    /// The trail view to add above the keys (Hex draws it there too).
    var trailView: SwipeTrailView? { swipe?.trail }

    // MARK: Touches (from KBKeyboardView)

    func touchWillBegin() { swipe?.touchWillBegin() }

    func began(id: Int, at point: CGPoint, letter: String) {
        guard let swipe, let key = layout.keys.first(where: { $0.character == letter }) else { return }
        touches[id] = SwipeHostTouch(committed: false, key: key)
        swipe.began(id: id, at: point)
    }

    func moved(id: Int, to point: CGPoint) -> Bool {
        swipe?.moved(id: id, to: point) ?? false
    }

    func ended(id: Int, at point: CGPoint?) {
        defer { touches[id] = nil }
        guard let swipe else { return }
        guard swipe.owns(id) else {
            swipe.forget(id)
            return
        }
        if let point { swipe.ended(id: id, at: point) } else { swipe.cancelled(id: id) }
    }

    func cancelAll() {
        touches.removeAll()
        swipe?.cancelAll()
    }

    /// Anything other than a swipe changed the text: its readings leave the bar.
    func forgetSwipedWord() {
        guard !alternatives.isEmpty else { return }
        alternatives = []
    }

    // MARK: SwipeTypingHost

    var layout: KeyboardLayout { typing.hex.layout ?? Self.fallbackLayout }
    var autocorrect: AutocorrectEngine { typing.hex.autocorrect }
    var allowsSwipes: Bool { isEnabled && lettersShown() && typing.hex.field.takesWords && typing.hex.layout != nil }
    var isMidTappedWord: Bool {
        guard typing.swipedWord == nil else { return false }
        if !typing.hex.tokenTaps.isEmpty { return true }
        guard let last = before?.last else { return false }
        return last.isLetter || last == "'"
    }
    var activeAccentMenu: Int? { nil }
    var swipeKeys: TypingDecoder.Keys {
        TypingDecoder.Keys(layout: layout) ?? TypingDecoder.Keys(centres: [:], pitch: .zero, bottomRowY: 0)
    }
    var swipeLeftContext: String {
        let before = self.before ?? ""
        return SwipeTyping.needsSpace(before: before) ? before + " " : before
    }
    var swipePreviousWord: String? { AutocorrectEngine.previousWord(swipeLeftContext, token: "") }
    var swipeStartsSentence: Bool {
        AutoCapitalization.shouldCapitalize(mode: .sentences, before: swipeLeftContext, hasText: true)
    }
    var swipeCapsLock: Bool { typing.shift == .locked }
    var isUppercase: Bool { typing.uppercase }
    var typingLog: AnyObject? { nil }
    func swipeNeuralSnapshot(leftContext: String) -> TypingLMSnapshot? { nil }

    func swipeReadsAsName(_ word: String) -> Bool {
        guard autocorrect.hasDictionary, word == word.lowercased(), word.count >= 2, let first = word.first else { return false }
        return autocorrect.checker.isWordValid(first.uppercased() + word.dropFirst()) && !autocorrect.checker.isWordValid(word)
    }

    func beginSwipe(touchID id: Int) {
        touches[id] = nil
        isSwiping = true
        preview = nil
        alternatives = []
        onSuggestionsChanged?()
    }

    func showSwipePreview(_ words: [String]) {
        guard isSwiping else { return }
        let next = reordered(readings(words)).first.map { cased($0, capital: capital) }
        guard next != preview else { return }
        preview = next
        onSuggestionsChanged?()
    }

    /// A tap that slid, or a thumb that rolled onto the space bar: types as the tap it was.
    func commitRescuedSwipeTap(id: Int, at point: CGPoint) {
        guard let key = layout.hitTest(point) else { return }
        switch key.kind {
        case .character(let c):
            typing.insertCharacter(c, tap: KBTap(point: point, down: point))
        case .space:
            typing.space(at: point)
        default:
            break
        }
    }

    func endSwipe(
        typing words: [String], points: Int, decodeTime: TimeInterval?, topScore: Double?, margin: Double?,
        scoredCandidates: [SwipeDecoder.Candidate], leftContext: String?, neuralDiagnostic: SwipeNeuralBlend.Diagnostic?
    ) {
        guard isSwiping else { return }
        isSwiping = false
        preview = nil
        let ordered = typingReordered(readings(words))
        guard let first = ordered.first else {
            onSuggestionsChanged?()
            return
        }
        let before = self.before
        let space = SwipeTyping.needsSpace(before: before)
        let capital = self.capital
        let word = cased(first, capital: capital)
        let inserted = (space ? " " : "") + word
        // The word ends any typed word before it as a space would (no correction: a swipe reads, it doesn't fix).
        typing.insertSwiped(inserted, word: word)
        alternatives = Array(ordered.dropFirst().prefix(3).map { cased($0, capital: capital) })
        onSuggestionsChanged?()
    }

    /// A reading picked from the bar takes the swiped word's place.
    func replaceSwipedWord(with reading: String) {
        guard let swiped = typing.swipedWord else { return }
        let prefix = String(swiped.inserted.dropLast(swiped.word.count))
        typing.replaceSwiped(with: prefix + reading, word: reading)
        alternatives = []
        onSuggestionsChanged?()
    }

    // MARK: Readings (Hex `FullKeyboardEngine+SwipeTyping`)

    private var before: String? { typing.hex.target.documentContextBeforeInput }

    private func readings(_ words: [String]) -> [String] {
        let previous = swipePreviousWord
        var seen = Set<String>()
        return words.filter { autocorrect.mayOffer($0, after: previous) && seen.insert($0.lowercased()).inserted }
    }

    /// Shift (one-shot, held, caps lock or automatic), or the automatic capital the swipe's space brings.
    private var capital: Bool {
        if typing.uppercase { return true }
        guard typing.autoCapitalize, SwipeTyping.needsSpace(before: before) else { return false }
        let mode = AutoCapitalization.Mode(typing.hex.target.autocapitalizationType)
        return AutoCapitalization.shouldCapitalize(mode: mode, before: (before ?? "") + " ", hasText: true)
    }

    private func cased(_ word: String, capital: Bool) -> String {
        if typing.shift == .locked { return word.uppercased() }
        guard let first = word.first else { return word }
        if capital { return first.uppercased() + word.dropFirst() }
        if !typing.autoCapitalize { return autocorrect.isOwnSpelling(word) ? word : word.lowercased() }
        if let spelled = autocorrect.modelSpelling(of: word) { return spelled }
        if swipeReadsAsName(word) { return first.uppercased() + word.dropFirst() }
        return autocorrect.withoutStrayCapital(word, typed: "")
    }

    private static func place(of before: String?) -> String {
        var text = before ?? ""
        while text.last == " " { text.removeLast() }
        return text
    }

    private func reordered(_ readings: [String]) -> [String] {
        guard let retries, retries.place == Self.place(of: before) else { return readings }
        return readings.filter { !retries.words.contains($0.lowercased()) } + readings.filter { retries.words.contains($0.lowercased()) }
    }

    private func typingReordered(_ readings: [String]) -> [String] {
        if let retries, retries.place != Self.place(of: before) { self.retries = nil }
        return reordered(readings)
    }

    private func tookBack(_ word: String) {
        let place = Self.place(of: before)
        if retries?.place != place { retries = (place, []) }
        retries?.words.append(word.lowercased())
        alternatives = []
    }

    // MARK: Before a layout exists

    private static let fallbackLayout = KeyboardLayout(
        freeFlow: [], width: 402, inset: 0, side: 6, gap: 5, rowGap: 11, keyHeight: 43, landscape: false, field: .text)
}
