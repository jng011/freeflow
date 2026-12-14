import Foundation

/// A dictation that stops mid-sentence ("…let's meet Friday at 3 in the") must reach the text field as
/// spoken: cleanup models "finish" or drop such a fragment ("…Friday."). `FFCleanup.clean` splits it off,
/// cleans the rest and appends the fragment unchanged (numbers normalised, no added period).
public enum FFCleanupCutOff {

    /// Words a finished sentence practically never ends on: a dictation that stops on one was cut off
    /// ("Let's meet Friday at 3 in the").
    static let danglingWords: Set<String> = [
        "a", "an", "the", "my", "your", "our", "their", "and", "or", "but", "because", "of", "with", "very",
    ]

    /// Splits a cut-off last sentence from the rest: ("Sounds good.", "Let's meet Friday at 3 in the"), with
    /// the period Parakeet may have put after the dangling word dropped. nil when the text ends normally.
    public static func split(_ text: String) -> (head: String, fragment: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastChar = trimmed.last, lastChar != "?", lastChar != "!" else { return nil }
        let core = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".…,;: \n"))
        let words = core.split(whereSeparator: { !($0.isLetter || $0 == "'" || $0 == "’") })
        guard let last = words.last, danglingWords.contains(last.lowercased()) else { return nil }
        // The last sentence boundary: ".", "!" or "?" followed by whitespace.
        var boundary: String.Index?
        var i = core.startIndex
        while i < core.endIndex {
            let next = core.index(after: i)
            if ".!?…\n".contains(core[i]), next < core.endIndex, core[next].isWhitespace { boundary = next }
            i = next
        }
        guard let boundary else { return ("", core) }
        let head = String(core[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        let fragment = String(core[boundary...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (head, fragment)
    }
}

/// Rejects AI output that is not a cleaned-up version of what was said (port of the Mac FlowCleanupGuard).
public enum FFCleanupGuard {
    private static let chattyOpenings = [
        "sure", "here is", "here's", "certainly", "of course", "okay, here", "i've cleaned", "as an ai",
    ]

    /// Words a dictation can be made of only when it said nothing: cleaning it to "" is right.
    private static let fillerOnly: Set<String> = [
        "um", "uh", "uhm", "umm", "uhh", "ah", "ahh", "hmm", "hm", "mm", "mmm", "er", "erm", "eh", "like", "so",
        "oh", "well", "you", "know",
    ]

    public static func accepts(input: String, output: String) -> Bool {
        let cleaned = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Nothing was said (only punctuation left): any text would be invented.
        guard input.contains(where: { $0.isLetter || $0.isNumber }) else { return cleaned.isEmpty }
        // An empty result is right only for filler ("Um, so, uh."); otherwise the model dropped what was said.
        guard !cleaned.isEmpty else { return !words(input).isEmpty && words(input).allSatisfy(fillerOnly.contains) }
        // Small models sometimes drop the end ("...plus a three percent fee." -> "...plus a 3%.").
        // A spoken self-correction ("Tuesday. Actually no, Wednesday works better.") legitimately rewrites
        // the end, so the tail check only applies when there is none.
        if !hasSelfCorrection(input), droppedTail(input: input, output: cleaned) { return false }
        let lowered = cleaned.lowercased()
        let inputLowered = input.lowercased()
        for opening in chattyOpenings where lowered.hasPrefix(opening) && !inputLowered.hasPrefix(opening) {
            return false
        }
        let inputWords = FFWordCounter.count(in: input)
        guard inputWords >= 8 else { return true }
        let ratio = Double(FFWordCounter.count(in: cleaned)) / Double(inputWords)
        if ratio > 1.35 { return false }
        if ratio >= 0.45 { return true }
        guard inputWords < 30 else { return false }
        return sharedWordFraction(of: cleaned, in: input) >= 0.8
    }

    private static let correctionCue: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(?:actually|no wait|wait no|i mean|sorry|rather|make that|scratch that|scratched that|correction|no,)"#,
        options: [.caseInsensitive])

    static func hasSelfCorrection(_ input: String) -> Bool {
        correctionCue?.firstMatch(in: input, range: NSRange(location: 0, length: (input as NSString).length)) != nil
    }

    /// Words cleanup may legitimately drop or turn into something else at the end of a dictation: fillers,
    /// hedges, and number words (they become digits).
    private static let tailExempt: Set<String> = fillerOnly.union([
        "right", "okay", "ok", "yeah", "yep", "though", "anyway", "basically", "actually", "just", "really",
        "mean", "gonna", "wanna", "gotta", "kinda", "sorta", "thanks", "please", "guess", "whatever", "etc",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
        "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
        "percent", "dollar", "dollars", "cent", "cents", "point", "oclock", "o'clock", "first", "second",
        "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth",
        "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth",
        "twentieth", "thirtieth", "fortieth", "fiftieth", "sixtieth", "seventieth", "eightieth", "ninetieth",
        "hundredth", "thousandth",
        // Function words: they join number phrases ("three hundred and thirty" -> "3:30") or get rephrased.
        "and", "the", "for", "but", "nor", "yet", "are", "was", "its", "our", "his", "her", "who", "how",
        "why", "can", "did", "has", "had", "not", "all", "any", "too", "off", "out", "per", "via", "that",
        "this", "then", "than", "with", "from", "into", "onto", "also", "very",
    ])

    /// True when a content word among the input's last three words is nowhere in the output (nor a close
    /// spelling of it, which a dictionary correction may produce: "jon" -> "John"). Only the very end is
    /// checked: earlier words can legitimately go ("the fifteenth, no wait, the sixteenth").
    static func droppedTail(input: String, output: String) -> Bool {
        var spoken = words(input)
        while let last = spoken.last, fillerOnly.contains(last) { spoken.removeLast() }
        guard
            let tail = spoken.suffix(3).last(where: { w in
                w.count >= 3 && w.allSatisfy(\.isLetter) && !tailExempt.contains(w)
            })
        else { return false }
        let out = words(output)
        if out.contains(tail) { return false }
        if tail.count >= 4, out.contains(where: { editDistance($0, tail, limit: 2) <= 2 }) { return false }
        return true
    }

    private static func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > limit { return limit + 1 }
        var prev = Array(0...y.count)
        for i in 1...max(1, x.count) where !x.isEmpty {
            var cur = [i] + Array(repeating: 0, count: y.count)
            for j in 1...max(1, y.count) where !y.isEmpty {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return x.isEmpty ? y.count : (y.isEmpty ? x.count : prev[y.count])
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'’")).inverted)
            .filter { !$0.isEmpty }
    }

    private static func sharedWordFraction(of output: String, in input: String) -> Double {
        let outputWords = words(output)
        guard !outputWords.isEmpty else { return 0 }
        let inputWords = Set(words(input))
        return Double(outputWords.filter { inputWords.contains($0) }.count) / Double(outputWords.count)
    }
}
