import SwiftUI

/// Settings > Transcription: the on-device dictation model and transcription options.
/// Everything here runs on this Mac.
struct FlowTranscriptionPane: View {
    @EnvironmentObject private var presenter: FlowSettingsPresenter

    @AppStorage(FlowLegacyKeys.vadEnabled) private var vadEnabled = true
    @AppStorage(FlowLegacyKeys.prewarmOnWake) private var prewarmOnWake = true
    @AppStorage(FlowLegacyKeys.transcriptionPrompt) private var vocabularyPrompt = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            onThisMacCard
            advanced
        }
    }

    // MARK: On this Mac

    private var onThisMacCard: some View {
        FlowSettingsSection(
            title: "On this Mac",
            subtitle: "This Mac: \(FlowDeviceProfile.chipName), \(FlowDeviceProfile.memoryGB) GB memory"
        ) {
            FlowSettingsCard {
                FlowLocalModelRow(option: FlowLocalModelCatalog.recommended, isRecommended: true)
                ForEach(FlowLocalModelCatalog.others) { option in
                    FlowLocalModelRow(option: option, isRecommended: false)
                }
                if FlowLocalModelCatalog.compatible.count < FlowLocalModelCatalog.all.count {
                    Text("Larger models are hidden because they need more memory than this Mac has.")
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .padding(.vertical, 8)
                }
            }
        }
    }

    // MARK: Advanced

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 16) {
            FlowSettingsHeading(title: "Advanced")
            FlowSettingsCard {
                FlowSettingsRow(title: "Voice detection", description: "Skips silence before transcribing") {
                    FlowSettingsSwitch(isOn: notifying($vadEnabled))
                }
                FlowSettingsRow(title: "Prepare model on wake", description: "Gets this Mac's model ready after sleep") {
                    FlowSettingsSwitch(isOn: notifying($prewarmOnWake))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Vocabulary prompt")
                        .flowText(.smEmph)
                        .foregroundStyle(FlowColor.foreground)
                    Text("Words and names sent to the transcriber as a hint.")
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                    FlowSettingsTextArea(
                        placeholder: "Example: names, brands, jargon",
                        text: notifying($vocabularyPrompt),
                        height: 96
                    )
                }
                .padding(.vertical, 8)
                FlowSettingsRow(title: "Diagnostics", description: "Export logs to share when something goes wrong") {
                    FlowSettingsActionButton(title: "Open") { presenter.sheet = .diagnostics }
                }
            }
        }
    }

    private func notifying<T>(_ binding: Binding<T>) -> Binding<T> {
        Binding(
            get: { binding.wrappedValue },
            set: { newValue in
                binding.wrappedValue = newValue
                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
            }
        )
    }
}

struct FlowSettingsProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(FlowColor.neutral200)
                Capsule()
                    .fill(FlowSettingsPalette.fathom900)
                    .frame(width: proxy.size.width * min(max(value, 0), 1))
            }
        }
        .frame(height: 6)
    }
}

/// One on-device model row: download, delete or switch to it.
private struct FlowLocalModelRow: View {
    @ObservedObject private var engine = FlowTranscriptionEngine.shared
    @EnvironmentObject private var whisperModelManager: WhisperModelManager
    @EnvironmentObject private var fluidAudioModelManager: FluidAudioModelManager
    let option: FlowLocalModelOption
    let isRecommended: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(option.title)
                        .flowText(.smEmph)
                        .foregroundStyle(FlowColor.foreground)
                    if isRecommended {
                        FlowSettingsPillBadge(
                            title: "Recommended for this Mac",
                            fill: FlowSettingsPalette.dynamic(light: 0xD1FAE5, dark: 0x065F46),
                            foreground: FlowSettingsPalette.dynamic(light: 0x065F46, dark: 0xD1FAE5)
                        )
                    }
                }
                Text(detail)
                    .flowText(.sm)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                if let progress {
                    FlowSettingsProgressBar(value: progress)
                        .frame(maxWidth: 220)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action
                .frame(width: flowSettingsControlWidth, alignment: .trailing)
        }
        .padding(.vertical, 8)
    }

    private var detail: String {
        var parts = [option.note]
        if let size = option.size { parts.append(size) }
        if option.ramGB > 0 { parts.append(String(format: "%.1f GB RAM", option.ramGB)) }
        return parts.joined(separator: " · ")
    }

    private var isSelected: Bool { engine.localModelKey == option.key }

    private var whisperModel: WhisperModel? {
        TranscriptionModelRegistry.models.first { $0.name == option.key } as? WhisperModel
    }

    private var parakeetModel: FluidAudioModel? {
        TranscriptionModelRegistry.models.first { $0.name == option.key } as? FluidAudioModel
    }

    private var isDownloaded: Bool {
        switch option.kind {
        case .whisper: return whisperModelManager.availableModels.contains { $0.name == option.key }
        case .parakeet: return parakeetModel.map { fluidAudioModelManager.isFluidAudioModelDownloaded($0) } ?? false
        }
    }

    private var progress: Double? {
        switch option.kind {
        case .whisper: return isDownloaded ? nil : whisperModelManager.downloadProgress[option.key]
        case .parakeet:
            guard let model = parakeetModel, fluidAudioModelManager.isFluidAudioModelDownloading(model) else {
                return nil
            }
            return fluidAudioModelManager.downloadStatus(for: model)?.fractionCompleted ?? 0
        }
    }

    @ViewBuilder
    private var action: some View {
        if isSelected && isDownloaded {
            HStack(spacing: 6) {
                FlowSettingsIcon(name: "circle-check", size: 16, stroke: 2, color: FlowColor.success, fallback: "checkmark.circle.fill")
                Text("In use")
                    .flowText(.smEmph)
                    .foregroundStyle(FlowColor.success)
            }
        } else if isDownloaded {
            FlowSettingsActionButton(title: "Use") {
                engine.localModelKey = option.key
                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
            }
        } else if progress != nil {
            FlowSettingsActionButton(title: "Cancel") { cancel() }
        } else {
            FlowSettingsActionButton(title: "Download", kind: isRecommended ? .primary : .secondary) { download() }
        }
    }

    private func download() {
        switch option.kind {
        case .whisper: if let model = whisperModel { whisperModelManager.startDownload(model) }
        case .parakeet: if let model = parakeetModel { fluidAudioModelManager.startDownload(model) }
        }
        FlowLocalModelAutoSelect.watch(option.key)
    }

    private func cancel() {
        switch option.kind {
        case .whisper: if let model = whisperModel { whisperModelManager.cancelDownload(model) }
        case .parakeet: if let model = parakeetModel { fluidAudioModelManager.cancelDownload(model) }
        }
    }
}
