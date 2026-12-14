import SwiftUI

/// Settings: session length, AI cleanup, Parakeet model, sounds, clear history, about.
struct SettingsView: View {
    @ObservedObject private var settings = AppSettingsModel.shared
    @ObservedObject private var session = SessionBridge.shared
    @ObservedObject private var history = AppHistoryModel.shared
    @ObservedObject private var keyboard = KeyboardStatusModel.shared
    @StateObject private var permissions = PermissionsModel()

    @State private var confirmClear = false
    @State private var confirmDeleteModel: FFParakeetModel?
    @State private var modelErrors: [FFParakeetModel: String] = [:]
    /// The model the person last tapped while it was downloading: it becomes active when the download ends.
    @State private var pendingPick: FFParakeetModel?
    /// Hidden Diagnostics: tap Version five times.
    @AppStorage("ff.ui.showDiagnostics") private var showDiagnosticsRow = false
    @State private var versionTaps = 0
    @State private var diagnosticsOpen = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowSpacing.s24) {
                FlowPageTitle(lead: "Settings")
                    .padding(.top, FlowSpacing.s12)

                group("Keyboard") {
                    row(title: keyboard.title, detail: keyboard.detail) {
                        if keyboard.status == .ready {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(FlowColor.success)
                                .accessibilityLabel("Keyboard ready")
                        } else {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .buttonStyle(FlowButtonStyle(.outline, size: .small))
                        }
                    }
                    SettingsKeyboardSection()  // TYPING: auto-correction and typing options
                }

                group("Permissions") {
                    permissionRow(
                        title: "Microphone", detail: "The keyboard listens only while you dictate.",
                        status: permissions.mic,
                        request: { Task { await permissions.requestMic() } })
                }

                group("Session") {
                    row(
                        title: "Keep Free Flow ready for",
                        detail: "Free Flow stays ready in the background (Parakeet loaded, microphone off) so the keyboard dictates without opening the app. It stops after this long without dictating."
                    ) {
                        Menu {
                            Picker("Keep Free Flow ready for", selection: $settings.sessionMinutes) {
                                ForEach(FFSettings.sessionMinuteOptions, id: \.self) { m in
                                    Text(FFSettings.sessionLengthLabel(m)).tag(m)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(FFSettings.sessionLengthLabel(settings.sessionMinutes))
                                    .flowText(.smEmph)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(FlowColor.foreground)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous)
                                    .fill(FlowColor.backgroundSecondary)
                            )
                        }
                    }
                }

                group("Transcription") {
                    modelPickerHeader
                    ForEach(FFParakeetModel.allCases) { model in
                        divider
                        modelRow(model)
                    }
                    divider
                    SettingsKeyboardModelRow()  // DICTATION: Parakeet in the keyboard (after Hex)
                    divider
                    SettingsCleanupSection()
                }

                group("General") {
                    row(title: "Sounds", detail: "Play a sound when dictation starts and stops.") {
                        Toggle("Sounds", isOn: $settings.soundsEnabled)
                            .labelsHidden()
                            .tint(FlowColor.toggleOn)
                    }
                    divider
                    Button {
                        confirmClear = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Clear history")
                                    .flowText(.mdEmph)
                                    .foregroundStyle(FlowColor.destructive)
                                Text("\(history.records.count) \(history.records.count == 1 ? "dictation" : "dictations") stored on this iPhone.")
                                    .flowText(.xs)
                                    .foregroundStyle(FlowColor.foregroundTertiary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(history.records.isEmpty)
                    .opacity(history.records.isEmpty ? 0.5 : 1)
                }

                group("About") {
                    row(title: "Version", detail: nil) {
                        Text(AppFormat.appVersion)
                            .flowText(.sm)
                            .foregroundStyle(FlowColor.foregroundTertiary)
                            .monospacedDigit()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        versionTaps += 1
                        if versionTaps >= 5 {
                            versionTaps = 0
                            showDiagnosticsRow.toggle()
                            AppHaptics.success()
                        }
                    }
                    if showDiagnosticsRow {
                        divider
                        Button {
                            diagnosticsOpen = true
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Diagnostics").flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                                    Text("Timings of the last 20 dictations.")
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
                    divider
                    SettingsAboutRows()
                    divider
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            FlowLogoMark(height: 16)
                            Text("Free Flow").flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                        }
                        Text("Everything runs on your iPhone. No accounts, no servers. Audio and transcripts never leave the device; only daily stats sync through your own iCloud.")
                            .flowText(.xs)
                            .foregroundStyle(FlowColor.foregroundTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, FlowSpacing.s20)
            .padding(.bottom, FlowSpacing.s40)
        }
        .scrollIndicators(.hidden)
        .background(FlowColor.background.ignoresSafeArea())
        .onAppear {
            keyboard.reload()
            permissions.refresh()
            FFParakeet.shared.refreshStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
        .sheet(isPresented: $diagnosticsOpen) { DiagnosticsView() }
        .confirmationDialog("Clear all history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) {
                history.clear()
                AppHaptics.success()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every dictation and resets your stats. It cannot be undone.")
        }
        .confirmationDialog(
            "Delete \(confirmDeleteModel?.displayName ?? "the model")?",
            isPresented: Binding(get: { confirmDeleteModel != nil }, set: { if !$0 { confirmDeleteModel = nil } }),
            titleVisibility: .visible, presenting: confirmDeleteModel
        ) { model in
            Button("Delete model", role: .destructive) {
                do { try session.deleteModel(model) } catch { modelErrors[model] = error.localizedDescription }
                if pendingPick == model { pendingPick = nil }
            }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            Text(
                model == session.selectedModel
                    ? "Frees \(session.modelSizeDescription(model)). Dictation won't work until you download it again or pick the other model."
                    : "Frees \(session.modelSizeDescription(model)). You can download it again any time.")
        }
    }

    // MARK: Model picker

    private var modelPickerHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Speech model")
                .flowText(.mdEmph)
                .foregroundStyle(FlowColor.foreground)
            Text("Parakeet runs fully on your iPhone. Each model downloads only when you pick it.")
                .flowText(.xs)
                .foregroundStyle(FlowColor.foregroundTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 14)
    }

    private func modelRow(_ model: FFParakeetModel) -> some View {
        let selected = session.selectedModel == model
        let downloading = session.modelDownloading(model)
        return VStack(alignment: .leading, spacing: FlowSpacing.s12) {
            HStack(alignment: .top, spacing: FlowSpacing.s12) {
                Button {
                    pick(model)
                } label: {
                    HStack(alignment: .top, spacing: FlowSpacing.s12) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(selected ? FlowColor.primary : FlowColor.foregroundTertiary)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(model.displayName)
                                    .flowText(.mdEmph)
                                    .foregroundStyle(FlowColor.foreground)
                                statusChip(model)
                            }
                            Text(modelDetail(model))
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
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(session.modelDownloaded(model) ? "Use this model" : "Download and use this model")
                modelAction(model)
            }
            if downloading {
                ProgressView(value: session.modelProgress(model))
                    .tint(FlowColor.primary)
                Text("\(Int(session.modelProgress(model) * 100))% of \(session.modelSizeDescription(model))")
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                    .monospacedDigit()
            }
            if let error = modelErrors[model] {
                Text(error)
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.destructive)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func modelAction(_ model: FFParakeetModel) -> some View {
        if session.modelDownloading(model) {
            ProgressView().controlSize(.small)
        } else if session.modelDownloaded(model) {
            Button("Delete") { confirmDeleteModel = model }
                .buttonStyle(FlowButtonStyle(.outline, size: .small))
        } else {
            Button("Download") { pick(model) }
                .buttonStyle(FlowButtonStyle(.primary, size: .small))
        }
    }

    /// Tapping a model: use it if it's on disk, otherwise download it and use it once it's there (the
    /// current model keeps working meanwhile).
    private func pick(_ model: FFParakeetModel) {
        modelErrors[model] = nil
        if session.modelDownloaded(model) {
            pendingPick = nil
            if model != session.selectedModel {
                session.selectModel(model)
                AppHaptics.success()
            }
            return
        }
        pendingPick = model
        guard !session.modelDownloading(model) else { return }
        Task {
            do {
                try await session.downloadModel(model)
                if pendingPick == model || !session.modelDownloaded(session.selectedModel) {
                    pendingPick = nil
                    session.selectModel(model)
                }
                AppHaptics.success()
            } catch {
                modelErrors[model] = "Download failed: \(error.localizedDescription)"
                if pendingPick == model { pendingPick = nil }
                AppHaptics.warning()
            }
        }
    }

    private func statusChip(_ model: FFParakeetModel) -> some View {
        let (label, color): (String, Color) = {
            switch session.modelStatus(model) {
            case .ready: return ("Loaded", FlowColor.success)
            case .downloaded: return ("Ready", FlowColor.success)
            case .loading: return ("Loading", FlowColor.warning)
            case .downloading: return ("Downloading", FlowColor.info)
            case .failed: return ("Error", FlowColor.destructive)
            case .notDownloaded: return ("Not downloaded", FlowColor.foregroundTertiary)
            }
        }()
        return Text(label)
            .flowText(.xxs)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private func modelDetail(_ model: FFParakeetModel) -> String {
        let size = session.modelSizeDescription(model)
        let sizeText = session.modelDownloaded(model) ? "Uses \(size)." : "About \(size) download."
        var text = "\(model.blurb) \(sizeText)"
        if case .failed(let message) = session.modelStatus(model) { text += " \(message)" }
        return text
    }

    // MARK: Building blocks

    @ViewBuilder
    private func permissionRow(
        title: String, detail: String, status: PermissionsModel.Status, request: @escaping () -> Void
    ) -> some View {
        row(title: title, detail: detail) {
            switch status {
            case .granted:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(FlowColor.success)
                    .accessibilityLabel("\(title) allowed")
            case .undetermined:
                Button("Allow", action: request)
                    .buttonStyle(FlowButtonStyle(.outline, size: .small))
            case .denied:
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(FlowButtonStyle(.outline, size: .small))
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(FlowColor.border).frame(height: 1)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: FlowSpacing.s8) {
            FlowSectionLabel(text: title)
                .padding(.leading, FlowSpacing.s4)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(.horizontal, FlowSpacing.s16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous).fill(FlowColor.card))
            .overlay(
                RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous)
                    .strokeBorder(FlowColor.border, lineWidth: 1)
            )
            .flowShadow(.xs)
        }
    }

    private func row<Accessory: View>(
        title: String, detail: String?, @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(alignment: .center, spacing: FlowSpacing.s12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .flowText(.mdEmph)
                    .foregroundStyle(FlowColor.foreground)
                if let detail {
                    Text(detail)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            accessory()
        }
        .padding(.vertical, 14)
    }
}
