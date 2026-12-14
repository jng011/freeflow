import Foundation

/// Sound-alike pass for the personal dictionary: Parakeet writes names it doesn't know the way they sound
/// ("Jon Smyth" for "John Smith"). After the exact replacements, a run of words whose phonetic key equals an
/// entry's key, and whose spelling is close, becomes the entry's spelling. Deterministic, no model; runs on every
/// path (keyboard model, app, before and after AI cleanup) through `FFDictionaryStore.applyReplacements`.
///
/// Guards against touching ordinary words: the keys must be equal (not just similar), the letter edit distance
/// must be small (`maxRatio`), single-word entries need 4+ letters and the same first letter, and a run never
/// crosses punctuation.
public enum FFDictionaryFuzzy {
    /// Edit distance / target length above which a sound-alike isn't taken.
    static let maxRatio = 0.45
    static let maxRatioSingleWord = 0.34

    /// `text` with sound-alikes of each (search phrase, written form) pair replaced by the written form.
    public static func apply(_ text: String, entries: [(phrase: String, target: String)]) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for entry in entries.sorted(by: { $0.phrase.count > $1.phrase.count }) {
            result = apply(result, phrase: entry.phrase, target: entry.target)
        }
        return result
    }

    static func apply(_ text: String, phrase: String, target: String) -> String {
        let phraseWords = words(in: phrase).map { String(phrase[$0]) }
        let letters = phraseWords.joined().lowercased()
        guard !phraseWords.isEmpty, letters.count >= 4, letters.contains(where: \.isLetter) else { return text }
        let key = phoneticKey(letters)
        guard key.count >= 2 else { return text }
        let targetLetters = words(in: target).map { String(target[$0]) }.joined().lowercased()
        let n = phraseWords.count
        var result = text
        var searchOffset = 0  // characters already settled
        while true {
            let floor = result.index(result.startIndex, offsetBy: min(searchOffset, result.count))
            let tokens = words(in: result).filter { $0.lowerBound >= floor }
            guard !tokens.isEmpty else { break }
            var replaced = false
            outer: for start in tokens.indices {
                for size in [n, n + 1, n - 1] where size >= 1 && start + size <= tokens.count {
                    let run = Array(tokens[start..<(start + size)])
                    // Only spaces or hyphens between the words of a run.
                    var joined = true
                    for i in 1..<max(1, run.count) {
                        let gap = result[run[i - 1].upperBound..<run[i].lowerBound]
                        if gap.isEmpty || gap.contains(where: { !($0 == " " || $0 == "-") }) { joined = false }
                    }
                    guard joined else { continue }
                    let candidate = run.map { String(result[$0]) }.joined().lowercased()
                    let range = run[0].lowerBound..<run[run.count - 1].upperBound
                    if candidate == targetLetters, String(result[range]) == target { continue }
                    guard accepts(candidate: candidate, phraseLetters: letters, phraseKey: key, singleWord: n == 1)
                    else { continue }
                    let lower = result.distance(from: result.startIndex, to: range.lowerBound)
                    result.replaceSubrange(range, with: target)
                    searchOffset = lower + target.count
                    replaced = true
                    break outer
                }
            }
            if !replaced { break }
        }
        return result
    }

    static func accepts(candidate: String, phraseLetters: String, phraseKey: String, singleWord: Bool) -> Bool {
        guard candidate.count >= 3, phoneticKey(candidate) == phraseKey else { return false }
        let distance = levenshtein(Array(candidate), Array(phraseLetters))
        if distance == 0 { return true }  // same letters, other spacing/case: written form wins
        let ratio = Double(distance) / Double(max(phraseLetters.count, 1))
        if singleWord {
            guard candidate.count >= 4, candidate.first == phraseLetters.first, distance <= 2 else { return false }
            return ratio <= maxRatioSingleWord
        }
        return ratio <= maxRatio
    }

    /// Ranges of letter/digit runs.
    static func words(in text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var start: String.Index?
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch.isLetter || ch.isNumber {
                if start == nil { start = i }
            } else if let s = start {
                out.append(s..<i)
                start = nil
            }
            i = text.index(after: i)
        }
        if let s = start { out.append(s..<text.endIndex) }
        return out
    }

    /// Rough sound key (English spelling): equivalent consonant spellings merged, vowels (and y) treated as one
    /// sound, silent h dropped, repeats collapsed. "Smith" and "Smyth" share a key.
    public static func phoneticKey(_ word: String) -> String {
        var s = word.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        s = String(s.filter { $0.isLetter || $0.isNumber })
        for (a, b) in [("ph", "f"), ("gh", "g"), ("ck", "k"), ("qu", "kw"), ("q", "k"), ("x", "ks"), ("z", "s"), ("wh", "w")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        let chars = Array(s)
        var mapped: [Character] = []
        for (i, ch) in chars.enumerated() {
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            switch ch {
            case "c": mapped.append(next.map { "eiy".contains($0) } == true ? "s" : "k")
            case "h": if i == 0 { mapped.append("h") }  // silent after a letter
            case "y", "a", "e", "i", "o", "u": mapped.append("a")
            default: mapped.append(ch)
            }
        }
        var key: [Character] = []
        for ch in mapped where key.last != ch { key.append(ch) }
        return String(key)
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
