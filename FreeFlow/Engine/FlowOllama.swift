import AppKit
import Foundation
import os

/// Which local model cleans up dictations. Both run on this Mac; nothing leaves it.
enum FlowCleanupEngine: String, CaseIterable, Identifiable {
    case apple
    case ollama

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "Apple on-device"
        case .ollama: return "Ollama (local model)"
        }
    }

    var subtitle: String {
        switch self {
        case .apple: return "Built into macOS, no setup"
        case .ollama: return "Qwen, Gemma and more, via Ollama"
        }
    }

    static var current: FlowCleanupEngine {
        get {
            UserDefaults.standard.string(forKey: FlowKeys.cleanupEngine).flatMap(FlowCleanupEngine.init(rawValue:))
                ?? .apple
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: FlowKeys.cleanupEngine)
            NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
        }
    }

    var provider: AIProvider {
        switch self {
        case .apple: return .appleIntelligence
        case .ollama: return .ollama
        }
    }
}

/// Talks to a local Ollama server (default http://localhost:11434).
/// Memory: the model loads when you start dictating (prewarm on key-down) and is unloaded
/// once you've been idle for `idleUnloadSeconds` (default 60 s), so it isn't sitting in RAM.
/// Thinking is always off (`think: false`).
enum FlowOllama {
    static let defaultURL = "http://localhost:11434"
    static let defaultModel = "qwen3.5:4b"

    /// Models worth trying for cleanup, smallest/fastest first. Shown as one-click downloads.
    static let suggested: [(id: String, name: String, note: String)] = [
        ("qwen3.5:4b", "Qwen 3.5 4B", "Tested: ~0.5s, 4.1 GB"),
        ("hf.co/superwhisper/s1-mini-GGUF:Q4_K_M", "Superwhisper S1-mini", "Fastest (~0.2s), light cleanup, 0.5 GB"),
        ("gemma4:e2b-it-qat", "Gemma 4 E2B (QAT)", "Smallest Gemma, 4.3 GB"),
        ("gemma4:e4b-it-qat", "Gemma 4 E4B (QAT)", "Tested: most accurate, 6.1 GB"),
    ]

    private static let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "FlowOllama")

    /// The Ollama server on this Mac. Only a loopback address is accepted (any port), so
    /// cleanup text never goes to another machine; anything else falls back to the default.
    static var baseURL: String {
        let stored = UserDefaults.standard.string(forKey: FlowKeys.ollamaURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard isLoopback(stored) else { return defaultURL }
        return stored.hasSuffix("/") ? String(stored.dropLast()) : stored
    }

    /// True for an http(s) URL whose host is localhost, 127.0.0.1 or ::1.
    static func isLoopback(_ urlString: String) -> Bool {
        guard let components = URLComponents(string: urlString),
            let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = components.host?.lowercased()
        else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    static var model: String {
        let stored = UserDefaults.standard.string(forKey: FlowKeys.ollamaModel)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? defaultModel : stored
    }

    /// Seconds of idle before the model is dropped from RAM. 0 = right after each cleanup, -1 = keep loaded.
    /// -2 = smart: stay loaded, unload only when macOS reports memory pressure.
    static let smartUnload = -2
    static let unloadOptions: [(seconds: Int, title: String)] = [
        (smartUnload, "Smart: when memory is low or after 2h idle"), (0, "Right after cleanup"), (60, "After 1 minute"),
        (300, "After 5 minutes"), (-1, "Never"),
    ]

    static var idleUnloadSeconds: Int {
        UserDefaults.standard.object(forKey: FlowKeys.ollamaUnloadAfter) as? Int ?? smartUnload
    }

    /// While a dictation is in flight the server holds the model this long, so live cleanup
    /// chunks during speech never trigger a reload. The app's own idle timer unloads it sooner.
    /// Smart and Never keep it resident; smart relies on the memory-pressure monitor.
    private static var serverKeepAlive: Any {
        switch idleUnloadSeconds {
        case smartUnload: return "\(smartIdleSeconds)s"  // server-side backstop if Free Flow isn't running
        case ..<0: return -1
        default: return "10m"
        }
    }

    /// Smart mode still drops models nobody has used for a long stretch.
    static let smartIdleSeconds = 2 * 60 * 60

    // MARK: Memory pressure

    /// An idle model in RAM costs ~no power (DRAM refreshes either way), so the only reason to drop it
    /// is space. Ollama holds weights in GPU buffers macOS can't reclaim by itself, so when the system
    /// reports pressure we unload every model Ollama has loaded (and Free Flow's own diarizer).
    private nonisolated(unsafe) static var pressureSource: DispatchSourceMemoryPressure?

    /// Models Free Flow itself loaded, so quitting or memory pressure only unloads ours
    /// (not a model the user is chatting with in the Ollama app).
    private nonisolated(unsafe) static var ownModels: Set<String> = []
    private static let ownModelsLock = NSLock()

    static func noteLoaded(_ name: String) {
        ownModelsLock.lock(); ownModels.insert(name); ownModelsLock.unlock()
    }

    private static func takeOwnModels() -> [String] {
        ownModelsLock.lock(); defer { ownModelsLock.unlock() }
        let names = Array(ownModels)
        ownModels.removeAll()
        return names
    }

    private nonisolated(unsafe) static var quitObserver: NSObjectProtocol?

    /// Runs at quit: unload our models synchronously (async work would die with the process).
    private static func unloadOwnModelsBlocking() {
        let names = takeOwnModels()
        guard !names.isEmpty else { return }
        let group = DispatchGroup()
        for name in names {
            guard var req = try? request("/api/generate", body: ["model": name, "keep_alive": 0], timeout: 2) else { continue }
            req.timeoutInterval = 2
            group.enter()
            session.dataTask(with: req) { _, _, _ in group.leave() }.resume()
        }
        _ = group.wait(timeout: .now() + 2.5)
    }

    static func startMemoryPressureMonitor() {
        if quitObserver == nil {
            quitObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: nil
            ) { _ in unloadOwnModelsBlocking() }
        }
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler {
            let level = source.data.contains(.critical) ? "critical" : "warning"
            logger.notice("Memory pressure \(level, privacy: .public): unloading local models")
            unloadOwnModels()
            Task { await FlowSpeakerDiarizer.shared.release() }
        }
        source.resume()
        pressureSource = source
    }

    /// Unloads the models Free Flow loaded.
    static func unloadOwnModels() {
        let names = takeOwnModels()
        Task.detached(priority: .utility) {
            for name in names {
                _ = try? await send(try request("/api/generate", body: ["model": name, "keep_alive": 0], timeout: 5))
            }
        }
    }

    /// Chat model for jobs S1-mini can't do (prompt mode, commands, summaries).
    static var chatFallbackModel: String {
        let stored = UserDefaults.standard.string(forKey: FlowFilesSettings.summaryModelKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !stored.isEmpty && !isS1Mini(stored) ? stored : "gemma4:e4b-it-qat"
    }

    static func setModel(_ name: String) {
        let old = model
        if old != name { unload(old) }
        UserDefaults.standard.set(name, forKey: FlowKeys.ollamaModel)
        NotificationCenter.default.post(name: .AppSettingsDidChange, object: nil)
    }

    enum OllamaError: LocalizedError {
        case badURL, notRunning, http(Int, String), empty
        var errorDescription: String? {
            switch self {
            case .badURL: return "Invalid Ollama URL"
            case .notRunning: return "Ollama isn't running"
            case .http(let code, let body): return "Ollama error \(code): \(body)"
            case .empty: return "Ollama returned nothing"
            }
        }
    }

    struct InstalledModel: Identifiable, Hashable {
        let name: String
        let size: Int64
        var id: String { name }
        var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 600  // per-request timeouts are set on each URLRequest
        return URLSession(configuration: config)
    }()

    private static func request(_ path: String, body: [String: Any]?, timeout: TimeInterval) throws -> URLRequest {
        guard let url = URL(string: baseURL + path) else { throw OllamaError.badURL }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private static func send(_ req: URLRequest) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            throw OllamaError.notRunning
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw OllamaError.http(http.statusCode, String(decoding: data.prefix(300), as: UTF8.self))
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: Cleanup

    private static func chatOptions(numCtx: Int?, maxTokens: Int?) -> [String: Any] {
        var options: [String: Any] = ["temperature": 0]
        if let numCtx { options["num_ctx"] = numCtx }
        if let maxTokens { options["num_predict"] = maxTokens }
        return options
    }

    /// Superwhisper's S1-mini is a single-task normalizer, not a chat model: it must get its own
    /// fixed system prompt, a control line, and Qwen3's chat format with an empty think block.
    static func isS1Mini(_ name: String) -> Bool { name.lowercased().contains("s1-mini") }

    /// S1 chunks are <= ~450 words, so 3k tokens of context is plenty: 664 MB in RAM instead of 2.3 GB
    /// at Ollama's default 16k. Prewarm must use the same value or Ollama reloads the model.
    static let s1ContextTokens = 3072

    private static let s1SystemPrompt =
        "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."

    /// The raw transcript inside Free Flow's `<TRANSCRIPT>` wrapper (S1 can't use the rest).
    private static func bareTranscript(_ userPrompt: String) -> String {
        guard let open = userPrompt.range(of: "<TRANSCRIPT>"),
            let close = userPrompt.range(of: "</TRANSCRIPT>", range: open.upperBound..<userPrompt.endIndex)
        else { return userPrompt.trimmingCharacters(in: .whitespacesAndNewlines) }
        return String(userPrompt[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits at paragraph, then sentence, boundaries so each S1 pass stays well under ~1,000 tokens.
    private static func s1Chunks(_ text: String, maxWords: Int = 450) -> [(text: String, separator: String)] {
        var chunks: [(String, String)] = []
        for (index, paragraph) in text.components(separatedBy: "\n\n").enumerated() {
            let separator = index == 0 ? "" : "\n\n"
            let words = paragraph.split(whereSeparator: \.isWhitespace).count
            if words <= maxWords {
                chunks.append((paragraph, separator))
                continue
            }
            var current = ""
            var count = 0
            var first = true
            paragraph.enumerateSubstrings(in: paragraph.startIndex..., options: .bySentences) { sentence, _, _, _ in
                guard let sentence else { return }
                let n = sentence.split(whereSeparator: \.isWhitespace).count
                if count + n > maxWords, !current.isEmpty {
                    chunks.append((current, first ? separator : " "))
                    first = false
                    current = ""
                    count = 0
                }
                current += sentence
                count += n
            }
            if !current.isEmpty { chunks.append((current, first ? separator : " ")) }
        }
        return chunks.map { (text: $0.0.trimmingCharacters(in: .whitespacesAndNewlines), separator: $0.1) }
            .filter { !$0.text.isEmpty }
    }

    private static func s1Clean(_ userPrompt: String, model: String, timeout: TimeInterval) async throws -> String {
        let transcript = bareTranscript(userPrompt)
        let control = "[Styling: semi-formal] [Structure: prose] [Context: general]"
        var output = ""
        for chunk in s1Chunks(transcript) {
            let prompt =
                "<|im_start|>system\n\(s1SystemPrompt)<|im_end|>\n<|im_start|>user\n\(control)\n\(chunk.text)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
            let body: [String: Any] = [
                "model": model, "prompt": prompt, "raw": true, "stream": false,
                "keep_alive": serverKeepAlive,
                "options": [
                    "temperature": 0, "num_predict": 1536, "num_ctx": s1ContextTokens,
                    "stop": ["<|im_end|>", "<|im_start|>"],
                ],
            ]
            let json = try await send(try request("/api/generate", body: body, timeout: timeout))
            let cleaned = (json["response"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // S1 returns "" for filler-only input; that's correct for a short chunk, suspicious for a long one.
            if cleaned.isEmpty, chunk.text.split(whereSeparator: \.isWhitespace).count > 4 { throw OllamaError.empty }
            if !cleaned.isEmpty { output += (output.isEmpty ? "" : chunk.separator) + cleaned }
        }
        return output
    }

    static func chat(
        systemPrompt: String?, userPrompt: String, model: String? = nil, timeout: TimeInterval,
        numCtx: Int? = nil, maxTokens: Int? = nil
    ) async throws -> String {
        var messages: [[String: String]] = []
        if let systemPrompt, !systemPrompt.isEmpty { messages.append(["role": "system", "content": systemPrompt]) }
        messages.append(["role": "user", "content": userPrompt])
        var body: [String: Any] = [
            "model": model ?? self.model,
            "messages": messages,
            "stream": false,
            "think": false,
            "keep_alive": serverKeepAlive,
            "options": chatOptions(numCtx: numCtx, maxTokens: maxTokens),
        ]
        let start = Date()
        startMemoryPressureMonitor()
        await UnloadTimer.shared.cancel()
        defer { scheduleUnload() }
        var resolvedModel = model ?? self.model
        if isS1Mini(resolvedModel), !userPrompt.contains("<TRANSCRIPT>") {
            // S1 only does transcript cleanup. Prompt mode, commands etc. need a chat model.
            resolvedModel = chatFallbackModel
            body["model"] = resolvedModel
        }
        noteLoaded(resolvedModel)
        if isS1Mini(resolvedModel) {
            let text = try await s1Clean(userPrompt, model: resolvedModel, timeout: timeout)
            logger.notice(
                "Ollama S1 cleanup elapsed=\(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public)s"
            )
            return text
        }
        let json = try await send(try request("/api/chat", body: body, timeout: timeout))
        let text = ((json["message"] as? [String: Any])?["content"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        logger.notice(
            "Ollama cleanup model=\(model ?? self.model, privacy: .public) elapsed=\(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public)s"
        )
        guard !text.isEmpty else { throw OllamaError.empty }
        return text
    }

    /// Loads the model into memory (no generation) so the first cleanup isn't a cold start.
    /// Called when you start dictating; if no cleanup follows, the idle timer unloads it.
    static func prewarm() {
        startMemoryPressureMonitor()
        Task.detached(priority: .utility) {
            await UnloadTimer.shared.cancel()
            noteLoaded(model)
            var body: [String: Any] = ["model": model, "keep_alive": serverKeepAlive]
            if isS1Mini(model) { body["options"] = ["num_ctx": s1ContextTokens] }
            _ = try? await send(try request("/api/generate", body: body, timeout: 60))
            scheduleUnload(minimum: 120)  // dictation may still be running; give it room
        }
    }

    /// Drops `name` (default: the current model) from RAM now.
    static func unload(_ name: String? = nil) {
        let target = name ?? model
        Task.detached(priority: .utility) {
            await UnloadTimer.shared.cancel()
            _ = try? await send(try request("/api/generate", body: ["model": target, "keep_alive": 0], timeout: 5))
        }
    }

    private static func scheduleUnload(minimum: Int = 0) {
        let setting = idleUnloadSeconds
        let idle = setting == smartUnload ? smartIdleSeconds : setting
        guard idle >= 0 else { return }
        let delay = max(idle, minimum)
        let target = model
        Task { await UnloadTimer.shared.schedule(after: delay, model: target) }
    }

    /// One pending unload at a time; any new dictation or cleanup cancels it.
    private actor UnloadTimer {
        static let shared = UnloadTimer()
        private var task: Task<Void, Never>?

        func cancel() {
            task?.cancel()
            task = nil
        }

        func schedule(after seconds: Int, model: String) {
            task?.cancel()
            task = Task {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                _ = try? await FlowOllama.send(
                    try FlowOllama.request("/api/generate", body: ["model": model, "keep_alive": 0], timeout: 5))
            }
        }
    }

    // MARK: Models

    static func installedModels() async throws -> [InstalledModel] {
        let json = try await send(try request("/api/tags", body: nil, timeout: 3))
        let models = json["models"] as? [[String: Any]] ?? []
        return models.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            return InstalledModel(name: name, size: (item["size"] as? NSNumber)?.int64Value ?? 0)
        }
        .sorted { $0.name < $1.name }
    }

    /// Downloads `name` from the Ollama library, reporting 0...1 progress and status text.
    static func pull(_ name: String, progress: @escaping @MainActor (Double?, String) -> Void) async throws {
        var req = try request("/api/pull", body: ["model": name, "stream": true], timeout: 3600)
        req.timeoutInterval = 3600
        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw OllamaError.http(http.statusCode, "pull failed")
        }
        for try await line in bytes.lines {
            guard let data = line.data(using: .utf8),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if let error = json["error"] as? String { throw OllamaError.http(0, error) }
            let status = json["status"] as? String ?? ""
            var fraction: Double?
            if let total = (json["total"] as? NSNumber)?.doubleValue, total > 0,
                let done = (json["completed"] as? NSNumber)?.doubleValue
            {
                fraction = done / total
            }
            await progress(fraction, status)
        }
    }
}
