import Foundation

/// The cleanup passes that need no model, shared by the app (`FFCleanupPipeline`, before and around AI
/// cleanup) and the keyboard (its own Parakeet dictations, which get no AI cleanup: S1-mini stays in the app).
///
///     FFDeterministicCleanup.run("Um, call me at five, scratch that, six.")  // "Call me at 6."
public enum FFDeterministicCleanup {
    /// Raw Parakeet text -> filler-free text with explicit "scratch that" commands applied (the AI's input).
    public static func prepare(_ text: String) -> String {
        FFBacktrack.apply(to: FFTranscriptFilter.filter(text))
    }

    /// Everything without a model: fillers, backtrack, dictionary, spoken numbers and email addresses.
    /// Empty when only fillers were said.
    public static func run(_ raw: String, dictionary: FFDictionaryStore = .shared) -> String {
        let prepared = dictionary.applyReplacements(prepare(raw))
        guard prepared.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        var final = FFCleanupNumbers.normalize(prepared)
        if FFBacktrack.containsCommand(final) { final = FFBacktrack.apply(to: final) }
        return FFCleanupEmail.normalize(final)
    }
}
