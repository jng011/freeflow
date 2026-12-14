import AVFoundation
import SwiftUI
import UIKit

/// Four short pages: welcome, permissions, add the keyboard, Full Access + sessions.
struct OnboardingView: View {
    let onFinish: () -> Void

    @State private var page = 0
    @StateObject private var permissions = PermissionsModel()
    private let pageCount = 4

    var body: some View {
        VStack(spacing: 0) {
            topBar
            TabView(selection: $page) {
                WelcomePage().tag(0)
                PermissionsPage(permissions: permissions).tag(1)
                KeyboardPage().tag(2)
                FullAccessPage().tag(3)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .animation(FlowMotion.respecting(FlowMotion.standard), value: page)
            bottomBar
        }
        .background(FlowColor.background.ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }

    private var topBar: some View {
        HStack {
            HStack(spacing: 6) {
                FlowLogoMark(height: 18)
                FlowWordmark()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Free Flow")
            Spacer()
            if page < pageCount - 1 {
                Button("Skip") { finish() }
                    .buttonStyle(FlowButtonStyle(.ghost, size: .small))
            }
        }
        .padding(.horizontal, FlowSpacing.s20)
        .padding(.top, FlowSpacing.s8)
        .frame(height: 52)
    }

    private var bottomBar: some View {
        VStack(spacing: FlowSpacing.s16) {
            HStack(spacing: 6) {
                ForEach(0..<pageCount, id: \.self) { i in
                    Capsule()
                        .fill(i == page ? FlowColor.foreground : FlowColor.neutral300)
                        .frame(width: i == page ? 20 : 6, height: 6)
                }
            }
            .animation(FlowMotion.respecting(FlowMotion.standard), value: page)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Page \(page + 1) of \(pageCount)")

            HStack(spacing: FlowSpacing.s12) {
                if page > 0 {
                    Button("Back") { page -= 1 }
                        .buttonStyle(FlowButtonStyle(.secondary, size: .large))
                }
                Button(page == pageCount - 1 ? "Start using Free Flow" : "Continue") {
                    if page == pageCount - 1 {
                        finish()
                    } else if page == 1, permissions.needsRequest {
                        // Ask for anything still undetermined before moving on.
                        Task {
                            await permissions.requestAll()
                            page += 1
                        }
                    } else {
                        page += 1
                    }
                }
                .buttonStyle(FlowButtonStyle(.primary, size: .large, fullWidth: true))
            }
        }
        .padding(.horizontal, FlowSpacing.s20)
        .padding(.bottom, FlowSpacing.s16)
    }

    private func finish() {
        AppHaptics.success()
        onFinish()
    }
}

// MARK: - Pages

private struct OnboardingPage<Content: View>: View {
    let lead: String
    let italic: String?
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowSpacing.s24) {
                VStack(alignment: .leading, spacing: FlowSpacing.s12) {
                    FlowPageTitle(lead: lead, italic: italic, size: 40)
                    Text(subtitle)
                        .flowText(.md)
                        .foregroundStyle(FlowColor.foregroundSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content()
            }
            .padding(.horizontal, FlowSpacing.s20)
            .padding(.top, FlowSpacing.s32)
            .padding(.bottom, FlowSpacing.s24)
        }
        .scrollIndicators(.hidden)
    }
}

private struct WelcomePage: View {
    var body: some View {
        OnboardingPage(
            lead: "Talk, and it ",
            italic: "types",
            subtitle: "Free Flow turns your voice into clean, punctuated text in any app. Everything runs on your iPhone."
        ) {
            VStack(spacing: FlowSpacing.s12) {
                hero
                bullet("bolt.fill", "Fast", "Speak naturally, about four times faster than typing.")
                bullet("lock.fill", "Private", "Parakeet speech recognition and cleanup run on device. Nothing is uploaded.")
                bullet("character.book.closed.fill", "Yours", "Teach it names and words with your dictionary.")
            }
        }
    }

    private var hero: some View {
        ZStack {
            RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous)
                .fill(FlowColor.hex(0x0D0D0C))
            RadialGradient(
                colors: [FlowColor.hex(0x8A6A3A, alpha: 0.5), .clear],
                center: .topTrailing, startRadius: 10, endRadius: 260)
                .clipShape(RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous))
            FlowLogoMark(height: 56, color: FlowColor.hex(0xFCFCFB))
        }
        .frame(height: 160)
        .flowShadow(.md)
        .padding(.bottom, FlowSpacing.s8)
    }

    private func bullet(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: FlowSpacing.s12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(FlowColor.foreground)
                .frame(width: 32, height: 32)
                .background(Circle().fill(FlowColor.backgroundSecondary))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                Text(text)
                    .flowText(.sm)
                    .foregroundStyle(FlowColor.foregroundTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct PermissionsPage: View {
    @ObservedObject var permissions: PermissionsModel

    var body: some View {
        OnboardingPage(
            lead: "Let it ",
            italic: "listen",
            subtitle: "Free Flow needs the microphone while you dictate. Parakeet turns your voice into text right on your iPhone."
        ) {
            VStack(spacing: FlowSpacing.s12) {
                PermissionCard(
                    icon: "mic.fill",
                    title: "Microphone",
                    detail: "Only during a Flow session. Audio never leaves your iPhone.",
                    status: permissions.mic,
                    action: { Task { await permissions.requestMic() } })
                if permissions.mic == .denied {
                    Button("Open Settings") { openSettings() }
                        .buttonStyle(FlowButtonStyle(.outline, fullWidth: true))
                }
            }
        }
    }
}

private struct PermissionCard: View {
    let icon: String
    let title: String
    let detail: String
    let status: PermissionsModel.Status
    let action: () -> Void

    var body: some View {
        FlowCard {
            HStack(spacing: FlowSpacing.s12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(FlowColor.foreground)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous).fill(FlowColor.backgroundSecondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                    Text(detail)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                switch status {
                case .granted:
                    Label("Allowed", systemImage: "checkmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 22))
                        .foregroundStyle(FlowColor.success)
                        .accessibilityLabel("\(title) allowed")
                case .denied:
                    Text("Denied").flowText(.xsEmph).foregroundStyle(FlowColor.destructive)
                case .undetermined:
                    Button("Allow", action: action)
                        .buttonStyle(FlowButtonStyle(.primary, size: .small))
                }
            }
        }
    }
}

private struct KeyboardPage: View {
    @State private var testText = ""

    var body: some View {
        OnboardingPage(
            lead: "Add the ",
            italic: "keyboard",
            subtitle: "The Free Flow keyboard puts a mic in every app. Add it once in Settings."
        ) {
            VStack(alignment: .leading, spacing: FlowSpacing.s16) {
                FlowCard {
                    VStack(alignment: .leading, spacing: FlowSpacing.s12) {
                        step(1, "Tap **Open Settings** below")
                        step(2, "Tap **Keyboards**")
                        step(3, "Turn on **Free Flow**")
                        step(4, "Turn on **Allow Full Access**")
                        step(5, "Come back here")
                    }
                }
                Button {
                    openSettings()
                } label: {
                    Label("Open Settings", systemImage: "gear")
                }
                .buttonStyle(FlowButtonStyle(.secondary, size: .large, fullWidth: true))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Try it here")
                        .flowText(.xsEmph)
                        .foregroundStyle(FlowColor.foregroundSecondary)
                    TextField("Tap, then hold the globe key to pick Free Flow", text: $testText, axis: .vertical)
                        .font(FlowFont.sans(15))
                        .lineLimit(2...4)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous).fill(FlowColor.card))
                        .overlay(RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous).strokeBorder(FlowColor.border, lineWidth: 1))
                }
            }
        }
    }

    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: FlowSpacing.s12) {
            Text("\(n)")
                .flowText(.xsStrong)
                .foregroundStyle(FlowColor.primaryForeground)
                .frame(width: 22, height: 22)
                .background(Circle().fill(FlowColor.primary))
                .alignmentGuide(.firstTextBaseline) { d in d[.bottom] - 6 }
            Text(text)
                .flowText(.md)
                .foregroundStyle(FlowColor.foreground)
        }
    }
}

private struct FullAccessPage: View {
    var body: some View {
        OnboardingPage(
            lead: "How a session ",
            italic: "works",
            subtitle: "Full Access lets the keyboard talk to the Free Flow app, which does the listening. Nothing leaves your iPhone."
        ) {
            VStack(spacing: FlowSpacing.s12) {
                info(
                    "lock.shield",
                    "Why Full Access",
                    "iOS keyboards can't record or share data with their app without it. Free Flow never sends anything over the network.")
                info(
                    "bolt.horizontal.circle",
                    "Flow session",
                    "Free Flow stays ready in the background with Parakeet loaded, so the keyboard dictates without opening the app. The microphone is on only while you dictate; you can end the session any time.")
                info(
                    "mic",
                    "Just start talking",
                    "No session yet? Tap the mic: Free Flow opens for a moment, starts one and is already listening. Swipe back and keep talking, then tap to finish.")
                info(
                    "timer",
                    FFSettings.keepsReadyAlways ? "Stays ready" : "Ends on its own",
                    FFSettings.keepsReadyAlways
                        ? "Free Flow stays ready until you end it or restart your iPhone. Change this in Settings."
                        : "After \(FFSettings.sessionLengthLabel(FFSettings.sessionMinutes)) without dictating Free Flow stops. Change this in Settings.")
            }
        }
    }

    private func info(_ icon: String, _ title: String, _ text: String) -> some View {
        FlowCard {
            HStack(alignment: .top, spacing: FlowSpacing.s12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(FlowColor.foreground)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                    Text(text)
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

@MainActor
private func openSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url)
    }
}

// MARK: - Permissions

@MainActor
final class PermissionsModel: ObservableObject {
    enum Status { case undetermined, granted, denied }

    @Published private(set) var mic: Status = .undetermined

    init() { refresh() }

    var needsRequest: Bool { mic == .undetermined }

    func requestAll() async {
        if mic == .undetermined { await requestMic() }
    }

    func refresh() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: mic = .granted
        case .denied: mic = .denied
        default: mic = .undetermined
        }
    }

    func requestMic() async {
        _ = await Self.requestRecordPermission()
        refresh()
    }

    /// Nonisolated so the TCC callback (delivered on a background queue) doesn't inherit MainActor
    /// isolation; under Swift 6 that inherited isolation traps with dispatch_assert_queue.
    nonisolated private static func requestRecordPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}
