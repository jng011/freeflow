import AppKit
import ApplicationServices
import Foundation

/// The opt-in "ask Siri" voice command: a dictation that starts with "ask Siri" opens
/// Spotlight (Cmd+Space), types the rest there, and presses Return, so Spotlight's
/// Siri/AI answers it instead of the text landing in the current app.
enum FlowAskSiriCommand {
    static let enabledKey = "FlowAskSiriCommand"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// "Ask Siri, what's the weather?" / "Hey, ask Siri what's the weather" -> "What's the weather?"
    private static let regex = try? NSRegularExpression(
        // Whisper sometimes hears "ask Siri" as "asked Siri" (seen on the voice-clone test).
        pattern: #"^\s*(?:(?:hey|okay|ok|um|uh)[\s,.!]*)?ask(?:ed|s)?\s+siri\b[\s,.:;!?-]*"#,
        options: [.caseInsensitive]
    )

    /// The question with the command removed, or nil when the dictation doesn't start with it.
    static func question(in text: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
            let matchRange = Range(match.range, in: text)
        else { return nil }
        var rest = String(text[matchRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return nil }
        if let first = rest.first, first.isLowercase {
            rest = first.uppercased() + rest.dropFirst()
        }
        return rest
    }

    /// PID of the process that owns the system-wide focused UI element, or nil if it can't be read.
    /// Used to tell whether Cmd+Space actually moved focus to Spotlight.
    private static func focusedPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
            let element = focused
        else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element as! AXUIElement, &pid) == .success else { return nil }
        return pid
    }

    /// Cmd+Space, confirm Spotlight took focus, then paste + Return.
    /// Fail-safe: if focus never left the current app (Cmd+Space grabbed by input-source
    /// switching, Spotlight shortcut disabled, etc.) we abort instead of dumping the raw
    /// question into whatever the user was typing in.
    @MainActor
    static func send(_ question: String) async -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        let space: CGKeyCode = 49
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: space, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: space, keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        // The app we'd wrongly dump into if Spotlight never opens.
        let targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        FlowBarController.shared.showToast(FlowBarToast(style: .mini, title: "Asking Siri", icon: .siri, duration: 2.5))
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        // Spotlight's field takes a moment to appear and take focus.
        try? await Task.sleep(nanoseconds: 450_000_000)
        // If focus is still in the target app, Cmd+Space didn't open Spotlight. Bail out
        // rather than paste the question as literal text into the user's document.
        if let targetPID, focusedPID() == targetPID {
            FlowBarController.shared.showToast(
                FlowBarToast(
                    style: .mini, title: "Spotlight didn’t open — check ⌘Space", icon: .circleAlert, duration: 3))
            return false
        }
        let outcome = await CursorPaster.startPasteAtCursor(question, keepOnClipboard: false).value
        guard outcome.result.didPostPasteCommand else { return false }
        try? await Task.sleep(nanoseconds: 200_000_000)
        CursorPaster.performSendKey(.enter)
        return true
    }
}
