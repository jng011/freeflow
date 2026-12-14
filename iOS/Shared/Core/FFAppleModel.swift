import Foundation
import Synchronization
#if canImport(FoundationModels)
    import FoundationModels
#endif

/// Apple's on-device language model. Keeps one prewarmed session per system prompt.
/// All calls return nil on any failure (unavailable, guardrail, timeout).
@MainActor
public enum FFAppleModel {
    /// True when Apple Intelligence's on-device model is ready on this device/process.
    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
            if case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    /// Human-readable availability (for Settings/About).
    public static var availabilityDescription: String {
        #if canImport(FoundationModels)
            switch SystemLanguageModel.default.availability {
            case .available: return "Ready"
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible: return "Not supported on this iPhone"
                case .appleIntelligenceNotEnabled: return "Turn on Apple Intelligence in Settings"
                case .modelNotReady: return "Apple Intelligence is still downloading"
                @unknown default: return "Unavailable"
                }
            }
        #else
            return "Unavailable"
        #endif
    }

    #if canImport(FoundationModels)
        private static var keptSession: LanguageModelSession?
        private static var keptInstructions: String?
    #endif

    /// Loads the model ahead of time (call when recording starts).
    public static func prewarm(systemPrompt: String) {
        #if canImport(FoundationModels)
            guard isAvailable else { return }
            if keptSession == nil || keptInstructions != systemPrompt {
                keptSession = LanguageModelSession(instructions: systemPrompt)
                keptInstructions = systemPrompt
            }
            keptSession?.prewarm()
        #endif
    }

    /// Drops the kept session (e.g. on memory warning or session end).
    public static func release() {
        #if canImport(FoundationModels)
            keptSession = nil
            keptInstructions = nil
        #endif
    }

    /// True when the last `respond` gave up at its timeout (as opposed to failing or being unavailable).
    public private(set) static var lastResponseTimedOut = false

    /// One independent response. nil on unavailability, error, or after `timeout` seconds.
    public static func respond(systemPrompt: String, userPrompt: String, timeout: TimeInterval = 4) async -> String? {
        #if canImport(FoundationModels)
            guard isAvailable else { return nil }
            let session: LanguageModelSession
            let usedWarm: Bool
            if let warm = keptSession, keptInstructions == systemPrompt, !warm.isResponding {
                session = warm
                usedWarm = true
                // Never reuse it (transcripts must not carry over). The replacement is prewarmed only after
                // this response: prewarming a second session now competes with the generation we wait on.
                keptSession = nil
            } else {
                session = LanguageModelSession(instructions: systemPrompt)
                usedWarm = false
            }
            defer {
                if usedWarm, keptSession == nil {
                    keptSession = LanguageModelSession(instructions: systemPrompt)
                    keptInstructions = systemPrompt
                    keptSession?.prewarm()
                }
            }
            lastResponseTimedOut = false
            let gate = FFResumeOnce()
            return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                gate.set(continuation)
                let work = Task { @MainActor in
                    let options = GenerationOptions(temperature: 0)
                    let text = try? await session.respond(to: userPrompt, options: options).content
                    gate.resume(text)
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(timeout))
                    work.cancel()
                    if gate.resume(nil) { lastResponseTimedOut = true }
                }
            }
        #else
            return nil
        #endif
    }
}

/// Resumes a continuation exactly once.
final class FFResumeOnce: Sendable {
    private let state = Mutex<CheckedContinuation<String?, Never>?>(nil)

    func set(_ continuation: CheckedContinuation<String?, Never>) {
        state.withLock { $0 = continuation }
    }

    /// Returns true when this call resumed it (false when it was already resumed).
    @discardableResult
    func resume(_ value: String?) -> Bool {
        let c = state.withLock { s -> CheckedContinuation<String?, Never>? in
            let c = s
            s = nil
            return c
        }
        c?.resume(returning: value)
        return c != nil
    }
}
