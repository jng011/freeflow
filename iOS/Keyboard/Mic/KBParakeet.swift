import Foundation
import UIKit
import os

#if FF_KEYBOARD_PARAKEET
import CoreML
import FluidAudio
#endif

/// "Speech model in keyboard": Parakeet in the keyboard's own process, used when Free Flow isn't running so a
/// cold start needs no trip through the app. Adapted from Hex's `HEXKeyboard/KeyboardParakeet.swift`
/// (github.com/anomalyco/hex at 052ae25, MIT, Copyright (c) 2026 Christopher Langton): load after the keyboard's first frame,
/// off the main thread, from the App Group, on the CPU and Neural Engine only (never the GPU, which iOS gives
/// a keyboard only in the background role); keep it while the process lives, drop it on a memory warning; a
/// dictation never waits for a first compile beyond the keyboard's patience; a load or run that ended the
/// keyboard twice in a row keeps the model out for a day (`FFKeyboardModelKillGuard`); Hex's measured memory
/// budget (`FFKeyboardModelBudget`). Changes from Hex: the model is the one picked in Free Flow (Ultra or
/// Small), samples come from Free Flow's web mic (16 kHz Float32 in memory, capped at 90 s), and whenever the
/// model can't run the keyboard hands the recording to the Free Flow app (Parakeet there), never to Apple's
/// speech recognition.
///
/// Built for real only with the keyboard target linking FluidAudio and defining FF_KEYBOARD_PARAKEET (project.yml);
/// otherwise this compiles to a stub that is never available (the keyboard then always uses the app).
@MainActor
final class KBParakeet {
    static let shared = KBParakeet()

    struct Transcript {
        let text: String
        let model: String
        let seconds: Double
    }

    /// Readiness changed (loaded, released, set aside): the keyboard re-renders (mic instead of Start).
    var onChange: (() -> Void)?

    private let log = Logger(subsystem: FFConstants.logSubsystem, category: "KBParakeet")
    private var lastNote = ""
    private var memoryWarnedAt: Date?
    private var notedLaunch = false
    /// iOS warned about memory: no new load in this process for this long.
    static let reloadAfterWarning: TimeInterval = 300
    /// A load this long compiled the model for the Neural Engine (Hex: 0.3 s warm, 12-17 s compiling).
    static let compilingLoad: TimeInterval = 5

    #if FF_KEYBOARD_PARAKEET
    private struct Loaded {
        let model: String
        let manager: AsrManager
        let seconds: Double
    }

    private var loaded: Loaded?
    private var loadTask: Task<Void, Never>?
    private var loadingModel: String?
    /// Models that didn't load or didn't land on the Neural Engine in this process.
    private var setAside: Set<String> = []
    private var isTranscribing = false
    private var releaseAfterTranscription = false
    #endif

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { KBParakeet.shared.handleMemoryWarning() }
        }
    }

    /// The model id ("ultra" / "small") the app is set to.
    private var wanted: String { FFSettings.parakeetModel == "small" ? "small" : "ultra" }

    /// The wanted model is in memory and on the Neural Engine.
    var isReady: Bool {
        #if FF_KEYBOARD_PARAKEET
        return FFKeyboardModelSettings.isEnabled && loaded?.model == wanted
        #else
        return false
        #endif
    }

    /// A load of the wanted model is under way (a dictation may record meanwhile and wait for it at stop).
    var isLoading: Bool {
        #if FF_KEYBOARD_PARAKEET
        return FFKeyboardModelSettings.isEnabled && loadTask != nil && loadingModel == wanted
        #else
        return false
        #endif
    }

    /// Whether a dictation starting now should record for the keyboard's own model.
    var canTakeDictation: Bool { isReady || isLoading }

    // MARK: Warm-up

    /// After the keyboard's first frame: notes the keyboard's memory limit for Settings, then loads the model
    /// when everything allows it. Idempotent. `wanted`: only when it would be used (no Free Flow session).
    func warmUp() {
        let memory = FFKeyboardModelBudget.memory()
        if memory.available > 0 { FFKeyboardModelSettings.recordKeyboardLimit(memory.footprint + memory.available) }
        if !notedLaunch {
            notedLaunch = true
            FFKeyboardModelKillGuard.noteLaunch()
        }
        #if FF_KEYBOARD_PARAKEET
        guard FFKeyboardModelSettings.isEnabled else {
            if loaded != nil { release(reason: "turned off") }
            return
        }
        let model = wanted
        if loaded?.model == model {
            if FFKeyboardModelSettings.status?.state != .ready { FFKeyboardModelSettings.setStatus(.ready, model: model) }
            return
        }
        guard loadTask == nil, !setAside.contains(model) else { return }
        guard let version = Self.version(model) else { return }
        if !Self.isDownloaded(model, version: version) {
            // An older build's group folder may still hold it: move it into the canonical store first.
            FFModelStore.migrateLegacy { folder in
                guard let v = Self.version(forRepoFolder: folder.lastPathComponent) else { return nil }
                return AsrModels.modelsExist(at: folder, version: v)
            }
        }
        guard Self.isDownloaded(model, version: version) else {
            // Say so honestly (not "short of memory"): the app downloads it, this keyboard can't.
            note("not loaded: \(model) isn't downloaded at \(FFModelStore.root.path)")
            if FFKeyboardModelSettings.status?.reason != .notDownloaded || FFKeyboardModelSettings.status?.model != model {
                FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .notDownloaded)
            }
            return
        }
        if FFKeyboardModelBudget.limitTooSmall(footprint: memory.footprint, available: memory.available) {
            note("not loaded: keyboard limit under \(FFKeyboardModelBudget.requiredLimit / FFKeyboardModelBudget.megabyte) MB \(FFKeyboardModelBudget.describe(memory))")
            FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .smallLimit)
            return
        }
        if FFKeyboardModelKillGuard.isSetAside {
            note("not loaded: it ended the keyboard twice in a row")
            FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .loadFailed)
            return
        }
        if model == "small" {
            // Small returns empty text on some Neural Engines (a Mac's, in testing), so the keyboard runs it
            // only once the app's self-test passed it on this iPhone's Neural Engine. Failed: on the CPU its
            // weights would sit in the keyboard's footprint, so the app transcribes. Untested: wait for it.
            switch FFGroup.defaults.string(forKey: FFConstants.Keys.smallComputeUnits) {
            case "ane": break
            case "cpu":
                FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .cpuOnly)
                setAside.insert(model)
                return
            default:
                note("small not loaded: the app hasn't tested it on this Neural Engine yet")
                return
            }
        }
        if let warned = memoryWarnedAt, Date().timeIntervalSince(warned) < Self.reloadAfterWarning {
            note("not loaded after a memory warning")
            FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .memoryWarning)
            return
        }
        guard FFKeyboardModelBudget.allowsLoad(footprint: memory.footprint, available: memory.available) else {
            note("not loaded: short of memory \(FFKeyboardModelBudget.describe(memory))")
            FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .shortOfMemory, free: memory.available)
            return
        }
        guard Self.hasNeuralEngine else {
            setAside.insert(model)
            FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: .noNeuralEngine)
            return
        }
        if loaded != nil { release(reason: "model changed") }
        startLoad(model, version: version)
        onChange?()
        #endif
    }

    /// Waits up to `timeout` for a load in flight. True when the wanted model is ready.
    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isReady, isLoading, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return isReady
    }

    // MARK: Transcription

    /// 16 kHz mono Float32 -> text with the loaded model, or nil when the app must transcribe instead (not
    /// loaded, another transcription running, longer than `FFKeyboardModelBudget.longestAudio`, short of
    /// memory, nothing heard, or an error). The reason is logged.
    func transcribe(_ samples: [Float]) async -> Transcript? {
        #if FF_KEYBOARD_PARAKEET
        let seconds = Double(samples.count) / 16_000
        let before = FFKeyboardModelBudget.memory()
        func fallback(_ reason: String) -> Transcript? {
            note("dictation goes to the app (\(reason)), audio \(String(format: "%.1f", seconds)) s \(FFKeyboardModelBudget.describe(before))")
            return nil
        }
        guard let loaded, loaded.model == wanted else { return fallback(loadTask != nil ? "still loading" : "not loaded") }
        guard !isTranscribing else { return fallback("another transcription running") }
        guard FFKeyboardModelBudget.allowsTranscription(
            footprint: before.footprint, available: before.available, audioSeconds: seconds)
        else { return fallback(seconds > FFKeyboardModelBudget.longestAudio ? "longer than 90 s" : "short of memory") }
        isTranscribing = true
        FFKeyboardModelKillGuard.begin()
        var ranOK = false
        defer {
            FFKeyboardModelKillGuard.end(ok: ranOK)
            isTranscribing = false
            if releaseAfterTranscription {
                releaseAfterTranscription = false
                release(reason: "memory warning")
            }
        }
        let started = Date()
        do {
            let result = try await Self.run(loaded.manager, samples)
            ranOK = true
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let took = Date().timeIntervalSince(started)
            guard !text.isEmpty else { return fallback("\(loaded.model) heard nothing") }
            let after = FFKeyboardModelBudget.memory()
            log.info(
                "keyboard \(loaded.model, privacy: .public): \(String(format: "%.2f", took), privacy: .public) s for \(String(format: "%.1f", seconds), privacy: .public) s audio, footprint \(after.footprint / FFKeyboardModelBudget.megabyte) MB"
            )
            return Transcript(text: text, model: loaded.model, seconds: took)
        } catch {
            return fallback("\(loaded.model) failed: \(error.localizedDescription)")
        }
        #else
        return nil
        #endif
    }

    // MARK: Memory

    /// iOS warned the keyboard: the model goes (now, or once its transcription ends) and no new load starts
    /// in this process for `reloadAfterWarning`.
    func handleMemoryWarning() {
        memoryWarnedAt = Date()
        #if FF_KEYBOARD_PARAKEET
        if let task = loadTask {
            loadTask = nil
            loadingModel = nil
            task.cancel()
            FFKeyboardModelSettings.setStatus(.unavailable, model: wanted, reason: .memoryWarning)
            note("load cancelled for a memory warning")
            onChange?()
        }
        guard loaded != nil else { return }
        if isTranscribing {
            releaseAfterTranscription = true
        } else {
            release(reason: "memory warning")
        }
        #endif
    }

    private func note(_ message: String) {
        guard message != lastNote else { return }
        lastNote = message
        log.info("\(message, privacy: .public)")
    }

    #if FF_KEYBOARD_PARAKEET
    private func release(reason: String) {
        guard let current = loaded else { return }
        loaded = nil
        Task { await current.manager.cleanup() }
        FFKeyboardModelSettings.setStatus(nil)
        onChange?()
        note("released (\(reason)) \(FFKeyboardModelBudget.describe(FFKeyboardModelBudget.memory()))")
    }

    private func startLoad(_ model: String, version: AsrModelVersion) {
        FFKeyboardModelSettings.setStatus(.preparing, model: model)
        note("loading \(model) \(FFKeyboardModelBudget.describe(FFKeyboardModelBudget.memory()))")
        let directory = FFModelStore.directory(repoFolder: AsrModels.defaultCacheDirectory(for: version).lastPathComponent)
        let started = Date()
        let evidence = model == "small" ? Self.neuralEvidenceSmall : Self.neuralEvidence
        FFKeyboardModelKillGuard.begin()
        loadingModel = model
        loadTask = Task { [weak self] in
            var landed = false
            defer { FFKeyboardModelKillGuard.end(ok: landed) }
            let neuralBefore = Self.neuralBytes()
            do {
                var manager = try await Self.load(directory, version: version)
                guard let self, !Task.isCancelled, self.loadingModel == model else {
                    await manager.cleanup()
                    return
                }
                let neural = Self.neuralBytes()
                var onEngine = neural - neuralBefore >= evidence
                if !onEngine, neural == 0 {
                    // No reading of the Neural Engine's memory: ask Core ML's plan instead, with the model
                    // released first so the encoder is never resident twice.
                    await manager.cleanup()
                    guard await Self.plansNeuralEngine(directory, version: version), !Task.isCancelled,
                        self.loadingModel == model
                    else {
                        self.loadFinished(model, nil, started: started, reason: .loadFailed, setAside: true)
                        return
                    }
                    manager = try await Self.load(directory, version: version)
                    guard !Task.isCancelled, self.loadingModel == model else {
                        await manager.cleanup()
                        return
                    }
                    onEngine = true
                }
                guard onEngine else {
                    await manager.cleanup()
                    self.note("\(model) not on the Neural Engine")
                    self.loadFinished(model, nil, started: started, reason: .noNeuralEngine, setAside: true)
                    return
                }
                landed = true
                self.loadFinished(model, manager, started: started, reason: nil, setAside: false)
            } catch is CancellationError {
                self?.loadTask = nil
                self?.loadingModel = nil
            } catch {
                guard let self, self.loadingModel == model else { return }
                self.note("\(model) didn't load: \(error.localizedDescription)")
                self.loadFinished(model, nil, started: started, reason: .loadFailed, setAside: true)
            }
        }
    }

    private func loadFinished(
        _ model: String, _ manager: AsrManager?, started: Date, reason: FFKeyboardModelSettings.Reason?, setAside: Bool
    ) {
        loadTask = nil
        loadingModel = nil
        defer { onChange?() }
        if setAside { self.setAside.insert(model) }
        guard let manager else {
            FFKeyboardModelSettings.setStatus(.unavailable, model: model, reason: reason ?? .loadFailed)
            return
        }
        let seconds = Date().timeIntervalSince(started)
        loaded = Loaded(model: model, manager: manager, seconds: seconds)
        FFKeyboardModelSettings.setStatus(.ready, model: model)
        note(
            "\(model) loaded in \(String(format: "%.1f", seconds)) s (\(seconds >= Self.compilingLoad ? "compiled" : "warm")) \(FFKeyboardModelBudget.describe(FFKeyboardModelBudget.memory()))"
        )
    }

    /// Hex: the keyboard's Neural Engine memory rose 468 MB (V2) / 607 MB (Ultra) with the model on it.
    static let neuralEvidence = 100 * FFKeyboardModelBudget.megabyte
    /// Small (110M parameters) is about a fifth of that.
    static let neuralEvidenceSmall = 30 * FFKeyboardModelBudget.megabyte

    nonisolated private static func version(_ model: String) -> AsrModelVersion? {
        switch model {
        case "ultra": return .ultra
        case "small": return .tdtCtc110m
        default: return nil
        }
    }

    nonisolated private static func version(forRepoFolder folder: String) -> AsrModelVersion? {
        for v in [AsrModelVersion.ultra, .tdtCtc110m] where AsrModels.defaultCacheDirectory(for: v).lastPathComponent == folder {
            return v
        }
        return nil
    }

    nonisolated private static func isDownloaded(_ model: String, version: AsrModelVersion) -> Bool {
        let dir = FFModelStore.directory(repoFolder: AsrModels.defaultCacheDirectory(for: version).lastPathComponent)
        return AsrModels.modelsExist(at: dir, version: version)
    }

    /// The model files as FluidAudio's `loadLocal` reads them (no download, no network): the preprocessor on the
    /// CPU (fused into the encoder for Small, which then runs on the Neural Engine), the rest on the CPU and
    /// Neural Engine. One chunk at a time.
    nonisolated private static func load(_ directory: URL, version: AsrModelVersion) async throws -> AsrManager {
        try Task.checkCancellation()
        let configuration = AsrModels.defaultConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let models = try AsrModels.loadLocal(from: directory, version: version, configuration: configuration)
        try Task.checkCancellation()
        let manager = AsrManager(config: ASRConfig(parallelChunkConcurrency: 1))
        try await manager.loadModels(models)
        return manager
    }

    nonisolated private static func run(_ manager: AsrManager, _ samples: [Float]) async throws -> ASRResult {
        var input = samples
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        if input.count < minimum { input += [Float](repeating: 0, count: minimum - input.count) }
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(input, decoderState: &state, language: nil)
    }

    nonisolated private static var hasNeuralEngine: Bool {
        MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
    }

    /// Whether Core ML puts most of the encoder's work on the Neural Engine (Hex's check).
    nonisolated private static func plansNeuralEngine(_ directory: URL, version: AsrModelVersion) async -> Bool {
        let configuration = AsrModels.defaultConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let file = version.hasFusedEncoder ? ModelNames.ASR.preprocessorFile : ModelNames.ASR.encoderFile
        guard let plan = try? await MLComputePlan.load(contentsOf: directory.appendingPathComponent(file), configuration: configuration),
            case .program(let program) = plan.modelStructure
        else { return false }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred { neural += weight }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return total > 0 && neural / total >= 0.5
    }

    /// The Neural Engine's memory for this process (outside the footprint iOS limits); 0 when unknown.
    nonisolated private static func neuralBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
    }
    #endif
}
