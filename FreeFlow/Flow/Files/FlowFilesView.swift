import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The "Files" page: drop audio or video files, watch them transcribe, read and export results.
struct FlowFilesView: View {
    @ObservedObject private var store = FlowFilesStore.shared
    @AppStorage("FlowFilesBannerDismissed") private var bannerDismissed = false
    @State private var isPageTargeted = false
    @State private var openJob: FlowFileJob?
    @State private var showOptions = false

    private var sortedJobs: [FlowFileJob] {
        store.jobs.sorted { $0.addedAt > $1.addedAt }
    }

    private var hasFinishedJobs: Bool { store.jobs.contains(where: \.isFinished) }

    var body: some View {
        FlowPage(title: "Files", titleAccessory: { addFilesButton }) {
            VStack(alignment: .leading, spacing: 24) {
                if !bannerDismissed {
                    banner
                }

                FlowFilesDropZone(onChoose: chooseFiles, onDrop: add)

                FlowFilesOptionsCard()

                if store.jobs.isEmpty {
                    Text("Files you transcribe show up here")
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                } else {
                    queueSection
                }
            }
            .padding(.bottom, 40)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isPageTargeted) { providers in
            FlowFilesDropZone.loadURLs(from: providers, completion: add)
            return true
        }
        .sheet(item: $openJob) { job in
            FlowFileResultSheet(job: job) { openJob = nil }
        }
    }

    // MARK: - Header

    private var addFilesButton: some View {
        Button {
            chooseFiles()
        } label: {
            HStack(spacing: 8) {
                FlowFilesIcon("plus", fallback: "plus", size: 16, color: FlowColor.primaryForeground)
                Text("Add files")
            }
        }
        .buttonStyle(FlowButtonStyle(variant: .primary, size: .md))
    }

    private var banner: some View {
        FlowFilesBanner(
            title: Text("Drop a recording, get the ") + Text("words").font(FlowFont.serif(36, italic: true)) + Text("."),
            description: Text(
                "Voice memos, meetings, lectures or videos. Free Flow transcribes them and cleans them up like your dictations."
            ),
            onDismiss: {
                withAnimation(FlowMotion.standard) { bannerDismissed = true }
            }
        )
    }

    // MARK: - Queue

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("QUEUE")
                    .flowText(.label)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                Spacer()
                if hasFinishedJobs {
                    Button("Clear finished") {
                        withAnimation(FlowMotion.standard) { store.clearFinished() }
                    }
                    .buttonStyle(FlowButtonStyle(variant: .ghost, size: .xs))
                }
            }

            let jobs = sortedJobs
            VStack(spacing: 0) {
                ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                    FlowFileJobRow(job: job) { FlowFileDetailWindow.open(job) }
                    if index < jobs.count - 1 {
                        Rectangle()
                            .fill(FlowColor.border)
                            .frame(height: 1)
                    }
                }
            }
            .background(FlowColor.background)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(FlowColor.border, lineWidth: 1)
            )
        }
    }

    // MARK: - Actions

    private func chooseFiles() {
        FlowFilesDropZone.presentOpenPanel(completion: add)
    }

    private func add(_ urls: [URL]) {
        store.enqueue(urls: urls, origin: .user, cleanup: true)
    }
}

// MARK: - Banner

/// Files hero banner, drawn with the shared banner recipe: dark warm gradient, soft glow,
/// serif title in lumen, frosted dismiss button.
struct FlowFilesBanner: View {
    let title: Text
    let description: Text
    var onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private let lumen = FlowColor.hex(0xFFFFEB, alpha: 1)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            title
                .flowText(.serif36)
                .foregroundStyle(lumen)
                .frame(maxWidth: 700, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            description
                .flowText(.sm)
                .foregroundStyle(lumen)
                .frame(maxWidth: 600, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(32)
        .padding(.trailing, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            GeometryReader { proxy in
                ZStack {
                    LinearGradient(
                        colors: [FlowColor.hex(0x0E0D0C, alpha: 1), FlowColor.hex(0x2B2420, alpha: 1)],
                        startPoint: UnitPoint(x: 0, y: 0.41),
                        endPoint: UnitPoint(x: 1, y: 0.59)
                    )
                    RadialGradient(
                        colors: [FlowColor.hex(0xC9A46A, alpha: 0.22), FlowColor.hex(0xC9A46A, alpha: 0)],
                        center: UnitPoint(x: 0.78, y: 0.4),
                        startRadius: 0,
                        endRadius: max(1, proxy.size.width * 0.6)
                    )
                }
            }
        }
        .clipShape(shape)
        .overlay {
            if colorScheme == .dark {
                shape.strokeBorder(FlowColor.border, lineWidth: 1)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: onDismiss) {
                FlowFilesIcon("x", fallback: "xmark", size: 14, color: .white)
                    .frame(width: 24, height: 24)
                    .background(.ultraThinMaterial, in: Circle())
                    .background(Circle().fill(Color.white.opacity(0.15)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
            .padding(16)
        }
    }
}

// MARK: - Options

/// Speakers and summary settings for dropped files.
struct FlowFilesOptionsCard: View {
    @AppStorage(FlowFilesSettings.detectSpeakersKey) private var detectSpeakers = true
    @AppStorage(FlowFilesSettings.speakerCountKey) private var speakerCount = 0
    @AppStorage(FlowFilesSettings.autoSummaryKey) private var autoSummary = true
    @AppStorage(FlowFilesSettings.summaryStyleKey) private var styleRaw = FlowSummaryStyle.lectureNotes.rawValue
    @AppStorage(FlowFilesSettings.summaryModelKey) private var summaryModel = ""
    @AppStorage(FlowFilesSettings.summaryInstructionsKey) private var instructions = ""
    @State private var models: [String] = []
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(FlowMotion.standard) { expanded.toggle() }
            } label: {
                HStack {
                    Text("OPTIONS").flowText(.label).foregroundStyle(FlowColor.foregroundTertiary)
                    Text(summaryLine).flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FlowColor.foregroundTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                FlowSettingsCard {
                    FlowSettingsRow(title: "Detect speakers",
                                    description: "Label who said what (Speaker 1, Speaker 2...). Runs on this Mac.") {
                        FlowSettingsSwitch(isOn: $detectSpeakers)
                    }
                    if detectSpeakers {
                        FlowSettingsRow(title: "Number of speakers",
                                        description: "Set it when you know. It makes the split more accurate.") {
                            FlowSettingsDropdown(
                                selection: $speakerCount,
                                options: [FlowSettingsOption(value: 0, title: "Detect automatically")]
                                    + (2...10).map { FlowSettingsOption(value: $0, title: "\($0) speakers") },
                                width: 220)
                        }
                    }
                    FlowSettingsRow(title: "Summarize automatically",
                                    description: "Name and summarize recordings longer than 90 seconds.") {
                        FlowSettingsSwitch(isOn: $autoSummary)
                    }
                    FlowSettingsRow(title: "Summary style") {
                        FlowSettingsDropdown(
                            selection: $styleRaw,
                            options: FlowSummaryStyle.allCases.map {
                                FlowSettingsOption(value: $0.rawValue, title: $0.title, subtitle: $0.subtitle)
                            },
                            width: 220)
                    }
                    FlowSettingsRow(title: "Summary model", description: "A local Ollama chat model.") {
                        FlowSettingsDropdown(
                            selection: Binding(get: { FlowSummarizer.model }, set: { summaryModel = $0 }),
                            options: modelOptions,
                            width: 220)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Extra instructions").flowText(.smEmph).foregroundStyle(FlowColor.foreground)
                        FlowSettingsTextArea(
                            placeholder: "Example: This is AP Chemistry. Bold every formula. Mr. Gallway is the teacher.",
                            text: $instructions, height: 70)
                    }
                    .padding(.vertical, 8)
                }
                .padding(.top, 10)
            }
        }
        .task { models = ((try? await FlowOllama.installedModels()) ?? []).map(\.name).filter(FlowSummarizer.isUsable) }
    }

    private var summaryLine: String {
        var parts: [String] = [detectSpeakers ? "Speakers on" : "Speakers off"]
        parts.append(autoSummary ? (FlowSummaryStyle(rawValue: styleRaw) ?? .lectureNotes).title : "No auto summary")
        return parts.joined(separator: " · ")
    }

    private var modelOptions: [FlowSettingsOption<String>] {
        var list = models
        let current = FlowSummarizer.model
        if !list.contains(current) { list.insert(current, at: 0) }
        return list.map { FlowSettingsOption(value: $0, title: $0) }
    }
}
