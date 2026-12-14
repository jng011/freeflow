@preconcurrency import AVFoundation
import CoreML
import FluidAudio
import Foundation
import os

/// The two Parakeet models the person can pick in Settings. Parakeet only: there is no other engine and
/// never a fallback from one model to the other.
enum FFParakeetModel: String, CaseIterable, Identifiable, Sendable {
    /// parakeet-ultra (AsrModelVersion.ultra): most accurate, the Mac app's "parakeet-ultra". Default.
    case ultra
    /// parakeet-tdt-ctc-110m (AsrModelVersion.tdtCtc110m): about a third of the size, loads faster, writes
    /// numbers as words (cleanup turns them into digits). On a Mac the Neural Engine returned empty text, so
    /// the first load on each device self-tests .cpuAndNeuralEngine with a bundled clip and falls back to
    /// .cpuOnly when it fails; the winner is remembered (FFConstants.Keys.smallComputeUnits).
    case small

    static let `default`: FFParakeetModel = .ultra

    var id: String { rawValue }

    var version: AsrModelVersion {
        switch self {
        case .ultra: return .ultra
        case .small: return .tdtCtc110m
        }
    }

    var displayName: String {
        switch self {
        case .ultra: return "Parakeet Ultra"
        case .small: return "Parakeet Small"
        }
    }

    /// One line for the picker.
    var blurb: String {
        switch self {
        case .ultra: return "Most accurate. Larger download, takes longer to load the first time."
        case .small: return "Smaller and quicker to load. Slightly less accurate."
        }
    }

    /// Rough size on disk, for UI before download.
    var approximateDownloadBytes: Int64 {
        switch self {
        case .ultra: return 632 * 1_000 * 1_000
        case .small: return 227 * 1_000 * 1_000
        }
    }

    /// The model writes spoken numbers as words ("twenty five"); cleanup is told to use digits.
    var spellsNumbers: Bool { self == .small }

    /// Folder of this model's files: `<App Group>/Models/<repo>` (FFModelStore), one folder per model, so the
    /// keyboard can load the same files ("Speech model in keyboard", after Hex). Builds before that kept them
    /// in FluidAudio's default cache (Application Support/FluidAudio/Models/<repo>); `moveLegacyDownloads`
    /// renames them into the group at launch instead of downloading them again.
    var cacheDirectory: URL { FFModelStore.directory(repoFolder: repoFolder) }

    /// FluidAudio's folder name for this model's repo (the last path component of its default cache folder).
    var repoFolder: String { AsrModels.defaultCacheDirectory(for: version).lastPathComponent }

    /// Core ML configuration for the load (nil = FluidAudio's default, .cpuAndNeuralEngine).
    func makeConfiguration(_ units: FFComputeUnits) -> MLModelConfiguration? {
        switch units {
        case .ane: return nil
        case .cpu:
            let cfg = AsrModels.defaultConfiguration()
            cfg.computeUnits = .cpuOnly
            return cfg
        }
    }
}

/// Compute units a Parakeet model is loaded with. GPU (.all / .cpuAndGPU) is never used: the session runs in
/// the background while the person types in another app, and iOS refuses GPU work from background apps.
enum FFComputeUnits: String, Sendable {
    /// .cpuAndNeuralEngine (FluidAudio's default).
    case ane
    /// .cpuOnly.
    case cpu
}

/// Parakeet via FluidAudio, all on-device. Two models (FFParakeetModel); the one picked in Settings
/// (`selected`, stored in FFSettings.parakeetModel) is the one sessions load. Each model downloads only
/// when the person asks for it; switching frees the old model and (while a session runs) loads the new one.
///
/// The session starts loading the selected model the moment a session starts and keeps it for the whole
/// session; it is unloaded on session end or a real memory warning.
///
///     let p = FFParakeet.shared
///     if !p.isDownloaded { try await p.download() }   // selected model; progress in `downloadProgress`
///     p.startLoading()                                 // background, deduplicated
///     let manager = try await p.waitUntilLoaded(timeout: 120)
///     let text = try await FFParakeet.transcribe(manager, samples16k).text
@MainActor
final class FFParakeet: ObservableObject {
    enum Status: Equatable {
        case notDownloaded
        case downloading
        case downloaded  // on disk, not in memory
        case loading
        case ready  // in memory
        case failed(String)
    }

    static let shared = FFParakeet()

    /// Display name of the selected model, for the UI.
    static var displayName: String { shared.selected.displayName }

    /// The model sessions use (Settings picker). Change it with `select(_:)`.
    @Published private(set) var selected: FFParakeetModel
    /// Status of the selected model.
    @Published private(set) var status: Status = .notDownloaded
    /// 0...1 while the selected model downloads, nil otherwise.
    @Published private(set) var downloadProgress: Double?
    /// 0...1 per model while it downloads.
    @Published private(set) var progress: [FFParakeetModel: Double] = [:]
    /// Last download error per model (cleared when a download starts).
    @Published private(set) var downloadErrors: [FFParakeetModel: String] = [:]
    /// When the current load started (nil when not loading).
    @Published private(set) var loadStartedAt: Date?

    private let precision: ParakeetEncoderPrecision = .int8
    private var manager: AsrManager?
    /// Which model `manager` is.
    private(set) var loadedModel: FFParakeetModel?
    /// Compute units `manager` was loaded with.
    private(set) var loadedUnits: FFComputeUnits?
    /// The last Neural Engine self-test of Small, for Diagnostics ("passed in 412 ms: ...").
    private(set) var lastSelfTest: String?
    private var lastLoadError: String?

    /// One background load. FluidAudio's load can't be cancelled, so a load that is no longer wanted
    /// (unload, or a switch to the other model) keeps going and is freed when it lands, unless a
    /// startLoading() for the same model reuses it first. A new load waits for a discarded one to land
    /// so two models are never in memory at once.
    private final class LoadOp {
        let model: FFParakeetModel
        let task: Task<AsrManager, Error>
        let startedAt: Date
        let info: FFLoadInfo
        var discard = false
        var landed = false
        init(model: FFParakeetModel, task: Task<AsrManager, Error>, startedAt: Date, info: FFLoadInfo) {
            self.model = model
            self.task = task
            self.startedAt = startedAt
            self.info = info
        }
    }
    private var currentLoad: LoadOp?
    private var discardedLoad: LoadOp?
    private var downloadTasks: [FFParakeetModel: Task<Void, Error>] = [:]
    private let log = Logger(subsystem: FFConstants.logSubsystem, category: "Parakeet")

    private init() {
        selected = FFParakeetModel(rawValue: FFSettings.parakeetModel) ?? .default
        FFLegacyCleanup.run()
        Self.moveLegacyDownloads()
        refreshStatus()
    }

    /// Moves models older builds kept elsewhere into the one canonical folder (`FFModelStore.root`): the
    /// app's own FluidAudio cache (`Application Support/FluidAudio/Models`) and the earlier `<group>/Models`.
    /// A complete copy is never deleted unless an identical complete one is already in place.
    nonisolated static func moveLegacyDownloads() {
        let log = Logger(subsystem: FFConstants.logSubsystem, category: "Parakeet")
        let appCache = AsrModels.defaultCacheDirectory(for: FFParakeetModel.default.version).deletingLastPathComponent()
        let notes = FFModelStore.migrateLegacy(extraLegacyRoots: [appCache]) { folder in
            // A Parakeet repo folder: complete when FluidAudio finds every file it loads.
            guard let model = FFParakeetModel.allCases.first(where: { $0.repoFolder == folder.lastPathComponent })
            else { return nil }
            return AsrModels.modelsExist(at: folder, version: model.version, encoderPrecision: .int8)
        }
        for note in notes { log.info("model store: \(note, privacy: .public)") }
        for model in FFParakeetModel.allCases {
            let ok = AsrModels.modelsExist(at: model.cacheDirectory, version: model.version, encoderPrecision: .int8)
            log.info("model store: \(model.rawValue, privacy: .public) \(ok ? "present" : "absent", privacy: .public) at \(model.cacheDirectory.path, privacy: .public)")
        }
    }

    // MARK: Disk

    var cacheDirectory: URL { selected.cacheDirectory }

    /// The selected model is on disk.
    var isDownloaded: Bool { isDownloaded(selected) }

    func isDownloaded(_ model: FFParakeetModel) -> Bool {
        AsrModels.modelsExist(at: model.cacheDirectory, version: model.version, encoderPrecision: precision)
    }

    func isDownloading(_ model: FFParakeetModel) -> Bool { downloadTasks[model] != nil }

    /// The selected model is in memory.
    var isLoaded: Bool { manager != nil && loadedModel == selected }

    /// Bytes used on disk by the selected model (0 when absent).
    var diskSizeBytes: Int64 { FFModelStore.folderSize(cacheDirectory) }

    /// "480 MB"-style string for the selected model.
    var diskSizeDescription: String { diskSizeDescription(selected) }

    /// Real size when downloaded, else the approximate download size.
    func diskSizeDescription(_ model: FFParakeetModel) -> String {
        let bytes = isDownloaded(model) ? FFModelStore.folderSize(model.cacheDirectory) : model.approximateDownloadBytes
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Status of `model` (in memory only counts for the model that is loaded).
    func status(of model: FFParakeetModel) -> Status {
        if manager != nil, loadedModel == model { return .ready }
        if let currentLoad, currentLoad.model == model, !currentLoad.discard { return .loading }
        if downloadTasks[model] != nil { return .downloading }
        if model == selected, let lastLoadError, isDownloaded(model) { return .failed(lastLoadError) }
        if let error = downloadErrors[model], !isDownloaded(model) { return .failed(error) }
        return isDownloaded(model) ? .downloaded : .notDownloaded
    }

    func refreshStatus() {
        let next = status(of: selected)
        if status != next { status = next }
        let p = progress[selected]
        if downloadProgress != p { downloadProgress = p }
    }

    // MARK: Selection

    /// Makes `model` the one sessions use and persists it. Does not free, download or load anything: the
    /// old model stays in memory for a segment still using it, and FFSessionEngine.applyModelSelection()
    /// swaps (unloads the old one, loads the new one while a session runs) once nothing is using it.
    func select(_ model: FFParakeetModel) {
        guard model != selected else { return }
        log.info("model: \(self.selected.rawValue, privacy: .public) -> \(model.rawValue, privacy: .public)")
        selected = model
        lastLoadError = nil
        if FFSettings.parakeetModel != model.rawValue { FFSettings.parakeetModel = model.rawValue }
        refreshStatus()
    }

    /// Re-reads the stored selection (another writer, or a debug URL, may have changed it).
    func reloadSelection() {
        let stored = FFParakeetModel(rawValue: FFSettings.parakeetModel) ?? .default
        if stored != selected { select(stored) }
    }

    // MARK: Download

    /// Downloads the selected model.
    func download(progress handler: (@MainActor (Double) -> Void)? = nil) async throws {
        try await download(selected, progress: handler)
    }

    /// Downloads `model` (Hugging Face via FluidAudio). `progress[model]` and `handler` get 0...1.
    func download(_ model: FFParakeetModel, progress handler: (@MainActor (Double) -> Void)? = nil) async throws {
        if isDownloaded(model) { refreshStatus(); return }
        if let running = downloadTasks[model] { return try await running.value }
        downloadErrors[model] = nil
        progress[model] = 0
        let version = model.version
        let precision = self.precision
        let task = Task<Void, Error> {
            _ = try await AsrModels.download(
                to: model.cacheDirectory, version: version, encoderPrecision: precision,
                progressHandler: { p in
                    let fraction = p.fractionCompleted
                    Task { @MainActor in
                        FFParakeet.shared.setProgress(fraction, for: model)
                        handler?(fraction)
                    }
                })
        }
        downloadTasks[model] = task
        refreshStatus()
        do {
            try await task.value
            downloadTasks[model] = nil
            progress[model] = nil
            refreshStatus()
        } catch {
            downloadTasks[model] = nil
            progress[model] = nil
            if !(error is CancellationError) { downloadErrors[model] = error.localizedDescription }
            refreshStatus()
            log.error("download \(model.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    private func setProgress(_ fraction: Double, for model: FFParakeetModel) {
        guard downloadTasks[model] != nil else { return }
        progress[model] = fraction
        if model == selected { downloadProgress = fraction }
    }

    // MARK: Memory

    /// The loaded manager (whichever model it is), nil while nothing is in memory. A segment that started
    /// before a switch keeps using it until FFSessionEngine applies the switch.
    var loadedManager: AsrManager? { manager }

    /// Starts loading the selected model in the background if needed (no-op when it is loaded or loading,
    /// or not downloaded). A different model still in memory is freed first.
    /// Returns the in-flight load, or nil when already loaded / not downloaded.
    @discardableResult
    func startLoading() -> Task<AsrManager, Error>? {
        let model = selected
        if manager != nil, loadedModel == model { return nil }
        if manager != nil { freeManager() }
        if let op = currentLoad {
            if op.model == model { return op.task }
            discardLoad(op)
        }
        if let op = discardedLoad, op.model == model, !op.landed {
            // Reuse the load still running from before unload() instead of starting a second one.
            op.discard = false
            discardedLoad = nil
            currentLoad = op
            loadStartedAt = op.startedAt
            refreshStatus()
            log.info("reusing the in-flight Parakeet load")
            return op.task
        }
        guard isDownloaded(model) else {
            refreshStatus()
            return nil
        }
        lastLoadError = nil
        let started = Date()
        loadStartedAt = started
        let dir = model.cacheDirectory
        let version = model.version
        let precision = self.precision
        // Ultra: always FluidAudio's default (ANE). Small: the choice that passed the self-test on this
        // device, or (untested) try the Neural Engine first and self-test it.
        let stored = Self.storedSmallUnits
        let plan: FFComputeUnits = model == .small ? (stored ?? .ane) : .ane
        let selfTest = model == .small && stored == nil
        let info = FFLoadInfo(units: plan)
        let previous = discardedLoad?.task
        let log = self.log
        // Detached: the load and Neural Engine compile run off the main actor.
        let task = Task<AsrManager, Error>.detached(priority: .userInitiated) {
            // Never two models in memory: let a discarded load land (and be freed) first.
            if let previous { _ = try? await previous.value }
            func load(_ units: FFComputeUnits) async throws -> AsrManager {
                let models = try await AsrModels.load(
                    from: dir, configuration: model.makeConfiguration(units), version: version,
                    encoderPrecision: precision)
                let mgr = AsrManager(config: .default)
                try await mgr.loadModels(models)
                // Warm-up (the Mac's ModelPrewarmService): one tiny pass so the first real dictation doesn't
                // pay for the Neural Engine's first-run setup.
                let warm = Date()
                _ = try? await FFParakeet.transcribe(mgr, [Float](repeating: 0, count: 16_000))
                log.info("warm-up pass in \(FFTiming.ms(warm)) ms")
                return mgr
            }
            if selfTest {
                do {
                    let mgr = try await load(.ane)
                    let (passed, report) = await FFParakeet.selfTest(mgr)
                    info.set(units: passed ? .ane : .cpu, decided: true, report: "ane \(report)")
                    log.info("Small self-test on the Neural Engine \(report, privacy: .public)")
                    if passed { return mgr }
                    await mgr.cleanup()
                } catch {
                    info.set(units: .cpu, decided: true, report: "ane load failed: \(error.localizedDescription)")
                    log.error("Small Neural Engine load failed: \(error.localizedDescription, privacy: .public)")
                }
                log.info("Small falls back to the CPU")
                return try await load(.cpu)
            }
            return try await load(plan)
        }
        let op = LoadOp(model: model, task: task, startedAt: started, info: info)
        currentLoad = op
        refreshStatus()
        Task { [weak self] in
            let result: Result<AsrManager, Error>
            do { result = .success(try await task.value) } catch { result = .failure(error) }
            guard let self else {
                if case .success(let mgr) = result { await mgr.cleanup() }
                return
            }
            await self.landed(op, result)
        }
        return task
    }

    private func landed(_ op: LoadOp, _ result: Result<AsrManager, Error>) async {
        op.landed = true
        if discardedLoad === op { discardedLoad = nil }
        if currentLoad === op {
            currentLoad = nil
            loadStartedAt = nil
        }
        switch result {
        case .success(let mgr):
            if op.discard || op.model != selected || (manager != nil && loadedModel != op.model) {
                log.info("discarding \(op.model.rawValue, privacy: .public) load finished after unload/switch")
                refreshStatus()
                await mgr.cleanup()
                return
            }
            if let old = manager, old !== mgr { Task { await old.cleanup() } }
            manager = mgr
            loadedModel = op.model
            let snapshot = op.info.snapshot()
            loadedUnits = snapshot.units
            if snapshot.decided, op.model == .small {
                FFGroup.defaults.set(snapshot.units.rawValue, forKey: FFConstants.Keys.smallComputeUnits)
                lastSelfTest = snapshot.report
            }
            log.info(
                "\(op.model.displayName, privacy: .public) loaded (\(snapshot.units.rawValue, privacy: .public)) in \(Date().timeIntervalSince(op.startedAt), format: .fixed(precision: 1))s"
            )
        case .failure(let error):
            if !op.discard, op.model == selected {
                lastLoadError = error.localizedDescription
                log.error("load failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        refreshStatus()
    }

    private func discardLoad(_ op: LoadOp) {
        op.discard = true
        if currentLoad === op { currentLoad = nil }
        discardedLoad = op
        loadStartedAt = nil
    }

    /// Loads the selected model into memory (idempotent, deduplicated). Throws when not downloaded.
    func load() async throws {
        _ = try await waitUntilLoaded(timeout: .infinity)
    }

    /// The selected model's manager, loading it first if needed and waiting at most `timeout` seconds.
    /// Throws `FFParakeetError.notDownloaded`, `.loadTimedOut`, or the load error.
    func waitUntilLoaded(timeout: TimeInterval) async throws -> AsrManager {
        if let manager, loadedModel == selected { return manager }
        guard let task = startLoading() else {
            if let manager, loadedModel == selected { return manager }
            throw FFParakeetError.notDownloaded
        }
        guard timeout.isFinite else { return try await task.value }
        // Race the load against a timer with a resume-once continuation. (A task group would wait for
        // the load child even after the timer wins: awaiting Task.value ignores cancellation and
        // FluidAudio's load never checks it, so the timeout would never actually fire.)
        let gate = FFLoadRace()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AsrManager, Error>) in
            gate.set(continuation)
            Task.detached {
                do { gate.resume(.success(try await task.value)) } catch { gate.resume(.failure(error)) }
            }
            let timer = Task.detached {
                try? await Task.sleep(for: .seconds(timeout))
                gate.resume(.failure(FFParakeetError.loadTimedOut))
            }
            gate.onFinish { timer.cancel() }
        }
    }

    /// 16 kHz mono Float32 -> text with the loaded model (pads to the model minimum). Works for both
    /// models (the decoder state follows the model's layer count: 2 for Ultra, 1 for Small).
    nonisolated static func transcribe(_ manager: AsrManager, _ samples: [Float]) async throws -> ASRResult {
        var input = samples
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        if input.count < minimum { input += [Float](repeating: 0, count: minimum - input.count) }
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(input, decoderState: &state, language: nil)
    }

    /// Frees the model from memory (files stay on disk). An in-flight load can't be cancelled (FluidAudio
    /// never checks), so it is left to finish and freed then, unless `startLoading()` reuses it first.
    func unload() {
        if let op = currentLoad { discardLoad(op) }
        loadStartedAt = nil
        freeManager()
        refreshStatus()
    }

    private func freeManager() {
        if let manager {
            Task { await manager.cleanup() }
        }
        manager = nil
        loadedModel = nil
        loadedUnits = nil
    }

    // MARK: Compute units (Small)

    /// The compute units Small passed its self-test with on this device; nil when not tested yet.
    nonisolated static var storedSmallUnits: FFComputeUnits? {
        FFGroup.defaults.string(forKey: FFConstants.Keys.smallComputeUnits).flatMap(FFComputeUnits.init(rawValue:))
    }

    /// Forgets Small's compute-unit choice so the next load self-tests the Neural Engine again.
    func resetSmallComputeUnits() {
        FFGroup.defaults.removeObject(forKey: FFConstants.Keys.smallComputeUnits)
        lastSelfTest = nil
    }

    /// Small on the Neural Engine returned nothing for real speech: remember the CPU for this device, free
    /// the model and start loading it on the CPU. Returns the load (nil when it can't start).
    func demoteSmallToCPU() -> Task<AsrManager, Error>? {
        log.error("Small on the Neural Engine returned empty text for speech; switching to the CPU")
        FFGroup.defaults.set(FFComputeUnits.cpu.rawValue, forKey: FFConstants.Keys.smallComputeUnits)
        lastSelfTest = "ane gave empty text for real speech; using cpu"
        if loadedModel == .small { freeManager() }
        if let op = currentLoad, op.model == .small { discardLoad(op) }
        return startLoading()
    }

    /// Transcribes the bundled "This is a test." clip. Passes when the text contains "test".
    nonisolated static func selfTest(_ manager: AsrManager) async -> (Bool, String) {
        guard let samples = selfTestSamples() else { return (true, "skipped (no clip)") }
        let started = Date()
        do {
            let text = try await transcribe(manager, samples).text
            let ms = FFTiming.ms(started)
            let passed = text.lowercased().contains("test")
            return (passed, "\(passed ? "passed" : "FAILED") in \(ms) ms: \"\(text)\"")
        } catch {
            return (false, "FAILED: \(error.localizedDescription)")
        }
    }

    nonisolated private static func selfTestSamples() -> [Float]? {
        guard let url = Bundle.main.url(forResource: "ff-selftest", withExtension: "wav"),
            let file = try? AVAudioFile(forReading: url),
            file.processingFormat.sampleRate == 16_000,
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
            (try? file.read(into: buffer)) != nil,
            let data = buffer.floatChannelData
        else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
    }

    /// Unloads (if it is the model in memory) and deletes the selected model's files.
    func delete() throws { try delete(selected) }

    /// Deletes `model`'s files, unloading it first if it is in memory or loading.
    func delete(_ model: FFParakeetModel) throws {
        if loadedModel == model || currentLoad?.model == model { unload() }
        downloadTasks[model]?.cancel()
        downloadTasks[model] = nil
        progress[model] = nil
        downloadErrors[model] = nil
        if model == selected { lastLoadError = nil }
        let fm = FileManager.default
        if fm.fileExists(atPath: model.cacheDirectory.path) {
            try fm.removeItem(at: model.cacheDirectory)
        }
        refreshStatus()
    }

}

/// What a load ended up using (written by the detached load task, read when it lands).
private final class FFLoadInfo: @unchecked Sendable {
    private let lock = NSLock()
    private var units: FFComputeUnits
    private var decided = false
    private var report: String?

    init(units: FFComputeUnits) { self.units = units }

    func set(units: FFComputeUnits, decided: Bool, report: String?) {
        lock.lock(); defer { lock.unlock() }
        self.units = units
        self.decided = decided
        self.report = report
    }

    func snapshot() -> (units: FFComputeUnits, decided: Bool, report: String?) {
        lock.lock(); defer { lock.unlock() }
        return (units, decided, report)
    }
}

/// Resumes a throwing continuation exactly once (first of load / timeout wins).
private final class FFLoadRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AsrManager, Error>?
    private var finished = false
    private var finishHandler: (@Sendable () -> Void)?

    func set(_ c: CheckedContinuation<AsrManager, Error>) {
        lock.lock(); defer { lock.unlock() }
        continuation = c
    }

    /// Runs `handler` once the race is decided (immediately if it already is).
    func onFinish(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            handler()
            return
        }
        finishHandler = handler
        lock.unlock()
    }

    func resume(_ result: Result<AsrManager, Error>) {
        lock.lock()
        guard !finished, let c = continuation else {
            lock.unlock()
            return
        }
        finished = true
        continuation = nil
        let handler = finishHandler
        finishHandler = nil
        lock.unlock()
        c.resume(with: result)
        handler?()
    }
}

enum FFParakeetError: LocalizedError {
    case notDownloaded
    case loadTimedOut

    var errorDescription: String? {
        switch self {
        case .notDownloaded: return "Parakeet is not downloaded."
        case .loadTimedOut: return "Parakeet took too long to load."
        }
    }
}
