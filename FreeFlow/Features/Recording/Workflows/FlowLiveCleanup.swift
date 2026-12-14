import Foundation

/// Cleans up text while the person is still talking, the way Free Flow formats
/// behind the transcriber: text the streaming transcriber has locked in is buffered until it ends a
/// sentence and has enough words, then cleaned with the last ~500 characters of
/// already-cleaned text as fixed context. At release only the remainder is left.
/// Any failure turns it off for this dictation, and the normal full cleanup runs.
@MainActor
final class FlowLiveCleanup {
    typealias Cleaner = (_ text: String, _ preceding: String) async throws -> String

    private static let minimumWords = 12
    private static let contextCharacters = 500
    private static let finishTimeout: TimeInterval = 4

    private let cleaner: Cleaner
    private var pendingRaw = ""
    private var cleanedParts: [String] = []
    private var chain: Task<Void, Never>?
    private var failed = false

    init(cleaner: @escaping Cleaner) {
        self.cleaner = cleaner
    }

    func receive(_ locked: String) {
        guard !failed else { return }
        pendingRaw = pendingRaw.isEmpty ? locked : pendingRaw + " " + locked
        let trimmed = pendingRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WordCounter.count(in: trimmed) >= Self.minimumWords,
            let last = trimmed.last, ".?!".contains(last)
        else { return }
        let piece = trimmed
        pendingRaw = ""
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            guard let self, !self.failed else { return }
            let preceding = String(self.cleanedParts.joined(separator: " ").suffix(Self.contextCharacters))
            do {
                let cleaned = try await self.cleaner(piece, preceding)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty { self.failed = true } else { self.cleanedParts.append(cleaned) }
            } catch {
                self.failed = true
            }
        }
    }

    /// Waits briefly for in-flight cleanup. Returns the cleaned text so far and the
    /// raw text still to clean, or nil when the normal full cleanup should run.
    func finish(tail: String) async -> (cleanedPrefix: String, rawRemainder: String)? {
        if let chain {
            let finished = await withTaskGroup(of: Bool.self) { group -> Bool in
                group.addTask { await chain.value; return true }
                group.addTask {
                    try? await Task.sleep(for: .seconds(Self.finishTimeout))
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            if !finished { failed = true }
        }
        guard !failed, !cleanedParts.isEmpty else { return nil }
        let remainder = [pendingRaw, tail]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return (cleanedParts.joined(separator: " "), remainder)
    }
}

