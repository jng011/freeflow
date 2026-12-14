import Foundation
#if canImport(FoundationModels)
    import FoundationModels
#endif

/// Apple's on-device language model (Apple Intelligence). Used for cleanup on
/// Macs that can run it — the default on Mom's Mac. No key, nothing leaves the Mac.
enum FlowAppleModel {
    static let modelName = "on-device"

    static var isAvailable: Bool {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                if case .available = SystemLanguageModel.default.availability { return true }
            }
        #endif
        return false
    }

    #if canImport(FoundationModels)
        /// A kept-alive, prewarmed session. Holding one session resident keeps the on-device model
        /// loaded so the first cleanup after the user stops talking isn't a cold start (~2–4s → ~fast).
        @available(macOS 26.0, *)
        private final class Keeper {
            static let shared = Keeper()
            var session: LanguageModelSession?
            var instructions: String?
        }

        /// Warm the on-device model ahead of time. Call this the moment recording starts, so the
        /// model loads while the user is still speaking and cleanup is instant when they finish.
        @available(macOS 26.0, *)
        static func prewarm(systemPrompt: String?) {
            let keeper = Keeper.shared
            if keeper.session == nil || keeper.instructions != systemPrompt {
                keeper.session = LanguageModelSession(instructions: systemPrompt)
                keeper.instructions = systemPrompt
            }
            keeper.session?.prewarm()
        }
    #endif

    /// Public prewarm entry point (no-ops on unsupported OS).
    static func prewarmIfAvailable(systemPrompt: String?) {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *), isAvailable {
                prewarm(systemPrompt: systemPrompt)
            }
        #endif
    }

    static func respond(systemPrompt: String?, userPrompt: String) async throws -> String {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                // Reuse the prewarmed session when its instructions match (model already warm);
                // a fresh session is made only when the prompt changed or nothing was prewarmed.
                // A new session per call keeps each cleanup independent (no transcript build-up),
                // but the shared on-device model stays warm from prewarm().
                let keeper = Keeper.shared
                let session: LanguageModelSession
                if let warm = keeper.session, keeper.instructions == systemPrompt {
                    session = warm
                    // Drop the kept session so the next cleanup starts clean (no context carryover).
                    keeper.session = LanguageModelSession(instructions: systemPrompt)
                    keeper.session?.prewarm()
                } else {
                    session = LanguageModelSession(instructions: systemPrompt)
                }
                return try await session.respond(to: userPrompt).content
            }
        #endif
        throw NSError(
            domain: "FreeFlow", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Apple Intelligence isn’t available on this Mac."])
    }
}
