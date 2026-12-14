import SwiftUI

/// Settings > Keyboard: typing options the Free Flow keyboard reads from the App Group (FFKeyboardSettings).
struct SettingsKeyboardSection: View {
    @State private var autocorrect = FFKeyboardSettings.autocorrect
    @State private var autoCapitalize = FFKeyboardSettings.autoCapitalize
    @State private var doubleSpacePeriod = FFKeyboardSettings.doubleSpacePeriod
    @State private var keyHaptics = FFKeyboardSettings.keyHaptics
    @State private var learnHowIType = KBTypingSettings.learnHowIType
    @State private var adaptiveTouch = KBTypingSettings.adaptiveTouch
    @State private var swipeTyping = KBTypingSettings.swipeTyping
    @State private var adaptiveSummary = KBTypingSettings.adaptiveSummary
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            divider
            toggleRow(
                "Auto-Correction",
                detail: "Fixes typos when you finish a word, like the iPhone keyboard. Backspace right after a fix puts your word back.",
                isOn: $autocorrect
            ) { FFKeyboardSettings.autocorrect = $0 }
            divider
            toggleRow("Auto-Capitalization", detail: nil, isOn: $autoCapitalize) { FFKeyboardSettings.autoCapitalize = $0 }
            divider
            toggleRow("\u{201C}.\u{201D} Shortcut", detail: "Double-tap the space bar to type a period and a space.",
                      isOn: $doubleSpacePeriod) { FFKeyboardSettings.doubleSpacePeriod = $0 }
            divider
            toggleRow("Key Haptics", detail: "A light tap on every key (needs Full Access).", isOn: $keyHaptics) {
                FFKeyboardSettings.keyHaptics = $0
            }
            divider
            toggleRow("Swipe Typing", detail: "Slide across the letters to type a word; lift to put it in.",
                      isOn: $swipeTyping) { KBTypingSettings.swipeTyping = $0; Self.notifyKeyboard() }
            divider
            toggleRow(
                "Learn How I Type",
                detail: "Learns your typos, the fixes you undo, your own words and where you tap each key, so autocorrect fits you. Stays on this iPhone.",
                isOn: $learnHowIType
            ) {
                KBTypingSettings.learnHowIType = $0
                adaptiveTouch = KBTypingSettings.adaptiveTouch
                Self.notifyKeyboard()
            }
            divider
            toggleRow("Adaptive Touch", detail: adaptiveDetail, isOn: $adaptiveTouch) {
                KBTypingSettings.adaptiveTouch = $0
                Self.notifyKeyboard()
            }
            divider
            Button {
                confirmReset = true
            } label: {
                Text("Reset Touch Learning")
                    .flowText(.mdEmph)
                    .foregroundStyle(FlowColor.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .confirmationDialog("Reset touch learning?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset", role: .destructive) {
                    KBTypingSettings.resetAdaptiveTouch()
                    adaptiveSummary = nil
                    Self.notifyKeyboard()
                }
            } message: {
                Text("The keyboard forgets where you tap each key and starts learning again.")
            }
        }
        .onAppear { adaptiveSummary = KBTypingSettings.adaptiveSummary }
    }

    /// Hex `AdaptiveTouchStatus`: what Settings says under the switch.
    private var adaptiveDetail: String {
        let base = "Learns where you actually tap each key and moves its centre for you. Never leaves this iPhone."
        guard adaptiveTouch else { return base }
        guard let summary = adaptiveSummary, summary.taps > 0 else { return base + " Keep typing to start learning." }
        if summary.active { return base + " In use, from \(summary.taps) taps." }
        let left = max(0, KBTypingSettings.adaptiveActiveTaps - summary.taps)
        return base + " Learning: \(summary.taps) taps so far" + (left > 0 ? ", about \(left) more to go." : ".")
    }

    private static func notifyKeyboard() { FFDarwin.post(FFConstants.Note.settingsChanged) }

    private var divider: some View {
        Rectangle().fill(FlowColor.border).frame(height: 1)
    }

    private func toggleRow(
        _ title: String, detail: String?, isOn: Binding<Bool>, onChange: @escaping (Bool) -> Void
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
            // Persist only when the user flips the switch: a programmatic refresh of the @State (e.g.
            // Adaptive Touch following Learn How I Type) must not store an explicit value.
            Toggle(title, isOn: Binding(get: { isOn.wrappedValue }, set: { value in
                isOn.wrappedValue = value
                onChange(value)
            }))
                .labelsHidden()
                .tint(FlowColor.toggleOn)
        }
        .padding(.vertical, 14)
    }
}
