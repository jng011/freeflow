import Foundation

/// A dictionary word/phrase. With a replacement, matches of `phrase` become `replacement`;
/// without one, matches are re-cased to the exact spelling of `phrase`.
public struct FFDictionaryEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var phrase: String
    public var replacement: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), phrase: String, replacement: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.phrase = phrase
        let trimmed = replacement?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.replacement = (trimmed?.isEmpty ?? true) ? nil : trimmed
        self.createdAt = createdAt
    }
}

/// Personal dictionary: JSON in the group container. Mutations post Note.dictionaryChanged.
public final class FFDictionaryStore: Sendable {
    public static let shared = FFDictionaryStore()
    public let url: URL

    public init(url: URL = FFGroup.fileURL(FFConstants.Files.dictionary)) {
        self.url = url
    }

    /// All entries, oldest first.
    public func load() -> [FFDictionaryEntry] {
        guard let data = FFGroup.coordinatedRead(url) else { return [] }
        return ((try? JSONDecoder().decode([FFDictionaryEntry].self, from: data)) ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    public func save(_ entries: [FFDictionaryEntry]) {
        if let data = try? JSONEncoder().encode(entries) {
            FFGroup.coordinatedWrite(data, to: url)
        }
        FFDarwin.post(FFConstants.Note.dictionaryChanged)
    }

    @discardableResult
    public func add(phrase: String, replacement: String? = nil) -> FFDictionaryEntry? {
        let clean = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let entry = FFDictionaryEntry(phrase: clean, replacement: replacement)
        var entries = load()
        entries.removeAll { $0.phrase.caseInsensitiveCompare(clean) == .orderedSame }
        entries.append(entry)
        save(entries)
        return entry
    }

    public func update(_ entry: FFDictionaryEntry) {
        var entries = load()
        if let i = entries.firstIndex(where: { $0.id == entry.id }) { entries[i] = entry } else { entries.append(entry) }
        save(entries)
    }

    public func delete(id: UUID) {
        var entries = load()
        entries.removeAll { $0.id == id }
        save(entries)
    }

    /// Words to hand to cleanup as custom vocabulary (replacement when set, else phrase).
    public func vocabulary() -> [String] {
        Self.vocabulary(for: load())
    }

    /// Applies all entries to `text` (case-insensitive, whole-word).
    public func applyReplacements(_ text: String) -> String {
        Self.applyReplacements(text, entries: load())
    }

    public static func vocabulary(for entries: [FFDictionaryEntry]) -> [String] {
        var seen = Set<String>()
        return entries.compactMap { e in
            let word = e.replacement ?? e.phrase
            return seen.insert(word.lowercased()).inserted ? word : nil
        }
    }

    public static func applyReplacements(_ text: String, entries: [FFDictionaryEntry]) -> String {
        guard !text.isEmpty, !entries.isEmpty else { return text }
        var result = text
        // Longest phrases first so "New York City" wins over "New York".
        for entry in entries.sorted(by: { $0.phrase.count > $1.phrase.count }) {
            let phrase = entry.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { continue }
            let target = entry.replacement ?? phrase
            let escaped = NSRegularExpression.escapedPattern(for: phrase)
            let lead = phrase.first.map { $0.isLetter || $0.isNumber } == true ? "(?<![\\p{L}\\p{N}])" : ""
            let trail = phrase.last.map { $0.isLetter || $0.isNumber } == true ? "(?![\\p{L}\\p{N}])" : ""
            guard let regex = try? NSRegularExpression(pattern: lead + escaped + trail, options: [.caseInsensitive]) else {
                continue
            }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(
                in: result, options: [], range: range, withTemplate: NSRegularExpression.escapedTemplate(for: target))
        }
        // Sound-alikes ("Jon Smyth" for "John Smith"): of the phrase, and of the written form when it differs.
        var pairs: [(phrase: String, target: String)] = []
        for entry in entries {
            let phrase = entry.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { continue }
            let target = entry.replacement?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? phrase
            pairs.append((phrase, target))
            if target != phrase { pairs.append((target, target)) }
        }
        return FFDictionaryFuzzy.apply(result, entries: pairs)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
