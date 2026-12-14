import Foundation
import SwiftUI
import os

/// Titles, speaker names and summaries for file transcripts. Lives beside FlowFilesStore; state
/// is persisted per transcription in FlowFileExtrasStore.
@MainActor
final class FlowFileNotes: ObservableObject {
    static let shared = FlowFileNotes()

    enum SummaryState: Equatable {
        case idle
        case running(step: Int, total: Int, label: String)
        case failed(String)
    }

    @Published private(set) var summaryState: [UUID: SummaryState] = [:]
    /// Bumped whenever any extras change, so views re-read them.
    @Published private(set) var revision = 0

    private var cache: [UUID: FlowFileExtras] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "FlowFileNotes")

    /// Recordings shorter than this don't get an automatic summary.
    static let autoSummaryMinimumSeconds: TimeInterval = 90

    // MARK: Read / write

    func extras(for transcriptionID: UUID?) -> FlowFileExtras {
        guard let transcriptionID else { return FlowFileExtras() }
        if let cached = cache[transcriptionID] { return cached }
        let loaded = FlowFileExtrasStore.load(transcriptionID) ?? FlowFileExtras()
        cache[transcriptionID] = loaded
        return loaded
    }

    func update(_ transcriptionID: UUID, _ change: (inout FlowFileExtras) -> Void) {
        var value = extras(for: transcriptionID)
        change(&value)
        cache[transcriptionID] = value
        FlowFileExtrasStore.save(value, for: transcriptionID)
        revision += 1
    }

    /// The name shown for a job: the user's title, else the generated one, else the file name.
    func displayTitle(for job: FlowFileJob) -> String {
        let value = extras(for: job.transcriptionID)
        if let title = value.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return (job.filename as NSString).deletingPathExtension
    }

    func rename(_ job: FlowFileJob, to title: String) {
        guard let id = job.transcriptionID else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id) {
            $0.title = trimmed.isEmpty ? nil : trimmed
            $0.titleIsCustom = !trimmed.isEmpty
        }
    }

    func renameSpeaker(_ job: FlowFileJob, speaker: Int, to name: String) {
        guard let id = job.transcriptionID else { return }
        update(id) { $0.speakerNames[speaker] = name.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: Summary

    /// Called by FlowFilesStore when a file finishes transcribing.
    func fileFinished(_ job: FlowFileJob) {
        guard FlowFilesSettings.autoSummary, (job.audioDuration ?? 0) >= Self.autoSummaryMinimumSeconds
        else { return }
        summarize(job)
    }

    func isSummarizing(_ job: FlowFileJob) -> Bool {
        guard let id = job.transcriptionID, case .running = summaryState[id] else { return false }
        return true
    }

    func cancelSummary(_ job: FlowFileJob) {
        guard let id = job.transcriptionID else { return }
        tasks[id]?.cancel()
        tasks[id] = nil
        summaryState[id] = .idle
    }

    func summarize(_ job: FlowFileJob, style: FlowSummaryStyle = .current, model: String = FlowSummarizer.model) {
        guard let id = job.transcriptionID,
            let transcription = FlowFilesStore.shared.transcription(for: job)
        else { return }
        tasks[id]?.cancel()
        let value = extras(for: id)
        let transcript = value.hasSpeakers
            ? value.labeledTranscript(cleaned: true) : FlowFilesStore.bestText(for: transcription)
        let speakerNote = value.hasSpeakers ? Self.speakerNote(value) : nil
        let needsTitle = !(value.titleIsCustom ?? false)
        summaryState[id] = .running(step: 0, total: 1, label: "Starting...")

        tasks[id] = Task { [weak self] in
            do {
                let summary = try await FlowSummarizer.summarize(
                    transcript: transcript, speakerNote: speakerNote, style: style, model: model
                ) { step, total, label in
                    self?.summaryState[id] = .running(step: step, total: total, label: label)
                }
                try Task.checkCancellation()
                var title: String?
                if needsTitle {
                    self?.summaryState[id] = .running(step: 1, total: 1, label: "Naming it...")
                    title = try? await FlowSummarizer.title(for: summary, model: model)
                }
                guard let self else { return }
                self.update(id) {
                    $0.summary = summary
                    $0.summaryStyle = style.rawValue
                    $0.summaryModel = model
                    $0.summaryCreatedAt = Date()
                    $0.summaryError = nil
                    if let title, !(($0.titleIsCustom) ?? false) { $0.title = title }
                }
                self.summaryState[id] = .idle
            } catch is CancellationError {
                self?.summaryState[id] = .idle
            } catch {
                self?.logger.error("Summary failed: \(error.localizedDescription, privacy: .public)")
                self?.summaryState[id] = .failed(error.localizedDescription)
            }
            self?.tasks[id] = nil
        }
    }

    /// Tells the model who talks most, so it can tell the teacher from students.
    private static func speakerNote(_ value: FlowFileExtras) -> String {
        var words: [Int: Int] = [:]
        for turn in value.turns { words[turn.speaker, default: 0] += turn.text.split(separator: " ").count }
        let total = max(1, words.values.reduce(0, +))
        let parts = words.sorted { $0.value > $1.value }.map {
            "\(value.name(for: $0.key)) \(Int((Double($0.value) / Double(total) * 100).rounded()))%"
        }
        return "Speakers are labeled. Share of words spoken: \(parts.joined(separator: ", ")). "
            + "In a class, the one who talks most is usually the teacher."
    }
}
