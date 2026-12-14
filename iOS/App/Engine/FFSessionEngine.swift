@preconcurrency import AVFoundation
import Combine
import Foundation
import UIKit
import os

/// The "Free Flow is ready" session host. While a session is alive the app stays running in the background
/// WITHOUT the microphone (FFKeepAlive: .playback + mixWithOthers playing silence), keeps Parakeet loaded,
/// and transcribes each dictation the keyboard streams to it (FFAudioStream: the keyboard records with its
/// own web mic only while the person talks, so the mic indicator is on only then). It streams each segment
/// into Parakeet while the audio arrives (like the Mac app), applies the dictionary, cleans up, and returns
/// the text to the keyboard through FFSessionIPC. Parakeet only: there is no other speech engine. No UI.
///
/// The app's own mic is used only (a) for the bounce segment (the app wasn't running: the keyboard opened it,
/// the person can talk at once) and (b) as the fallback when the keyboard's web mic can't start. After an
/// app-mic segment the mic is turned off again unless the keyboard's mic keeps failing.
///
/// Start-and-talk: the audio and the Parakeet load start together. Every sample from the moment a segment
/// starts is buffered, so a segment that begins while Parakeet is still loading loses nothing; streaming
/// catches up as soon as the model is in memory, and a stop that comes first waits for the load
/// (state `.loadingModel`) instead of giving up.
///
///     @StateObject var engine = FFSessionEngine.shared
///     await engine.start()     // from a button, or via handle(url: freeflow://session[?start=<id>])
///     engine.stop()
@MainActor
final class FFSessionEngine: ObservableObject {
    static let shared = FFSessionEngine()

    // MARK: Published state (for the UI)

    /// True while the session is alive (keep-alive audio playing, heartbeat written).
    @Published private(set) var isRunning = false
    /// Mirrors FFSessionIPC.state for the current segment.
    @Published private(set) var state: FFSessionState = .idle
    /// 0...1 level of the current segment's audio (0 when not recording).
    @Published private(set) var level: Float = 0
    /// True while the app's own mic engine runs (bounce segment / fallback).
    @Published private(set) var micOn = false
    @Published private(set) var startedAt: Date?
    /// When the session will auto-end if nothing happens (nil when not running or kept ready always).
    @Published private(set) var idleDeadline: Date?
    /// Minutes until the idle auto-end (fractional, refreshed every second; nil when not running / always).
    @Published private(set) var minutesRemaining: Double?
    /// Last user-facing error (permission denied, audio failure, interruption...).
    @Published private(set) var lastError: String?
    /// Last finished result.
    @Published private(set) var lastResult: FFSessionResult?
    /// The keyboard opened the app (bounce or hand-off): show "Go back to keep typing" until then (Hex's
    /// "Swipe bar to return" cue over its 10 s hand-off window; spec 5.2's one-line hint).
    @Published private(set) var returnHintUntil: Date?

    let parakeet = FFParakeet.shared

    // MARK: Private

    /// The segment being recorded right now.
    private final class Segment {
        let requestID: String
        let source: FFAudioSource
        let startedAt = Date()
        let streamer: FFStreamingTranscriber
        let liveCleanup: FFLiveCleanup?
        /// Keyboard-mic segments: follows the keyboard's stream file into the segment buffer.
        let reader: FFAudioStreamReader?
        /// Cleanup started on a speculative transcript during the pause before the stop (raw text it cleans).
        var speculativeCleanup: (raw: String, task: Task<(String, FFTiming.Cleanup), Never>)?
        var speculativeCleanupDone = false

        init(
            requestID: String, source: FFAudioSource, streamer: FFStreamingTranscriber, liveCleanup: FFLiveCleanup?,
            reader: FFAudioStreamReader?
        ) {
            self.requestID = requestID
            self.source = source
            self.streamer = streamer
            self.liveCleanup = liveCleanup
            self.reader = reader
        }
    }

    private let log = Logger(subsystem: FFConstants.logSubsystem, category: "SessionEngine")
    /// The app's own mic (only while an app-mic segment needs it).
    private let audio = AVAudioEngine()
    private let tap = FFSegmentTap()
    private let keepAlive = FFKeepAlive()
    private var tapInstalled = false
    private var heartbeatTimer: Timer?
    private var levelTimer: Timer?
    /// 10 Hz command poll between segments: for 2 s after any command ping, and while the keyboard is shown.
    private var commandPollTimer: Timer?
    private var commandPollUntil = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private var commandObservation: FFDarwinObservation?
    private var handledCommandIDs: [UUID] = []
    private var handledBounceIDs: [String] = []
    private var segment: Segment?
    private var lastActivity = Date()
    private var pendingTranscriptions = 0
    private var interrupted = false
    private var isStarting = false
    private var unloadWhenIdle = false
    private var reloadTask: Task<Void, Never>?
    /// The Settings model picker changed the model while a segment was recording or transcribing with the
    /// old one; the swap happens as soon as nothing is using it.
    private var pendingModelSwitch = false
    /// Releases the cleanup model a while after the last dictation.
    private var cleanupReleaseTask: Task<Void, Never>?
    nonisolated static let cleanupIdleRelease: TimeInterval = 60
    /// The session mic was on when an interruption began (resume it when it ends).
    #if DEBUG
    private var levelTicks = 0
    #endif
    /// UIKit background tasks keeping the app running while a finished segment is transcribed, keyed by
    /// request id (belt and braces next to the keep-alive audio, e.g. while an interruption pauses it).
    private var backgroundTasks: [String: UIBackgroundTaskIdentifier] = [:]

    /// Hard cap on one segment so a lost `stop` (or a bounce the user never returns to) ends on its own.
    nonisolated static let maxSegmentSeconds: TimeInterval = 300
    /// Segments shorter than this are treated as silence.
    nonisolated static let minimumSegmentSeconds: TimeInterval = 0.25
    /// How long a stop waits for the rest of the keyboard's stream to arrive.
    nonisolated static let streamDrainTimeout: TimeInterval = 1.0

    private init() {}

    // MARK: Public API

    /// Handles freeflow:// URLs. `freeflow://session` (and `/start`) starts a session;
    /// `freeflow://session?start=<id>` (keyboard bounce) also begins a segment for that request right
    /// away; `freeflow://session?transcribe=<id>` (keyboard hand-off) transcribes the stream file the keyboard
    /// already recorded for that request; `freeflow://session/stop` ends the session. Returns true when the
    /// URL was ours.
    @discardableResult
    func handle(url: URL) -> Bool {
        guard url.scheme?.lowercased() == FFConstants.urlScheme, url.host?.lowercased() == "session" else {
            return false
        }
        if url.path.lowercased().hasPrefix("/stop") {
            stop()
            return true
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        if let handoffID = value("transcribe") {
            showReturnHint()
            Task { await self.transcribeFromURL(requestID: handoffID) }
            return true
        }
        let startID = value("start")
        if startID != nil { showReturnHint() }
        Task { await self.startFromURL(requestID: startID) }
        return true
    }

    /// Seconds the "Go back to keep typing" hint stays up after the keyboard opened the app.
    nonisolated static let returnHintSeconds: TimeInterval = 10

    private func showReturnHint() {
        returnHintUntil = Date().addingTimeInterval(Self.returnHintSeconds)
    }

    /// The person left the app (or dismissed the hint).
    func clearReturnHint() {
        returnHintUntil = nil
    }

    /// Starts the ready session (no-op if running). Must be called while the app is in the foreground.
    /// Asks for mic permission once (the bounce segment and the fallback need it; the session itself
    /// doesn't). Starts loading Parakeet at once. Returns once the session is running or has failed.
    func start() async {
        guard !isRunning else { touch(); return }
        guard !isStarting else {
            while isStarting { try? await Task.sleep(for: .milliseconds(50)) }
            return
        }
        isStarting = true
        defer { isStarting = false }
        await startAsync()
    }

    /// Cold launch with everything set up (onboarding done, a model on disk): be ready without a tap, so
    /// after a reboot opening Free Flow once is enough.
    func autoStartIfConfigured() {
        guard !isRunning, !isStarting, FFSettings.onboardingDone, parakeet.isDownloaded,
            UIApplication.shared.applicationState != .background
        else { return }
        log.info("auto-starting the ready session")
        Task { await start() }
    }

    /// Ends the session: stops the keep-alive (and the mic) and clears the heartbeat. A segment that is
    /// recording is finished (transcribed and saved), not thrown away.
    func stop() {
        guard isRunning else { return }
        if let seg = segment { finishSegment(requestID: seg.requestID, audioBytes: nil) }
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        levelTimer?.invalidate()
        levelTimer = nil
        commandPollTimer?.invalidate()
        commandPollTimer = nil
        commandObservation?.cancel()
        commandObservation = nil
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        reloadTask?.cancel()
        reloadTask = nil
        teardownMic()
        keepAlive.stop()
        endBackgroundWork(Self.interruptionTask)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        FFSessionIPC.endSession()
        isRunning = false
        if pendingTranscriptions == 0 { state = .idle }
        level = 0
        startedAt = nil
        idleDeadline = nil
        minutesRemaining = nil
        interrupted = false
        unloadWhenIdle = false
        if pendingTranscriptions == 0 {
            parakeet.unload()
            FFCleanup.release()
        }
        log.info("session stopped")
    }

    /// Call after `FFParakeet.select(_:)`. Frees the old model and, while a session runs, loads the new one
    /// in the background (segments that start meanwhile buffer their audio and wait for it, like any load).
    /// A segment still recording or transcribing with the old model finishes with it first.
    func modelSelectionChanged() {
        pendingModelSwitch = true
        applyModelSwitchIfIdle()
    }

    private func applyModelSwitchIfIdle() {
        guard pendingModelSwitch, segment == nil, pendingTranscriptions == 0 else { return }
        pendingModelSwitch = false
        guard parakeet.loadedModel != parakeet.selected || parakeet.loadStartedAt != nil else { return }
        if isRunning, parakeet.isDownloaded {
            log.info("switching to \(self.parakeet.selected.displayName, privacy: .public)")
            parakeet.startLoading()  // frees the old model first; never two in memory
        } else {
            parakeet.unload()
        }
    }

    /// Resets the idle timer (e.g. when the user interacts with the session UI).
    func touch() {
        lastActivity = Date()
        updateIdleDeadline()
    }

    // MARK: Start

    private func startFromURL(requestID: String?) async {
        await start()
        guard let requestID else { return }
        guard !handledBounceIDs.contains(requestID) else { return }
        guard FFSessionIPC.isFreshPendingStart(requestID) else {
            log.info("ignoring start link without a fresh keyboard request")
            return
        }
        handledBounceIDs.append(requestID)
        if handledBounceIDs.count > 16 { handledBounceIDs.removeFirst(handledBounceIDs.count - 16) }
        guard isRunning else {
            reject(requestID, lastError ?? "Couldn't start Free Flow.", code: .micBusy)
            return
        }
        // We're in the foreground now: a mic that couldn't start in the background (or after a call) can.
        interrupted = false
        log.info("bounce start \(requestID, privacy: .public)")
        touch()
        beginSegment(requestID: requestID, source: .app)
    }

    // MARK: Hand-off (the keyboard recorded, the app transcribes)

    private func transcribeFromURL(requestID: String) async {
        await start()
        guard let pending = FFSessionIPC.pendingStart, pending.requestID == requestID, pending.isHandoff,
            Date().timeIntervalSince(pending.issuedAt) <= FFSessionIPC.pendingAdoptMaxAge
        else {
            log.info("ignoring transcribe link without a keyboard hand-off")
            return
        }
        transcribeHandoff(requestID, fromLink: true)
    }

    /// A hand-off the keyboard left behind (the app couldn't be opened, or the keyboard went away first):
    /// transcribed into history when the session starts.
    /// Also hand-offs a newer pending start replaced (`FFSessionIPC.orphanHandoffs`).
    private func pickUpPendingHandoff() {
        for orphan in FFSessionIPC.orphanHandoffs {
            guard Date().timeIntervalSince(orphan.issuedAt) <= FFSessionIPC.handoffAdoptMaxAge else {
                FFSessionIPC.removeOrphanHandoff(requestID: orphan.requestID)
                FFAudioStream.remove(requestID: orphan.requestID)
                continue
            }
            transcribeHandoff(orphan.requestID, fromLink: false)
        }
        guard let pending = FFSessionIPC.pendingStart, pending.isHandoff else { return }
        guard Date().timeIntervalSince(pending.issuedAt) <= FFSessionIPC.handoffAdoptMaxAge else {
            FFSessionIPC.clearPendingStart(requestID: pending.requestID)
            FFAudioStream.remove(requestID: pending.requestID)
            return
        }
        transcribeHandoff(pending.requestID, fromLink: false)
    }

    /// Transcribes the finished stream file of `requestID` with the session's Parakeet and the full cleanup
    /// (S1-mini when on), writes the result for the keyboard (it inserts it once it is back on screen) and
    /// saves it to history. The pending hand-off stays until the keyboard takes the result.
    private func transcribeHandoff(_ requestID: String, fromLink: Bool) {
        guard !handledBounceIDs.contains(requestID) else { return }
        handledBounceIDs.append(requestID)
        if handledBounceIDs.count > 16 { handledBounceIDs.removeFirst(handledBounceIDs.count - 16) }
        guard let data = try? Data(contentsOf: FFAudioStream.url(for: requestID)), !data.isEmpty else {
            if fromLink, FFSessionIPC.readResult(requestID: requestID) == nil {
                reject(requestID, "Free Flow didn't get the audio. Try again.", code: .audioMissing)
            } else if FFSessionIPC.readResult(requestID: requestID) == nil {
                FFSessionIPC.clearPendingStart(requestID: requestID)
            }
            FFSessionIPC.removeOrphanHandoff(requestID: requestID)
            return
        }
        guard parakeet.isDownloaded else {
            reject(requestID, "Model not ready. Download Parakeet in the Free Flow app.", code: .modelNotReady)
            return
        }
        log.info("hand-off \(requestID, privacy: .public): transcribing the keyboard's recording")
        touch()
        let samples = FFAudioStream.floats(fromPCM16: data)
        let duration = Double(samples.count) / Double(FFAudioStream.sampleRate)
        let stopAt = Date()
        pendingTranscriptions += 1
        publish(parakeet.loadedManager != nil ? .transcribing : .loadingModel, requestID: requestID)
        beginBackgroundWork(requestID)
        Task {
            var timing = FFTiming(audioSeconds: duration, model: self.parakeet.selected.rawValue)
            var result: FFSessionResult
            if duration < Self.minimumSegmentSeconds {
                result = FFSessionResult(requestID: requestID, text: "", rawText: "", duration: duration)
            } else {
                do {
                    let waitStart = Date()
                    let manager = try await self.parakeet.waitUntilLoaded(timeout: FFSessionIPC.modelLoadTimeout)
                    timing.modelWaitMs = FFTiming.ms(waitStart)
                    self.publish(.transcribing, requestID: requestID)
                    FFSessionIPC.setModelLoadStartedAt(nil)
                    timing.model = (self.parakeet.loadedModel ?? self.parakeet.selected).rawValue
                    timing.computeUnits = self.parakeet.loadedUnits?.rawValue ?? "-"
                    let passStart = Date()
                    let raw = try await FFParakeet.transcribe(manager, samples).text
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    timing.finalPassMs = FFTiming.ms(passStart)
                    if raw.isEmpty {
                        result = FFSessionResult(
                            requestID: requestID, text: "", rawText: "", duration: duration, model: timing.model)
                    } else {
                        let cleanupStart = Date()
                        let output = FFStreamingTranscriber.Output(text: raw, stable: "", tail: raw)
                        let (final, kind) = await self.clean(raw, output: output, liveCleanup: nil)
                        timing.cleanupMs = FFTiming.ms(cleanupStart)
                        timing.cleanup = kind
                        result = FFSessionResult(
                            requestID: requestID, text: final, rawText: raw, engine: .parakeet, duration: duration,
                            model: timing.model)
                    }
                } catch {
                    self.log.error("hand-off transcription failed: \(error.localizedDescription, privacy: .public)")
                    let message =
                        (error as? FFParakeetError) == .loadTimedOut
                        ? "Model not ready. Parakeet is still loading, try again in a moment."
                        : "Transcription failed. Try again."
                    result = FFSessionResult(
                        requestID: requestID, text: "", rawText: "", duration: duration, error: message,
                        code: (error as? FFParakeetError) == nil ? .transcriptionFailed : .modelNotReady,
                        model: timing.model)
                }
            }
            FFAudioStream.remove(requestID: requestID)
            FFSessionIPC.removeOrphanHandoff(requestID: requestID)
            self.pendingTranscriptions -= 1
            timing.totalMs = FFTiming.ms(stopAt)
            timing.words = FFWordCounter.count(in: result.text)
            timing.error = result.error
            if result.model == nil, result.error == nil { result.model = timing.model }
            self.deliver(result, timing: timing)
            self.endBackgroundWork(requestID)
        }
    }

    private func startAsync() async {
        lastError = nil
        // The model load starts first and runs in the background.
        if parakeet.isDownloaded { parakeet.startLoading() }
        // Not required for the ready session; asked here (foreground) so the bounce/fallback mic can work.
        _ = await Self.requestMicPermission()
        guard !isRunning else { return }
        do {
            try configureReadySession()
            try keepAlive.start()
        } catch {
            keepAlive.stop()
            fail("Couldn't keep Free Flow ready: \(error.localizedDescription)")
            if pendingTranscriptions == 0 { parakeet.unload() }
            return
        }
        isRunning = true
        startedAt = Date()
        if pendingTranscriptions == 0 { state = .idle }
        FFSessionIPC.beginSession()
        FFSessionIPC.setAppMicOn(false)
        FFSessionIPC.setInputName(nil)
        handledCommandIDs = FFSessionIPC.readCommand().map { [$0.id] } ?? []  // ignore stale commands
        lastActivity = Date()
        updateIdleDeadline()
        observeCommands()
        observeSystem()
        startTimers()
        FFSound.shared.preload()
        // Hand-offs first (they read their audio now), then stale files; waiting hand-offs are never stale.
        pickUpPendingHandoff()
        FFAudioStream.removeStale(keeping: FFSessionIPC.pendingHandoffIDs)
        // Only Parakeet stays resident between dictations. The cleanup model loads when a dictation starts (it
        // has the whole speaking time) and is released `cleanupIdleRelease` after the last one.
        // No mic between dictations: the silent keep-alive keeps the process running; the keyboard records with
        // its own mic, and the app mic runs only for a bounce/fallback dictation.
        log.info("session ready (parakeet \(self.parakeet.isLoaded ? "loaded" : "loading", privacy: .public), mic \(self.micOn ? "on" : "off", privacy: .public))")
    }

    private static func requestMicPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    // MARK: Audio session

    /// Ready, mic off: playback only, mixing with other apps (no mic indicator, nothing ducked).
    private func configureReadySession() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try s.setActive(true)
    }

    /// App mic on (bounce segment / fallback).
    private func configureMicSession() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(
            .playAndRecord, mode: .default,
            // The app mic runs for one dictation only, so a Bluetooth headset mic (HFP) is fine to use.
            options: [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker])
        try s.setPreferredIOBufferDuration(0.02)
        try s.setActive(true)
    }

    /// Makes sure the app's mic is running. Returns why it can't, or nil when it runs.
    private func ensureMic() -> FFSessionErrorCode? {
        if micOn, audio.isRunning { return nil }
        if AVAudioApplication.shared.recordPermission == .denied { return .micDenied }
        if interrupted { return .micBusy }
        do {
            try configureMicSession()
            try startAudio()
        } catch {
            teardownMic()
            try? configureReadySession()
            try? keepAlive.start()
            let background = UIApplication.shared.applicationState == .background
            let code = (error as NSError).code
            log.error(
                "app mic failed to start (\(background ? "background" : "foreground", privacy: .public), code \(code)): \(error.localizedDescription, privacy: .public)"
            )
            if code == AVAudioSession.ErrorCode.insufficientPriority.rawValue { return .micBusy }
            return background ? .needsApp : .micBusy
        }
        micOn = true
        FFSessionIPC.setAppMicOn(true)
        publishInputName()
        try? keepAlive.start()  // a category change can pause the silent player
        log.info("app mic on")
        return nil
    }

    /// The app mic is one-shot: it turns off as soon as no app-mic segment needs it (no mic between dictations).
    private func releaseMicIfUnneeded() {
        guard micOn, segment?.source != .app else { return }
        teardownMic()
        do {
            try configureReadySession()
            try keepAlive.start()
        } catch {
            log.error("back to ready failed: \(error.localizedDescription, privacy: .public)")
        }
        log.info("app mic off")
    }

    private func startAudio() throws {
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(
                domain: "FreeFlow", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input available"])
        }
        if tapInstalled { input.removeTap(onBus: 0) }
        tap.configure(inputFormat: format)
        // The tap block must not be MainActor-isolated: AVAudioEngine calls it on its audio thread.
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeTapBlock(tap))
        tapInstalled = true
        audio.prepare()
        try audio.start()
    }

    /// Built outside MainActor isolation so Swift 6 inserts no main-executor check in the closure.
    nonisolated private static func makeTapBlock(_ tap: FFSegmentTap) -> AVAudioNodeTapBlock {
        { buffer, _ in tap.process(buffer) }
    }

    /// Built outside MainActor isolation: the stream reader calls it on its own queue.
    nonisolated private static func makeStreamSink(_ buffer: FFSampleBuffer) -> @Sendable ([Float]) -> Void {
        { samples in buffer.append(samples) }
    }

    /// Publishes the current mic's name for the keyboard ("iPhone Microphone", "AirPods Pro").
    private func publishInputName() {
        guard micOn else {
            FFSessionIPC.setInputName(nil)
            return
        }
        let input = AVAudioSession.sharedInstance().currentRoute.inputs.first
        // The built-in mic's portName is not user-facing everywhere (the simulator reports
        // "MicrophoneBuiltIn"); show it the way Settings does.
        let name = input?.portType == .builtInMic ? "iPhone Microphone" : input?.portName
        FFSessionIPC.setInputName(name)
    }

    private func teardownMic() {
        if audio.isRunning { audio.stop() }
        if tapInstalled {
            audio.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if micOn {
            micOn = false
            FFSessionIPC.setAppMicOn(false)
            FFSessionIPC.setInputName(nil)
        }
    }

    /// Restarts the mic after a route/config change, keeping the session (and any segment) alive.
    private func restartMic(reason: String) {
        guard isRunning, micOn, !interrupted else { return }
        log.info("restarting mic: \(reason, privacy: .public)")
        if audio.isRunning { audio.stop() }
        do {
            try configureMicSession()
            try startAudio()
            publishInputName()
        } catch {
            log.error("mic restart failed: \(error.localizedDescription, privacy: .public)")
            if let seg = segment, seg.source == .app { finishSegment(requestID: seg.requestID, audioBytes: nil) }
            teardownMic()
            try? configureReadySession()
            try? keepAlive.start()
        }
    }

    // MARK: Timers

    private func startTimers() {
        FFSessionIPC.writeHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: FFSessionIPC.heartbeatInterval, repeats: true) {
            _ in
            MainActor.assumeIsolated { FFSessionEngine.shared.heartbeatTick() }
        }
        heartbeatTimer?.tolerance = 0.2  // lets iOS coalesce the wake-up with others (freshness is 2.5 s)
    }

    /// 30 Hz while a segment records (level for the app card and the keyboard, command backstop); off
    /// otherwise so an always-ready session costs nothing between dictations.
    private func syncLevelTimer() {
        if segment != nil, levelTimer == nil {
            levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
                MainActor.assumeIsolated { FFSessionEngine.shared.levelTick() }
            }
        } else if segment == nil, let t = levelTimer {
            t.invalidate()
            levelTimer = nil
        }
    }

    private func heartbeatTick() {
        guard isRunning else { return }
        // Backstop for a coalesced command ping.
        processCommand()
        syncCommandPoll()
        if !keepAlive.isPlaying {
            // Also while "interrupted": the keyboard's WebKit capture (PlayAndRecord, phone-call class) interrupts
            // even this mixable session when it starts; the keep-alive comes back as soon as iOS lets it.
            if !interrupted { log.info("keep-alive audio stopped; restarting it") }
            resumeKeepAlive()
        }
        // "Ready" = this timer runs (the process isn't suspended) AND iOS will keep it running: background audio
        // is playing, a dictation's mic is recording, or work is in flight under a background task (a keyboard-mic
        // segment, a transcription, an interruption by the keyboard's capture). Otherwise the keyboard records
        // itself or bounces.
        let micRunning = micOn && audio.isRunning
        if keepAlive.isPlaying || micRunning || UIApplication.shared.applicationState != .background
            || segment != nil || pendingTranscriptions > 0 || backgroundTasks[Self.interruptionTask] != nil
        {
            FFSessionIPC.writeHeartbeat()
        }
        FFSessionIPC.setAppMicOn(micRunning)
        if let seg = segment {
            // Segment safety cap (also ends a bounce segment the user never came back to; it is saved).
            if Date().timeIntervalSince(seg.startedAt) > Self.maxSegmentSeconds || seg.streamer.buffer.isFull {
                log.info("segment cap reached")
                finishSegment(requestID: seg.requestID, audioBytes: nil)
            } else if let reader = seg.reader,
                reader.secondsSinceLastData
                    > (reader.hasData ? FFSessionIPC.streamStallTimeout : FFSessionIPC.streamFirstDataTimeout)
            {
                // The keyboard records continuously (silence too); a stream that stopped growing lost its
                // keyboard (dismissed or killed without a stop). Keep what was said.
                log.info("keyboard stream stalled; finishing the segment into history")
                finishSegment(requestID: seg.requestID, audioBytes: nil)
            }
        }
        // Idle timeout (never while a segment is recording or transcribing).
        updateIdleDeadline()
        if segment == nil, pendingTranscriptions == 0, let deadline = idleDeadline, Date() >= deadline {
            log.info("idle timeout")
            stop()
        }
    }

    /// Background-task key held while an interruption has the keep-alive down.
    private static let interruptionTask = "ff.interruption"

    /// Restarts the silent keep-alive if iOS lets it (fails quietly while another session still holds audio).
    /// Once it plays again the interruption is over for us.
    private func resumeKeepAlive() {
        do {
            try configureReadySessionIfMicOff()
            try keepAlive.start()
        } catch {
            return
        }
        guard keepAlive.isPlaying else { return }
        if interrupted { log.info("keep-alive resumed during interruption") }
        interrupted = false
        FFSessionIPC.writeHeartbeat()
        endBackgroundWork(Self.interruptionTask)
    }

    private func configureReadySessionIfMicOff() throws {
        if micOn { try configureMicSession() } else { try configureReadySession() }
    }

    private func levelTick() {
        // Darwin pings carry no payload and can be coalesced; poll the command slot as a backstop.
        // Repeats are filtered by handledCommandIDs and commandMaxAge.
        processCommand()
        guard let seg = segment else { return }
        // Already mapped and smoothed (FFLevelMeter), the same curve the keyboard shows.
        let l = max(0, min(1, seg.reader?.level ?? tap.level))
        level = l
        if seg.source == .app { FFSessionIPC.setAudioLevel(l) }
        #if DEBUG
        levelTicks += 1
        if levelTicks % 30 == 0 { log.debug("level \(l, format: .fixed(precision: 2))") }
        #endif
    }

    private func updateIdleDeadline() {
        guard isRunning, !FFSettings.keepsReadyAlways else {
            idleDeadline = nil
            minutesRemaining = nil
            return
        }
        let deadline = lastActivity.addingTimeInterval(TimeInterval(FFSettings.sessionMinutes * 60))
        if idleDeadline != deadline { idleDeadline = deadline }
        let remaining = max(0, deadline.timeIntervalSinceNow) / 60
        if minutesRemaining.map({ abs($0 - remaining) >= 1.0 / 60 }) ?? true { minutesRemaining = remaining }
    }

    // MARK: Commands

    private func observeCommands() {
        commandObservation = FFDarwin.observe(FFConstants.Note.command) {
            FFSessionEngine.shared.commandPinged()
        }
    }

    /// A ping can arrive a moment before the keyboard's defaults write is visible here: look again shortly.
    private func commandPinged() {
        processCommand()
        commandPollUntil = Date().addingTimeInterval(2)
        syncCommandPoll()
        for delay in [0.03, 0.12, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { FFSessionEngine.shared.processCommand() }
            }
        }
    }

    /// Between segments the 30 Hz level timer is off. A ping that arrives before the keyboard's write is
    /// visible, or while the main thread is busy, would otherwise wait for the 1 Hz heartbeat and the keyboard
    /// would give up and bounce. Poll at 10 Hz for 2 s after a ping (the start path), and at 4 Hz while the
    /// keyboard is merely on screen (a backstop for a lost ping; 10 Hz there woke the app 36k times an hour).
    private func syncCommandPoll() {
        let burst = Date() < commandPollUntil
        let wanted = isRunning && levelTimer == nil && (burst || FFSessionIPC.isKeyboardVisible)
        let interval: TimeInterval = burst ? 0.1 : 0.25
        if let t = commandPollTimer, !wanted || abs(t.timeInterval - interval) > 0.001 {
            t.invalidate()
            commandPollTimer = nil
        }
        if wanted, commandPollTimer == nil {
            let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
                MainActor.assumeIsolated {
                    FFSessionEngine.shared.processCommand()
                    FFSessionEngine.shared.syncCommandPoll()
                }
            }
            t.tolerance = interval / 5
            commandPollTimer = t
        }
    }

    private func processCommand() {
        guard isRunning, let cmd = FFSessionIPC.readCommand(), !handledCommandIDs.contains(cmd.id) else { return }
        handledCommandIDs.append(cmd.id)
        if handledCommandIDs.count > 32 { handledCommandIDs.removeFirst(handledCommandIDs.count - 32) }
        touch()
        switch cmd.kind {
        case .start: beginSegment(requestID: cmd.requestID, source: cmd.source ?? .app)
        case .stop:
            if cmd.requestID == segment?.requestID { finishSegment(requestID: cmd.requestID, audioBytes: cmd.audioBytes) }
        case .cancel:
            if cmd.requestID == segment?.requestID { cancelSegment(requestID: cmd.requestID) }
            FFAudioStream.remove(requestID: cmd.requestID)
        case .end:
            log.info("end session from the keyboard")
            stop()
        }
    }

    // MARK: Segments

    private func beginSegment(requestID: String, source: FFAudioSource) {
        if let seg = segment {
            if seg.requestID == requestID {
                FFSessionIPC.setState(.recording, requestID: requestID)  // re-ack
                return
            }
            if handledBounceIDs.contains(seg.requestID) || seg.source == .keyboard {
                // A bounced dictation the keyboard never took over, or a keyboard stream whose stop never came:
                // the person has been talking into it, so transcribe it and save it to history.
                log.info("new start while a segment is recording; finishing it to history")
                finishSegment(requestID: seg.requestID, audioBytes: nil)
            } else {
                cancelSegment(requestID: seg.requestID)
            }
        }
        guard parakeet.isDownloaded else {
            SessionBridge.shared.ensureSpeechModel()
            reject(
                requestID, "The speech model is downloading. Open Free Flow to see progress, then try again.",
                code: .modelNotReady)
            return
        }
        if source == .app, let problem = ensureMic() {
            switch problem {
            case .micDenied: reject(requestID, "Microphone access is off for Free Flow.", code: .micDenied)
            case .needsApp: reject(requestID, "Open Free Flow to use its microphone.", code: .needsApp)
            default: reject(requestID, "Microphone busy", code: .micBusy)
            }
            return
        }
        // Make sure the model is (re)loading; streaming catches up on the buffered audio once it's in.
        // (After a model switch the old model stays until the transcriptions using it are done.)
        if !(pendingModelSwitch && pendingTranscriptions > 0) {
            pendingModelSwitch = false
            parakeet.startLoading()
        }
        cleanupReleaseTask?.cancel()
        let maxSamples = Int(Self.maxSegmentSeconds * 16_000) + 16_000
        let buffer: FFSampleBuffer
        var reader: FFAudioStreamReader?
        switch source {
        case .app:
            buffer = tap.beginSegment(maxSamples: maxSamples)
            #if DEBUG
            if let test = FFDebugHooks.testSamples() {
                log.info("feeding FF_TEST_AUDIO (\(test.count) samples) into the segment instead of the mic")
                tap.feedTestAudio(test)
            }
            #endif
        case .keyboard:
            buffer = FFSampleBuffer(maxSamples: maxSamples)
            #if DEBUG
            if let test = FFDebugHooks.testSamples() {
                log.info("feeding FF_TEST_AUDIO (\(test.count) samples) ahead of the keyboard's stream")
                buffer.append(test)
            }
            #endif
            let r = FFAudioStreamReader(url: FFAudioStream.url(for: requestID), onSamples: Self.makeStreamSink(buffer))
            r.start()
            reader = r
        }
        let streamer = FFStreamingTranscriber(buffer: buffer, parakeet: parakeet)
        var live: FFLiveCleanup?
        if FFCleanup.isActive {
            let vocabulary = FFDictionaryStore.shared.vocabulary()
            let cleanup = FFLiveCleanup { text, preceding in
                let spelled = FFParakeet.shared.loadedModel?.spellsNumbers ?? FFParakeet.shared.selected.spellsNumbers
                // Per-chunk cap so one stuck chunk can't hold up the chain behind it (S1-mini: grows with length).
                return await FFCleanup.clean(
                    text, vocabulary: vocabulary, preceding: preceding, timeout: FFCleanup.budget(words: FFWordCounter.count(in: text)), spelledNumbers: spelled)
            }
            streamer.onConfirmed = { [weak cleanup] chunk in cleanup?.receive(chunk) }
            live = cleanup
            FFCleanup.prewarm(vocabulary: vocabulary, spelledNumbers: parakeet.selected.spellsNumbers)
        }
        // A stop right after a pause finds the text already transcribed (speculative pass) and, with cleanup on,
        // already cleaned.
        streamer.onSpeculation = { [weak self] text in self?.speculativeClean(text, requestID: requestID) }
        streamer.onSpeculationVoid = { [weak self] in self?.voidSpeculativeClean(requestID: requestID) }
        streamer.start()
        segment = Segment(requestID: requestID, source: source, streamer: streamer, liveCleanup: live, reader: reader)
        state = .recording
        FFSessionIPC.setState(.recording, requestID: requestID)
        syncLevelTimer()
        log.info("segment \(requestID, privacy: .public) recording from the \(source.rawValue, privacy: .public) mic")
        // The keyboard plays the cues for its own mic, outside its capture (FFSound.ownsChimeSession): a cue
        // from here would overlap the keyboard's call-like capture session (cut, or routed to the earpiece).
        if source == .app { FFSound.shared.play(.start) }
    }

    private func cancelSegment(requestID: String) {
        guard let seg = segment, seg.requestID == requestID else { return }
        if seg.source == .app { tap.endSegment() }
        if let reader = seg.reader {
            reader.stop()
            FFAudioStream.remove(requestID: requestID)
        }
        seg.streamer.cancel()
        voidSpeculativeClean(seg)
        segment = nil
        syncLevelTimer()
        level = 0
        if pendingTranscriptions == 0 { state = .idle }
        FFSessionIPC.setAudioLevel(0)
        FFSessionIPC.setState(.idle, requestID: requestID)
        releaseMicIfUnneeded()
        unloadIfDeferred()
        applyModelSwitchIfIdle()
    }

    /// `audioBytes`: for a keyboard-mic segment, how much audio the keyboard wrote (the stop waits until all
    /// of it was read); nil when unknown (cap, stall, session end).
    private func finishSegment(requestID: String, audioBytes: Int?) {
        guard let seg = segment, seg.requestID == requestID else { return }
        let stopAt = Date()
        if seg.source == .app { tap.endSegment() }
        segment = nil
        syncLevelTimer()
        level = 0
        FFSessionIPC.setAudioLevel(0)
        if seg.source == .app { FFSound.shared.play(.stop) }
        pendingTranscriptions += 1
        // loadedManager, not isLoaded: after a model switch mid-segment the old model is still in memory and
        // finishes this segment, so it is transcribing, not loading (isLoaded compares against the new pick).
        publish(parakeet.loadedManager != nil ? .transcribing : .loadingModel, requestID: requestID)
        beginBackgroundWork(requestID)
        // After an app-mic segment, or once the keyboard's mic works again: no mic between dictations.
        releaseMicIfUnneeded()
        Task {
            var streamMissing = false
            var drainMs = 0
            if let reader = seg.reader {
                let drainStart = Date()
                let complete = await reader.drain(expectedBytes: audioBytes, timeout: Self.streamDrainTimeout)
                reader.stop()
                FFAudioStream.remove(requestID: requestID)
                drainMs = FFTiming.ms(drainStart)
                if !complete {
                    self.log.error(
                        "keyboard stream incomplete: \(reader.consumedBytes) of \(audioBytes ?? -1) bytes")
                }
                streamMissing = reader.consumedBytes == 0 && (audioBytes ?? 0) > 0
            }
            var (result, timing) =
                streamMissing
                ? (FFSessionResult(
                    requestID: requestID, text: "", rawText: "", duration: 0,
                    error: "Free Flow didn't get the audio. Try again.", code: .audioMissing),
                    FFTiming(model: self.parakeet.selected.rawValue))
                : await self.transcribe(seg)
            self.pendingTranscriptions -= 1
            timing.totalMs = FFTiming.ms(stopAt)
            timing.streamDrainMs += drainMs
            timing.words = FFWordCounter.count(in: result.text)
            timing.error = result.error
            if result.model == nil, result.error == nil { result.model = timing.model }
            self.deliver(result, timing: timing)
            self.endBackgroundWork(requestID)
        }
    }

    /// The cleanup model (S1-mini: hundreds of MB) is not kept between dictations on a phone: it goes
    /// `cleanupIdleRelease` after the last one, unless another dictation is under way by then.
    private func scheduleCleanupRelease() {
        cleanupReleaseTask?.cancel()
        cleanupReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.cleanupIdleRelease))
            guard !Task.isCancelled, let self, self.segment == nil, self.pendingTranscriptions == 0 else { return }
            FFCleanup.release()
            self.log.info("cleanup model released after \(Int(Self.cleanupIdleRelease)) s idle")
        }
    }

    private func beginBackgroundWork(_ requestID: String) {
        endBackgroundWork(requestID)
        let id = UIApplication.shared.beginBackgroundTask(
            withName: "ff.transcribe", expirationHandler: Self.makeExpirationHandler(requestID))
        if id != .invalid { backgroundTasks[requestID] = id }
    }

    private func endBackgroundWork(_ requestID: String) {
        guard let id = backgroundTasks.removeValue(forKey: requestID) else { return }
        UIApplication.shared.endBackgroundTask(id)
    }

    /// Built outside MainActor isolation (no executor check in the closure). UIKit calls it on the main
    /// thread and the task must be ended before it returns, so it ends synchronously there.
    nonisolated private static func makeExpirationHandler(_ requestID: String) -> @Sendable () -> Void {
        {
            if Thread.isMainThread {
                MainActor.assumeIsolated { FFSessionEngine.shared.endBackgroundWork(requestID) }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { FFSessionEngine.shared.endBackgroundWork(requestID) }
                }
            }
        }
    }

    /// Shows a processing state for `requestID` unless a newer segment is recording.
    private func publish(_ next: FFSessionState, requestID: String) {
        if next == .loadingModel {
            FFSessionIPC.setModelLoadStartedAt(parakeet.loadStartedAt ?? Date())
        }
        guard segment == nil else { return }
        state = next
        FFSessionIPC.setState(next, requestID: requestID)
    }

    /// Refuses a start. No sound here: the keyboard plays the error cue (once) when it shows the error.
    private func reject(_ requestID: String, _ message: String, code: FFSessionErrorCode) {
        log.info("start rejected (\(code.rawValue, privacy: .public)): \(message, privacy: .public)")
        FFSessionIPC.writeResult(
            FFSessionResult(requestID: requestID, text: "", rawText: "", duration: 0, error: message, code: code))
        if segment == nil, pendingTranscriptions == 0 { state = .error }
    }

    private func deliver(_ result: FFSessionResult, timing: FFTiming? = nil) {
        FFSessionIPC.setModelLoadStartedAt(nil)
        FFSessionIPC.writeResult(result)
        lastResult = result
        // No error sound here: the keyboard plays it once when it shows the error.
        if let timing {
            FFTimingLog.append(timing)
            log.info("timing \(timing.logLine, privacy: .public)")
        }
        if result.error == nil, !result.text.isEmpty {
            let record = FFDictation(
                rawText: result.rawText, finalText: result.text, duration: result.duration,
                engine: result.engine, model: result.model ?? parakeet.loadedModel?.rawValue, timing: timing)
            // Coordinated read-modify-write of the history file: off the main thread.
            DispatchQueue.global(qos: .utility).async { FFHistoryStore.shared.append(record) }
        }
        // A new segment may have started while this one was transcribing; keep its state visible.
        if let current = segment {
            state = .recording
            FFSessionIPC.setState(.recording, requestID: current.requestID)
        } else {
            state = pendingTranscriptions > 0 ? .transcribing : (result.error == nil ? .idle : .error)
        }
        touch()
        scheduleCleanupRelease()
        if !isRunning, pendingTranscriptions == 0 {
            parakeet.unload()
            FFCleanup.release()
        } else {
            unloadIfDeferred()
            applyModelSwitchIfIdle()
        }
    }

    // MARK: Pipeline

    private func transcribe(_ seg: Segment) async -> (FFSessionResult, FFTiming) {
        let id = seg.requestID
        let duration = seg.streamer.buffer.duration
        var timing = FFTiming(audioSeconds: duration, model: parakeet.selected.rawValue)
        func noteModel() {
            timing.model = (parakeet.loadedModel ?? parakeet.selected).rawValue
            timing.computeUnits = parakeet.loadedUnits?.rawValue ?? "-"
        }
        guard duration >= Self.minimumSegmentSeconds else {
            seg.streamer.cancel()
            return (FFSessionResult(requestID: id, text: "", rawText: "", duration: duration), timing)
        }
        var output: FFStreamingTranscriber.Output
        do {
            output = try await seg.streamer.finish(
                loadTimeout: FFSessionIPC.modelLoadTimeout,
                onWaitingForModel: {
                    self.log.info("stop before Parakeet is ready; waiting for the load")
                    self.publish(.loadingModel, requestID: id)
                },
                onModelReady: {
                    // The final pass is transcription, not loading: show it as such.
                    self.publish(.transcribing, requestID: id)
                    FFSessionIPC.setModelLoadStartedAt(nil)
                })
            noteModel()
            // Small on the Neural Engine passed its self-test but returned nothing for what is clearly
            // speech: move it to the CPU for good and redo this segment there, so nothing is lost.
            if output.text.isEmpty, parakeet.loadedModel == .small, parakeet.loadedUnits == .ane, duration >= 1.5,
                Self.rms(seg.streamer.buffer.all()) > 0.01, let reload = parakeet.demoteSmallToCPU()
            {
                let manager = try await reload.value
                output = try await seg.streamer.retranscribeWhole(with: manager)
                noteModel()
            }
        } catch {
            noteModel()
            log.error("transcription failed: \(error.localizedDescription, privacy: .public)")
            let message: String
            var code = FFSessionErrorCode.modelNotReady
            switch error {
            case FFParakeetError.notDownloaded: message = "Model not ready. Download Parakeet in the Free Flow app."
            case FFParakeetError.loadTimedOut: message = "Model not ready. Parakeet is still loading, try again in a moment."
            default:
                if parakeet.isLoaded {
                    message = "Transcription failed. Try again."
                    code = .transcriptionFailed
                } else {
                    message = "Model not ready. Parakeet failed to load."
                }
            }
            return (
                FFSessionResult(
                    requestID: id, text: "", rawText: "", duration: duration, error: message, code: code,
                    model: timing.model),
                timing
            )
        }
        timing.streamPasses = output.stats.passes
        timing.streamMs = output.stats.passMs
        timing.streamDrainMs = output.stats.drainMs
        timing.modelWaitMs = output.stats.modelWaitMs
        timing.finalPassMs = output.stats.finalMs
        timing.finalWholeSegment = output.stats.finalWhole
        publish(.transcribing, requestID: id)
        FFSessionIPC.setModelLoadStartedAt(nil)

        let raw = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return (FFSessionResult(requestID: id, text: "", rawText: "", duration: duration, model: timing.model), timing)
        }
        let cleanupStart = Date()
        let final: String
        let kind: FFTiming.Cleanup
        if output.stats.speculative, let spec = seg.speculativeCleanup, spec.raw == raw {
            (final, kind) = await spec.task.value
            log.info("cleanup: speculative result reused")
        } else {
            if seg.speculativeCleanup != nil { voidSpeculativeClean(seg) }
            (final, kind) = await clean(raw, output: output, liveCleanup: seg.liveCleanup)
        }
        timing.cleanupMs = FFTiming.ms(cleanupStart)
        timing.cleanup = kind
        log.info("cleanup \(kind.rawValue, privacy: .public) in \(timing.cleanupMs) ms")
        return (
            FFSessionResult(
                requestID: id, text: final, rawText: raw, engine: .parakeet, duration: duration, model: timing.model),
            timing
        )
    }

    /// Deterministic passes, then AI cleanup (S1-mini or Apple Intelligence) within `FFCleanup.budget`; the
    /// deterministic text wins whenever the model is slow, fails, or is rejected by the guard.
    /// See `FFCleanupPipeline`.
    private func clean(
        _ raw: String, output: FFStreamingTranscriber.Output, liveCleanup: FFLiveCleanup?
    ) async -> (String, FFTiming.Cleanup) {
        // The model that produced the text (Small spells numbers as words; cleanup turns them into digits).
        let spelledNumbers = parakeet.loadedModel?.spellsNumbers ?? parakeet.selected.spellsNumbers
        return await FFCleanupPipeline.run(
            raw: raw, output: output, liveCleanup: liveCleanup, spelledNumbers: spelledNumbers)
    }

    /// Starts cleaning a speculative transcript of the recording segment `requestID` (see FFStreamingTranscriber
    /// "Speculation"). Only when nothing else is cleaning, so it never delays a real result.
    private func speculativeClean(_ text: String, requestID: String) {
        guard let seg = segment, seg.requestID == requestID, FFCleanup.isActive, pendingTranscriptions == 0 else { return }
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, seg.speculativeCleanup?.raw != raw else { return }
        if seg.speculativeCleanup != nil { voidSpeculativeClean(seg) }
        seg.speculativeCleanupDone = false
        let output = FFStreamingTranscriber.Output(text: raw, stable: "", tail: raw)
        let task = Task { [weak seg] in
            let result = await self.clean(raw, output: output, liveCleanup: nil)
            seg?.speculativeCleanupDone = true
            return result
        }
        seg.speculativeCleanup = (raw, task)
    }

    private func voidSpeculativeClean(requestID: String) {
        guard let seg = segment, seg.requestID == requestID else { return }
        voidSpeculativeClean(seg)
    }

    /// Drops a speculative cleanup; aborts its generation when it is still the one running.
    private func voidSpeculativeClean(_ seg: Segment) {
        guard let spec = seg.speculativeCleanup else { return }
        seg.speculativeCleanup = nil
        spec.task.cancel()
        if !seg.speculativeCleanupDone, pendingTranscriptions <= 1 { FFCleanup.cancel() }
    }

    nonisolated private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for v in samples { sum += v * v }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// Raw Parakeet text -> filler-free text with explicit "scratch that" commands applied.
    nonisolated static func prepare(_ text: String) -> String {
        FFCleanupPipeline.prepare(text)
    }


    // MARK: System events

    private func observeSystem() {
        let nc = NotificationCenter.default
        let s = AVAudioSession.sharedInstance()
        observers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: s, queue: .main) { note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                MainActor.assumeIsolated { FFSessionEngine.shared.handleInterruption(type) }
            })
        observers.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: s, queue: .main) { note in
                let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                MainActor.assumeIsolated { FFSessionEngine.shared.handleRouteChange(reason) }
            })
        observers.append(
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: s, queue: .main) { _ in
                MainActor.assumeIsolated { FFSessionEngine.shared.handleMediaServicesReset() }
            })
        observers.append(
            nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { _ in
                MainActor.assumeIsolated { FFSessionEngine.shared.restartMic(reason: "engine configuration") }
            })
        observers.append(
            nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) {
                _ in
                MainActor.assumeIsolated { FFSessionEngine.shared.handleMemoryWarning() }
            })
        observers.append(
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { FFSessionEngine.shared.enteredBackground() }
            })
        observers.append(
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { FFSessionEngine.shared.becameActive() }
            })
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType?) {
        guard isRunning, let type else { return }
        switch type {
        case .began:
            log.info("interruption began")
            interrupted = true
            // Usually the keyboard's own mic (WebKit capture) taking the audio session for a dictation. Stay
            // running meanwhile (background task) so the keyboard's stream is read and the heartbeat stays fresh,
            // and take the keep-alive back as soon as iOS allows (heartbeat tick retries every second).
            beginBackgroundWork(Self.interruptionTask)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated {
                    let engine = FFSessionEngine.shared
                    if engine.isRunning, !engine.keepAlive.isPlaying { engine.resumeKeepAlive() }
                }
            }
            if let seg = segment, seg.source == .app {
                // Keep what was said before the interruption. (A keyboard-mic segment records in the
                // keyboard's own capture and isn't affected by our audio session.)
                finishSegment(requestID: seg.requestID, audioBytes: nil)
            }
            teardownMic()
        case .ended:
            log.info("interruption ended")
            interrupted = false
            // Resume the keep-alive (never the mic). A failure does NOT end the session: the next foreground
            // restores it, and meanwhile the heartbeat says whether the process can still take dictations.
            do {
                try configureReadySessionIfMicOff()
                try keepAlive.start()
                FFSessionIPC.writeHeartbeat()
                endBackgroundWork(Self.interruptionTask)
            } catch {
                log.error("keep-alive resume failed: \(error.localizedDescription, privacy: .public)")
            }
        @unknown default:
            break
        }
    }

    /// Into the background (where jetsam limits apply): drop the cleanup model now if nothing uses it; only
    /// Parakeet stays.
    private func enteredBackground() {
        guard segment == nil, pendingTranscriptions == 0 else { return }
        cleanupReleaseTask?.cancel()
        FFCleanup.release()
    }

    /// Back in the foreground: restore the keep-alive if iOS took it while in the background.
    private func becameActive() {
        guard isRunning else { return }
        interrupted = false
        if !keepAlive.isPlaying {
            try? configureReadySessionIfMicOff()
            try? keepAlive.start()
        }
        FFSessionIPC.writeHeartbeat()
    }

    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
        guard isRunning, let reason else { return }
        publishInputName()
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override:
            // A new input format needs a fresh tap; AVAudioEngineConfigurationChange usually
            // follows, but restart here too if the engine stopped.
            if micOn, !audio.isRunning { restartMic(reason: "route change") }
            if !interrupted, !keepAlive.isPlaying { try? keepAlive.start() }
        default:
            break
        }
    }

    private func handleMediaServicesReset() {
        guard isRunning else { return }
        log.info("media services reset")
        keepAlive.stop()
        if let seg = segment, seg.source == .app { finishSegment(requestID: seg.requestID, audioBytes: nil) }
        teardownMic()
        do {
            try configureReadySession()
            try keepAlive.start()
        } catch {
            fail("Audio stopped: \(error.localizedDescription)")
            stop()
        }
    }

    /// A real memory warning: drop the cleanup model, and Parakeet as soon as nothing is using it. It is
    /// reloaded shortly after (and at the next segment start at the latest); audio is buffered meanwhile.
    private func handleMemoryWarning() {
        log.info("memory warning")
        FFCleanup.release()
        unloadWhenIdle = true
        unloadIfDeferred()
    }

    private func unloadIfDeferred() {
        guard unloadWhenIdle, segment == nil, pendingTranscriptions == 0 else { return }
        unloadWhenIdle = false
        parakeet.unload()
        log.info("Parakeet unloaded after memory warning")
        guard isRunning else { return }
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            self.parakeet.startLoading()
        }
    }

    private func fail(_ message: String) {
        lastError = message
        log.error("\(message, privacy: .public)")
    }
}

/// Audio-thread side of the session: converts mic buffers to 16 kHz mono Float32, keeps a short
/// pre-roll so the first word isn't clipped, appends to the active segment's buffer and tracks the level.
final class FFSegmentTap: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var preroll: [Float] = []
    private var buffer: FFSampleBuffer?
    private var _level: Float = 0
    #if DEBUG
    /// DEBUG: audio fed into the segment instead of the mic, paced by the mic clock.
    private var testFeed: [Float]?
    private var testOffset = 0
    #endif

    /// 0.35 s of audio before `start` is kept.
    private let prerollSamples = 5_600

    var level: Float {
        lock.lock(); defer { lock.unlock() }
        return _level
    }

    func configure(inputFormat: AVAudioFormat) {
        lock.lock(); defer { lock.unlock() }
        self.inputFormat = inputFormat
        converter = AVAudioConverter(from: inputFormat, to: outFormat)
        preroll.removeAll(keepingCapacity: true)
    }

    /// Starts collecting into a new buffer (pre-filled with the pre-roll) and returns it.
    func beginSegment(maxSamples: Int) -> FFSampleBuffer {
        lock.lock(); defer { lock.unlock() }
        let b = FFSampleBuffer(prefill: preroll, maxSamples: maxSamples)
        buffer = b
        #if DEBUG
        testFeed = nil
        testOffset = 0
        #endif
        return b
    }

    /// Stops collecting; the segment's buffer is complete after this returns.
    func endSegment() {
        lock.lock(); defer { lock.unlock() }
        buffer = nil
        _level = 0
        #if DEBUG
        testFeed = nil
        #endif
    }

    #if DEBUG
    /// Replaces the mic with `samples` for the current segment (silence after the end).
    func feedTestAudio(_ samples: [Float]) {
        lock.lock(); defer { lock.unlock() }
        testFeed = samples
        testOffset = 0
    }
    #endif

    /// Called on the audio render thread.
    func process(_ pcm: AVAudioPCMBuffer) {
        lock.lock()
        let converter = self.converter
        lock.unlock()
        guard let converter, var samples = convert(pcm, with: converter), !samples.isEmpty else { return }
        lock.lock()
        #if DEBUG
        if let feed = testFeed {
            let n = samples.count
            let end = min(feed.count, testOffset + n)
            var chunk = testOffset < end ? Array(feed[testOffset..<end]) : []
            if chunk.count < n { chunk += [Float](repeating: 0, count: n - chunk.count) }
            testOffset += n
            samples = chunk
        }
        #endif
        let rms = Self.rms(samples)
        // Same mapping and smoothing as the keyboard (FFLevelMeter).
        _level = FFLevelMeter.smooth(_level, toward: FFLevelMeter.height(rms: rms))
        let target = buffer
        preroll.append(contentsOf: samples)
        if preroll.count > prerollSamples { preroll.removeFirst(preroll.count - prerollSamples) }
        lock.unlock()
        target?.append(samples)
    }

    private func convert(_ pcm: AVAudioPCMBuffer, with converter: AVAudioConverter) -> [Float]? {
        let ratio = outFormat.sampleRate / pcm.format.sampleRate
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return pcm
        }
        guard status != .error, let data = out.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }

    private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for v in samples { sum += v * v }
        return (sum / Float(samples.count)).squareRoot()
    }
}
