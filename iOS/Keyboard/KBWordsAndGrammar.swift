import UIKit

// MARK: - Spell checker

/// The keyboard's one `UITextChecker`, used by the grammar checker (the typing engine has its own word model).
@MainActor
enum KBSharedTextChecker {
    static let checker = UITextChecker()
}

// MARK: - Next-word predictions

/// Your own next words: what this user typed after a word (learned on this iPhone, in the keyboard's own
/// defaults, never shared), offered before the engine's predictions once typed twice. Learning only runs in fields
/// that allow suggestions, never in secure ones.
@MainActor
final class KBNextWords {
    static let defaultsKey = "ff.keyboard.bigrams"
    static let maxPrevious = 1500
    static let maxFollowers = 6

    /// previous word (lowercased) -> [next word: count]
    private var learned: [String: [String: Int]] = [:]
    private var order: [String] = []
    private var dirty = false
    private var saveTimer: Timer?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
            let stored = try? JSONDecoder().decode(Stored.self, from: data)
        {
            learned = stored.learned
            order = stored.order
        }
    }

    private struct Stored: Codable {
        var learned: [String: [String: Int]]
        var order: [String]
    }

    /// The user typed `next` after `previous`.
    func learn(previous: String, next: String) {
        let p = Self.norm(previous), n = next.lowercased() == "i" ? "I" : next
        guard !p.isEmpty, !n.isEmpty, n.count <= 24 else { return }
        var followers = learned[p] ?? [:]
        followers[n, default: 0] += 1
        if followers.count > Self.maxFollowers {
            // Drop the least used.
            if let weakest = followers.min(by: { $0.value < $1.value })?.key, weakest != n { followers[weakest] = nil }
        }
        learned[p] = followers
        order.removeAll { $0 == p }
        order.append(p)
        if order.count > Self.maxPrevious {
            for old in order.prefix(order.count - Self.maxPrevious) { learned[old] = nil }
            order.removeFirst(order.count - Self.maxPrevious)
        }
        scheduleSave()
    }

    func forget() {
        learned = [:]
        order = []
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    private func scheduleSave() {
        dirty = true
        guard saveTimer == nil else { return }
        saveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.save() }
        }
    }

    func save() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard dirty else { return }
        dirty = false
        if let data = try? JSONEncoder().encode(Stored(learned: learned, order: order)) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Words typed at least twice after `previous`, most used first (at most three).
    func learned(after previous: String) -> [String] {
        let p = Self.norm(previous)
        guard !p.isEmpty, let mine = learned[p] else { return [] }
        return Array(mine.filter { $0.value >= 2 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key).prefix(3))
    }

    static func norm(_ w: String) -> String {
        w.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    }
}

// MARK: - Grammar

/// Grammar fixes offered in the bar after a word is finished: the iOS 27 `UITextChecker` grammar checker when it
/// returns anything, and a small built-in rule set (a/an, their/there, your/you're, its/it's, "should of",
/// "better then") that always runs, so the common fixes work on every device.
@MainActor
final class KBGrammar {
    struct Fix: Equatable {
        /// Text that must end the document before the cursor (the wrong phrase plus the space after it).
        var wrong: String
        /// What replaces it (keeps the same trailing space).
        var right: String
        /// Bar label.
        var label: String
    }

    private var checker: UITextChecker { KBSharedTextChecker.checker }
    private var systemResults: [String: [Fix]] = [:]
    private var inFlight = Set<String>()
    var onSystemResult: (() -> Void)?

    /// The fix for the phrase that ends right before the cursor (the text ends with a word and one space).
    func fix(before: String) -> Fix? {
        guard before.hasSuffix(" "), !before.hasSuffix("  ") else { return nil }
        let sentence = Self.currentSentence(before)
        if let sys = systemResults[sentence]?.first(where: { before.hasSuffix($0.wrong) }) { return sys }
        requestSystemCheck(sentence)
        return Self.ruleFix(before)
    }

    private func requestSystemCheck(_ sentence: String) {
        guard #available(iOS 27.0, *) else { return }
        let words = sentence.split(separator: " ")
        guard words.count >= 2, sentence.count <= 400, !inFlight.contains(sentence), systemResults[sentence] == nil else {
            return
        }
        inFlight.insert(sentence)
        let ns = sentence as NSString
        checker.requestGrammarChecking(of: sentence, range: NSRange(location: 0, length: ns.length), waitForAllResults: false) {
            @Sendable [weak self] results in
            let fixes = Self.fixes(from: results, in: sentence)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inFlight.remove(sentence)
                    if self.systemResults.count > 64 { self.systemResults.removeAll() }
                    self.systemResults[sentence] = fixes
                    if !fixes.isEmpty { self.onSystemResult?() }
                }
            }
        }
    }

    /// Only fixes whose range reaches the end of the sentence can be applied from the cursor (we only edit text
    /// right before it).
    nonisolated private static func fixes(from results: [NSTextCheckingResult], in sentence: String) -> [Fix] {
        let ns = sentence as NSString
        var out: [Fix] = []
        for r in results {
            var ranges: [(NSRange, String)] = []
            if r.resultType == .correction, let rep = r.replacementString { ranges.append((r.range, rep)) }
            for detail in r.grammarDetails ?? [] {
                guard let value = detail["NSGrammarRange"] as? NSValue,
                    let corrections = detail["NSGrammarCorrections"] as? [String], let first = corrections.first
                else { continue }
                var range = value.rangeValue
                range.location += r.range.location
                ranges.append((range, first))
            }
            for (range, rep) in ranges where NSMaxRange(range) <= ns.length {
                // The flagged phrase must be the tail of the sentence (allowing the trailing space).
                let tail = ns.substring(from: NSMaxRange(range)).trimmingCharacters(in: .whitespaces)
                guard tail.isEmpty else { continue }
                let wrong = ns.substring(with: range)
                guard !wrong.isEmpty, wrong != rep else { continue }
                out.append(Fix(wrong: wrong + " ", right: rep + " ", label: rep))
            }
        }
        return out
    }

    /// The text of the sentence the cursor is in (after the last . ! ? or newline), with its trailing space.
    static func currentSentence(_ before: String) -> String {
        var idx = before.endIndex
        while idx > before.startIndex {
            let p = before.index(before: idx)
            let c = before[p]
            if c == "." || c == "!" || c == "?" || c.isNewline { break }
            idx = p
        }
        return String(before[idx...]).trimmingCharacters(in: .init(charactersIn: " ")) + " "
    }

    // MARK: Built-in rules

    private static let anExceptions: Set<String> = [
        "hour", "hours", "hourly", "honest", "honestly", "honor", "honour", "honors", "honours", "heir", "heirs",
        "herb", "herbs",
    ]
    private static let aExceptions: Set<String> = [
        "one", "once", "university", "unicorn", "user", "users", "unique", "usual", "useful", "uniform", "unit",
        "united", "union", "utility", "euro", "european", "eulogy", "ewe", "use", "used", "usb", "ufo", "uk", "us",
        "unanimous", "uranium", "urinal", "usage", "utensil", "utopia", "eucalyptus", "unicycle", "universal",
    ]
    private static let thereVerbs: Set<String> = ["is", "are", "was", "were", "isn't", "aren't", "wasn't", "weren't"]
    private static let youreNext: Set<String> = [
        "welcome", "going", "coming", "doing", "being", "right", "wrong", "not", "so", "very", "too", "a", "an", "the",
        "my", "amazing", "awesome", "the", "kidding", "joking", "sure", "late", "early", "here", "there",
    ]
    private static let itsNext: Set<String> = [
        "a", "an", "the", "been", "not", "going", "time", "ok", "okay", "my", "your", "so", "very", "really", "just",
        "fine", "all", "about", "getting", "raining", "snowing", "late", "early", "too", "only", "always", "never",
    ]
    private static let modalsOf: Set<String> = ["should", "could", "would", "must", "might"]
    private static let comparatives: Set<String> = ["more", "less", "better", "worse", "rather", "other", "bigger", "smaller", "faster", "older", "younger"]

    /// Deterministic fixes on the last two words before the cursor ("a apple " -> "an apple ").
    static func ruleFix(_ before: String) -> Fix? {
        let trimmed = before.dropLast()
        let words = trimmed.split(whereSeparator: { $0 == " " || $0.isNewline }).suffix(2).map(String.init)
        guard words.count == 2 else { return nil }
        let (w1raw, w2raw) = (words[0], words[1])
        let w1 = w1raw.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let w2 = w2raw.lowercased().trimmingCharacters(in: .punctuationCharacters)
        // The last word must be plain letters (no trailing punctuation: the fix keeps the text after it intact).
        guard !w2.isEmpty, w2raw.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "\u{2019}" }) else { return nil }
        let phrase = w1raw + " " + w2raw + " "
        guard before.hasSuffix(phrase) else { return nil }
        func make(_ newFirst: String, _ newSecond: String? = nil) -> Fix {
            let first = matchCase(newFirst, to: w1raw)
            let right = first + " " + (newSecond ?? w2raw) + " "
            return Fix(wrong: phrase, right: right, label: first + " " + (newSecond ?? w2raw))
        }
        // An all-caps second word is an abbreviation ("a URL", "an FAQ"): leave it.
        let secondIsAcronym = w2raw.count > 1 && w2raw.allSatisfy { $0.isUppercase }
        if w1 == "a", !secondIsAcronym, startsWithVowelSound(w2) { return make("an") }
        if w1 == "an", !secondIsAcronym, !startsWithVowelSound(w2), w2.first?.isLetter == true { return make("a") }
        if (w1 == "their" || w1 == "thier"), thereVerbs.contains(w2) { return make("there") }
        if w1 == "your", youreNext.contains(w2) { return make("you're") }
        if w1 == "its", itsNext.contains(w2) { return make("it's") }
        if modalsOf.contains(w1), w2 == "of" { return make(w1raw, "have") }
        if comparatives.contains(w1), w2 == "then" { return make(w1raw, matchCase("than", to: w2raw)) }
        if w1 == "could", w2 == "care" { return nil }
        return nil
    }

    static func startsWithVowelSound(_ word: String) -> Bool {
        let w = word.lowercased()
        guard let f = w.first, f.isLetter else { return false }
        if anExceptions.contains(w) || w.hasPrefix("hour") || w.hasPrefix("honest") || w.hasPrefix("honor") { return true }
        if aExceptions.contains(w) || w.hasPrefix("uni") || w.hasPrefix("eu") || w.hasPrefix("use") || w.hasPrefix("one") {
            return false
        }
        return "aeiou".contains(f)
    }

    private static func matchCase(_ word: String, to original: String) -> String {
        guard original.first?.isUppercase == true else { return word }
        if original.count > 1, original.allSatisfy({ !$0.isLowercase }) { return word.uppercased() }
        return word.prefix(1).uppercased() + word.dropFirst()
    }
}
