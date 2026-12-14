import Combine
import SwiftUI
import UIKit

/// The only place the UI touches the engine (FFSessionEngine / FFParakeet in App/Engine).
/// Views observe this; it forwards engine changes and keeps a rolling level buffer for the waveform.
@MainActor
final class SessionBridge: ObservableObject {
    static let shared = SessionBridge()
    static let barCount = 28

    @Published private(set) var levels: [CGFloat] = Array(repeating: 0, count: SessionBridge.barCount)

    private var cancellables = Set<AnyCancellable>()
    private var sampler: Timer?

    private init() {
        // Forward everything except `level` (the sampler reads it directly) so screens
        // don't re-render at audio rate.
        let engine = FFSessionEngine.shared
        Publishers.Merge5(
            engine.$isRunning.map { _ in () },
            engine.$state.map { _ in () },
            engine.$minutesRemaining.map { _ in () },
            engine.$lastError.map { _ in () },
            engine.$micOn.map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.syncSampler()
        }
        .store(in: &cancellables)
        FFParakeet.shared.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.syncSampler() }
                .store(in: &cancellables)
        }
        syncSampler()
        // Cold launch (e.g. after a reboot): be ready again without a tap.
        engine.autoStartIfConfigured()
        ensureSpeechModel()
    }

    /// Dictation can't work without Parakeet: when the selected model isn't on disk (first launch after
    /// onboarding, or it was deleted), download it now (Home shows the progress), then start the session.
    func ensureSpeechModel() {
        let p = FFParakeet.shared
        guard FFSettings.onboardingDone, !p.isDownloaded, !p.isDownloading(p.selected) else { return }
        Task {
            do {
                try await p.download()
                FFSessionEngine.shared.autoStartIfConfigured()
            } catch {
                // Home's banner shows the error and a Download button.
            }
        }
    }

    // MARK: Session

    var isRunning: Bool { FFSessionEngine.shared.isRunning }
    /// The app's own mic is on (bounce segment / fallback); normally the keyboard records.
    var micOn: Bool { FFSessionEngine.shared.micOn }
    var state: FFSessionState { FFSessionEngine.shared.state }
    var level: CGFloat { CGFloat(min(max(Double(FFSessionEngine.shared.level), 0), 1)) }
    var minutesRemaining: Int? { FFSessionEngine.shared.minutesRemaining.map { Int(($0 as Double).rounded(.up)) } }
    var lastError: String? { FFSessionEngine.shared.lastError }

    func start() async {
        AppHaptics.start()
        await FFSessionEngine.shared.start()
    }

    func stop() {
        AppHaptics.stop()
        FFSessionEngine.shared.stop()
    }

    func handle(url: URL) {
        _ = FFSessionEngine.shared.handle(url: url)
    }

    // MARK: Parakeet model

    var modelStatus: FFParakeet.Status { FFParakeet.shared.status }
    var modelDownloaded: Bool { FFParakeet.shared.isDownloaded }
    var modelDownloading: Bool { FFParakeet.shared.status == .downloading }
    var modelProgress: Double { min(max(FFParakeet.shared.downloadProgress ?? 0, 0), 1) }
    var modelSizeDescription: String { FFParakeet.shared.diskSizeDescription }

    func downloadModel() async throws {
        try await downloadModel(FFParakeet.shared.selected)
    }
    func deleteModel() throws { try deleteModel(FFParakeet.shared.selected) }

    // MARK: Model picker (Parakeet Ultra / Parakeet Small)

    var selectedModel: FFParakeetModel { FFParakeet.shared.selected }
    func modelStatus(_ model: FFParakeetModel) -> FFParakeet.Status { FFParakeet.shared.status(of: model) }
    func modelDownloaded(_ model: FFParakeetModel) -> Bool { FFParakeet.shared.isDownloaded(model) }
    func modelDownloading(_ model: FFParakeetModel) -> Bool { FFParakeet.shared.isDownloading(model) }
    func modelProgress(_ model: FFParakeetModel) -> Double {
        min(max(FFParakeet.shared.progress[model] ?? 0, 0), 1)
    }
    func modelSizeDescription(_ model: FFParakeetModel) -> String { FFParakeet.shared.diskSizeDescription(model) }

    /// Makes `model` the one dictation uses: frees the old model and, while a session runs, loads the new
    /// one in the background. Only for a downloaded model (pick one that isn't with `downloadModel(_:)`).
    func selectModel(_ model: FFParakeetModel) {
        guard model != FFParakeet.shared.selected, FFParakeet.shared.isDownloaded(model) else { return }
        FFParakeet.shared.select(model)
        FFSessionEngine.shared.modelSelectionChanged()
    }

    /// Downloads `model`. `selectWhenDone`: switch to it once it is on disk (the current model keeps
    /// working until then).
    func downloadModel(_ model: FFParakeetModel, selectWhenDone: Bool = false) async throws {
        try await FFParakeet.shared.download(model)
        if selectWhenDone, model != FFParakeet.shared.selected {
            selectModel(model)
        } else if model == FFParakeet.shared.selected, FFSessionEngine.shared.isRunning {
            // A session that is already running keeps the model loaded.
            FFSessionEngine.shared.modelSelectionChanged()
        }
    }

    func deleteModel(_ model: FFParakeetModel) throws { try FFParakeet.shared.delete(model) }

    // MARK: Waveform sampling

    /// 30 Hz only while a dictation records and the app is on screen. Before, it ran whenever the session was
    /// on (hours, in the background), waking the main thread 30x a second for bars nobody could see.
    private func syncSampler() {
        let wanted =
            FFSessionEngine.shared.state == .recording && UIApplication.shared.applicationState != .background
        if wanted, sampler == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sample() }
            }
            RunLoop.main.add(timer, forMode: .common)
            sampler = timer
        } else if !wanted, let timer = sampler {
            timer.invalidate()
            sampler = nil
            levels = Array(repeating: 0, count: Self.barCount)
        }
    }

    private func sample() {
        var next = levels
        next.removeFirst()
        // The engine already spreads the level (pow 2.5) before publishing it and sharing it with the keyboard.
        next.append(state == .recording ? level : 0)
        levels = next
    }
}
