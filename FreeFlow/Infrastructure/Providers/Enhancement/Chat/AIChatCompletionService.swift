import Foundation
import LLMkit

struct AIChatCompletionResult: Sendable {
    let text: String
}

extension AIService {
    /// Runs a chat completion on this Mac: Apple's on-device model or a local Ollama model.
    func performChatCompletion(
        provider: AIProvider,
        modelName: String?,
        messages: [ChatMessage],
        systemPrompt: String? = nil,
        localUserPrompt: String? = nil,
        timeout: TimeInterval = 30
    ) async throws -> AIChatCompletionResult {
        let resolvedModel = modelName?.isEmpty == false ? modelName! : selectedModel(for: provider)
        let userPrompt = localUserPrompt ?? chatPrompt(from: messages)

        let result: String
        switch provider {
        case .ollama:
            do {
                result = try await FlowOllama.chat(
                    systemPrompt: systemPrompt, userPrompt: userPrompt, model: resolvedModel, timeout: timeout)
            } catch {
                // Fail safe: if Ollama is down or the model is missing, clean up with Apple's
                // on-device model instead of pasting raw text.
                guard FlowAppleModel.isAvailable, !(error is CancellationError) else { throw error }
                result = try await FlowAppleModel.respond(systemPrompt: systemPrompt, userPrompt: userPrompt)
            }
        case .appleIntelligence:
            result = try await FlowAppleModel.respond(systemPrompt: systemPrompt, userPrompt: userPrompt)
        }

        return AIChatCompletionResult(text: result)
    }

    func completeChat(
        provider: AIProvider,
        modelName: String?,
        messages: [ChatMessage],
        systemPrompt: String? = nil,
        timeout: TimeInterval = 30
    ) async throws -> String {
        let completion = try await performChatCompletion(
            provider: provider,
            modelName: modelName,
            messages: messages,
            systemPrompt: systemPrompt,
            timeout: timeout
        )
        return AIEnhancementOutputFilter.filter(completion.text)
    }

    private func chatPrompt(from messages: [ChatMessage]) -> String {
        let formattedMessages = messages.map { message in
            let label: String
            switch message.role {
            case "assistant":
                label = "assistant"
            case "user":
                label = "user"
            case "system":
                label = "system"
            default:
                label = "other"
            }
            return """
                <message role="\(label)">
                \(message.content)
                </message>
                """
        }
        .joined(separator: "\n\n")

        return """
            <conversation>
            \(formattedMessages)
            </conversation>
            """
    }
}
