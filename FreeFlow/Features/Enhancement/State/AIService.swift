import Combine
import Foundation

/// Who cleans up a dictation. Both run on this Mac: Apple's on-device model or a local
/// Ollama model (Settings > AI cleanup). Nothing leaves the Mac.
enum AIProvider: String, CaseIterable {
    case appleIntelligence = "Apple Intelligence"
    case ollama = "Ollama"

    var defaultModel: String {
        switch self {
        case .appleIntelligence: FlowAppleModel.modelName
        case .ollama: FlowOllama.model
        }
    }

    var availableModels: [String] {
        switch self {
        case .appleIntelligence: [FlowAppleModel.modelName]
        case .ollama: [FlowOllama.model]
        }
    }

    var supportsEnhancement: Bool { true }
}

final class AIService: ObservableObject {
    @Published var selectedProvider: AIProvider {
        didSet {
            defaults.set(selectedProvider.rawValue, forKey: Self.providerKey)
            NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
        }
    }

    @Published private var selectedModels: [AIProvider: String] = [:]
    private let defaults = UserDefaults.standard
    private var observers: [NSObjectProtocol] = []

    private static let providerKey = "selectedAIProvider"
    private static func modelKey(_ provider: AIProvider) -> String { "\(provider.rawValue)SelectedModel" }

    init() {
        // Cleanup runs on this Mac only: Apple's on-device model or a local Ollama model.
        selectedProvider = FlowCleanupEngine.current.provider
        for provider in AIProvider.allCases {
            if let model = defaults.string(forKey: Self.modelKey(provider)), !model.isEmpty {
                selectedModels[provider] = model
            }
        }
        seedAutoLearnProvider()

        observers.append(
            NotificationCenter.default.addObserver(forName: .AppSettingsDidChange, object: nil, queue: .main) {
                [weak self] _ in
                self?.seedAutoLearnProvider()
            })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    // MARK: Providers and models

    /// Local providers that can clean up right now.
    var connectedProviders: [AIProvider] {
        AIProvider.allCases.filter { provider in
            switch provider {
            case .appleIntelligence: FlowAppleModel.isAvailable
            case .ollama: FlowCleanupEngine.current == .ollama
            }
        }
    }

    var currentModel: String { selectedModel(for: selectedProvider) }

    var availableModels: [String] { availableModels(for: selectedProvider) }

    func availableModels(for provider: AIProvider) -> [String] {
        provider.availableModels
    }

    func selectedModel(for provider: AIProvider) -> String {
        if let model = selectedModels[provider], !model.isEmpty { return model }
        return provider.defaultModel
    }

    func selectModel(_ model: String) { selectModel(model, for: selectedProvider) }

    func selectModel(_ model: String, for provider: AIProvider) {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return }
        selectedModels[provider] = model
        defaults.set(model, forKey: Self.modelKey(provider))
        NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
    }

    // MARK: Auto Learn

    func reviewAutoLearnCandidates(
        payload: String, systemPrompt: String, provider: AIProvider, modelName: String?
    ) async throws -> String {
        guard AutoLearnProviderPolicy.isSupported(provider) else { throw EnhancementError.notConfigured }
        return try await performChatCompletion(
            provider: provider, modelName: modelName, messages: [.user(payload)], systemPrompt: systemPrompt,
            localUserPrompt: payload, timeout: EnhancementRequestSettings.timeout
        ).text
    }

    /// Gives Auto Learn a provider the first time one is connected.
    private func seedAutoLearnProvider() {
        if let current = AutoLearnSettings.selectedProvider, AutoLearnProviderPolicy.isSupported(current) { return }
        let usable = connectedProviders.filter(AutoLearnProviderPolicy.isSupported)
        guard let provider = usable.contains(selectedProvider) ? selectedProvider : usable.first else { return }
        AutoLearnSettings.initializeSelectionIfNeeded(provider: provider, model: selectedModel(for: provider))
    }
}
