import Foundation

/// Deterministic spoken-number normalisation (runs whether or not AI cleanup is on, and before it).
///
/// Parakeet Small writes every number as words ("twenty five", "three thirty", "ten percent"); Ultra mostly
/// writes digits already, so this is a no-op there. Rules, in the spirit of the cleanup prompt's number rule:
/// - 10 and up become digits ("twenty five" -> 25, "two hundred and fifty" -> 250, "twenty thousand" ->
///   20,000, "three million" -> 3 million). Years: "twenty twenty six" / "nineteen eighty four" -> 2026 / 1984.
/// - Small numbers (zero to nine) stay words ("one of them", "two options", "no one"), except with money,
///   percentages, units, decimals, times, after a month and after "version"/"number"/"step"/... .
/// - Times: "at three" -> "at 3", "seven thirty pm" -> "7:30 PM", "at three hundred and thirty" (how Small
///   hears "three thirty") -> "at 3:30", "nine oh five" -> 9:05.
/// - "forty dollars" -> $40, "five dollars and fifty cents" -> $5.50, "ten percent" -> 10%, "three point
///   five" -> 3.5, "fifteenth" -> 15th, "March third" -> March 3. Three or more single digits in a row are a
///   code or phone number: "five five five one two" -> 55512.
/// - "a hundred times" / "a couple" / "a thousand thanks" stay words (no leading number word, no unit).
///
///     FFCleanupNumbers.normalize("We processed twenty thousand records in thirty-five files.")
///     // "We processed 20,000 records in 35 files."
public enum FFCleanupNumbers {
    public static func normalize(_ text: String) -> String {
        guard text.rangeOfCharacter(from: .letters) != nil else { return text }
        let tokens = tokenize(text)
        guard tokens.contains(where: { $0.isWord && isNumberWord($0.lower) }) else { return text }
        var index = 0
        var out: [String] = []
        while index < tokens.count {
            if tokens[index].isWord, let consumed = convert(at: index, in: tokens, output: &out) {
                index = consumed
                continue
            }
            out.append(tokens[index].text)
            index += 1
        }
        return out.joined()
    }

    // MARK: Tokens

    struct Token {
        var text: String
        var isWord: Bool
        var lower: String { text.lowercased() }
    }

    /// Words (letters and inner apostrophes) and everything between them, in order.
    static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentIsWord = false
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            let isWordChar =
                c.isLetter
                || ((c == "'" || c == "’") && currentIsWord && i + 1 < chars.count && chars[i + 1].isLetter)
            if current.isEmpty {
                current.append(c)
                currentIsWord = isWordChar
            } else if isWordChar == currentIsWord {
                current.append(c)
            } else {
                tokens.append(Token(text: current, isWord: currentIsWord))
                current = String(c)
                currentIsWord = isWordChar
            }
        }
        if !current.isEmpty { tokens.append(Token(text: current, isWord: currentIsWord)) }
        return tokens
    }

    // MARK: Vocabulary

    static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    static let teens: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fourty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80,
        "ninety": 90,
    ]
    static let scales: [String: Int] = ["hundred": 100, "thousand": 1000, "million": 1_000_000, "billion": 1_000_000_000]
    static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8,
        "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19, "twentieth": 20,
        "thirtieth": 30, "fortieth": 40, "fiftieth": 50, "sixtieth": 60, "seventieth": 70, "eightieth": 80,
        "ninetieth": 90, "hundredth": 100, "thousandth": 1000,
    ]

    static func isNumberWord(_ w: String) -> Bool {
        units[w] != nil || teens[w] != nil || tens[w] != nil || scales[w] != nil || ordinals[w] != nil
    }

    static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]
    /// Words before a number that make even a small one a figure ("version 2", "step 3").
    static let figureLeads: Set<String> = [
        "version", "number", "step", "page", "chapter", "room", "level", "gate", "floor", "season", "episode",
        "ios", "macos", "iphone", "ipad", "watchos", "android", "windows", "pixel", "galaxy", "mac", "track",
        "line", "row", "column", "option", "item", "figure", "table", "section", "grade", "size", "channel", "zone",
    ]
    static let timePrepositions: Set<String> = ["at", "by", "around", "until", "till", "til", "before", "after", "from", "since"]
    /// Units after a number that make even a small one a figure ("5 km", "3 GB").
    static let unitWords: Set<String> = [
        "percent", "km", "kilometers", "kilometres", "kilometer", "kilometre", "miles", "mile", "meters", "metres",
        "meter", "metre", "cm", "centimeters", "mm", "millimeters", "feet", "foot", "inches", "inch", "kg",
        "kilograms", "kilogram", "kilos", "grams", "gram", "pounds", "lbs", "ounces", "oz", "liters", "litres",
        "liter", "litre", "ml", "milliliters", "gallons", "gb", "gigabytes", "gigabyte", "mb", "megabytes",
        "megabyte", "tb", "terabytes", "kb", "kilobytes", "ghz", "mhz", "hz", "mph", "kph", "degrees", "degree",
        "cents", "cent", "bucks", "k",
    ]
    static let timeFollowers: Set<String> = [
        "o'clock", "o’clock", "oclock", "today", "tomorrow", "tonight", "sharp", "on", "this", "in", "to", "and",
        "or", "until", "till", "then", "next", "yesterday",
    ]

    // MARK: Parsing a run of number words

    /// One parsed number inside a run of number words.
    struct Chunk {
        var value: Int
        var ordinal: Bool
        var startsWithScale: Bool
        /// Word indices (into `run`) this chunk covers.
        var range: Range<Int>
        var singleUnit: Bool { range.count == 1 && value < 10 && !ordinal }
        var largestScale: Int
        var isPairHalf: Bool { !startsWithScale && largestScale == 0 && value >= 10 && value <= 99 }
    }

    /// Splits number words into well-formed numbers: "twenty twenty six" -> [20, 26],
    /// "two hundred and fifty" -> [250], "seven thirty" -> [7, 30].
    static func chunks(_ words: [String]) -> [Chunk] {
        var result: [Chunk] = []
        var total = 0
        var current = 0
        var start = 0
        var lastKind = ""  // "unit", "teen", "tens", "scale", "and", "oh"
        var lastScale = Int.max
        var largestScale = 0
        var startsWithScale = false
        var ordinal = false
        var open = false

        func close(at end: Int) {
            guard open else { return }
            result.append(
                Chunk(
                    value: total + current, ordinal: ordinal, startsWithScale: startsWithScale, range: start..<end,
                    largestScale: largestScale))
            total = 0
            current = 0
            lastKind = ""
            lastScale = Int.max
            largestScale = 0
            startsWithScale = false
            ordinal = false
            open = false
        }

        for (i, raw) in words.enumerated() {
            var w = raw
            var isOrd = false
            if let o = ordinals[w] {
                isOrd = true
                if o >= 100 { w = o == 100 ? "hundred" : "thousand" } else if o >= 20 && o % 10 == 0 {
                    w = tens.first { $0.value == o }?.key ?? w
                } else if o >= 10 {
                    w = teens.first { $0.value == o }?.key ?? w
                } else {
                    w = units.first { $0.value == o }?.key ?? w
                }
            }
            if w == "and" {
                lastKind = "and"
                continue
            }
            if let u = units[w] {
                // A unit extends "twenty" / "hundred" / "and"; otherwise it starts a new number.
                if open, lastKind == "tens" || lastKind == "scale" || lastKind == "and" {
                    current += u
                } else {
                    close(at: i)
                    start = i
                    open = true
                    current = u
                }
                lastKind = "unit"
            } else if let t = teens[w] {
                if open, (lastKind == "scale" || lastKind == "and"), current % 100 == 0 {
                    current += t
                } else {
                    close(at: i)
                    start = i
                    open = true
                    current = t
                }
                lastKind = "teen"
            } else if let t = tens[w] {
                if open, (lastKind == "scale" || lastKind == "and"), current % 100 == 0 {
                    current += t
                } else {
                    close(at: i)
                    start = i
                    open = true
                    current = t
                }
                lastKind = "tens"
            } else if let s = scales[w] {
                if !open {
                    start = i
                    open = true
                    startsWithScale = true
                    current = 1
                } else if s >= lastScale, !(lastScale == 100 && s >= 1000) {
                    // "thousand thousand": not a number we write as one.
                    close(at: i)
                    start = i
                    open = true
                    startsWithScale = true
                    current = 1
                }
                if s == 100 {
                    current = max(current, 1) * 100
                } else {
                    total += max(current, 1) * s
                    current = 0
                }
                lastScale = s
                largestScale = max(largestScale, s)
                lastKind = "scale"
            }
            if isOrd {
                ordinal = true
                close(at: i + 1)
            }
        }
        close(at: words.count)
        return result
    }

    // MARK: Conversion

    /// Converts the run of number words starting at `index` (if any). Returns the index after everything
    /// consumed, or nil when nothing was converted (the caller copies the token as is).
    static func convert(at index: Int, in tokens: [Token], output: inout [String]) -> Int? {
        guard isNumberWord(tokens[index].lower) else { return nil }
        // Gather the run: number words joined by spaces or hyphens, "and" between parts, "oh" as a time digit.
        var wordIdx: [Int] = [index]
        var j = index + 1
        while j + 1 < tokens.count {
            let sep = tokens[j].text
            guard !tokens[j].isWord, sep.allSatisfy({ $0 == " " || $0 == "-" }), !sep.isEmpty, tokens[j + 1].isWord
            else { break }
            let w = tokens[j + 1].lower
            let prev = tokens[wordIdx.last!].lower
            if isNumberWord(w), ordinals[prev] == nil {
                wordIdx.append(j + 1)
                j += 2
                continue
            }
            // "two hundred and fifty": "and" only after hundred/thousand and before a number word under 100.
            if w == "and", scales[prev] != nil, j + 3 < tokens.count, tokens[j + 2].text == " ",
                tokens[j + 3].isWord, let next = Optional(tokens[j + 3].lower),
                units[next] != nil || teens[next] != nil || tens[next] != nil
            {
                wordIdx.append(j + 1)
                j += 2
                continue
            }
            // "nine oh five", "twenty oh five".
            if w == "oh" || w == "o", units[prev] != nil || teens[prev] != nil || tens[prev] != nil,
                j + 3 < tokens.count, tokens[j + 2].text == " ", tokens[j + 3].isWord,
                let digit = units[tokens[j + 3].lower], digit > 0
            {
                wordIdx.append(j + 1)
                j += 2
                continue
            }
            break
        }
        let words = wordIdx.map { tokens[$0].lower }
        let end = wordIdx.last! + 1  // token index after the run

        let before = previousWord(tokens, before: index)
        let beforeBefore = before.flatMap { previousWord(tokens, before: $0.index) }
        let after = nextWord(tokens, after: end - 1)
        let afterLower = after?.word.lowercased()

        // "nine oh five" style: replace "oh" by a zero digit marker.
        if let ohPos = words.firstIndex(where: { $0 == "oh" || $0 == "o" }) {
            let head = Array(words[..<ohPos])
            let tail = Array(words[(ohPos + 1)...])
            let h = chunks(head)
            let m = chunks(tail)
            guard h.count == 1, m.count == 1, m[0].value < 10 else { return nil }
            let hv = h[0].value
            let text: String
            if (hv == 19 || hv == 20) {
                text = "\(hv)0\(m[0].value)"  // year 2005
            } else if hv >= 1, hv <= 12 {
                text = "\(hv):0\(m[0].value)"
            } else {
                return nil
            }
            return emit(text, tokens: tokens, runEnd: end, output: &output, after: after, isTime: hv <= 12)
        }

        let parts = chunks(words)
        guard !parts.isEmpty else { return nil }

        // Phone numbers and codes: three or more single digits in a row.
        if parts.count >= 3, parts.allSatisfy({ $0.singleUnit }) {
            return emit(parts.map { String($0.value) }.joined(), tokens: tokens, runEnd: end, output: &output, after: after, isTime: false)
        }

        // "from nine to five": the second time follows "to" right after a number.
        let rangeStart = beforeBefore.flatMap { previousWord(tokens, before: $0.index) }?.word.lowercased()
        let rangeEnd = before?.word.lowercased() == "to" && beforeBefore.map { isNumberWord($0.word.lowercased()) } == true
            && (rangeStart == "from" || rangeStart == "between")
        let timeContext = rangeEnd || (before.map { timePrepositions.contains($0.word.lowercased()) } ?? false)
        let ampm = afterLower.map { isAmPm($0, tokens: tokens, afterIndex: after!.index) } ?? false

        // Two numbers side by side.
        if parts.count == 2 {
            let a = parts[0]
            let b = parts[1]
            // Time: "seven thirty", "eleven fifteen pm".
            if !a.ordinal, !b.ordinal, a.largestScale == 0, b.largestScale == 0, a.value >= 1, a.value <= 12,
                b.value >= 10, b.value <= 59, timeContext || ampm || after == nil
            {
                return emit(String(format: "%d:%02d", a.value, b.value), tokens: tokens, runEnd: end, output: &output, after: after, isTime: true)
            }
            // Year: "twenty twenty six", "nineteen eighty four".
            let yearLead = before.map { ["in", "since", "year", "of", "by", "from", "until", "circa"].contains($0.word.lowercased()) || months.contains($0.word.lowercased()) } ?? false
            if !a.ordinal, !b.ordinal, a.isPairHalf, b.isPairHalf, a.value == 19 || a.value == 20 || (a.value >= 11 && a.value <= 18 && yearLead) {
                return emit("\(a.value)\(b.value < 10 ? "0" : "")\(b.value)", tokens: tokens, runEnd: end, output: &output, after: after, isTime: false)
            }
        }

        // "at three hundred and thirty": Parakeet Small's way of writing "three thirty".
        if parts.count == 1, timeContext, !parts[0].ordinal, parts[0].largestScale == 100, !parts[0].startsWithScale {
            let v = parts[0].value
            let h = v / 100
            let m = v % 100
            if h >= 1, h <= 12, m >= 10, m <= 59, words.contains("hundred") {
                return emit(String(format: "%d:%02d", h, m), tokens: tokens, runEnd: end, output: &output, after: after, isTime: true)
            }
        }

        // Decimal: "three point five", "two point five million".
        if parts.count == 1, !parts[0].ordinal, let a = after, a.word.lowercased() == "point",
            let decimal = decimalDigits(tokens, from: a.index)
        {
            var text = "\(parts[0].value).\(decimal.digits)"
            var next = decimal.end
            if let s = nextWord(tokens, after: decimal.end - 1), s.word.lowercased() == "million" || s.word.lowercased() == "billion" {
                text += " " + s.word.lowercased()
                next = s.index + 1
            }
            output.append(text)
            return next
        }

        // Everything else: each number on its own.
        var pieces: [String] = []
        var consumedAfter = end
        for (k, part) in parts.enumerated() {
            let isLast = k == parts.count - 1
            let original = tokens[wordIdx[part.range.lowerBound]...wordIdx[part.range.upperBound - 1]].map(\.text).joined()
            let prevWordLower: String? =
                k == 0 ? before?.word.lowercased() : words[part.range.lowerBound - 1]
            let followLower: String? = isLast ? afterLower : words[part.range.upperBound]
            var rendered = render(
                part, original: original, before: prevWordLower, beforeBefore: k == 0 ? beforeBefore?.word.lowercased() : nil,
                after: followLower, timeContext: k == 0 && timeContext, rangeEnd: k == 0 && rangeEnd,
                ampm: isLast && ampm, isOnly: parts.count == 1)
            // Money and percentages swallow the word after the number.
            if isLast, let r = rendered, let a = after {
                let al = a.word.lowercased()
                if al == "dollars" || al == "dollar" || al == "euros" || al == "euro" {
                    let symbol = al.hasPrefix("dollar") ? "$" : "€"
                    var money = symbol + r
                    consumedAfter = a.index + 1
                    // "five dollars and fifty cents" -> $5.50
                    if let cents = centsAfter(tokens, from: a.index) {
                        money = symbol + r + "." + String(format: "%02d", cents.value)
                        consumedAfter = cents.end
                    }
                    // "a hundred dollars": the "a" goes with it ("a thousand dollar computer" keeps it).
                    if part.startsWithScale, al.hasSuffix("s") { dropArticle(before: index, in: &output, tokens: tokens) }
                    rendered = money
                } else if al == "percent" || (al == "per" && nextWord(tokens, after: a.index)?.word.lowercased() == "cent") {
                    consumedAfter = (al == "per" ? nextWord(tokens, after: a.index)!.index : a.index) + 1
                    if part.startsWithScale { dropArticle(before: index, in: &output, tokens: tokens) }
                    rendered = r + "%"
                }
            }
            pieces.append(rendered ?? original)
        }
        let joined = pieces.joined(separator: " ")
        let original = tokens[index..<end].map(\.text).joined()
        if joined == original, consumedAfter == end { return nil }
        output.append(joined)
        if ampm, consumedAfter == end, let a = after {
            // Normalise "pm" / "p.m." / "p m" to "PM".
            return appendAmPm(tokens: tokens, runEnd: end, after: a, output: &output)
        }
        return consumedAfter
    }

    /// Text for one number, or nil to keep its words.
    static func render(
        _ c: Chunk, original: String, before: String?, beforeBefore: String?, after: String?, timeContext: Bool,
        rangeEnd: Bool = false, ampm: Bool, isOnly: Bool
    ) -> String? {
        let money = after == "dollars" || after == "dollar" || after == "euros" || after == "euro"
        let percent = after == "percent"
        if c.startsWithScale {
            // "hundred" / "a thousand" with no number word in front: only with money or percent.
            guard money || percent else { return nil }
            return group(c.value)
        }
        if c.ordinal {
            if let b = before, months.contains(b) { return String(c.value) }
            guard c.value >= 10 else { return nil }
            return "\(c.value)\(suffix(c.value))"
        }
        if c.value < 10 {
            let lead = before.map { figureLeads.contains($0) || months.contains($0) } ?? false
            let unit = after.map { unitWords.contains($0) } ?? false
            let time = (timeContext && isOnly && (rangeEnd || timeFollowerOK(after))) || ampm
            guard money || percent || lead || unit || time else { return nil }
            return String(c.value)
        }
        if c.value >= 1_000_000, c.value % 1_000_000 == 0, c.value / 1_000_000 < 1000 {
            return c.value % 1_000_000_000 == 0 ? "\(c.value / 1_000_000_000) billion" : "\(c.value / 1_000_000) million"
        }
        // "two thousand twenty six" after "in"/"since"/a month: a year, no comma.
        if c.value >= 1100, c.value <= 2099, let b = before,
            ["in", "since", "of", "year", "by", "until", "from"].contains(b) || months.contains(b)
        {
            return String(c.value)
        }
        return group(c.value)
    }

    static func timeFollowerOK(_ after: String?) -> Bool {
        guard let after else { return true }
        return timeFollowers.contains(after)
    }

    static func group(_ v: Int) -> String {
        guard v >= 1000 else { return String(v) }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }

    static func suffix(_ v: Int) -> String {
        if (11...13).contains(v % 100) { return "th" }
        switch v % 10 {
        case 1: return "st"
        case 2: return "nd"
        case 3: return "rd"
        default: return "th"
        }
    }

    // MARK: Helpers

    static func previousWord(_ tokens: [Token], before index: Int) -> (word: String, index: Int)? {
        var i = index - 1
        while i >= 0 {
            if tokens[i].isWord { return (tokens[i].text, i) }
            // Only spaces between: punctuation breaks the context.
            if !tokens[i].text.allSatisfy({ $0 == " " }) { return nil }
            i -= 1
        }
        return nil
    }

    static func nextWord(_ tokens: [Token], after index: Int) -> (word: String, index: Int)? {
        var i = index + 1
        while i < tokens.count {
            if tokens[i].isWord { return (tokens[i].text, i) }
            if !tokens[i].text.allSatisfy({ $0 == " " }) { return nil }
            i += 1
        }
        return nil
    }

    /// "pm", "PM", "p.m." or "p m" right after the number.
    static func isAmPm(_ w: String, tokens: [Token], afterIndex: Int) -> Bool {
        if w == "am" || w == "pm" { return true }
        if w == "a" || w == "p" {
            if afterIndex + 2 < tokens.count, tokens[afterIndex + 1].text == ".", tokens[afterIndex + 2].lower == "m" {
                return true
            }
            if afterIndex + 2 < tokens.count, tokens[afterIndex + 1].text == " ", tokens[afterIndex + 2].lower == "m" {
                return true
            }
        }
        return false
    }

    static func appendAmPm(tokens: [Token], runEnd: Int, after: (word: String, index: Int), output: inout [String]) -> Int {
        let w = after.word.lowercased()
        let label = (w.hasPrefix("a") ? "AM" : "PM")
        output.append(" " + label)
        var next = after.index + 1
        if w == "a" || w == "p" {
            next = after.index + 3
            // "p.m." keeps nothing of its dots; a sentence-ending dot after "m" survives as the next token.
            if next < tokens.count, tokens[next].text.hasPrefix(".") {
                let rest = String(tokens[next].text.dropFirst())
                // "p.m." followed by more text: the last dot was part of the abbreviation unless the text ends
                // there or a new sentence starts.
                let isEnd = next == tokens.count - 1 && rest.trimmingCharacters(in: .whitespaces).isEmpty
                let newSentence = next + 1 < tokens.count && tokens[next + 1].isWord
                    && tokens[next + 1].text.first?.isUppercase == true
                output.append(isEnd || newSentence ? "." + rest : rest)
                next += 1
            }
        }
        return next
    }

    static func emit(
        _ text: String, tokens: [Token], runEnd: Int, output: inout [String], after: (word: String, index: Int)?,
        isTime: Bool
    ) -> Int {
        output.append(text)
        if isTime, let a = after, isAmPm(a.word.lowercased(), tokens: tokens, afterIndex: a.index) {
            return appendAmPm(tokens: tokens, runEnd: runEnd, after: a, output: &output)
        }
        return runEnd
    }

    /// "point five", "point one four": the digits after "point" (single number words 0-9 only).
    static func decimalDigits(_ tokens: [Token], from pointIndex: Int) -> (digits: String, end: Int)? {
        var digits = ""
        var i = pointIndex
        var end = pointIndex + 1
        while let n = nextWord(tokens, after: i), let d = units[n.word.lowercased()] {
            digits += String(d)
            i = n.index
            end = n.index + 1
        }
        if digits.isEmpty, let n = nextWord(tokens, after: pointIndex) {
            let c = chunks([n.word.lowercased()])
            if c.count == 1, !c[0].ordinal, c[0].value < 100 { return (String(c[0].value), n.index + 1) }
        }
        return digits.isEmpty ? nil : (digits, end)
    }

    /// "... dollars and fifty cents": the cents value and the index after "cents".
    static func centsAfter(_ tokens: [Token], from dollarsIndex: Int) -> (value: Int, end: Int)? {
        guard let and = nextWord(tokens, after: dollarsIndex), and.word.lowercased() == "and" else { return nil }
        var words: [String] = []
        var i = and.index
        var last = and.index
        while let n = nextWord(tokens, after: i), isNumberWord(n.word.lowercased()) {
            words.append(n.word.lowercased())
            i = n.index
            last = n.index
        }
        guard !words.isEmpty, let c = nextWord(tokens, after: last), c.word.lowercased().hasPrefix("cent") else { return nil }
        let parts = chunks(words)
        guard parts.count == 1, parts[0].value < 100, !parts[0].ordinal else { return nil }
        return (parts[0].value, c.index + 1)
    }

    /// Removes a trailing "a " / "one " already copied to the output ("a hundred dollars" -> "$100").
    static func dropArticle(before index: Int, in output: inout [String], tokens: [Token]) {
        guard output.count >= 2, output[output.count - 1].allSatisfy({ $0 == " " }) else { return }
        let w = output[output.count - 2].lowercased()
        guard w == "a" || w == "one" else { return }
        output.removeLast(2)
    }
}
