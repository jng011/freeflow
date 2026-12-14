import CoreGraphics
import Foundation

/// The engine refuses to record without a mode. The old onboarding created one;
/// Flow's onboarding does not, so a fresh install gets the same default Dictation mode here.
enum FlowModeSeeder {
    @MainActor static func ensureDefaultMode() {
        guard ModeManager.shared.configurations.isEmpty else { return }
        StarterModeFactory.install(
            kinds: [.clean],
            provider: FlowCleanupEngine.current.provider,
            modelName: FlowCleanupEngine.current.provider.defaultModel,
            transcriptionModelName: FlowTranscriptionEngine.shared.localModelKey,
            isRealtimeTranscriptionEnabled: true,
            selectedLanguage: "en"
        )
    }
}

/// Context awareness reads names on screen with on-device OCR, which needs Screen Recording.
/// macOS only shows its permission prompt when asked, so ask once while the setting is on.
enum FlowScreenContextPermission {
    private static let askedKey = "FlowScreenRecordingAsked"

    static func requestIfNeeded() {
        guard UserDefaults.standard.bool(forKey: FlowKeys.contextAwareness),
            !CGPreflightScreenCaptureAccess(),
            !UserDefaults.standard.bool(forKey: askedKey)
        else { return }
        UserDefaults.standard.set(true, forKey: askedKey)
        CGRequestScreenCaptureAccess()
    }
}
