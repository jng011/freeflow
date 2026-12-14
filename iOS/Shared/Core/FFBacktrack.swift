import Foundation

// Port of the Mac app's FlowBacktrack (FreeFlow/Flow/Engine/FlowBacktrack.swift). Keep in sync.

/// Backtrack: a spoken "scratch that" or "never mind" throws away what was said right
/// before it, and dictation carries on from there.
///
/// Works like a classic "scratch that" voice command: the command has to stand on its own, set off by
/// Parakeet's punctuation (which follows the speaker's pauses), so "never mind the cost"
/// or "forget that file" stay as content. It removes the sentence in progress, or the
/// previous sentence when the command starts a new one. Softer corrections ("actually",
/// "I mean", "six, no, seven") need judgment and are left to AI cleanup, which runs first;
/// this pass guarantees an explicit command never ends up pasted.
enum FFBacktrack {
    /// Explicit cancel commands, longest first so "never mind that" wins over "never mind".
    /// iOS: "scratched that" is how Parakeet Small often hears "scratch that"; it only counts as a
    /// stand-alone phrase, so "I scratched that itch" stays content.
    private static let commands = [
        "scratch all of that", "forget all of that", "scratch all that", "forget all that",
        "never mind that", "scratch that", "scratched that", "scrap that", "strike that", "forget that", "cancel that",
        "never mind", "nevermind",
    ]

    /// Words that may surround a command inside its own phrase ("oh wait, never mind").
    private static let fillers: Set<String> = [
        "oh", "uh", "um", "umm", "ah", "hmm", "wait", "no", "nope", "sorry", "okay", "ok", "so", "actually",
    ]

    /// Characters that end a phrase when followed by a space or the end of the text.
    private static let phraseEnders: Set<Character> = [".", ",", "!", "?", ";", ":", "…", "\n"]
    private static let sentenceEnders: Set<Character> = [".", "!", "?", "…", "\n"]

    private struct Phrase {
        /// Words and inner punctuation, without the closing delimiter.
        var body: String
        /// Closing punctuation and the whitespace after it (may be empty at the end).
        var tail: String

        var endsSentence: Bool { tail.contains { FFBacktrack.sentenceEnders.contains($0) } }
    }

    /// True when the text holds a stand-alone cancel command.
    static func containsCommand(_ text: String) -> Bool {
        phrases(of: separatingRepeatedCommands(in: text)).contains { isCommand($0.body) }
    }

    /// "…is blah never mind never mind hello…" with no punctuation: saying it twice is a
    /// clear enough signal, so set the pair off as its own phrase.
    private static let repeatedCommand: NSRegularExpression? = {
        let one = "(?:scratch that|scrap that|strike that|forget that|cancel that|never ?mind)"
        return try? NSRegularExpression(
            pattern: "[\\s,]*\\b(\(one)(?:[\\s,.!]+\(one))+)\\b[,.!]?\\s*",
            options: [.caseInsensitive]
        )
    }()

    /// "The meeting is at five. Scratch that six.": Parakeet often drops the comma after a command that
    /// opens a sentence and is followed by a one- or two-word correction. Set it off ("Scratch that, six.")
    /// so the correction replaces the corrected part. "Scratch that off the list" (a particle or object
    /// after "that", or more than two words) stays content.
    private static let sentenceStartScratch: NSRegularExpression? = try? NSRegularExpression(
        pattern:
            "(?:^|(?<=[.!?…][ \\t]))((?:scratch(?:ed)?|scrap|strike) that)[ \\t]+"
            + "(?!(?:off|out|up|down|from|away|in|on|of|for|to|the|a|an|my|your|it|this|that|one|idea|itch|list|"
            + "part|line|word|sentence|thing|last)\\b)"
            + "([\\p{L}\\p{N}'’:$%]+(?:[ \\t]+[\\p{L}\\p{N}'’:$%]+)?)(?=[.!?…]|[ \\t]*$)",
        options: [.caseInsensitive])

    private static func separatingSentenceStartScratch(in text: String) -> String {
        guard let regex = sentenceStartScratch else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1, $2")
    }

    private static func separatingRepeatedCommands(in text: String) -> String {
        let text = separatingUnpunctuatedScratch(in: separatingSentenceStartScratch(in: text))
        guard let repeatedCommand else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return repeatedCommand.stringByReplacingMatches(in: text, range: range, withTemplate: ", $1, ")
    }

    /// iOS: Parakeet (Small especially) often drops the comma before the command ("…and three tables
    /// scratch that, we need four."). "Scratch/scrap/strike that" directly followed by punctuation or
    /// the end is set off as its own phrase, unless the word before makes it content ("to scratch
    /// that.", "can strike that."). Without punctuation after it ("scratch that off the list") it stays.
    private static let unpunctuatedScratch: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\b([\\p{L}'’]+)[ \\t]+((?:scratch(?:ed)?|scrap|strike) that)(?=[,.!;:…]|[ \\t]*$)",
        options: [.caseInsensitive])
    private static let contentLeadIns: Set<String> = [
        "to", "can", "could", "will", "would", "should", "must", "might", "may", "please", "i'll", "you'll",
        "we'll", "don't", "didn't", "won't", "can't", "not", "and", "or", "you", "did", "i", "we", "they",
    ]

    private static func separatingUnpunctuatedScratch(in text: String) -> String {
        guard let regex = unpunctuatedScratch else { return text }
        let ns = text as NSString
        var result = text
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let before = ns.substring(with: match.range(at: 1)).lowercased().replacingOccurrences(of: "’", with: "'")
            guard !contentLeadIns.contains(before) else { continue }
            let lead = ns.substring(with: match.range(at: 1))
            let command = ns.substring(with: match.range(at: 2))
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: lead + ", " + command)
        }
        return result
    }

    /// The text with every stand-alone cancel command applied. A command with nothing
    /// before it is ordinary speech ("Never mind." as a reply) and is kept.
    static func apply(to text: String) -> String {
        let input = phrases(of: separatingRepeatedCommands(in: text))
        guard input.contains(where: { isCommand($0.body) }) else { return text }

        var output: [Phrase] = []
        var previousWasCommand = false
        var didBacktrack = false

        var skipThrough = -1
        for (position, phrase) in input.enumerated() {
            if position <= skipThrough { continue }
            if isCommand(phrase.body) {
                // "never mind, never mind" is one command said twice, not two.
                if previousWasCommand { continue }
                previousWasCommand = true
                // Only filler before it ("Oh wait, never mind.") still counts as a command when
                // more follows ("... Let's do Friday."); said on its own it's a reply, kept as words.
                let hasContent = output.contains { !isBlank($0.body) && !isFillerOnly($0.body) }
                let fillerThenMore = output.contains { !isBlank($0.body) }
                    && input[(position + 1)...].contains { !isBlank($0.body) && !isCommand($0.body) }
                guard hasContent || fillerThenMore else {
                    // Nothing to take back: it was meant as words.
                    output.append(phrase)
                    previousWasCommand = false
                    continue
                }
                // "Wait, scratch that": a lead-in that is only filler belongs to the command.
                while let last = output.last, !last.endsSentence, isFillerOnly(last.body) {
                    output.removeLast()
                }
                let kept = output.count
                let before = output
                removeLastSentence(from: &output)
                didBacktrack = true
                // "Book it for Monday, scratch that, Tuesday": a short correction replaces only the part it
                // corrects ("Book it for Tuesday."), not the whole sentence it sits in.
                let removed = Array(before[output.count..<kept])
                if let repair = correctedClause(removed: removed, following: input, after: position) {
                    output.append(repair.phrase)
                    skipThrough = repair.lastIndex
                    previousWasCommand = false
                }
                continue
            }
            previousWasCommand = false
            if isBlank(phrase.body) { continue }
            output.append(phrase)
        }

        guard didBacktrack else { return text }
        return assemble(output)
    }

    /// Live cleanup splits a dictation: the start is cleaned while the person talks, the rest
    /// on release. When the rest opens with a cancel command ("Wait, scrap that. ..."), the
    /// thing it takes back sits in the already-cleaned start, out of the AI's reach. This moves
    /// the start's last sentence back in front of the rest, so the final cleanup sees the
    /// command with what it refers to and decides how much to drop ("It costs $12.99, and the
    /// server is $199. Wait, scrap that." keeps the price). Nil when the rest doesn't open
    /// with a command.
    static func applyAcrossBoundary(cleanedStart: String, rawRest: String) -> (start: String, rest: String)? {
        let rest = phrases(of: separatingRepeatedCommands(in: rawRest))
        var index = 0
        while index < rest.count, !rest[index].endsSentence, isFillerOnly(rest[index].body) { index += 1 }
        guard index < rest.count, isCommand(rest[index].body) else { return nil }

        var start = phrases(of: cleanedStart)
        guard start.contains(where: { !isBlank($0.body) }) else { return nil }
        let kept = start.count
        removeLastSentence(from: &start)
        let moved = Array(phrases(of: cleanedStart)[start.count..<kept])
        let movedText = moved.map { $0.body.trimmingCharacters(in: .whitespaces) + $0.tail }
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let startText = start.isEmpty ? "" : assemble(start)
        return (startText, movedText + " " + rawRest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Corrected clause

    /// Words a short correction can start with that also mark where it goes in the taken-back words
    /// ("…to Mark, scratch that, to Lisa" -> the last "to").
    private static let anchorWords: Set<String> = [
        "to", "at", "on", "in", "for", "with", "from", "by", "into", "onto", "the", "a", "an", "my", "your", "our",
        "his", "her", "their", "this", "that", "next", "before", "after", "around", "about", "until",
    ]
    /// A correction that starts like a sentence of its own replaces the whole sentence (old behaviour).
    private static let sentenceStarters: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it", "let's", "lets", "let", "please", "just", "can", "could",
        "would", "will", "should", "send", "call", "tell", "make", "do", "don't", "go", "get", "put", "use",
        "there", "here", "what", "how", "why", "when", "where", "who", "is", "are", "was", "were",
    ]
    private static let weekdays: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]
    private static let timeWords: Set<String> = [
        "today", "tomorrow", "tonight", "yesterday", "morning", "afternoon", "evening", "noon", "midnight",
        "weekend", "am", "pm",
    ]
    private static let maxCorrectionWords = 5
    /// How far back from the end of the taken-back words a correction may reach.
    private static let anchorReach = 8

    private enum WordClass { case number, weekday, month, time, name }

    private static func wordClass(_ word: String, capitalizedMidSentence: Bool) -> WordClass? {
        let w = word.lowercased()
        if w.first?.isNumber == true || FFCleanupNumbers.isNumberWord(w) { return .number }
        if weekdays.contains(w) { return .weekday }
        if FFCleanupNumbers.months.contains(w), w != "may" { return .month }
        if timeWords.contains(w) { return .time }
        if capitalizedMidSentence { return .name }
        return nil
    }

    /// Word ranges (text, range) of `text`, letters/digits/apostrophes/colons/dots inside numbers.
    private static func wordRanges(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        var result: [(String, Range<String.Index>)] = []
        var start: String.Index?
        var i = text.startIndex
        func isWordChar(_ c: Character, at idx: String.Index) -> Bool {
            if c.isLetter || c.isNumber || c == "'" || c == "’" || c == "$" || c == "%" { return true }
            // "3:30", "3.5" keep their inner punctuation.
            if c == ":" || c == "." {
                let next = text.index(after: idx)
                return start != nil && next < text.endIndex && text[next].isNumber
            }
            return false
        }
        while i < text.endIndex {
            if isWordChar(text[i], at: i) {
                if start == nil { start = i }
            } else if let s = start {
                result.append((String(text[s..<i]), s..<i))
                start = nil
            }
            i = text.index(after: i)
        }
        if let s = start { result.append((String(text[s..<text.endIndex]), s..<text.endIndex)) }
        return result
    }

    /// The taken-back words with their corrected part swapped for the correction that follows the command,
    /// or nil when the correction is a sentence of its own (or doesn't clearly fit anywhere).
    private static func correctedClause(
        removed: [Phrase], following input: [Phrase], after commandIndex: Int
    ) -> (phrase: Phrase, lastIndex: Int)? {
        guard removed.contains(where: { !isBlank($0.body) }) else { return nil }
        // The correction: the phrases after the command up to the end of that sentence.
        var index = commandIndex + 1
        while index < input.count, isBlank(input[index].body) || isCommand(input[index].body) { index += 1 }
        guard index < input.count else { return nil }
        var correction: [Phrase] = []
        var lastIndex = index
        while index < input.count {
            let p = input[index]
            if isCommand(p.body) { return nil }
            correction.append(p)
            lastIndex = index
            if p.endsSentence { break }
            index += 1
        }
        let correctionText = correction.enumerated().map { i, p in
            p.body.trimmingCharacters(in: .whitespaces) + (i == correction.count - 1 ? "" : p.tail)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let correctionWords = wordRanges(correctionText)
        guard let first = correctionWords.first, correctionWords.count <= maxCorrectionWords else { return nil }
        let firstLower = first.word.lowercased().replacingOccurrences(of: "’", with: "'")
        if sentenceStarters.contains(firstLower) { return nil }

        // The taken-back sentence as one string, without its closing punctuation.
        var removedText = ""
        for (i, p) in removed.enumerated() {
            removedText += p.body.trimmingCharacters(in: .whitespaces)
            if i < removed.count - 1 { removedText += p.tail.hasSuffix(" ") ? p.tail : p.tail + " " }
        }
        removedText = removedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let removedWords = wordRanges(removedText)
        guard removedWords.count >= 2 else { return nil }
        let reachStart = max(0, removedWords.count - anchorReach)

        var cut: String.Index?
        var keepAfter = ""
        if anchorWords.contains(firstLower) {
            // "to Lisa" replaces from the last "to" on.
            if let hit = removedWords[reachStart...].lastIndex(where: { $0.word.lowercased() == firstLower }), hit > 0 {
                cut = removedWords[hit].range.lowerBound
            }
        } else {
            // "Tuesday" replaces the last weekday, "six" the last number, "Lisa" the last name.
            let correctionCapitalized = first.word.first?.isUppercase == true
            guard let cls = wordClass(first.word, capitalizedMidSentence: correctionCapitalized) else { return nil }
            var hit: Int?
            for k in stride(from: removedWords.count - 1, through: max(1, removedWords.count - 4), by: -1) {
                let w = removedWords[k].word
                let midCap = k > 0 && w.first?.isUppercase == true
                if wordClass(w, capitalizedMidSentence: midCap) == cls { hit = k; break }
            }
            guard var end = hit else { return nil }
            var begin = end
            // The whole run of that class ("seven thirty", "New York").
            while begin - 1 >= 1,
                wordClass(removedWords[begin - 1].word, capitalizedMidSentence: removedWords[begin - 1].word.first?.isUppercase == true) == cls
            {
                begin -= 1
            }
            while end + 1 < removedWords.count,
                wordClass(removedWords[end + 1].word, capitalizedMidSentence: removedWords[end + 1].word.first?.isUppercase == true) == cls
            {
                end += 1
            }
            cut = removedWords[begin].range.lowerBound
            keepAfter = String(removedText[removedWords[end].range.upperBound...])
            // "three tables. Scratch that, four tables" / "five pm … six pm": the words after the correction's
            // own run replace as many words after the corrected run, so they aren't said twice.
            var run = 1
            while run < correctionWords.count,
                wordClass(correctionWords[run].word, capitalizedMidSentence: correctionWords[run].word.first?.isUppercase == true) == cls
            {
                run += 1
            }
            let extra = correctionWords.count - run
            let keepWords = wordRanges(keepAfter)
            if extra > 0, !keepWords.isEmpty {
                keepAfter = String(keepAfter[keepWords[min(extra, keepWords.count) - 1].range.upperBound...])
            }
        }
        guard let cut else { return nil }
        var head = String(removedText[..<cut])
        if !head.hasSuffix(" ") { head += " " }
        // The correction keeps its own capitalisation only for names; "Tuesday" stays capitalised anyway.
        var body = correctionText
        if let f = body.first, f.isUppercase, body.count > 1, wordClass(first.word, capitalizedMidSentence: false) == nil,
            anchorWords.contains(firstLower) || FFCleanupNumbers.isNumberWord(firstLower)
        {
            body = f.lowercased() + body.dropFirst()
        }
        let joined = (head + body + keepAfter).trimmingCharacters(in: .whitespaces)
        let tail = correction.last?.tail ?? ""
        return (Phrase(body: joined, tail: tail.isEmpty ? "" : tail), lastIndex)
    }

    // MARK: - Steps

    /// Drops the sentence in progress, or the whole previous sentence when the command
    /// started a fresh one ("I'll be there at 5. Scratch that. At 6.").
    ///
    /// iOS difference from the Mac: Parakeet sometimes runs several sentences together with commas
    /// ("…for review, after that, we can start on the app. Scratch that."). When the sentence to drop is
    /// such a run-on (more than `runOnWords` (15) words over several phrases), only its trailing phrases are
    /// dropped, at least `minimumRemovedWords` words, instead of everything back to the last period.
    private static func removeLastSentence(from output: inout [Phrase]) {
        let sentenceStart = (output.dropLast().lastIndex(where: { $0.endsSentence }).map { $0 + 1 }) ?? 0
        let sentence = output[sentenceStart...]
        let sentenceWords = sentence.reduce(0) { $0 + words(of: $1.body).count }
        if sentence.count > 1, sentenceWords > runOnWords {
            var removed = 0
            while output.count > sentenceStart, removed < minimumRemovedWords {
                removed += words(of: output.removeLast().body).count
            }
            // A short lead-in left dangling ("…for review, after that, [removed]") goes with it.
            while output.count > sentenceStart + 1, let last = output.last, words(of: last.body).count <= 2 {
                output.removeLast()
            }
            return
        }
        if let last = output.last, last.endsSentence {
            output.removeLast()
        }
        while let last = output.last, !last.endsSentence {
            output.removeLast()
        }
    }

    /// iOS: 15, not 25. Parakeet Ultra often comma-joins two short sentences ("…on March 3 at 9.30, we
    /// need 12 chairs and three tables. Scratch that"), which at 25 lost the whole first sentence.
    private static let runOnWords = 15
    private static let minimumRemovedWords = 6

    private static func assemble(_ phrases: [Phrase]) -> String {
        var result = ""
        for phrase in phrases {
            var body = phrase.body.trimmingCharacters(in: .whitespaces)
            let startsSentence = result.isEmpty
                || result.trimmingCharacters(in: .whitespaces).last.map { sentenceEnders.contains($0) } == true
            if startsSentence { body = capitalizingFirstLetter(body) }
            if !result.isEmpty, !result.hasSuffix(" "), !result.hasSuffix("\n") { result += " " }
            result += body + phrase.tail
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        // A cut can leave "…at home," at the very end.
        while let last = result.last, ",;:".contains(last) {
            result.removeLast()
            if !result.isEmpty { result += "." }
        }
        return result
    }

    // MARK: - Parsing

    private static func phrases(of text: String) -> [Phrase] {
        var result: [Phrase] = []
        var body = ""
        var tail = ""
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if phraseEnders.contains(character), endsPhrase(at: index, in: characters) {
                tail = String(character)
                index += 1
                // Gather a run of punctuation ("?!", "...") and the whitespace after it.
                while index < characters.count,
                    phraseEnders.contains(characters[index]) || characters[index].isWhitespace
                {
                    tail.append(characters[index])
                    index += 1
                }
                result.append(Phrase(body: body, tail: tail))
                body = ""
                tail = ""
                continue
            }
            body.append(character)
            index += 1
        }
        if !body.isEmpty { result.append(Phrase(body: body, tail: "")) }
        return result
    }

    /// "3.5", "1,000", "10:30" and "example.com" don't end a phrase: a delimiter only
    /// counts before whitespace, more punctuation, or the end of the text.
    private static func endsPhrase(at index: Int, in characters: [Character]) -> Bool {
        if characters[index] == "\n" { return true }
        let next = index + 1
        guard next < characters.count else { return true }
        let following = characters[next]
        return following.isWhitespace || phraseEnders.contains(following) || "\"'”’)".contains(following)
    }

    private static func words(of body: String) -> [String] {
        body.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
    }

    /// The phrase is only cancel commands, optionally with fillers ("oh wait, never mind").
    private static func isCommand(_ body: String) -> Bool {
        var remaining = words(of: body).filter { !fillers.contains($0) }.joined(separator: " ")
        guard !remaining.isEmpty else { return false }
        var matched = false
        while !remaining.isEmpty {
            guard let command = commands.first(where: { remaining == $0 || remaining.hasPrefix($0 + " ") }) else {
                return false
            }
            matched = true
            remaining = String(remaining.dropFirst(command.count)).trimmingCharacters(in: .whitespaces)
        }
        return matched
    }

    private static func isFillerOnly(_ body: String) -> Bool {
        let bodyWords = words(of: body)
        return !bodyWords.isEmpty && bodyWords.allSatisfy { fillers.contains($0) }
    }

    private static func isBlank(_ body: String) -> Bool {
        words(of: body).isEmpty
    }

    private static func capitalizingFirstLetter(_ text: String) -> String {
        guard let index = text.firstIndex(where: { $0.isLetter }) else { return text }
        return text.replacingCharacters(in: index...index, with: String(text[index]).uppercased())
    }
}
