import QuartzCore
import UIKit

/// Free Flow's typing brain on Hex's engine (`HexTyping/`, MIT): spatial autocorrect from where each letter was
/// tapped, the likelier next letter claiming a touch on a key border, Adaptive touch's personal key centres,
/// Learn how I type (typos you make, corrections you turn down), your own words learned as they stand, and the
/// split-word join ("be cause" -> "because"). It follows what `FullKeyboardEngine` does at each step
/// (`typeSpace`, `correctWord`, `finishWord`, `deleteBackward`, `insert`, `revertCorrection`), without Hex's views,
/// retroactive repair or neural model. `KBTyping` keeps the keys' own behaviour (shift, layers, double-space
/// period, delete repeat) and calls in here; the harness drives the same class on a fake field.
@MainActor
final class KBHexTypist {
    /// A word finished with a space, kept so the next word can join it when that space was a slip.
    struct FinishedWord {
        var typed: String
        var text: String
        var before: String
        var taps: [CGPoint]?
        var space: CGPoint?
    }

    /// A word typed as it is that may be your own, until the next word shows it stood.
    struct StagedOwnWord: Equatable {
        var word: String
        var tail: String
        static let tailLength = 48
    }

    let autocorrect: AutocorrectEngine
    let target: KeyboardTextTarget
    private(set) var layout: KeyboardLayout?
    var field: KeyboardFieldKind = .text { didSet { if field != oldValue { syncAdaptiveField() } } }
    /// Settings: spatial letter odds and Adaptive touch need a word list.
    private(set) var letterOdds: TypingDecoderModel?
    /// Learn how I type; nil while off.
    var journal: TypingJournal? {
        didSet {
            guard journal !== oldValue else { return }
            syncLearning()
            refreshTapOffsets()
        }
    }
    /// Adaptive touch; nil while off.
    var adaptiveTouch: AdaptiveTouch? {
        didSet {
            guard adaptiveTouch !== oldValue else { return }
            adaptiveTouch?.onChange = { [weak self] in self?.syncDecoderKeys() }
            adaptiveTouch?.clock = { [weak self] in self?.clock() ?? CACurrentMediaTime() }
            adaptiveTouch?.forget()
            syncAdaptiveField()
            syncDecoderKeys()
        }
    }
    private(set) var adaptiveLearning: AdaptiveTouch?
    var tapOffsets: [Character: CGVector] = [:] {
        didSet { if tapOffsets != oldValue { syncDecoderKeys() } }
    }
    var clock: () -> TimeInterval = { CACurrentMediaTime() }
    /// How far past its own target a likelier letter may reach, in points (Hex: 5), and the odds per point.
    var letterReach: CGFloat = 5
    var letterOddsPerPoint = 0.8

    private(set) var tokenTaps: [CGPoint?] = []
    private(set) var finishedWord: FinishedWord?
    private var stagedOwnWord: StagedOwnWord?
    /// What followed the latest correction (a space or mark), which backspace takes back with it.
    private(set) var correctionEnding: String?
    private var continuationCache: (prefix: [UInt8], mass: [Double]?)?
    private var wordStartMass: [Double]??
    private var journalKeysRevision = -1

    init(target: KeyboardTextTarget, learnedWords: LearnedWordsStore = LearnedWordsStore()) {
        self.target = target
        autocorrect = AutocorrectEngine(learnedWords: learnedWords)
        autocorrect.setLanguage(.english)
        let words = TypingDecoderModel.bundled(KeyboardLanguage.english.rawValue)
        letterOdds = words
        autocorrect.contextModel = words
        autocorrect.decoder = words.map { TypingDecoder(model: $0) }
    }

    // MARK: Field and layout

    var learning: TypingJournal? {
        guard let journal, TypingJournal.allows(field: field, target: target) else { return nil }
        return journal
    }

    /// Autocorrect may change words here: a field typed in words that allows it, never a secure one.
    var correctsHere: Bool {
        autocorrect.isEnabled && field.takesWords && target.autocorrectionType != .no && target.isSecureTextEntry != true
    }

    func setLayout(_ layout: KeyboardLayout) {
        guard layout != self.layout else { return }
        self.layout = layout
        autocorrect.setKeys(.english, letters: layout.letters)
        refreshTapOffsets(force: true)
        syncDecoderKeys()
    }

    /// The keyboard appeared on a field, or moved to another: forget the last field's words.
    func beginField() {
        tokenTaps.removeAll()
        finishedWord = nil
        stagedOwnWord = nil
        correctionEnding = nil
        continuationCache = nil
        LearnedWordsStore.beginSession()
        autocorrect.forgetCorrection()
        adaptiveTouch?.beginSession()
        syncAdaptiveField()
        syncLearning()
        refreshTapOffsets()
    }

    /// Text Free Flow put in (a dictation, a paste-like insert): nothing before it is a typed word.
    func externalInsertion() {
        tokenTaps.removeAll()
        finishedWord = nil
        stagedOwnWord = nil
        correctionEnding = nil
        adaptiveTouch?.forget()
        autocorrect.forgetCorrection()
    }

    /// The host moved the cursor or changed the text on its own.
    func hostChanged() {
        autocorrect.hostDidChange(beforeInput: target.documentContextBeforeInput)
        if let ending = correctionEnding,
           autocorrect.revertibleCorrection(before: before.map { String($0.dropLast(ending.count)) }) == nil {
            correctionEnding = nil
        }
    }

    private var before: String? { target.documentContextBeforeInput }

    private func syncAdaptiveField() {
        adaptiveLearning = adaptiveTouch.flatMap { AdaptiveTouch.allows(field: field, target: target) ? $0 : nil }
    }

    private func syncLearning() {
        autocorrect.applyLearning(journal?.typingLearning(for: autocorrect.language) ?? TypingLearning())
    }

    private func refreshTapOffsets(force: Bool = false) {
        guard let layout else { return }
        let revision = journal?.keysRevision ?? -1
        guard force || revision != journalKeysRevision else { return }
        journalKeysRevision = revision
        tapOffsets = letterOdds == nil ? [:] : TypingDecoder.offsets(from: journal?.currentKeys ?? [:], layout: layout)
    }

    /// Hex's `syncDecoderKeys`: the letters the decoder reads taps against, Adaptive touch's personal centres once
    /// it has a profile in use (the stock keys beside them as the baseline), else the keys moved by tap offsets.
    func syncDecoderKeys() {
        guard let layout, let keys = TypingDecoder.Keys(layout: layout, offsets: tapOffsets) else { return }
        autocorrect.decoderGeometricKeys = tapOffsets.isEmpty ? keys : TypingDecoder.Keys(layout: layout)
        guard let adaptive = adaptiveTouch?.offsets(for: layout), !adaptive.isEmpty,
              let personal = TypingDecoder.Keys(layout: layout, offsets: adaptive) else {
            autocorrect.decoderKeys = keys
            autocorrect.decoderBaselineKeys = nil
            return
        }
        autocorrect.decoderKeys = personal
        autocorrect.decoderBaselineKeys = personal == keys ? nil : keys
    }

    // MARK: Touches (Hex `FullKeyboardEngine.key(at:)`)

    /// The letter a touch at `point` types: the key under it (`stock`), or a neighbouring letter within
    /// `letterReach` points that is enough likelier to come next in the word. Nil keeps `stock`.
    func letter(at point: CGPoint, stock: Character, capsLocked: Bool) -> Character? {
        guard let layout, let model = letterOdds, correctsHere, !capsLocked,
              let stockKey = layout.keys.first(where: { $0.character == String(stock) }) else { return nil }
        let near = layout.keys.filter {
            $0.character != nil && $0.kind != stockKey.kind && Self.distance(from: point, to: $0.hitFrame) < letterReach
        }
        guard !near.isEmpty, let continuations = continuationMass(model) else { return nil }
        var mass = [Double](repeating: 0, count: continuations.count)
        let keyed = Set(layout.keys.compactMap { key in key.character.flatMap { $0.count == 1 ? model.codes[Character($0)] : nil } })
        for (code, m) in continuations.enumerated() where m > 0 {
            mass[keyed.contains(UInt8(code)) ? code : Int(model.baseCodes[code])] += m
        }
        let total = mass.reduce(0, +)
        func odds(_ k: KeyboardKey) -> Double? {
            guard let c = k.character, c.count == 1, let code = model.codes[Character(c)] else { return nil }
            return log(mass[Int(code)] + total * 1e-4)
        }
        guard let own = odds(stockKey) else { return nil }
        var best: KeyboardKey?
        var bestScore = own
        for other in near {
            guard let theirs = odds(other) else { continue }
            let score = theirs - letterOddsPerPoint * Double(Self.distance(from: point, to: other.hitFrame))
            if score > bestScore {
                best = other
                bestScore = score
            }
        }
        return best?.character?.first
    }

    private func continuationMass(_ model: TypingDecoderModel) -> [Double]? {
        let before = self.before ?? ""
        let token = AutocorrectEngine.currentToken(in: before)
        if token == nil, let last = before.last, last.isLetter || last.isNumber || last == "'" { return nil }
        guard let prefix = model.encode((token ?? "").lowercased()) else { return nil }
        if prefix.isEmpty {
            if let cached = wordStartMass { return cached }
            let mass = model.continuations(after: [])
            wordStartMass = .some(mass)
            return mass
        }
        if let cache = continuationCache, cache.prefix == prefix { return cache.mass }
        let mass = model.continuations(after: prefix)
        continuationCache = (prefix, mass)
        return mass
    }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// A letter key went down at `point` and was read as `letter` (`claimed`: the letter odds moved it off the key
    /// under the finger, which teaches nothing).
    func recordTap(letter: Character, at point: CGPoint, claimed: Bool) {
        guard !claimed, let key = layout?.keys.first(where: { $0.character == String(letter) }) else { return }
        learning?.recordTap(on: key, at: point)
    }

    // MARK: Typing (Hex `commitCharacter` / `insert`)

    /// Types `text` (one key's character, an accent, a mark) at the cursor. `point`: where a letter's key was
    /// tapped (nil for one that came another way); `down`: where the finger went down, for Adaptive touch.
    func type(_ text: String, at point: CGPoint? = nil, down: CGPoint? = nil, slid: Bool = false) {
        commitPendingKeep()
        undoCorrectionInsideAddress(before: text)
        let isLetter = text.count == 1 && text.first?.isLetter == true
        if isLetter, let down {
            adaptiveLearning?.typed(text.lowercased(), down: down, slid: slid)
        }
        if !(text.count == 1 && (isLetter || text == "'")) {
            finishedWord = nil
        }
        correctionEnding = nil
        if isLetter {
            tokenTaps.append(point)
        } else {
            let taps = tokenTaps
            tokenTaps.removeAll()
            let before = self.before
            let token = AutocorrectEngine.currentToken(in: before)
            adaptiveLearning?.finish(token: token, before: before)
            ownWordEnded(token, taps: taps, before: before)
        }
        target.insertText(text)
    }

    /// Free Flow never corrects URLs, hosts or emails: a word the period corrected ("gihtub." -> "GitHub.") that a
    /// letter or digit then follows straight away ("gihtub.com") was part of an address, so it goes back as typed,
    /// teaching nothing.
    private func undoCorrectionInsideAddress(before text: String) {
        guard text.count == 1, let c = text.first, c.isLetter || c.isNumber,
              let (correction, ending) = revertible, ending == "." else { return }
        autocorrect.forgetCorrection()
        correctionEnding = nil
        for _ in 0..<(correction.corrected.count + ending.count) { target.deleteBackward() }
        target.insertText(correction.original + ending)
    }

    /// The taps of the word being typed when every letter came from a key, else nil.
    private var currentTokenTaps: [CGPoint]? {
        let taps = tokenTaps.compactMap { $0 }
        return taps.count == tokenTaps.count && !taps.isEmpty ? taps : nil
    }

    /// Space (Hex `typeSpace`, less its double-space period, which `KBTyping` keeps): your text replacement or the
    /// word's correction goes in with the space, else the space alone. `typedHere`: the word was typed on these keys
    /// (Free Flow never corrects dictated or pasted words). `point`: where the space bar was tapped.
    func space(at point: CGPoint?, typedHere: Bool) {
        commitPendingKeep()
        let before = self.before
        let token = AutocorrectEngine.currentToken(in: before)
        let taps = currentTokenTaps
        learning?.didFinish(word: token, language: autocorrect.language.rawValue)
        syncLearning()
        autocorrect.decoderTaps = taps
        if typedHere, applyTextReplacement(ending: " ") { return }
        if typedHere, finishWord(ending: " ") {
            rememberFinishedWord(typed: token, taps: taps, space: point)
            return
        }
        type(" ")
        if typedHere, let token { rememberFinishedWord(typed: token, taps: taps, space: point) }
    }

    /// A closing mark (, . ! ? ; : ) " /) right after a word corrects it as space does (Hex `correctWord`), then
    /// goes in. Returns false, typing nothing, when there is nothing to fix.
    func correctWord(endingWith text: String, typedHere: Bool) -> Bool {
        commitPendingKeep()
        guard typedHere, text.count == 1, let mark = text.first else { return false }
        let beforeSlash = mark == "/"
        guard beforeSlash || SmartPunctuation.wordEnders.contains(mark) else { return false }
        if !beforeSlash, applyTextReplacement(ending: text) { return true }
        let before = self.before
        guard let last = before?.last, last.isLetter || last == "'", let token = AutocorrectEngine.currentToken(in: before) else {
            return false
        }
        if mark == ".", AutocorrectEngine.abbreviations.contains(token.lowercased()) { return false }
        learning?.didFinish(word: token, language: autocorrect.language.rawValue)
        syncLearning()
        autocorrect.decoderTaps = currentTokenTaps
        guard finishWord(ending: text, sureOnly: beforeSlash) else { return false }
        finishedWord = nil
        return true
    }

    /// Return: a text replacement and the word's correction go in first, then the new line on its own.
    func returnKey(typedHere: Bool) {
        commitPendingKeep()
        learning?.didFinish(word: AutocorrectEngine.currentToken(in: before), language: autocorrect.language.rawValue)
        syncLearning()
        if typedHere, !applyTextReplacement(ending: "") {
            autocorrect.decoderTaps = currentTokenTaps
            _ = finishWord(ending: "")
        }
        type("\n")
    }

    private func applyTextReplacement(ending: String) -> Bool {
        let before = self.before
        guard field.takesWords, target.autocorrectionType != .no, target.isSecureTextEntry != true,
              let replaced = autocorrect.textReplacement(before: before) else { return false }
        adaptiveLearning?.finish(token: replaced.typed, corrected: replaced.replacement, before: before)
        let prefix = before.map { String($0.dropLast(replaced.typed.count)) }
        ownWordEnded(nil, before: prefix)
        for _ in 0..<replaced.typed.count { target.deleteBackward() }
        target.insertText(replaced.replacement + ending)
        tokenTaps.removeAll()
        finishedWord = nil
        correctionEnding = nil
        return true
    }

    /// Hex `finishWord`, without retroactive repair: the split-word join, else the word's own correction.
    private func finishWord(ending: String, sureOnly: Bool = false) -> Bool {
        let before = self.before ?? ""
        guard let token = AutocorrectEngine.currentToken(in: before), target.isSecureTextEntry != true else { return false }
        if field.takesWords, target.autocorrectionType != .no,
           let undone = autocorrect.consumeDismantledRetype(beforeInput: before) {
            for change in undone {
                learning?.record(.undone, typed: change.to, final: change.from, language: change.language?.rawValue)
            }
            return false
        }
        if !sureOnly, let finished = finishedWord, before == finished.before + token,
           let taps = finished.taps, let space = finished.space, field.takesWords, target.autocorrectionType != .no,
           let merged = autocorrect.merge(
               first: finished.typed, firstTaps: taps, space: space, second: token,
               before: String(finished.before.dropLast())
           ) {
            adaptiveTouch?.forget()
            stagedOwnWord = nil
            let original = finished.text + " " + token
            for _ in 0..<original.count { target.deleteBackward() }
            target.insertText(merged + ending)
            tokenTaps.removeAll()
            learning?.record(.autocorrected, typed: token, final: merged, language: autocorrect.language.rawValue)
            recordCorrection(original: original, corrected: merged, ending: ending,
                             changes: [.init(from: token, to: merged, language: autocorrect.language)])
            return true
        }
        let fix = sureOnly
            ? autocorrect.replacementBeforeSlash(beforeInput: before, field: field, autocorrectionType: target.autocorrectionType)
            : autocorrect.replacementOnSpace(beforeInput: before, field: field, autocorrectionType: target.autocorrectionType)
        // Free Flow's never-correct list keeps ALL CAPS words as typed (Hex fixes 3+ letter ones: TEH -> THE).
        guard let fix, !Self.isAllCaps(fix.original),
              !vetoesNameCapital(typed: fix.original, replacement: fix.replacement) else { return false }
        let fixLanguage = autocorrect.lastFixLanguage
        adaptiveLearning?.finish(token: token, corrected: fix.replacement, previousRevised: false, before: before)
        let prefix = String(before.dropLast(fix.original.count))
        ownWordEnded(nil, before: prefix)
        for _ in 0..<fix.original.count { target.deleteBackward() }
        target.insertText(fix.replacement + ending)
        tokenTaps.removeAll()
        learning?.record(.autocorrected, typed: fix.original, final: fix.replacement, language: fixLanguage?.rawValue)
        recordCorrection(original: fix.original, corrected: fix.replacement, ending: ending,
                         changes: [.init(from: fix.original, to: fix.replacement, language: fixLanguage)])
        return true
    }

    /// Free Flow precision gate (not in Hex): a lowercase word only capitalised as a name ("tuens" -> "Tuens",
    /// "amy" typed for "any" stays as typed rather than becoming an obscure name) is kept as typed unless it is a
    /// well-known proper noun (`en.names`, capitalised in at least `nameCapitalShare`% of uses) or one of yours
    /// (contacts, text replacements, the Free Flow Dictionary). Measured on the muesli corpus: removes the
    /// capitalised-typo wrong fixes without touching "mary" -> "Mary" or "monday" -> "Monday". 90, not 97, so
    /// "english" and "google" (94) still get their capital; the pronoun "i" (not in `en.names`) always does.
    static let nameCapitalShare = 90

    /// Two or more letters, all capitals (API, TEH, NYC).
    static func isAllCaps(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    private func vetoesNameCapital(typed: String, replacement: String) -> Bool {
        guard replacement != typed, typed == typed.lowercased(), let first = typed.first,
              replacement == first.uppercased() + typed.dropFirst() else { return false }
        let lower = typed.lowercased()
        if lower == "i" { return false }
        if autocorrect.vocabularyTerm(for: typed) != nil || autocorrect.lexiconTerms.contains(where: { $0.lowercased() == lower }) {
            return false
        }
        let share = HexWordList.bundled("en", "names")?.value(of: lower) ?? 0
        return share < Self.nameCapitalShare
    }

    private func recordCorrection(original: String, corrected: String, ending: String, changes: [AutocorrectEngine.AppliedCorrection.Change]) {
        let before = (self.before ?? "").dropLast(ending.count)
        let text = String(before)
        let anchor = text.range(of: corrected, options: .backwards).map { String(text[..<$0.upperBound]) } ?? text
        autocorrect.recordAppliedCorrection(original: original, corrected: corrected, anchor: anchor, changes: changes)
        correctionEnding = ending
        finishedWord = nil
    }

    private func rememberFinishedWord(typed: String?, taps: [CGPoint]?, space: CGPoint?) {
        guard let typed, let before = self.before, before.last == " ",
              let word = AutocorrectEngine.currentToken(in: String(before.dropLast())) else {
            finishedWord = nil
            return
        }
        finishedWord = FinishedWord(typed: typed, text: word, before: before, taps: taps, space: space)
    }

    // MARK: Your own words (Hex `FullKeyboardEngine+OwnWords`)

    private func ownWordEnded(_ token: String?, taps: [CGPoint?] = [], before: String?) {
        let staged = stagedOwnWord
        stagedOwnWord = nil
        guard learning != nil, target.isSecureTextEntry != true, let before else { return }
        if let staged, Self.follows(staged, in: before, ending: token) {
            autocorrect.noteStood(staged.word)
        }
        if let token, before.hasSuffix(token), autocorrect.isOwnWordCandidate(token),
           AutocorrectEngine.tapsFit(token, taps: taps, keys: autocorrect.decoderKeys) {
            stagedOwnWord = StagedOwnWord(word: token, tail: String(before.suffix(StagedOwnWord.tailLength)))
        }
    }

    static func follows(_ staged: StagedOwnWord, in before: String, ending token: String?) -> Bool {
        var rest = Substring(before)
        if let token, rest.hasSuffix(token) { rest = rest.dropLast(token.count) }
        var separators = 0
        var spaced = false
        while let last = rest.last, !last.isLetter, last != "'" {
            rest = rest.dropLast()
            separators += 1
            spaced = spaced || last.isWhitespace
        }
        return spaced && separators <= 3 && rest.hasSuffix(staged.tail)
    }

    // MARK: Delete and revert

    /// Backspace, one character (Hex `deleteBackward`).
    func deleteBackward() {
        let before = self.before
        finishedWord = nil
        correctionEnding = nil
        learning?.willErase(word: AutocorrectEngine.currentToken(in: before))
        if autocorrect.revertibleCorrection(before: before.map { String($0.dropLast()) }) == nil {
            adaptiveLearning?.willDelete(before: before)
        }
        if let last = before?.last, last.isLetter || last == "'", !tokenTaps.isEmpty {
            tokenTaps.removeLast()
        } else {
            tokenTaps.removeAll()
        }
        target.deleteBackward()
        autocorrect.noteDeleteAcrossCorrection(beforeDelete: before, afterDelete: self.before)
    }

    /// Delete repeat's whole words: nothing typed is pending after it.
    func willDeleteWords() {
        tokenTaps.removeAll()
        finishedWord = nil
        correctionEnding = nil
        adaptiveTouch?.forget()
        learning?.willErase(word: AutocorrectEngine.currentToken(in: before))
    }

    /// The latest autocorrection, when the cursor is right after it (or after it and the space or mark it got).
    var revertible: (correction: AutocorrectEngine.AppliedCorrection, ending: String)? {
        let before = self.before
        if let ending = correctionEnding, !ending.isEmpty,
           before?.hasSuffix(ending) == true,
           let c = autocorrect.revertibleCorrection(before: before.map { String($0.dropLast(ending.count)) }) {
            return (c, ending)
        }
        if let c = autocorrect.revertibleCorrection(before: before) { return (c, "") }
        return nil
    }

    /// Puts back what you typed in place of the latest autocorrection (Free Flow: the first backspace right after
    /// it, or the quoted word on the bar), with the space or mark that followed. The word is kept from then on.
    @discardableResult
    func revertCorrection(learnNow: Bool = true) -> Bool {
        guard let (correction, ending) = revertible else { return false }
        pendingKeep = nil
        autocorrect.forgetCorrection()
        correctionEnding = nil
        tokenTaps.removeAll()
        finishedWord = nil
        adaptiveLearning?.undone(original: correction.original)
        for _ in 0..<(correction.corrected.count + ending.count) { target.deleteBackward() }
        target.insertText(correction.original + ending)
        // Free Flow: a correction you take back is never made again (Hex leaves it to repeated keeps). A tap on the
        // revert pill keeps the word at once; a backspace keeps it only once you type on with the word still there,
        // so holding delete to clear text (or reverting, then retyping the word) never teaches a typo.
        if learnNow {
            keep(correction.changes)
        } else {
            pendingKeep = (correction.changes, correction.original + ending)
        }
        return true
    }

    /// The corrections a backspace revert took back, and the text that must still stand before the cursor to keep
    /// them.
    private var pendingKeep: (changes: [AutocorrectEngine.AppliedCorrection.Change], text: String)?

    /// Hex's revert bookkeeping (suppress, journal "undone"), plus Free Flow's learned word.
    private func keep(_ changes: [AutocorrectEngine.AppliedCorrection.Change]) {
        guard !changes.isEmpty else { return }
        for change in changes {
            autocorrect.suppressAndKeep(change.from)
            learning?.record(.undone, typed: change.to, final: change.from, language: change.language?.rawValue)
            autocorrect.learnedWords.learn(change.from)
        }
        autocorrect.learnedWordsChanged()
    }

    /// The next key after a backspace revert: the reverted word still stands, so it was meant.
    private func commitPendingKeep() {
        guard let keep = pendingKeep else { return }
        pendingKeep = nil
        let word = keep.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let before, !word.isEmpty, before.hasSuffix(keep.text) || before.hasSuffix(word) else { return }
        self.keep(keep.changes)
    }

    // MARK: Swipes

    /// A swiped word goes in (`inserted`: a space first when one was needed): it ends the word typed before it,
    /// which is not corrected, and the taps so far teach nothing.
    func insertSwiped(_ inserted: String) {
        let before = self.before
        let space = inserted.first == " "
        let token = space ? AutocorrectEngine.currentToken(in: before) : nil
        if space { learning?.didFinish(word: token, language: autocorrect.language.rawValue) }
        let taps = tokenTaps
        tokenTaps.removeAll()
        adaptiveTouch?.forget()
        ownWordEnded(token, taps: taps, before: before)
        finishedWord = nil
        correctionEnding = nil
        target.insertText(inserted)
    }

    // MARK: Suggestions

    /// The bar's suggestions for the text before the cursor (Hex's three slots and kinds).
    func suggestions(capitalizesNext: Bool) -> [KeyboardSuggestion] {
        autocorrect.decoderTaps = currentTokenTaps
        let all = autocorrect.suggestions(
            beforeInput: before, field: field, autocorrectionType: target.autocorrectionType,
            predictionModel: letterOdds, capitalizesNext: capitalizesNext)
        // The bar promises only what space will do: a fix Free Flow vetoes (ALL CAPS, an obscure name's capital)
        // stays offered, not highlighted.
        guard let token = AutocorrectEngine.currentToken(in: before) else { return all }
        return all.map { s in
            guard s.willAutoReplace, Self.isAllCaps(token) || vetoesNameCapital(typed: token, replacement: s.replacement) else { return s }
            return KeyboardSuggestion(displayText: s.displayText, replacement: s.replacement, kind: .primary(autoReplace: false))
        }
    }

    /// The typed word kept from the bar ("teh" in quotes): never corrected again this session; Learn how I type
    /// hears that you turned the fix down.
    func keep(_ token: String, overFix fix: String?) {
        if let journal = learning {
            journal.didFinish(word: token, language: autocorrect.language.rawValue)
            if let fix { journal.record(.keptTyped, typed: fix, final: token, language: autocorrect.language.rawValue) }
        }
        adaptiveLearning?.picked(token: token, replacement: token, overCorrection: fix != nil, before: before)
        autocorrect.suppressAndKeep(token)
        tokenTaps.removeAll()
        finishedWord = nil
    }

    /// A suggestion picked in place of the word being typed (`token`).
    func picked(_ replacement: String, for token: String) {
        if let journal = learning {
            if !token.isEmpty, token != replacement {
                journal.record(.picked, typed: token, final: replacement, language: autocorrect.language.rawValue)
            } else {
                journal.didFinish(word: token, language: autocorrect.language.rawValue)
            }
        }
        if !token.isEmpty {
            adaptiveLearning?.picked(token: token, replacement: replacement, overCorrection: false, before: before)
        }
        tokenTaps.removeAll()
        finishedWord = nil
        correctionEnding = nil
    }
}
