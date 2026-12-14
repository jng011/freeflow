import AppKit
import SwiftUI

/// Opens a file transcript as its own resizable window (one per job), like a meeting note.
@MainActor
enum FlowFileDetailWindow {
    private static var windows: [UUID: NSWindow] = [:]
    private static var delegates: [UUID: Delegate] = [:]

    static func open(_ job: FlowFileJob) {
        if let window = windows[job.id] {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 520)
        window.title = FlowFileNotes.shared.displayTitle(for: job)
        window.contentView = NSHostingView(rootView: FlowFileDetailView(jobID: job.id))
        window.center()
        window.setFrameAutosaveName("FlowFileDetail")
        let delegate = Delegate(jobID: job.id)
        window.delegate = delegate
        delegates[job.id] = delegate
        windows[job.id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    fileprivate static func closed(_ id: UUID) {
        windows[id] = nil
        delegates[id] = nil
    }

    private final class Delegate: NSObject, NSWindowDelegate {
        let jobID: UUID
        init(jobID: UUID) { self.jobID = jobID }
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated { FlowFileDetailWindow.closed(jobID) }
        }
    }
}

struct FlowFileDetailView: View {
    let jobID: UUID

    @ObservedObject private var store = FlowFilesStore.shared
    @ObservedObject private var notes = FlowFileNotes.shared
    @State private var tab: Tab = .summary
    @State private var titleDraft = ""
    @State private var editingTitle = false
    @State private var showSpeakers = false
    @State private var search = ""
    @State private var myNotes = ""
    @State private var style = FlowSummaryStyle.current
    @State private var summaryModel = FlowSummarizer.model
    @State private var models: [String] = []
    @FocusState private var titleFocused: Bool
    @Namespace private var tabNamespace

    enum Tab: String, CaseIterable, Identifiable {
        case summary = "Summary", transcript = "Transcript", notes = "My notes", original = "Original"
        var id: String { rawValue }
    }

    private var job: FlowFileJob? { store.jobs.first { $0.id == jobID } }
    private var extras: FlowFileExtras { _ = notes.revision; return notes.extras(for: job?.transcriptionID) }
    private var transcription: Transcription? { job.flatMap { store.transcription(for: $0) } }

    var body: some View {
        Group {
            if let job {
                content(job)
            } else {
                Text("This file was removed.").flowText(.sm).foregroundStyle(FlowColor.foregroundTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(FlowColor.background)
        .sheet(isPresented: $showSpeakers) {
            if let job { FlowAssignSpeakersSheet(job: job) { showSpeakers = false } }
        }
        .task { await loadModels() }
    }

    private func content(_ job: FlowFileJob) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(job)
                .padding(.horizontal, 40)
                .padding(.top, 44)
            pills
                .padding(.horizontal, 40)
                .padding(.top, 20)
            Rectangle().fill(FlowColor.border).frame(height: 1)
            Group {
                switch tab {
                case .summary: summaryTab(job)
                case .transcript: transcriptTab
                case .notes: notesTab(job)
                case .original: originalTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            titleDraft = notes.displayTitle(for: job)
            myNotes = extras.notes ?? ""
        }
    }

    // MARK: Header

    private func header(_ job: FlowFileJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if editingTitle {
                    TextField("Untitled recording", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(FlowFont.serif(30))
                        .foregroundStyle(FlowColor.foreground)
                        .focused($titleFocused)
                        .onSubmit { commitTitle(job) }
                        .onExitCommand { editingTitle = false; titleDraft = notes.displayTitle(for: job) }
                        .onChange(of: titleDraft) { _, value in
                            let oneLine = value.replacingOccurrences(of: "\n", with: " ")
                            if oneLine.count > 120 || oneLine != value { titleDraft = String(oneLine.prefix(120)) }
                        }
                } else {
                    Text(notes.displayTitle(for: job))
                        .font(FlowFont.serif(30))
                        .foregroundStyle(FlowColor.foreground)
                        .lineLimit(2)
                        .onTapGesture(count: 2) { beginEditingTitle(job) }
                        .help("Double-click to rename")
                    Button { beginEditingTitle(job) } label: {
                        Image(systemName: "pencil").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(FlowColor.foregroundTertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Rename")
                }
                Spacer(minLength: 12)
                shareMenu(job)
            }
            HStack(spacing: 8) {
                Text(metaLine(job)).flowText(.sm).foregroundStyle(FlowColor.foregroundTertiary)
                if extras.hasSpeakers {
                    Button("Assign speakers") { showSpeakers = true }
                        .buttonStyle(FlowButtonStyle(variant: .ghost, size: .xs))
                }
            }
        }
    }

    private func metaLine(_ job: FlowFileJob) -> String {
        var parts: [String] = []
        let date = transcription?.timestamp ?? job.finishedAt ?? job.addedAt
        parts.append(date.formatted(date: .abbreviated, time: .shortened))
        if let duration = transcription?.duration ?? job.audioDuration, duration > 0 {
            parts.append(FlowFileFormat.duration(duration))
        }
        if extras.hasSpeakers { parts.append("\(extras.speakerCount) speakers") }
        let words = (transcription?.text ?? "").split(whereSeparator: \.isWhitespace).count
        if words > 0 { parts.append("\(words.formatted()) words") }
        return parts.joined(separator: " · ")
    }

    private func beginEditingTitle(_ job: FlowFileJob) {
        titleDraft = notes.displayTitle(for: job)
        editingTitle = true
        DispatchQueue.main.async { titleFocused = true }
    }

    private func commitTitle(_ job: FlowFileJob) {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { notes.rename(job, to: trimmed) }
        editingTitle = false
        NSApp.keyWindow?.title = notes.displayTitle(for: job)
    }

    private func shareMenu(_ job: FlowFileJob) -> some View {
        Menu {
            Button("Copy as Markdown") { FlowFileExporter.copy(markdown(job)) }
            Button("Copy summary") { FlowFileExporter.copy(extras.summary ?? "") }.disabled(extras.summary == nil)
            Button("Copy transcript") { FlowFileExporter.copy(transcriptText) }
            Divider()
            Button("Export...") {
                FlowFileExporter.export(text: markdown(job), job: job, duration: transcription?.duration)
            }
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func markdown(_ job: FlowFileJob) -> String {
        var out = "# \(notes.displayTitle(for: job))\n\n_\(metaLine(job))_\n\n"
        if let summary = extras.summary { out += "## Summary\n\n\(summary)\n\n" }
        if let mine = extras.notes, !mine.isEmpty { out += "## My notes\n\n\(mine)\n\n" }
        out += "## Transcript\n\n\(transcriptText)\n"
        return out
    }

    private var transcriptText: String {
        if extras.hasSpeakers { return extras.labeledTranscript(cleaned: true) }
        return transcription.map(FlowFilesStore.bestText(for:)) ?? ""
    }

    // MARK: Pills

    private var pills: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases) { item in
                let selected = item == tab
                Button {
                    withAnimation(FlowMotion.standard) { tab = item }
                } label: {
                    Text(item.rawValue)
                        .flowText(.smStrong)
                        .foregroundStyle(selected ? FlowColor.foreground : FlowColor.neutral500)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 12)
                        .overlay(alignment: .bottom) {
                            if selected {
                                Rectangle().fill(FlowColor.neutral800).frame(height: 2)
                                    .matchedGeometryEffect(id: "underline", in: tabNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .offset(x: -12)
    }

    // MARK: Summary

    private func summaryTab(_ job: FlowFileJob) -> some View {
        let state = job.transcriptionID.flatMap { notes.summaryState[$0] } ?? .idle
        return VStack(alignment: .leading, spacing: 0) {
            summaryControls(job, state: state)
                .padding(.horizontal, 40)
                .padding(.vertical, 14)
            Rectangle().fill(FlowColor.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch state {
                    case .running(let step, let total, let label):
                        VStack(alignment: .leading, spacing: 10) {
                            Text(label).flowText(.smEmph).foregroundStyle(FlowColor.foreground)
                            ProgressView(value: Double(max(0, step - 1)), total: Double(max(1, total)))
                                .frame(maxWidth: 360)
                            Text("Runs on this Mac with \(summaryModel). Nothing leaves it.")
                                .flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                        }
                    case .failed(let message):
                        VStack(alignment: .leading, spacing: 8) {
                            Text("The summary couldn't be made").flowText(.smEmph).foregroundStyle(FlowColor.foreground)
                            Text(message).flowText(.sm).foregroundStyle(FlowColor.destructive)
                            Text("Is Ollama running, and is \(summaryModel) downloaded?")
                                .flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                        }
                    case .idle:
                        if let summary = extras.summary {
                            FlowMarkdownView(markdown: summary)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("No summary yet").flowText(.smEmph).foregroundStyle(FlowColor.foreground)
                                Text("Pick a style and press Summarize. It runs on this Mac.")
                                    .flowText(.sm).foregroundStyle(FlowColor.foregroundTertiary)
                            }
                        }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 40)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func summaryControls(_ job: FlowFileJob, state: FlowFileNotes.SummaryState) -> some View {
        let running: Bool = { if case .running = state { return true }; return false }()
        return HStack(spacing: 10) {
            FlowSettingsDropdown(
                selection: $style,
                options: FlowSummaryStyle.allCases.map { FlowSettingsOption(value: $0, title: $0.title, subtitle: $0.subtitle) },
                width: 200)
            FlowSettingsDropdown(
                selection: $summaryModel,
                options: modelOptions,
                width: 230)
            Spacer()
            if running {
                Button("Stop") { notes.cancelSummary(job) }
                    .buttonStyle(FlowButtonStyle(variant: .ghost, size: .sm))
            }
            Button(extras.summary == nil ? "Summarize" : "Regenerate") {
                notes.summarize(job, style: style, model: summaryModel)
            }
            .buttonStyle(FlowButtonStyle(variant: .primary, size: .sm))
            .disabled(running)
            if let summary = extras.summary {
                Button("Copy") { FlowFileExporter.copy(summary) }
                    .buttonStyle(FlowButtonStyle(variant: .secondary, size: .sm))
            }
        }
    }

    private var modelOptions: [FlowSettingsOption<String>] {
        var list = models.filter(FlowSummarizer.isUsable)
        if !list.contains(summaryModel) { list.insert(summaryModel, at: 0) }
        return list.map { FlowSettingsOption(value: $0, title: $0) }
    }

    private func loadModels() async {
        models = ((try? await FlowOllama.installedModels()) ?? []).map(\.name)
    }

    // MARK: Transcript

    private var transcriptTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                FlowSettingsTextField(placeholder: "Search transcript...", text: $search, width: 280)
                Spacer()
                Button("Copy transcript") { FlowFileExporter.copy(transcriptText) }
                    .buttonStyle(FlowButtonStyle(variant: .secondary, size: .sm))
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 14)
            Rectangle().fill(FlowColor.border).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if extras.hasSpeakers {
                        ForEach(filteredTurns) { turn in turnRow(turn) }
                    } else {
                        Text(highlighted(transcriptText))
                            .flowText(.sm)
                            .foregroundStyle(FlowColor.foregroundSecondary)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 40)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var filteredTurns: [FlowSpeakerTurn] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return extras.turns }
        return extras.turns.filter {
            $0.bestText.localizedCaseInsensitiveContains(q) || extras.name(for: $0.speaker).localizedCaseInsensitiveContains(q)
        }
    }

    private func turnRow(_ turn: FlowSpeakerTurn) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle().fill(FlowSpeakerColor.color(turn.speaker)).frame(width: 8, height: 8)
                Text(extras.name(for: turn.speaker)).flowText(.smStrong).foregroundStyle(FlowColor.foreground)
                Text(FlowSpeakerFormat.timestamp(turn.start)).flowText(.xs).monospacedDigit()
                    .foregroundStyle(FlowColor.foregroundTertiary)
            }
            Text(highlighted(turn.bestText))
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundSecondary)
                .textSelection(.enabled)
                .padding(.leading, 16)
        }
    }

    private func highlighted(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return value }
        var range = value.startIndex..<value.endIndex
        while let found = value[range].range(of: q, options: .caseInsensitive) {
            value[found].backgroundColor = Color.yellow.opacity(0.35)
            range = found.upperBound..<value.endIndex
        }
        return value
    }

    // MARK: My notes / Original

    private func notesTab(_ job: FlowFileJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your own notes. Saved automatically, and included in Copy as Markdown.")
                .flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
            TextEditor(text: $myNotes)
                .font(.system(size: 15))
                .scrollContentBackground(.hidden)
                .padding(12)
                .background(FlowColor.backgroundTertiary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onChange(of: myNotes) { _, value in
                    guard let id = job.transcriptionID else { return }
                    notes.update(id) { $0.notes = value }
                }
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 20)
    }

    private var originalTab: some View {
        ScrollView {
            Text(extras.hasSpeakers ? extras.labeledTranscript(cleaned: false) : (transcription?.text ?? ""))
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 40)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

enum FlowSpeakerColor {
    private static let palette: [Color] = [
        Color(red: 0.36, green: 0.55, blue: 0.95), Color(red: 0.93, green: 0.55, blue: 0.27),
        Color(red: 0.30, green: 0.70, blue: 0.47), Color(red: 0.78, green: 0.40, blue: 0.82),
        Color(red: 0.90, green: 0.38, blue: 0.45), Color(red: 0.25, green: 0.70, blue: 0.75),
    ]
    static func color(_ speaker: Int) -> Color { palette[(max(1, speaker) - 1) % palette.count] }
}

/// "Name each voice and we'll relabel the whole transcript."
struct FlowAssignSpeakersSheet: View {
    let job: FlowFileJob
    var onClose: () -> Void
    @ObservedObject private var notes = FlowFileNotes.shared
    @State private var names: [Int: String] = [:]

    private var extras: FlowFileExtras { notes.extras(for: job.transcriptionID) }

    var body: some View {
        let speakers = Array(Set(extras.turns.map(\.speaker))).sorted()
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Assign speakers").flowText(.h4).foregroundStyle(FlowColor.foreground)
                Text("Name each voice and the whole transcript is relabeled.")
                    .flowText(.sm).foregroundStyle(FlowColor.foregroundTertiary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(speakers, id: \.self) { speaker in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Circle().fill(FlowSpeakerColor.color(speaker)).frame(width: 8, height: 8)
                                Text("Speaker \(speaker)").flowText(.smStrong).foregroundStyle(FlowColor.foreground)
                                Text(share(speaker)).flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                            }
                            Text("\u{201C}\(sample(speaker))\u{201D}")
                                .flowText(.xs).foregroundStyle(FlowColor.foregroundSecondary).lineLimit(2)
                            FlowSettingsTextField(
                                placeholder: "Type a name",
                                text: Binding(get: { names[speaker] ?? "" }, set: { names[speaker] = $0 }))
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).buttonStyle(FlowButtonStyle(variant: .ghost, size: .md))
                Button("Save names") {
                    for (speaker, name) in names { notes.renameSpeaker(job, speaker: speaker, to: name) }
                    onClose()
                }
                .buttonStyle(FlowButtonStyle(variant: .primary, size: .md))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520, height: 560)
        .background(FlowColor.background)
        .onAppear { names = extras.speakerNames }
    }

    private func share(_ speaker: Int) -> String {
        let total = max(1, extras.turns.reduce(0) { $0 + $1.text.split(separator: " ").count })
        let mine = extras.turns.filter { $0.speaker == speaker }.reduce(0) { $0 + $1.text.split(separator: " ").count }
        return "\(Int((Double(mine) / Double(total) * 100).rounded()))% of words"
    }

    /// The longest thing this speaker said, so you can tell who it is.
    private func sample(_ speaker: Int) -> String {
        let text = extras.turns.filter { $0.speaker == speaker }.max { $0.text.count < $1.text.count }?.bestText ?? ""
        return text.count > 160 ? String(text.prefix(160)) + "..." : text
    }
}

/// Minimal Markdown blocks for summaries: headings, bullets, numbered lines, paragraphs, inline bold/italics.
struct FlowMarkdownView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let text, let level):
                    Text(inline(text))
                        .font(.system(size: level <= 2 ? 19 : 16, weight: .semibold))
                        .foregroundStyle(FlowColor.foreground)
                        .padding(.top, 10)
                case .bullet(let text, let indent):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(FlowColor.foregroundTertiary)
                        Text(inline(text)).flowText(.sm).foregroundStyle(FlowColor.foregroundSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(indent) * 18)
                case .paragraph(let text):
                    Text(inline(text)).flowText(.sm).foregroundStyle(FlowColor.foregroundSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
    }

    private enum Block { case heading(String, Int), bullet(String, Int), paragraph(String) }

    private var blocks: [Block] {
        markdown.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("#") {
                let level = trimmed.prefix { $0 == "#" }.count
                return .heading(String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces), level)
            }
            let indent = (line.prefix { $0 == " " }.count) / 2
            for marker in ["- ", "* ", "• "] where trimmed.hasPrefix(marker) {
                return .bullet(String(trimmed.dropFirst(marker.count)), indent)
            }
            return .paragraph(trimmed)
        }
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
