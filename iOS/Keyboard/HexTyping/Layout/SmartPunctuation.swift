import UIKit

/// Smart quotes and dashes as Apple's keyboard types them (black box, iOS 27.2 simulator, in a
/// UITextView with each trait on and off, and in a text field):
/// - The ' and " keys type an opening quote at the start, after a space or a new line, after
///   ( [ { or after an opening quote (‘Hi’, (“ok”), ‘“b”’), else a closing one (it’s, 5’9”).
/// - The keys' language picks the marks (`SmartQuotes.forLanguage`), as each of Apple's
///   keyboards does: „ “ and ‚ ‘ in German (Swiss too, the apostrophe key typing ‘ even in a
///   word), « » with no-break spaces inside in French (France, Canada and Switzerland), „ ”
///   and ‚ ’ in Polish, « » without spaces in Norwegian, Russian and Ukrainian, ” and ’ both
///   opening and closing in Swedish (”Hej” sa hon, ’ok’), and “ ” and
///   ‘ ’ in English, Spanish, Italian, Portuguese and Romanian. Serbian, which the simulator
///   has no keyboard for, gets those too.
/// - Autocorrect's and suggestions' apostrophes (don’t, I’d) are ’.
/// - A hyphen typed after a hyphen makes the two an em dash (a--b is a—b, a third stays a hyphen:
///   a—-b); delete then takes the dash whole.
/// A field's `smartQuotesType` and `smartDashesType` of `.no` turn each off, as there;
/// `.default` follows Smart Punctuation, which a keyboard can't read, so it counts as on, its
/// default. `smartInsertDeleteType` changed nothing Apple's keyboard types: a suggestion's
/// space went before , . ? ! ; : ) with it off too.
nonisolated struct SmartQuotes: Equatable, Sendable {
    let openDouble: String
    let closeDouble: String
    let openSingle: String
    let closeSingle: String

    static let english = SmartQuotes(openDouble: "\u{201C}", closeDouble: "\u{201D}", openSingle: "\u{2018}", closeSingle: "\u{2019}")
    static let german = SmartQuotes(openDouble: "\u{201E}", closeDouble: "\u{201C}", openSingle: "\u{201A}", closeSingle: "\u{2018}")
    static let french = SmartQuotes(openDouble: "\u{00AB}\u{00A0}", closeDouble: "\u{00A0}\u{00BB}", openSingle: "\u{2018}", closeSingle: "\u{2019}")
    static let polish = SmartQuotes(openDouble: "\u{201E}", closeDouble: "\u{201D}", openSingle: "\u{201A}", closeSingle: "\u{2019}")
    static let swedish = SmartQuotes(openDouble: "\u{201D}", closeDouble: "\u{201D}", openSingle: "\u{2019}", closeSingle: "\u{2019}")
    static let guillemets = SmartQuotes(openDouble: "\u{00AB}", closeDouble: "\u{00BB}", openSingle: "\u{2018}", closeSingle: "\u{2019}")

    static func forLanguage(_ language: KeyboardLanguage) -> SmartQuotes {
        switch language {
        case .german: .german
        case .french, .frenchCanadian, .frenchSwiss: .french
        case .polish: .polish
        case .swedish: .swedish
        case .norwegian, .russian, .ukrainian: .guillemets
        default: .english
        }
    }
}

nonisolated enum SmartPunctuation {
    static let apostrophe = "\u{2019}"
    static let emDash = "\u{2014}"

    /// Core clause-closing marks that always attach directly to a preceding word:
    /// `, . ! ? ; : )`. Shared source of truth for suggestion space dropping, word-ending
    /// autocorrect, retroactive repair endings, swipe joiners, and smart-space closing marks.
    static let clauseClosing: Set<Character> = [",", ".", "!", "?", ";", ":", ")"]
    static let wordEnders: Set<Character> = clauseClosing.union(["\""])
    static let swipeJoiners: Set<Character> = clauseClosing.union(["]", "}", "'", "’", "”", "»", "›", "-", "/"])
    static let closingMarks: Set<Character> = clauseClosing.union(["]", "}", "\"", "'", "»", "…"])

    /// `.default` (Smart Punctuation, on unless you turned it off) and `.yes` are on.
    static func isOn(_ type: UITextSmartQuotesType?) -> Bool {
        type == .default || type == .yes
    }

    static func isOn(_ type: UITextSmartDashesType?) -> Bool {
        type == .default || type == .yes
    }

    /// Whether typing `"` after `plainBefore` closes an already-open quote rather than
    /// starting a new quoted span. Tracks quote depth from opening positions so an earlier
    /// inch/ditto mark (e.g. `5" tall, “hello`) does not flip quote parity.
    static func closesOpenDoubleQuote(in plainBefore: String?) -> Bool {
        guard let plainBefore, !plainBefore.isEmpty else { return false }
        var openDouble = 0
        var previous: Character?
        for ch in plainBefore {
            if ch == "\"" {
                if openDouble > 0 {
                    if previous == nil || previous!.isWhitespace || "([{".contains(previous!) {
                        openDouble += 1
                    } else {
                        openDouble -= 1
                    }
                } else {
                    let attachesLeft = previous.map { $0.isLetter || $0.isNumber || ".,!?)]}'".contains($0) } ?? false
                    if !attachesLeft { openDouble = 1 }
                }
            } else if ch == "«" || ch == "‹" {
                openDouble += 1
            } else if (ch == "»" || ch == "›") && openDouble > 0 {
                openDouble -= 1
            }
            previous = ch
        }
        return openDouble > 0
    }

    /// Whether a quote after `previous` opens: at the start, after a space or a new line, a
    /// bracket, or the language's own opening quotes (German's closing “ is English's opening).
    static func opens(after previous: Character?, quotes: SmartQuotes) -> Bool {
        guard let previous else { return true }
        return previous.isWhitespace || "([{".contains(previous)
            || previous == quotes.openDouble.first || previous == quotes.openSingle.first
    }

    /// `text` with its straight quotes curled, `previous` being the character before it: an
    /// apostrophe between letters is ’ (`apostrophe`), any other quote opens or closes by
    /// what comes before it.
    static func curled(_ text: String, after previous: Character?, quotes: SmartQuotes) -> String {
        guard text.contains(where: { $0 == "'" || $0 == "\"" }) else { return text }
        var out = ""
        var last = previous
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            let piece: String
            switch character {
            case "'":
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                if characters.count > 1, last?.isLetter == true, next?.isLetter == true {
                    piece = apostrophe
                } else {
                    piece = opens(after: last, quotes: quotes) ? quotes.openSingle : quotes.closeSingle
                }
            case "\"":
                piece = opens(after: last, quotes: quotes) ? quotes.openDouble : quotes.closeDouble
            default:
                piece = String(character)
            }
            out += piece
            last = piece.last
        }
        return out
    }

    /// The text as the keys reason about it: curly quotes straight again, one character for
    /// one, so counts still match the field.
    static func plain(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x2018...0x201E).contains($0.value) }) else { return text }
        return String(text.map { character -> Character in
            switch character {
            case "\u{2018}", "\u{2019}", "\u{201A}": "'"
            case "\u{201C}", "\u{201D}", "\u{201E}": "\""
            default: character
            }
        })
    }
}

extension KeyboardTextTarget {
    var smartQuotesType: UITextSmartQuotesType? { nil }
    var smartDashesType: UITextSmartDashesType? { nil }
}


