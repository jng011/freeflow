import SwiftUI

enum FlowCleanupLevel: String, CaseIterable, Identifiable {
    case none, light, medium, high
    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        case .light: return "Light"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }

    var detail: String {
        switch self {
        case .none: return "Transcribes exactly what you said, including mistakes"
        case .light: return "Cleans up filler words and grammar"
        case .medium: return "Edits for clarity and conciseness"
        case .high: return "Rewrites for brevity and polish"
        }
    }
}

/// Turns AI cleanup on or off the same way the Engine page did: through the default mode,
/// FlowCleanupAutoEnabled mirrors the switch. Which local model cleans up is FlowCleanupEngine.
@MainActor
enum FlowCleanupSwitch {
    static var defaultMode: ModeConfig? {
        ModeManager.shared.configurations.first(where: \.isDefault) ?? ModeManager.shared.configurations.first
    }

    static var isOn: Bool {
        defaultMode?.isAIEnhancementEnabled ?? UserDefaults.standard.bool(forKey: FlowLegacyKeys.liveCleanup)
    }

    static func set(_ on: Bool, aiService: AIService) {
        UserDefaults.standard.set(on, forKey: FlowLegacyKeys.liveCleanup)
        if var mode = defaultMode {
            mode.isAIEnhancementEnabled = on
            if on {
                if mode.selectedPrompt == nil { mode.selectedPrompt = PromptTemplates.defaultPromptId.uuidString }
                let provider = FlowCleanupEngine.current.provider
                mode.selectedAIProvider = provider.rawValue
                mode.selectedAIModel = aiService.selectedModel(for: provider)
            }
            ModeManager.shared.updateConfiguration(mode)
        }
        NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
    }
}

struct FlowAICleanupPane: View {
    @EnvironmentObject private var presenter: FlowSettingsPresenter
    @EnvironmentObject private var aiService: AIService

    @AppStorage(FlowKeys.autoCleanupLevel) private var levelRaw = FlowCleanupLevel.light.rawValue
    @AppStorage(FlowKeys.cleanupCustomRules) private var customRules = ""
    @AppStorage(FlowKeys.pressEnterCommand) private var pressEnter = false
    @AppStorage(FlowAskSiriCommand.enabledKey) private var askSiri = false
    @AppStorage(FlowPromptMode.enabledKey) private var promptMode = true
    @AppStorage(FlowLegacyKeys.skipShortEnhancement) private var skipShort = true
    @AppStorage(FlowLegacyKeys.shortEnhancementWordThreshold) private var shortThreshold = 8
    @AppStorage(EnhancementRequestSettings.timeoutKey) private var timeoutSeconds = EnhancementRequestSettings
        .defaultTimeoutSeconds
    @AppStorage(EnhancementRequestSettings.retryOnTimeoutKey) private var retryOnTimeout = EnhancementRequestSettings
        .defaultRetryOnTimeout

    @State private var cleanupOn = false
    @State private var styleRevision = 0
    @AppStorage(FlowKeys.ollamaUnloadAfter) private var unloadAfter = FlowOllama.smartUnload
    @State private var engine = FlowCleanupEngine.current
    @State private var ollamaModel = FlowOllama.model
    @State private var ollamaURL = FlowOllama.baseURL
    @State private var ollamaStatus: OllamaStatus = .checking
    @State private var installed: [FlowOllama.InstalledModel] = []
    @State private var pullName = ""
    @State private var pullState: PullState = .idle
    @State private var testResult: String?
    @State private var isTesting = false

    enum OllamaStatus: Equatable { case checking, running, notRunning }
    enum PullState: Equatable { case idle, pulling(String, Double?), failed(String) }

    private static let rulesLimit = 1000

    private var level: FlowCleanupLevel { FlowCleanupLevel(rawValue: levelRaw) ?? .light }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            cleanupCard
            styleCard
            rulesCard
            modelCard
            voiceCommandsCard
            advanced
        }
        .onAppear(perform: load)
    }

    // MARK: Cleanup

    private var cleanupCard: some View {
        FlowSettingsSection(title: "Cleanup") {
            FlowSettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Cleanup level")
                        .flowText(.smEmph)
                        .foregroundStyle(FlowColor.foreground)
                    HStack(spacing: 8) {
                        ForEach(FlowCleanupLevel.allCases) { item in
                            FlowSettingsChip(title: item.title, isSelected: level == item) {
                                setLevel(item)
                            }
                        }
                    }
                    Text(level.detail)
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                }
                .padding(.vertical, 8)

                if level != .none {
                    FlowSettingsRow(
                        title: "Clean up while dictating",
                        description: "Free Flow tidies your words with AI before pasting."
                    ) {
                        FlowSettingsSwitch(
                            isOn: Binding(
                                get: { cleanupOn },
                                set: { newValue in
                                    cleanupOn = newValue
                                    FlowCleanupSwitch.set(newValue, aiService: aiService)
                                }
                            ))
                    }
                }
            }
        }
    }

    private func setLevel(_ newLevel: FlowCleanupLevel) {
        let oldLevel = level
        guard newLevel != oldLevel else { return }
        let defaults = UserDefaults.standard
        if newLevel == .none {
            defaults.set(FlowCleanupSwitch.isOn, forKey: FlowSettingsPrivateKeys.previousLiveCleanup)
            FlowCleanupSwitch.set(false, aiService: aiService)
            cleanupOn = false
        } else if oldLevel == .none {
            let previous =
                defaults.object(forKey: FlowSettingsPrivateKeys.previousLiveCleanup) as? Bool ?? true
            FlowCleanupSwitch.set(previous, aiService: aiService)
            cleanupOn = previous
        }
        levelRaw = newLevel.rawValue
        NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
    }

    // MARK: Style

    private var styleCard: some View {
        FlowSettingsSection(title: "Style", subtitle: "Style formatting only applies in English.") {
            FlowSettingsCard {
                styleRow("Personal messages", category: .personal)
                styleRow("Work messages", category: .work)
                styleRow("Email", category: .email)
                styleRow("Other", category: .other)
            }
            .id(styleRevision)
        }
    }

    private func styleRow(_ title: String, category: FlowStyleCategory) -> some View {
        let presets: [FlowStylePreset] =
            category == .personal ? [.formal, .casual, .veryCasual] : [.formal, .casual, .excited]
        return FlowSettingsRow(title: title, description: styleSubtitle(FlowDefaults.stylePreset(for: category))) {
            FlowSettingsDropdown(
                selection: Binding(
                    get: { FlowDefaults.stylePreset(for: category) },
                    set: { newValue in
                        FlowDefaults.setStylePreset(newValue, for: category)
                        styleRevision += 1
                    }
                ),
                options: presets.map {
                    FlowSettingsOption(value: $0, title: styleTitle($0), subtitle: styleSubtitle($0))
                }
            )
        }
    }

    private func styleTitle(_ preset: FlowStylePreset) -> String {
        switch preset {
        case .formal: return "Formal"
        case .casual: return "Casual"
        case .veryCasual: return "very casual"
        case .excited: return "Excited"
        }
    }

    private func styleSubtitle(_ preset: FlowStylePreset) -> String {
        switch preset {
        case .formal: return "Caps + Punctuation"
        case .casual: return "Caps + Less punctuation"
        case .veryCasual: return "No Caps + Less punctuation"
        case .excited: return "More exclamations"
        }
    }

    // MARK: Rules

    private var rulesCard: some View {
        FlowSettingsSection(title: "Your rules") {
            FlowSettingsCard {
                VStack(alignment: .trailing, spacing: 8) {
                    FlowSettingsTextArea(
                        placeholder: "Example: Always write numbers as digits. Spell my company as ACME.",
                        text: Binding(
                            get: { customRules },
                            set: { newValue in
                                customRules = String(newValue.prefix(Self.rulesLimit))
                                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
                            }
                        ),
                        height: 120
                    )
                    Text("\(customRules.count)/\(Self.rulesLimit)")
                        .flowText(.xs)
                        .monospacedDigit()
                        .foregroundStyle(FlowColor.foregroundTertiary)
                }
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: Model

    private var engineOptions: [FlowSettingsOption<FlowCleanupEngine>] {
        FlowCleanupEngine.allCases.map { FlowSettingsOption(value: $0, title: $0.title, subtitle: $0.subtitle) }
    }

    private var installedOptions: [FlowSettingsOption<String>] {
        var options = installed.map { model in
            FlowSettingsOption(
                value: model.name, title: model.name,
                subtitle: FlowOllama.suggested.first(where: { $0.id == model.name })?.note ?? model.sizeText)
        }
        if !ollamaModel.isEmpty, !options.contains(where: { $0.value == ollamaModel }) {
            options.insert(FlowSettingsOption(value: ollamaModel, title: ollamaModel, subtitle: "Not downloaded"), at: 0)
        }
        return options
    }

    private var modelCard: some View {
        FlowSettingsSection(title: "Model", subtitle: "Both options run on this Mac. Nothing leaves it.") {
            FlowSettingsCard {
                FlowSettingsRow(
                    title: "Cleanup model",
                    description: engine == .apple
                        ? "Apple Intelligence's built-in model."
                        : "Falls back to Apple on-device if Ollama isn't reachable.",
                    controlWidth: 240
                ) {
                    FlowSettingsDropdown(
                        selection: Binding(get: { engine }, set: { setEngine($0) }),
                        options: engineOptions,
                        width: 240
                    )
                }

                if engine == .ollama {
                    ollamaRows
                }
            }
        }
    }

    @ViewBuilder
    private var ollamaRows: some View {
        FlowSettingsRow(title: "Ollama", controlWidth: 240) {
            ollamaStatusText
        } control: {
            HStack(spacing: 8) {
                if ollamaStatus == .notRunning {
                    FlowSettingsActionButton(title: "Open Ollama") { openOllama() }
                }
                FlowSettingsActionButton(title: "Refresh") { refreshOllama() }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }

        FlowSettingsRow(
            title: "Ollama model",
            description: "Models you've downloaded in Ollama.",
            controlWidth: 240
        ) {
            FlowSettingsDropdown(
                selection: Binding(
                    get: { ollamaModel },
                    set: { newValue in
                        ollamaModel = newValue
                        FlowOllama.setModel(newValue)
                        testResult = nil
                    }
                ),
                options: installedOptions,
                width: 240,
                placeholder: "No models yet"
            )
        }

        FlowSettingsRow(
            title: "Free up memory",
            description: "An idle model uses almost no battery. Smart keeps it ready and gives the memory back when your Mac needs it.",
            controlWidth: 240
        ) {
            FlowSettingsDropdown(
                selection: Binding(
                    get: { unloadAfter },
                    set: { newValue in
                        unloadAfter = newValue
                        if newValue == 0 { FlowOllama.unload() }
                        NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
                    }
                ),
                options: FlowOllama.unloadOptions.map { FlowSettingsOption(value: $0.seconds, title: $0.title) },
                width: 240
            )
        }

        FlowSettingsRow(title: "Test speed", controlWidth: 240) {
            Text(testResult ?? "Cleans a sample sentence and times it.")
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundTertiary)
                .fixedSize(horizontal: false, vertical: true)
        } control: {
            FlowSettingsActionButton(title: isTesting ? "Testing..." : "Run test") { runTest() }
                .disabled(isTesting || ollamaStatus != .running)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }

        VStack(alignment: .leading, spacing: 10) {
            Text("Download a model")
                .flowText(.smEmph)
                .foregroundStyle(FlowColor.foreground)
            HStack(spacing: 8) {
                ForEach(FlowOllama.suggested, id: \.id) { item in
                    FlowSettingsChip(
                        title: installed.contains(where: { $0.name == item.id }) ? "\(item.name) ✓" : item.name,
                        isSelected: pullName == item.id
                    ) { pullName = item.id }
                }
            }
            HStack(spacing: 8) {
                FlowSettingsTextField(placeholder: "Model tag, e.g. gemma4:e2b-it-qat", text: $pullName) { startPull() }
                FlowSettingsActionButton(title: isPulling ? "Downloading..." : "Download") { startPull() }
                    .disabled(isPulling || pullName.trimmingCharacters(in: .whitespaces).isEmpty
                        || ollamaStatus != .running)
            }
            pullStatusText
            Text(FlowOllama.suggested.first(where: { $0.id == pullName })?.note
                ?? "Any tag from ollama.com/library works. Smaller models clean up faster.")
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundTertiary)
        }
        .padding(.vertical, 8)

        FlowSettingsRow(
            title: "Server URL", description: "Where Ollama listens on this Mac (localhost only).", controlWidth: 240
        ) {
            FlowSettingsTextField(placeholder: FlowOllama.defaultURL, text: $ollamaURL) {
                let entered = ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if FlowOllama.isLoopback(entered) {
                    UserDefaults.standard.set(entered, forKey: FlowKeys.ollamaURL)
                } else {
                    UserDefaults.standard.removeObject(forKey: FlowKeys.ollamaURL)
                }
                ollamaURL = FlowOllama.baseURL
                refreshOllama()
            }
        }
    }

    private var isPulling: Bool {
        if case .pulling = pullState { return true }
        return false
    }

    @ViewBuilder
    private var ollamaStatusText: some View {
        switch ollamaStatus {
        case .checking:
            Text("Checking...").flowText(.sm).foregroundStyle(FlowColor.foregroundTertiary)
        case .running:
            Text("Running · \(installed.count) model\(installed.count == 1 ? "" : "s")")
                .flowText(.sm).foregroundStyle(FlowColor.success)
        case .notRunning:
            Text("Not running at \(FlowOllama.baseURL)")
                .flowText(.sm).foregroundStyle(FlowColor.destructive)
        }
    }

    @ViewBuilder
    private var pullStatusText: some View {
        switch pullState {
        case .idle:
            EmptyView()
        case .pulling(let status, let fraction):
            HStack(spacing: 8) {
                if let fraction {
                    ProgressView(value: fraction).frame(width: 160)
                    Text("\(Int(fraction * 100))%").flowText(.sm).monospacedDigit()
                        .foregroundStyle(FlowColor.foregroundTertiary)
                }
                Text(status).flowText(.sm).foregroundStyle(FlowColor.foregroundTertiary).lineLimit(1)
            }
        case .failed(let message):
            Text(message).flowText(.sm).foregroundStyle(FlowColor.destructive)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func setEngine(_ newValue: FlowCleanupEngine) {
        engine = newValue
        FlowCleanupEngine.current = newValue
        aiService.selectedProvider = newValue.provider
        testResult = nil
        if newValue == .ollama {
            refreshOllama()
        } else {
            FlowOllama.unload()
            FlowAppleModel.prewarmIfAvailable(systemPrompt: nil)
        }
    }

    private func refreshOllama() {
        ollamaStatus = .checking
        Task {
            do {
                installed = try await FlowOllama.installedModels()
                ollamaStatus = .running
                // First run: pick a downloaded model if the default isn't there.
                if !installed.contains(where: { $0.name == ollamaModel }), let first = installed.first,
                    UserDefaults.standard.string(forKey: FlowKeys.ollamaModel) == nil
                {
                    ollamaModel = first.name
                    FlowOllama.setModel(first.name)
                }
            } catch {
                installed = []
                ollamaStatus = .notRunning
            }
        }
    }

    private func openOllama() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.electron.ollama") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        } else if let url = URL(string: "https://ollama.com/download") {
            NSWorkspace.shared.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { refreshOllama() }
    }

    private func startPull() {
        let name = pullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isPulling else { return }
        pullState = .pulling("Starting...", nil)
        Task {
            do {
                try await FlowOllama.pull(name) { fraction, status in
                    pullState = .pulling(status, fraction)
                }
                pullState = .idle
                installed = (try? await FlowOllama.installedModels()) ?? installed
                ollamaModel = name
                FlowOllama.setModel(name)
                FlowToastCenter.shared.show("\(name) downloaded")
            } catch {
                pullState = .failed(error.localizedDescription)
            }
        }
    }

    private func runTest() {
        isTesting = true
        testResult = "Loading model..."
        let model = ollamaModel
        Task {
            defer { isTesting = false }
            do {
                let system = "Clean up this dictation: fix punctuation and remove filler words. Return only the text."
                // Warm-up so the timing reflects a loaded model, like a real dictation.
                _ = try await FlowOllama.chat(systemPrompt: system, userPrompt: "hi", model: model, timeout: 120)
                let start = Date()
                let output = try await FlowOllama.chat(
                    systemPrompt: system,
                    userPrompt: "um so I think we should uh meet on friday at like three and then go over the the plan",
                    model: model, timeout: 60)
                let elapsed = Date().timeIntervalSince(start)
                testResult = String(format: "%.2fs · ", elapsed) + output
            } catch {
                testResult = error.localizedDescription
            }
        }
    }

    // MARK: Voice commands

    private var voiceCommandsCard: some View {
        FlowSettingsSection(title: "Voice commands") {
            FlowSettingsCard {
                FlowSettingsRow(
                    title: "Press enter command",
                    description: "Say 'press enter' at the end of a dictation to send it"
                ) {
                    FlowSettingsSwitch(
                        isOn: Binding(
                            get: { pressEnter },
                            set: { newValue in
                                pressEnter = newValue
                                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
                            }
                        ))
                }

                FlowSettingsRow(
                    title: "Prompt mode",
                    description: "Hold Ctrl with fn to turn what you say into a structured prompt for an AI"
                ) {
                    FlowSettingsSwitch(
                        isOn: Binding(
                            get: { promptMode },
                            set: { newValue in
                                promptMode = newValue
                                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
                            }
                        ))
                }

                FlowSettingsRow(
                    title: "Ask Siri command",
                    description: "Start with 'ask Siri' to send the rest to Spotlight and press Return"
                ) {
                    FlowSettingsSwitch(
                        isOn: Binding(
                            get: { askSiri },
                            set: { newValue in
                                askSiri = newValue
                                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
                            }
                        ))
                }
            }
        }
    }

    // MARK: Advanced

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 16) {
            FlowSettingsHeading(title: "Advanced")
            FlowSettingsCard {
                FlowSettingsRow(title: "Skip cleanup for short dictations", controlWidth: 220) {
                    if skipShort {
                        FlowSettingsStepper(
                            value: notifying($shortThreshold),
                            range: 1...20,
                            label: { $0 == 1 ? "Up to 1 word" : "Up to \($0) words" }
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } control: {
                    FlowSettingsSwitch(isOn: notifying($skipShort))
                }

                FlowSettingsRow(title: "Request timeout", description: "How long to wait for the AI model", controlWidth: 220) {
                    FlowSettingsStepper(
                        value: notifying($timeoutSeconds),
                        range: 5...60,
                        label: { "\($0) s" }
                    )
                }

                FlowSettingsRow(title: "Retry on timeout") {
                    FlowSettingsSwitch(isOn: notifying($retryOnTimeout))
                }

                FlowSettingsRow(title: "Advanced: Modes", description: "Per-app prompts and models") {
                    FlowSettingsActionButton(title: "Open") { presenter.sheet = .modes }
                }
            }
        }
    }

    // MARK: Actions

    private func notifying<T>(_ binding: Binding<T>) -> Binding<T> {
        Binding(
            get: { binding.wrappedValue },
            set: { newValue in
                binding.wrappedValue = newValue
                NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
            }
        )
    }

    private func load() {
        cleanupOn = level != .none && FlowCleanupSwitch.isOn
        shortThreshold = min(max(shortThreshold, 1), 20)
        timeoutSeconds = min(max(timeoutSeconds, 5), 60)
        engine = FlowCleanupEngine.current
        aiService.selectedProvider = engine.provider
        if engine == .ollama { refreshOllama() }
    }

}
