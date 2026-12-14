import Foundation

/// Deterministic clean-up of raw Parakeet text before AI cleanup, ported from the Mac app's
/// TranscriptionOutputFilter (FreeFlow/Features/Recording/Processing/TranscriptionOutputFilter.swift):
/// drops `<TAG>…</TAG>` blocks and bracketed hallucinations ("[Music]"), and strips the default filler
/// words (FillerWordManager.defaultFillerWords). Unlike the Mac's plain regex it keeps sentence-ending
/// punctuation and the capital letter of a sentence that started with a filler ("Um, so I went." ->
/// "So I went."), because on iPhone live-cleaned chunks and raw fallbacks are pasted as they are.
///
///     FFTranscriptFilter.filter("Um, I think, uh, it works.")  // "I think, it works."
enum FFTranscriptFilter {
    /// The Mac's default filler list, plus "ah"/"ahh"/"erm" (Parakeet writes these for a hesitation too).
    static let fillerWords = [
        "uh", "um", "uhm", "umm", "uhh", "uhhh", "hmm", "hm", "mmm", "mm", "mh", "ehh", "ah", "ahh", "erm",
    ]
    /// "you know" set off by commas is filler (", you know," / "You know, ..."); "you know what" is content.
    private static let youKnow: [NSRegularExpression] = [
        #",[ \t]*you know[ \t]*,"#, #"^[ \t]*you know[ \t]*,[ \t]*"#, #"(?<=[.!?])([ \t]+)you know[ \t]*,[ \t]*"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let tagBlock = try? NSRegularExpression(pattern: #"<([A-Za-z][A-Za-z0-9:_-]*)[^>]*>[\s\S]*?</\1>"#)
    private static let brackets: [NSRegularExpression] = [#"\[.*?\]"#, #"\(.*?\)"#, #"\{.*?\}"#]
        .compactMap { try? NSRegularExpression(pattern: $0) }
    /// A filler word, the punctuation right after it and the spaces after that.
    private static let filler: NSRegularExpression? = {
        let words = fillerWords.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        return try? NSRegularExpression(pattern: "(?<![-'’])\\b(?:\(words))\\b(?![-'’])([,.!?…;:]*)[ \\t]*", options: [.caseInsensitive])
    }()

    static func filter(_ text: String) -> String {
        var out = text
        if let tagBlock { out = replace(tagBlock, in: out, with: "") }
        for regex in brackets { out = replace(regex, in: out, with: "") }
        out = stripFillers(out)
        out = stripYouKnow(out)
        out = out.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: #"[ \t]+([,.!?…;:])"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: #",([.!?…])"#, with: "$1", options: .regularExpression)
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        // A filler that opened the text can leave a stray comma in front ("um, …" handled above; ", …" here).
        while let first = out.first, ",;:".contains(first) {
            out.removeFirst()
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A dictation starts with a capital ("what is…" -> "What is…"); "iPhone" / "eBay" stay as they are.
        if let firstWord = out.split(separator: " ", maxSplits: 1).first, firstWord.allSatisfy({ !$0.isUppercase }),
            let letter = out.firstIndex(where: { $0.isLetter }), letter == out.startIndex
        {
            out.replaceSubrange(letter...letter, with: String(out[letter]).uppercased())
        }
        return out
    }

    /// Drops comma-delimited "you know" (the bench pre-pass rule); a sentence it opened keeps its capital.
    private static func stripYouKnow(_ text: String) -> String {
        guard text.range(of: "you know", options: .caseInsensitive) != nil, youKnow.count == 3 else { return text }
        var out = replace(youKnow[0], in: text, with: "")
        for regex in youKnow[1...] {
            let ns = out as NSString
            for m in regex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                guard let r = Range(m.range, in: out) else { continue }
                let keep = m.numberOfRanges > 1 ? Range(m.range(at: 1), in: out).map { String(out[$0]) } ?? "" : ""
                let offset = out.distance(from: out.startIndex, to: r.lowerBound) + keep.count
                out.replaceSubrange(r, with: keep)
                let from = out.index(out.startIndex, offsetBy: offset, limitedBy: out.endIndex) ?? out.endIndex
                if let letter = out[from...].firstIndex(where: { $0.isLetter }) {
                    out.replaceSubrange(letter...letter, with: String(out[letter]).uppercased())
                }
            }
        }
        return out
    }

    private static func stripFillers(_ text: String) -> String {
        guard let filler else { return text }
        var result = text
        // Front to back, one match at a time on the current text: removing a filler can also take the comma
        // that ended the previous one ("Um, uh, um."), so ranges found up front would go stale.
        var searchFrom = 0
        while searchFrom <= (result as NSString).length,
            let match = filler.firstMatch(
                in: result, range: NSRange(location: searchFrom, length: (result as NSString).length - searchFrom)),
            let range = Range(match.range, in: result)
        {
            let punctuation = Range(match.range(at: 1), in: result).map { String(result[$0]) } ?? ""
            let before = result[..<range.lowerBound]
            let startsSentence = isSentenceStart(before)
            let firstOfFiller = result[range.lowerBound]
            // Keep sentence-ending punctuation ("…the store, um." -> "…the store."); drop a comma.
            // A filler that is a whole sentence ("Hmm.") goes with its punctuation.
            let kept = startsSentence ? "" : punctuation.filter { ".!?…".contains($0) }
            var replacement = kept.isEmpty ? "" : kept + " "
            if !kept.isEmpty, range.upperBound == result.endIndex { replacement = kept }
            // "thinking, uh, we" -> "thinking we": the comma that set the filler off goes with it (the bench
            // pre-pass rule), unless the filler ended a sentence ("…the store, um." -> "…the store.").
            var target = range
            if !startsSentence {
                let trimmedBefore = before.reversed().drop(while: { $0 == " " || $0 == "\t" })
                if trimmedBefore.first == ",", let comma = before.lastIndex(of: ",") {
                    target = comma..<range.upperBound
                    if kept.isEmpty { replacement = " " }
                }
            }
            let offset = NSRange(target.lowerBound..<target.lowerBound, in: result).location
            result.replaceSubrange(target, with: replacement)
            // The filler opened a sentence with a capital: the next word takes it over.
            if startsSentence, kept.isEmpty, firstOfFiller.isUppercase,
                let from = Range(NSRange(location: offset, length: 0), in: result)?.lowerBound,
                let letter = result[from...].firstIndex(where: { $0.isLetter })
            {
                result.replaceSubrange(letter...letter, with: String(result[letter]).uppercased())
            }
            searchFrom = offset + (replacement as NSString).length
        }
        return result
    }

    /// True when `before` is empty or ends a sentence (ignoring trailing spaces).
    private static func isSentenceStart(_ before: Substring) -> Bool {
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return true }
        return ".!?…\n".contains(last)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }
}
