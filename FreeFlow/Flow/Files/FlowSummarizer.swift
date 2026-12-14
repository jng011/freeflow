import Foundation
import os

/// What kind of summary to write for a file transcript.
enum FlowSummaryStyle: String, CaseIterable, Identifiable {
    case lectureNotes, studyGuide, brief, meeting

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lectureNotes: return "Lecture notes"
        case .studyGuide: return "Study guide"
        case .brief: return "Short summary"
        case .meeting: return "Meeting notes"
        }
    }

    var subtitle: String {
        switch self {
        case .lectureNotes: return "Topics, key ideas, definitions, examples"
        case .studyGuide: return "Notes plus likely test questions"
        case .brief: return "One paragraph and the main points"
        case .meeting: return "Decisions, action items, open questions"
        }
    }

    static var current: FlowSummaryStyle {
        UserDefaults.standard.string(forKey: FlowFilesSettings.summaryStyleKey).flatMap(Self.init(rawValue:))
            ?? .lectureNotes
    }

    /// Instructions for the final, whole-recording pass.
    var finalInstructions: String {
        switch self {
        case .lectureNotes:
            return """
                Write clear, well-organized lecture notes in Markdown:
                - Start with a 2-3 sentence overview of what the class covered.
                - Then one "## " section per topic, in the order taught. Under each: the key ideas as bullets, \
                every definition, formula, equation, unit and worked example exactly as given, and anything \
                the teacher stressed ("this will be on the test", "remember this", repeated points).
                - End with "## Announcements & homework" (due dates, assignments, test dates). Leave it out \
                if there were none.
                """
        case .studyGuide:
            return """
                Write a study guide in Markdown:
                - "## Overview": 2-3 sentences.
                - "## Key concepts": each concept with a one-line explanation; include every definition, \
                formula, equation and unit exactly as given.
                - "## Worked examples": each example problem and how it was solved, step by step.
                - "## What the teacher emphasized": anything stressed or repeated.
                - "## Practice questions": 5-8 questions a test on this lesson would likely ask, each with \
                a short answer.
                - "## Announcements & homework" if any were mentioned.
                """
        case .brief:
            return """
                Write a short summary in Markdown: one paragraph of 3-5 sentences, then "## Main points" \
                with 4-7 bullets. Keep every important number, name and date.
                """
        case .meeting:
            return """
                Write meeting notes in Markdown: "## Summary" (2-4 sentences), "## Decisions", \
                "## Action items" (who does what, by when, when said), "## Open questions". Omit empty sections.
                """
        }
    }
}

enum FlowSummarizer {
    private static let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "FlowSummary")

    /// Chat models that can summarize (S1-mini is a single-task normalizer, not a chat model).
    static func isUsable(_ model: String) -> Bool { !FlowOllama.isS1Mini(model) }

    static var model: String {
        let stored = UserDefaults.standard.string(forKey: FlowFilesSettings.summaryModelKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !stored.isEmpty, isUsable(stored) { return stored }
        let cleanup = FlowOllama.model
        return isUsable(cleanup) ? cleanup : "gemma4:e4b-it-qat"
    }

    private static let baseRules = """
        You turn a transcript of a recording (often a class lecture) into notes. The transcript is \
        machine-generated: expect misheard words. Fix an obviously misheard technical term only when \
        context makes it certain; otherwise keep it. Never invent facts, numbers or examples that are not \
        in the transcript. Write in the same language as the transcript. Do not use em dashes. \
        Output only the notes, no preamble.
        """

    /// ~2,200 words per part keeps each request well inside a small model's context window.
    private static let partWords = 2200

    /// Summarizes `transcript`. Long recordings are summarized part by part, then merged.
    /// `progress` gets (step, totalSteps, label).
    static func summarize(
        transcript: String,
        speakerNote: String?,
        style: FlowSummaryStyle = .current,
        model: String = FlowSummarizer.model,
        progress: @escaping @MainActor (Int, Int, String) -> Void
    ) async throws -> String {
        let extra = UserDefaults.standard.string(forKey: FlowFilesSettings.summaryInstructionsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let extraBlock = extra.isEmpty ? "" : "\n\nAlso follow these instructions from the user:\n\(extra)"
        let speakers = speakerNote.map { "\n\n\($0)" } ?? ""
        let parts = split(transcript)
        let start = Date()

        if parts.count == 1 {
            await progress(1, 1, "Summarizing...")
            let text = try await FlowOllama.chat(
                systemPrompt: baseRules + "\n\n" + style.finalInstructions + extraBlock,
                userPrompt: "TRANSCRIPT\(speakers)\n\n\(parts[0])",
                model: model, timeout: 300, numCtx: 8192, maxTokens: 2048)
            logger.notice("Summary in \(Date().timeIntervalSince(start), format: .fixed(precision: 1), privacy: .public)s")
            return text
        }

        // Map: detailed notes per part, nothing dropped.
        var notes: [String] = []
        for (i, part) in parts.enumerated() {
            await progress(i + 1, parts.count + 1, "Reading part \(i + 1) of \(parts.count)...")
            let partNotes = try await FlowOllama.chat(
                systemPrompt: baseRules + """


                    This is part \(i + 1) of \(parts.count) of one recording. Write detailed bullet notes for \
                    this part only, in the order things were said: every topic, definition, formula, \
                    equation, number, worked example, and anything stressed or assigned (homework, due \
                    dates, tests). These notes will be merged later, so keep detail rather than summarizing \
                    it away.
                    """,
                userPrompt: "TRANSCRIPT PART \(i + 1)/\(parts.count)\(speakers)\n\n\(part)",
                model: model, timeout: 300, numCtx: 8192, maxTokens: 1400)
            notes.append("PART \(i + 1)\n\(partNotes)")
        }

        // Reduce: one set of notes in the chosen style.
        await progress(parts.count + 1, parts.count + 1, "Writing the summary...")
        let text = try await FlowOllama.chat(
            systemPrompt: baseRules + "\n\nYou are given notes taken on consecutive parts of one recording. "
                + "Merge them into one document, removing repetition across parts.\n\n" + style.finalInstructions
                + extraBlock,
            userPrompt: notes.joined(separator: "\n\n"),
            model: model, timeout: 420, numCtx: 16384, maxTokens: 3000)
        logger.notice(
            "Summary (\(parts.count, privacy: .public) parts) in \(Date().timeIntervalSince(start), format: .fixed(precision: 1), privacy: .public)s"
        )
        return text
    }

    /// A short, specific name for the recording, from its summary (like "Stoichiometry and Limiting Reagents").
    static func title(for summary: String, model: String = FlowSummarizer.model) async throws -> String {
        let raw = try await FlowOllama.chat(
            systemPrompt: """
                Give this recording a short, specific title of 3 to 7 words in Title Case, naming the main \
                subject (for a class: the lesson topic). No quotes, no trailing punctuation, no words like \
                "Lecture", "Recording", "Summary" or "Notes" unless needed. Output only the title.
                """,
            userPrompt: String(summary.prefix(6000)), model: model, timeout: 60, numCtx: 4096, maxTokens: 24)
        let line = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? raw
        let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'*#`.:"))
        guard !cleaned.isEmpty, cleaned.count <= 80 else { throw FlowOllama.OllamaError.empty }
        return cleaned
    }

    /// Splits at paragraph (speaker turn) boundaries into parts of about `partWords` words.
    private static func split(_ text: String) -> [String] {
        let blocks = text.components(separatedBy: "\n\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var parts: [String] = []
        var current: [String] = []
        var count = 0
        for block in blocks {
            let words = block.split(whereSeparator: \.isWhitespace).count
            if count + words > partWords, !current.isEmpty {
                parts.append(current.joined(separator: "\n\n"))
                current = []
                count = 0
            }
            if words > partWords {
                // One huge block (no speaker turns): cut it by sentences.
                var piece = ""
                var pieceCount = 0
                block.enumerateSubstrings(in: block.startIndex..., options: .bySentences) { sentence, _, _, _ in
                    guard let sentence else { return }
                    let n = sentence.split(whereSeparator: \.isWhitespace).count
                    if pieceCount + n > partWords, !piece.isEmpty {
                        parts.append(piece)
                        piece = ""
                        pieceCount = 0
                    }
                    piece += sentence
                    pieceCount += n
                }
                if !piece.isEmpty {
                    current = [piece]
                    count = pieceCount
                }
            } else {
                current.append(block)
                count += words
            }
        }
        if !current.isEmpty { parts.append(current.joined(separator: "\n\n")) }
        return parts.isEmpty ? [text] : parts
    }
}
