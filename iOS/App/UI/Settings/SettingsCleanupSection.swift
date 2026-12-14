import SwiftUI

/// Settings > Transcription > AI cleanup: S1-mini (recommended, downloads in the app) / Apple Intelligence /
/// Off. Fillers, "scratch that" and spoken numbers are fixed in every mode; the model adds punctuation,
/// grammar and self-corrections on top. Default: S1-mini once it's downloaded, Apple Intelligence before.
struct SettingsCleanupSection: View {
    @ObservedObject private var s1 = FFS1Mini.shared
    /// Bumped after every pick so the checkmarks re-read the stored preference.
    @State private var revision = 0
    @State private var error: String?
    @State private var confirmDelete = false
    /// S1-mini was tapped while not downloaded: it becomes active when the download ends.
    @State private var pendingS1 = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("AI cleanup")
                    .flowText(.mdEmph)
                    .foregroundStyle(FlowColor.foreground)
                Text("Adds punctuation, fixes grammar and self-corrections, on your iPhone. Filler words, \u{201C}scratch that\u{201D} and numbers are always fixed.")
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 14)
            divider
            option(.s1Mini)
            divider
            option(.apple)
            divider
            option(.off)
            if let error {
                Text(error)
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.destructive)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 10)
            }
            divider
            Text("S1-mini by Superwhisper (Apache-2.0), run with llama.cpp (MIT) on the CPU.")
                .flowText(.xxs)
                .foregroundStyle(FlowColor.foregroundTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 10)
        }
        .id(revision)
        .confirmationDialog("Delete S1-mini?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete model", role: .destructive) {
                try? s1.delete()
                revision += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees \(FFS1Mini.sizeDescription). Cleanup uses Apple Intelligence (if available) until you download it again.")
        }
    }

    // MARK: Rows

    private func option(_ backend: FFCleanupBackend) -> some View {
        let active = FFCleanup.activeBackend == backend
        let enabled = isPickable(backend)
        return VStack(alignment: .leading, spacing: FlowSpacing.s12) {
            HStack(alignment: .top, spacing: FlowSpacing.s12) {
                Button {
                    pick(backend)
                } label: {
                    HStack(alignment: .top, spacing: FlowSpacing.s12) {
                        Image(systemName: active ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(active ? FlowColor.primary : FlowColor.foregroundTertiary)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(backend.displayName)
                                    .flowText(.mdEmph)
                                    .foregroundStyle(FlowColor.foreground)
                                if backend == .s1Mini { chip("Recommended", FlowColor.success) }
                                if backend == .s1Mini, let status = s1StatusChip { chip(status.0, status.1) }
                            }
                            Text(detail(backend))
                                .flowText(.xs)
                                .foregroundStyle(FlowColor.foregroundTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.5)
                .accessibilityAddTraits(active ? .isSelected : [])
                if backend == .s1Mini { s1Action }
            }
            if backend == .s1Mini, s1.isDownloading {
                ProgressView(value: s1.progress)
                    .tint(FlowColor.primary)
                Text("\(Int(s1.progress * 100))% of \(FFS1Mini.sizeDescription)")
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var s1Action: some View {
        if s1.isDownloading {
            Button("Cancel") { s1.cancelDownload() }
                .buttonStyle(FlowButtonStyle(.outline, size: .small))
        } else if s1.isDownloaded {
            Button("Delete") { confirmDelete = true }
                .buttonStyle(FlowButtonStyle(.outline, size: .small))
        } else {
            Button("Download") { pick(.s1Mini) }
                .buttonStyle(FlowButtonStyle(.primary, size: .small))
        }
    }

    private var s1StatusChip: (String, Color)? {
        switch s1.status {
        case .ready: return ("Loaded", FlowColor.success)
        case .loading: return ("Loading", FlowColor.warning)
        case .downloading: return ("Downloading", FlowColor.info)
        case .failed: return ("Error", FlowColor.destructive)
        case .downloaded, .notDownloaded: return nil
        }
    }

    private func chip(_ label: String, _ color: Color) -> some View {
        Text(label)
            .flowText(.xxs)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private func detail(_ backend: FFCleanupBackend) -> String {
        switch backend {
        case .s1Mini:
            var text = "Best quality, fully on device. Works while Free Flow is in the background."
            text += s1.isDownloaded ? " Uses \(FFS1Mini.sizeDescription)." : " About \(FFS1Mini.sizeDescription) download."
            if case .failed(let message) = s1.status { text += " \(message)" }
            return text
        case .apple:
            return FFAppleModel.isAvailable
                ? "Apple's on-device model."
                : "Not available: \(FFAppleModel.availabilityDescription)."
        case .off:
            return "Only the basic fixes: filler words, \u{201C}scratch that\u{201D}, numbers and your dictionary."
        }
    }

    private func isPickable(_ backend: FFCleanupBackend) -> Bool {
        switch backend {
        case .s1Mini, .off: return true
        case .apple: return FFAppleModel.isAvailable
        }
    }

    // MARK: Actions

    private func pick(_ backend: FFCleanupBackend) {
        error = nil
        switch backend {
        case .s1Mini:
            FFCleanupSettings.preferredBackend = .s1Mini
            revision += 1
            guard !s1.isDownloaded else {
                AppHaptics.success()
                return
            }
            pendingS1 = true
            guard !s1.isDownloading else { return }
            Task {
                do {
                    try await s1.download()
                    if pendingS1 { FFCleanupSettings.preferredBackend = .s1Mini }
                    pendingS1 = false
                    revision += 1
                    AppHaptics.success()
                } catch {
                    pendingS1 = false
                    if (error as? URLError)?.code != .cancelled {
                        self.error = "Download failed: \(error.localizedDescription)"
                        AppHaptics.warning()
                    }
                    revision += 1
                }
            }
        case .apple, .off:
            pendingS1 = false
            FFCleanupSettings.preferredBackend = backend
            revision += 1
            AppHaptics.success()
        }
    }

    private var divider: some View {
        Rectangle().fill(FlowColor.border).frame(height: 1)
    }
}
