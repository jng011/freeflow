import SwiftUI

/// Home: shown while a model Free Flow needs (Parakeet) is missing, or while the optional cleanup model
/// (S1-mini) is offered or downloading. Downloads run here with progress, so a missing model is never a
/// silent failure. Hidden once Parakeet is on disk and S1-mini is downloaded or dismissed.
struct ModelsBanner: View {
    @ObservedObject private var parakeet = FFParakeet.shared
    @ObservedObject private var s1 = FFS1Mini.shared
    @AppStorage("ff.home.s1OfferDismissed") private var s1Dismissed = false
    @State private var error: String?

    static func isNeeded(parakeet: FFParakeet, s1: FFS1Mini, s1Dismissed: Bool) -> Bool {
        !parakeet.isDownloaded || s1.isDownloading || (!s1.isDownloaded && !s1Dismissed)
    }

    var body: some View {
        if Self.isNeeded(parakeet: parakeet, s1: s1, s1Dismissed: s1Dismissed) {
            FlowCard {
                VStack(alignment: .leading, spacing: FlowSpacing.s12) {
                    if !parakeet.isDownloaded { speechRow }
                    if !s1.isDownloaded, !s1Dismissed || s1.isDownloading { cleanupRow }
                    if let error {
                        Text(error).flowText(.xs).foregroundStyle(FlowColor.destructive)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    // MARK: Parakeet (required)

    private var speechRow: some View {
        row(
            icon: "waveform", tint: FlowColor.warning,
            title: "Download the speech model",
            detail: "\(parakeet.selected.displayName) (\(parakeet.diskSizeDescription)) turns your voice into text on this iPhone. Dictation can't start until it's downloaded.",
            progress: parakeet.status == .downloading ? (parakeet.downloadProgress ?? 0) : nil
        ) {
            Button(parakeet.status == .downloading ? "Downloading…" : "Download") { downloadParakeet() }
                .buttonStyle(FlowButtonStyle(.primary, size: .small))
                .disabled(parakeet.status == .downloading)
        }
    }

    private func downloadParakeet() {
        error = nil
        Task {
            do {
                try await SessionBridge.shared.downloadModel()
                FFSessionEngine.shared.autoStartIfConfigured()
            } catch {
                self.error = "Download failed: \(error.localizedDescription) Check your connection and try again."
            }
        }
    }

    // MARK: S1-mini (optional)

    private var cleanupRow: some View {
        row(
            icon: "sparkles", tint: FlowColor.foregroundSecondary,
            title: "Better cleanup (optional)",
            detail: "S1-mini (\(FFS1Mini.sizeDescription)) tidies punctuation and wording on this iPhone. Without it, Free Flow uses its built-in rules and Apple Intelligence when available.",
            progress: s1.isDownloading ? s1.progress : nil
        ) {
            HStack(spacing: FlowSpacing.s8) {
                Button(s1.isDownloading ? "Downloading…" : "Download") { downloadS1() }
                    .buttonStyle(FlowButtonStyle(.outline, size: .small))
                    .disabled(s1.isDownloading)
                if !s1.isDownloading {
                    Button("Not now") { s1Dismissed = true }
                        .buttonStyle(FlowButtonStyle(.ghost, size: .small))
                }
            }
        }
    }

    private func downloadS1() {
        error = nil
        Task {
            do {
                try await s1.download()
                FFCleanupSettings.preferredBackend = .s1Mini
            } catch {
                self.error = "S1-mini download failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Row

    private func row<Action: View>(
        icon: String, tint: Color, title: String, detail: String, progress: Double?,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(alignment: .top, spacing: FlowSpacing.s12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                Text(detail)
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let progress {
                    ProgressView(value: min(max(progress, 0), 1))
                        .tint(FlowColor.foreground)
                        .padding(.top, 2)
                    Text("\(Int((min(max(progress, 0), 1) * 100).rounded())) %")
                        .flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                }
                action().padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
    }
}
