import Foundation

/// Which model cleans dictations. Stored in the App Group defaults next to `FFSettings.cleanupEnabled`
/// (which stays the master switch: Off in the picker turns it off).
public enum FFCleanupBackend: String, CaseIterable, Identifiable, Sendable {
    /// Superwhisper's S1-mini (Qwen3 0.6B fine-tune, GGUF Q4_K_M) through llama.cpp on the CPU.
    case s1Mini = "s1-mini"
    /// Apple Intelligence's on-device model (Foundation Models).
    case apple
    /// No AI: fillers, "scratch that" and numbers are still fixed deterministically.
    case off

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .s1Mini: return "S1-mini"
        case .apple: return "Apple Intelligence"
        case .off: return "Off"
        }
    }
}

public enum FFCleanupSettings {
    static let backendKey = "ff.settings.cleanupBackend"

    /// The person's explicit pick, or nil (never picked: S1-mini once it's downloaded, else Apple Intelligence).
    public static var preferredBackend: FFCleanupBackend? {
        get {
            if !FFSettings.cleanupEnabled { return .off }
            return FFGroup.defaults.string(forKey: backendKey).flatMap(FFCleanupBackend.init(rawValue:))
        }
        set {
            switch newValue {
            case .off?:
                FFSettings.cleanupEnabled = false
            case let backend?:
                FFGroup.defaults.set(backend.rawValue, forKey: backendKey)
                FFSettings.cleanupEnabled = true
            case nil:
                FFGroup.defaults.removeObject(forKey: backendKey)
                FFSettings.cleanupEnabled = true
            }
        }
    }
}

/// The local cleanup model (S1-mini). Implemented in the app target (llama.cpp is linked there only) and
/// registered at launch with `FFCleanup.localEngine = ...`; the keyboard never has one.
@MainActor
public protocol FFLocalCleanupEngine: AnyObject {
    /// The model file is on disk (it loads on demand).
    var isDownloaded: Bool { get }
    /// True when the last `clean` gave up at its deadline.
    var lastResponseTimedOut: Bool { get }
    /// Loads the model in the background (call when a session or recording starts).
    func prewarm()
    /// Frees the model (session end, memory warning). Aborts a running generation.
    func release()
    /// Aborts a running generation (its `clean` returns nil).
    func cancel()
    /// Cleans already pre-passed text. nil on failure, timeout or when not downloaded. "" is a valid result
    /// (the input was only filler).
    func clean(_ text: String, timeout: TimeInterval) async -> String?
}
