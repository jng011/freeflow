import SwiftUI

/// One bundled (or downloaded) third-party piece and its license file in App/Resources/Licenses.
struct FFAcknowledgement: Identifiable, Hashable {
    let name: String
    let detail: String
    let license: String
    /// Resource name of the license text (".txt" in the app bundle).
    let file: String
    var id: String { file }

    /// Every third-party piece Free Flow ships or downloads.
    static let all: [FFAcknowledgement] = [
        FFAcknowledgement(
            name: "Hex for iPhone",
            detail: "Keyboard typing engine: autocorrect, suggestions, Adaptive touch, Learn how I type and swipe typing, adapted; the keyboard's own Parakeet loader with its memory budget and kill guard, and opening Free Flow from the keyboard, adapted. github.com/anomalyco/hex",
            license: "MIT", file: "Hex-MIT"),
        FFAcknowledgement(
            name: "Hex typing data",
            detail: "English word model and key calibration: Google Books Ngram (CC BY 3.0), SCOWL/VarCon and WordNet, Leipzig Corpora (CC BY 4.0), FUTO swipe and How-We-Swipe (MIT), LDNOOBW (CC BY 4.0).",
            license: "See text", file: "Hex-TypingData-Notices"),
        FFAcknowledgement(
            name: "llama.cpp / ggml",
            detail: "Runs the S1-mini cleanup model on the CPU. github.com/ggml-org/llama.cpp",
            license: "MIT", file: "llama.cpp-MIT"),
        FFAcknowledgement(
            name: "S1-mini by Superwhisper",
            detail: "On-device transcript cleanup model (s1-mini-q4_k_m.gguf). A derivative of Qwen3-0.6B by Alibaba Cloud.",
            license: "Apache-2.0 + naming term", file: "S1-mini-LICENSE"),
        FFAcknowledgement(
            name: "FluidAudio",
            detail: "Parakeet speech recognition on Core ML. github.com/FluidInference/FluidAudio",
            license: "Apache-2.0", file: "FluidAudio-Apache-2.0"),
        FFAcknowledgement(
            name: "FluidAudio third-party: NeMo text processing",
            detail: "Bundled inside FluidAudio.", license: "See text", file: "FluidAudio-ThirdParty-NemoTextProcessing-LICENSE"),
        FFAcknowledgement(
            name: "FluidAudio third-party: fastcluster",
            detail: "Bundled inside FluidAudio.", license: "BSD-2-Clause", file: "FluidAudio-ThirdParty-fastcluster-LICENSE"),
        FFAcknowledgement(
            name: "FluidAudio third-party: VBx",
            detail: "Bundled inside FluidAudio.", license: "Apache-2.0", file: "FluidAudio-ThirdParty-vbx-LICENSE"),
        FFAcknowledgement(
            name: "FluidAudio third-party: Japanese text frontend",
            detail: "Bundled inside FluidAudio.", license: "See text", file: "FluidAudio-ThirdParty-JapaneseG2P-LICENSE"),
        FFAcknowledgement(
            name: "FluidAudio third-party: Spanish / French text frontends",
            detail: "Bundled inside FluidAudio.", license: "See text",
            file: "FluidAudio-ThirdParty-KokoroAneSpanishFrenchG2P-LICENSE"),
        FFAcknowledgement(
            name: "Parakeet speech models",
            detail: "NVIDIA Parakeet (Ultra by moondream), Core ML conversions by FluidInference. Downloaded in the app.",
            license: "CC BY 4.0", file: "Parakeet-CC-BY-4.0"),
        FFAcknowledgement(
            name: "Figtree", detail: "Interface font.", license: "SIL OFL 1.1", file: "Figtree-OFL"),
        FFAcknowledgement(
            name: "EB Garamond", detail: "Serif font.", license: "SIL OFL 1.1", file: "EBGaramond-OFL"),
        FFAcknowledgement(
            name: "Google Sans Code", detail: "Monospaced font.", license: "SIL OFL 1.1", file: "GoogleSansCode-OFL"),
    ]

    var text: String {
        guard let url = Bundle.main.url(forResource: file, withExtension: "txt"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "License text missing from this build (\(file).txt)." }
        return text
    }
}

/// Settings > About > Acknowledgements: every third-party piece with its license text.
struct AcknowledgementsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Free Flow is built with these open-source projects, models and fonts. Tap one for its full license.")
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundSecondary)
                }
                Section {
                    ForEach(FFAcknowledgement.all) { item in
                        NavigationLink(value: item) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(item.name).flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                                    Spacer(minLength: 8)
                                    Text(item.license).flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                                }
                                Text(item.detail)
                                    .flowText(.xs)
                                    .foregroundStyle(FlowColor.foregroundTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Acknowledgements")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: FFAcknowledgement.self) { item in
                ScrollView {
                    Text(item.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(FlowColor.foreground)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(FlowSpacing.s16)
                }
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// Settings > About rows: iCloud stats sync toggle + status, and the Acknowledgements entry.
struct SettingsAboutRows: View {
    @ObservedObject private var sync = FFCloudSyncController.shared
    @ObservedObject private var stats = AppStatsModel.shared
    @State private var acknowledgementsOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: FlowSpacing.s12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync stats with iCloud")
                        .flowText(.mdEmph)
                        .foregroundStyle(FlowColor.foreground)
                    Text(syncDetail)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if sync.isSyncing {
                    ProgressView().controlSize(.small)
                }
                Toggle("Sync stats with iCloud", isOn: $sync.enabled)
                    .labelsHidden()
                    .tint(FlowColor.toggleOn)
            }
            .padding(.vertical, 14)

            Rectangle().fill(FlowColor.border).frame(height: 1)

            Button {
                acknowledgementsOpen = true
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Acknowledgements").flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                        Text("Open-source licenses, models and fonts.")
                            .flowText(.xs)
                            .foregroundStyle(FlowColor.foregroundTertiary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(FlowColor.foregroundTertiary)
                }
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .sheet(isPresented: $acknowledgementsOpen) { AcknowledgementsView() }
    }

    private var syncDetail: String {
        let base = "Daily totals only (words, streak, speed). Transcripts never leave this iPhone."
        guard sync.enabled else { return base }
        let status = sync.status?.label ?? stats.syncStatus
        if let last = stats.lastSync, sync.status?.isSynced ?? true {
            return "\(base) Last synced \(last.formatted(.relative(presentation: .named)))."
        }
        if let status { return "\(base) \(status)." }
        return base
    }
}
