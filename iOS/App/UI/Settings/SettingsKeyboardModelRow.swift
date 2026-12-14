import SwiftUI

/// Settings › Transcription › "Speech model in keyboard" (on by default). With it on, the keyboard loads the
/// picked Parakeet model itself and dictates without Free Flow running (after Hex's in-keyboard Parakeet); the
/// line under it says what the keyboard last reported. Off, the keyboard opens Free Flow when no session runs.
struct SettingsKeyboardModelRow: View {
    @ObservedObject private var parakeet = FFParakeet.shared
    @State private var enabled = FFKeyboardModelSettings.isEnabled
    @State private var detail = ""
    @State private var observation: FFDarwinObservation?

    var body: some View {
        HStack(alignment: .center, spacing: FlowSpacing.s12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Speech model in keyboard")
                    .flowText(.mdEmph)
                    .foregroundStyle(FlowColor.foreground)
                Text(detail)
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: FlowSpacing.s12)
            Toggle("Speech model in keyboard", isOn: $enabled)
                .labelsHidden()
                .tint(FlowColor.toggleOn)
        }
        .padding(.vertical, 14)
        .onChange(of: enabled) { _, on in
            FFKeyboardModelSettings.isEnabled = on
            if on { FFKeyboardModelKillGuard.forget() }
            FFKeyboardModelSettings.setStatus(nil)
            refresh()
        }
        .onAppear {
            refresh()
            observation = FFDarwin.observe(FFConstants.Note.settingsChanged) { refreshFromNote() }
        }
        .onDisappear {
            observation?.cancel()
            observation = nil
        }
        .onReceive(parakeet.objectWillChange) { _ in
            DispatchQueue.main.async { refresh() }
        }
    }

    private func refreshFromNote() {
        enabled = FFKeyboardModelSettings.isEnabled
        refresh()
    }

    private func refresh() {
        detail = FFKeyboardModelSettings.summary(
            downloaded: parakeet.isDownloaded, modelName: parakeet.selected.displayName)
    }
}
