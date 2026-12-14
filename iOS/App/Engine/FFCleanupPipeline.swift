import Foundation

/// Raw Parakeet text -> the text that gets inserted. Called by `FFSessionEngine` at every stop.
///
/// 1. Deterministic pre-pass (always): bracketed hallucinations and fillers out (`FFTranscriptFilter`, incl.
///    "ah" and comma-set "you know"), explicit "scratch that" / "never mind" applied (`FFBacktrack`, which also
///    swaps in a short correction: "for Monday, scratch that, Tuesday" -> "for Tuesday"), dictionary.
/// 2. AI cleanup (S1-mini or Apple Intelligence, `FFCleanup`) within `FFCleanup.budget`; a cut-off last
///    sentence is kept as spoken; the guard rejects output that isn't a cleaned version of the input.
/// 3. Spoken numbers to digits (`FFCleanupNumbers`), on the AI output or, with cleanup off / failed, on the
///    deterministic text. S1-mini gets the words, not digits: it was trained on spoken numbers and drops words
///    around pre-normalised ones ("plus a 3% fee" -> "plus a 3%").
@MainActor
enum FFCleanupPipeline {
    /// At or under this many words no AI cleanup runs.
    static let deterministicOnlyMaxWords = 3

    /// Raw Parakeet text -> filler-free text with explicit "scratch that" commands applied (the AI's input).
    nonisolated static func prepare(_ text: String) -> String {
        FFDeterministicCleanup.prepare(text)
    }

    /// What is inserted when no AI runs (cleanup off, unavailable, too slow or rejected).
    nonisolated static func deterministic(_ text: String) -> String {
        FFCleanupEmail.normalize(FFCleanupNumbers.normalize(prepare(text)))
    }

    static func run(
        raw: String, output: FFStreamingTranscriber.Output, liveCleanup: FFLiveCleanup?, spelledNumbers: Bool
    ) async -> (String, FFTiming.Cleanup) {
        let dictionary = FFDictionaryStore.shared
        let vocabulary = dictionary.vocabulary()
        var prepared = dictionary.applyReplacements(prepare(raw))
        // Only fillers were said ("Um, uh."): nothing to insert, and nothing for a model to invent text from.
        if !prepared.contains(where: { $0.isLetter || $0.isNumber }) { prepared = "" }
        let fallback = FFCleanupNumbers.normalize(prepared)
        var final = fallback
        var kind = FFTiming.Cleanup.deterministic
        let backend = FFCleanup.activeBackend
        let deadline = Date().addingTimeInterval(FFCleanup.budget(words: FFWordCounter.count(in: raw)))
        func remaining() -> TimeInterval { max(0.3, deadline.timeIntervalSinceNow) }
        func failure() -> FFTiming.Cleanup { FFCleanup.lastResponseTimedOut ? .timeout : .rejected }
        // Three words or fewer: deterministic rules only (the Mac's TranscriptionPipeline): a model can't
        // improve "Sounds good." and only adds latency.
        let shortEnough = FFWordCounter.count(in: prepared) <= Self.deterministicOnlyMaxWords
        if backend != .off, !prepared.isEmpty, !shortEnough {
            let live = !output.stable.isEmpty ? await liveCleanup?.finish(tail: output.tail, timeout: remaining() - 0.3) : nil
            if var live {
                // Most of it was cleaned while the person talked; clean only the rest.
                live.rawRemainder = FFTranscriptFilter.filter(live.rawRemainder)
                // "Scratch that" right after the cleaned part takes back its last sentence.
                if let crossed = FFBacktrack.applyAcrossBoundary(
                    cleanedStart: live.cleanedPrefix, rawRest: live.rawRemainder), !crossed.rest.isEmpty
                {
                    live = (crossed.start, crossed.rest)
                }
                var tail = ""
                kind = backend == .s1Mini ? .s1Live : .fmLive
                if !live.rawRemainder.isEmpty {
                    let rest = dictionary.applyReplacements(FFBacktrack.apply(to: live.rawRemainder))
                    if !rest.isEmpty {
                        if let cleaned = await FFCleanup.clean(
                            rest, vocabulary: vocabulary, preceding: String(live.cleanedPrefix.suffix(500)),
                            timeout: remaining(), spelledNumbers: spelledNumbers)
                        {
                            tail = cleaned
                        } else {
                            tail = rest
                            kind = failure()
                        }
                    }
                }
                final = FFCleanupNumbers.normalize(
                    dictionary.applyReplacements([live.cleanedPrefix, tail].filter { !$0.isEmpty }.joined(separator: " ")))
            } else {
                // A live-cleanup chunk still generating is no longer needed: free the model for the full pass.
                if liveCleanup != nil { FFCleanup.cancel() }
                if let cleaned = await FFCleanup.clean(
                    prepared, vocabulary: vocabulary, timeout: remaining(), spelledNumbers: spelledNumbers)
                {
                    final = dictionary.applyReplacements(cleaned)
                    kind = backend == .s1Mini ? .s1 : .fm
                } else {
                    kind = failure()
                }
            }
        }
        // Backtrack again on the final text (the Mac's guarantee): an explicit command never reaches the paste,
        // whether or not cleanup ran or kept it.
        if FFBacktrack.containsCommand(final) { final = FFBacktrack.apply(to: final) }
        // Spoken email addresses ("john dot smith at gmail dot com"), whichever path produced the text.
        final = FFCleanupEmail.normalize(final)
        return (final, kind)
    }
}
