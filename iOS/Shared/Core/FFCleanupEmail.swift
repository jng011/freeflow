import Foundation

/// Spoken email addresses to written ones, deterministic (runs with cleanup Off and after AI cleanup):
/// "john dot smith at gmail dot com" / Parakeet's "John.smith at gmail.com" -> "john.smith@gmail.com".
///
/// "at" is an ordinary word, so a match needs the address to look like one: a user name with a dot,
/// underscore or digit ("j.smith", "sam_22") and any domain, or a one-word user name at a common mail
/// provider ("sam at gmail.com"). "Look at apple.com" and "I work at acme.io" stay as spoken.
public enum FFCleanupEmail {
    private static let tlds =
        "com|net|org|io|co|edu|gov|me|us|uk|ca|au|de|fr|nl|nz|ie|in|es|it|app|dev|ai|info|biz|xyz|email|mail"
    private static let providers: Set<String> = [
        "gmail", "googlemail", "yahoo", "outlook", "hotmail", "live", "msn", "icloud", "me", "mac", "aol",
        "proton", "protonmail", "pm", "gmx", "yandex", "fastmail", "hey", "zoho", "mail",
    ]
    /// One-word "user names" that are really the words before "at" in a sentence.
    private static let notUsers: Set<String> = [
        "look", "looked", "looking", "me", "him", "her", "us", "them", "it", "this", "that", "is", "are", "was",
        "be", "here", "there", "arrive", "arrived", "meet", "work", "works", "worked", "working", "sign",
        "signed", "log", "logged", "found", "find", "stay", "stayed", "available", "go", "went", "check",
        "and", "or", "but", "to", "me", "you", "i", "we", "they", "anyone", "someone", "everyone", "only",
    ]
    private static let separator = #"(?:\.|[ \t]+dot[ \t]+)"#
    private static let regex: NSRegularExpression? = {
        let user = #"([A-Za-z0-9][A-Za-z0-9_%+-]*(?:(?:\.|[ \t]+dot[ \t]+|[ \t]+underscore[ \t]+)[A-Za-z0-9_%+-]+)*)"#
        let domain = #"([A-Za-z0-9][A-Za-z0-9-]*(?:"# + separator + #"[A-Za-z0-9-]+)*"# + separator + "(?:" + tlds + "))"
        return try? NSRegularExpression(
            pattern: #"(?<![\w@.])"# + user + #"[ \t]+(?:at|@)[ \t]+"# + domain + #"(?![\w-])"#,
            options: [.caseInsensitive])
    }()

    public static func normalize(_ text: String) -> String {
        guard let regex, text.range(of: "at", options: .caseInsensitive) != nil else { return text }
        var out = text
        let ns = out as NSString
        for m in regex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let whole = Range(m.range, in: out), let u = Range(m.range(at: 1), in: out),
                let d = Range(m.range(at: 2), in: out)
            else { continue }
            let user = spoken(String(out[u]))
            let domain = spoken(String(out[d]))
            let base = domain.split(separator: ".").first.map(String.init) ?? ""
            let userLooksLikeOne = user.contains(where: { $0 == "." || $0 == "_" || $0.isNumber })
            guard userLooksLikeOne || (providers.contains(base) && !notUsers.contains(user)) else { continue }
            out.replaceSubrange(whole, with: user + "@" + domain)
        }
        return out
    }

    private static func spoken(_ part: String) -> String {
        part.replacingOccurrences(of: #"[ \t]+dot[ \t]+"#, with: ".", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"[ \t]+underscore[ \t]+"#, with: "_", options: [.regularExpression, .caseInsensitive])
            .lowercased()
    }
}
