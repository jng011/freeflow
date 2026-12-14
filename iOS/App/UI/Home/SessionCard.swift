import SwiftUI

/// Dark hero card (the Mac Home banner) that starts/stops the warm Flow session.
struct SessionCard: View {
    @ObservedObject var session: SessionBridge
    @ObservedObject private var settings = AppSettingsModel.shared
    @State private var starting = false

    private let ink = FlowColor.hex(0xFCFCFB)
    private let inkMuted = FlowColor.hex(0xFCFCFB, alpha: 0.62)

    var body: some View {
        VStack(alignment: .leading, spacing: FlowSpacing.s16) {
            header
            if session.isRunning {
                SessionWaveform(levels: session.levels, active: session.state == .recording, color: ink)
                    .frame(height: 44)
                    .transition(.opacity)
            }
            if let note = modelNote {
                HStack(spacing: 8) {
                    if session.modelStatus == .loading {
                        ProgressView().tint(ink).controlSize(.mini)
                    }
                    Text(note)
                        .flowText(.xs)
                        .foregroundStyle(inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error = session.lastError, !error.isEmpty {
                Text(error)
                    .flowText(.xs)
                    .foregroundStyle(FlowColor.hex(0xFF8A80))
                    .fixedSize(horizontal: false, vertical: true)
            }
            actionButton
        }
        .padding(FlowSpacing.s24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .clipShape(RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous))
        .flowShadow(.md)
        .animation(FlowMotion.respecting(FlowMotion.standard), value: session.isRunning)
        .animation(FlowMotion.respecting(FlowMotion.standard), value: session.state)
    }

    // MARK: Pieces

    private var background: some View {
        ZStack {
            FlowColor.hex(0x0D0D0C)
            RadialGradient(
                colors: [FlowColor.hex(0x8A6A3A, alpha: session.isRunning ? 0.55 : 0.35), .clear],
                center: .topTrailing, startRadius: 10, endRadius: 320)
            RadialGradient(
                colors: [FlowColor.hex(0x3A4A6A, alpha: 0.35), .clear],
                center: .bottomTrailing, startRadius: 10, endRadius: 260)
        }
    }

    @ViewBuilder
    private var header: some View {
        if session.isRunning {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(statusLabel)
                        .flowText(.label)
                        .foregroundStyle(inkMuted)
                    Spacer()
                    if let minutes = session.minutesRemaining {
                        Text(minutes <= 1 ? "Under 1 min left" : minutes >= 120 ? "\(minutes / 60) h left" : "\(minutes) min left")
                            .flowText(.xs)
                            .foregroundStyle(inkMuted)
                            .monospacedDigit()
                    }
                }
                Text("\(Text("You're in the ").font(FlowFont.serif(32)))\(Text("flow").font(FlowFont.serif(32, italic: true)))")
                    .tracking(-0.96)
                    .foregroundStyle(ink)
                Text(session.micOn
                    ? "Free Flow's microphone is on for this dictation. Switch back and keep talking; Parakeet runs on your iPhone."
                    : "Switch to any app and tap the mic on the Free Flow keyboard. The microphone is on only while you dictate; nothing is uploaded.")
                    .flowText(.sm)
                    .foregroundStyle(inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(Text("Start a Flow ").font(FlowFont.serif(32)))\(Text("session").font(FlowFont.serif(32, italic: true)))")
                    .tracking(-0.96)
                    .foregroundStyle(ink)
                Text(settings.sessionMinutes == FFSettings.alwaysReady
                    ? "Keeps Parakeet ready in the background (microphone off between dictations) so the keyboard dictates without opening the app. End the session any time."
                    : "Keeps Parakeet ready in the background so the keyboard dictates without opening the app. Stops after \(FFSettings.sessionLengthLabel(settings.sessionMinutes)) without dictating.")
                    .flowText(.sm)
                    .foregroundStyle(inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var actionButton: some View {
        Button {
            if session.isRunning {
                session.stop()
            } else {
                starting = true
                Task {
                    await session.start()
                    starting = false
                }
            }
        } label: {
            HStack(spacing: 8) {
                if starting {
                    ProgressView().tint(FlowColor.hex(0x1A1A1A)).controlSize(.small)
                } else {
                    Image(systemName: session.isRunning ? "stop.fill" : "waveform")
                        .font(.system(size: 14, weight: .semibold))
                }
                Text(session.isRunning ? "End session" : (starting ? "Starting" : "Start session"))
            }
        }
        .buttonStyle(SessionPillStyle(filled: !session.isRunning))
        .disabled(starting)
    }

    /// Parakeet status line: download needed, loading, or load error.
    private var modelNote: String? {
        switch session.modelStatus {
        case .notDownloaded: return "Download Parakeet in Settings to start dictating."
        case .downloading: return "Downloading Parakeet… \(Int(session.modelProgress * 100))%"
        case .loading: return session.isRunning ? "Loading Parakeet. You can already talk; nothing is lost." : nil
        case .failed(let message): return "Parakeet couldn't load: \(message)"
        case .downloaded, .ready: return nil
        }
    }

    private var statusLabel: String {
        switch session.state {
        case .recording: return "Listening"
        case .loadingModel: return "Loading model"
        case .transcribing: return "Transcribing"
        case .error: return "Needs attention"
        case .idle: return "Ready"
        }
    }

    private var statusColor: Color {
        switch session.state {
        case .recording: return FlowColor.hex(0xFF5A4E)
        case .loadingModel, .transcribing: return FlowColor.hex(0xF5C451)
        case .error: return FlowColor.hex(0xFF8A80)
        case .idle: return FlowColor.hex(0x6FD08C)
        }
    }
}

/// Light pill on the dark card (Mac banner "Start now" button).
private struct SessionPillStyle: ButtonStyle {
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .flowText(.mdEmph)
            .foregroundStyle(filled ? FlowColor.hex(0x1A1A1A) : FlowColor.hex(0xFCFCFB))
            .padding(.horizontal, 20)
            .frame(height: 48)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: FlowRadius.md, style: .continuous)
                    .fill(filled ? FlowColor.hex(0xF4F2EE) : FlowColor.hex(0xFFFFFF, alpha: 0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: FlowRadius.md, style: .continuous)
                    .strokeBorder(FlowColor.hex(0xFFFFFF, alpha: filled ? 0 : 0.18), lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(FlowMotion.standard, value: configuration.isPressed)
    }
}

/// Rolling bar waveform fed by the session audio level.
struct SessionWaveform: View {
    let levels: [CGFloat]
    let active: Bool
    var color: Color = FlowColor.foreground

    var body: some View {
        GeometryReader { geo in
            let count = max(levels.count, 1)
            let spacing: CGFloat = 4
            let barWidth = max(2, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(levels.indices, id: \.self) { i in
                    let shaped = levels[i]  // the engine already shapes the level (pow 2.5 in FFSessionEngine.levelTick)
                    Capsule()
                        .fill(color.opacity(active ? 0.9 : 0.35))
                        .frame(width: barWidth, height: max(barWidth, shaped * geo.size.height))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            .animation(.linear(duration: 0.06), value: levels)
        }
        .accessibilityHidden(true)
    }
}
