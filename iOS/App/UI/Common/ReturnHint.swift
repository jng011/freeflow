import SwiftUI

/// "Go back to keep typing": shown over the bottom of the app for a few seconds after the keyboard opened it
/// (a bounce, or a hand-off of a recording the keyboard couldn't transcribe itself). Spec 5.2's one-line hint;
/// Hex shows the same kind of cue ("Swipe bar to return") over its 10 s hand-off window. The app never opens
/// the previous app itself: the person swipes the home bar or taps the status-bar back link.
struct ReturnHint: View {
    @ObservedObject private var engine = FFSessionEngine.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var now = Date()

    var body: some View {
        let visible = engine.returnHintUntil.map { $0 > now } ?? false
        VStack(spacing: FlowSpacing.s8) {
            Spacer()
            if visible {
                HStack(spacing: FlowSpacing.s8) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 13, weight: .semibold))
                    Text(engine.state == .recording ? "Listening. Go back to keep typing" : "Go back to keep typing")
                        .flowText(.smEmph)
                }
                .foregroundStyle(FlowColor.foreground)
                .padding(.horizontal, FlowSpacing.s16)
                .frame(height: 40)
                .background(Capsule().fill(FlowColor.backgroundSecondary))
                .padding(.bottom, FlowSpacing.s8)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isStaticText)
            }
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .animation(FlowMotion.respecting(FlowMotion.standard), value: visible)
        .task(id: engine.returnHintUntil) {
            now = Date()
            guard let until = engine.returnHintUntil, until > now else { return }
            try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow + 0.05))
            now = Date()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { engine.clearReturnHint() }
        }
    }
}
