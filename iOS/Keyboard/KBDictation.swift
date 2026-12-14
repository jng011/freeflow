import Foundation
import UIKit
import os
#if DEBUG
import AVFoundation
#endif

/// A failed dictation, with what the keyboard can offer for it (spec 5.10, 5.12).
struct KBFailure: Equatable {
    enum Kind: Equatable {
        /// Retry offered.
        case general
        /// "No speech", "audio capture failed", cancelled: only Dismiss.
        case noRetry
        /// Another app holds the mic (5.12, action "Retry").
        case micBusy
        /// Mic permission off for Free Flow (5.12, action "Open Free Flow").
        case micDenied
    }

    var message: String
    var kind: Kind

    init(_ message: String, kind: Kind = .general) {
        self.message = message
        self.kind = kind
    }

    var isMicUnavailable: Bool { kind == .micBusy || kind == .micDenied }
}

/// The keyboard's dictation state machine. The app holds Parakeet and returns text over FFSessionIPC; the
/// keyboard records the mic itself while the person talks.
///
/// Free Flow ready (session alive), normal path: the keyboard's web mic (Mic/KBWebMic) records into an
/// FFAudioStream file that the app transcribes as it arrives. `start` opens the stream, starts the mic and
/// sends `.start(source: .keyboard)`; it listens once both the mic runs and the app acknowledged. `stop`
/// stops the mic at once (mic indicator off), finishes the stream and sends `.stop(audioBytes:)`, then waits
/// for the result (through the app's `.loadingModel` wait when Parakeet isn't in memory yet).
///
/// Fallback: when the web mic can't start (or failed in the last 30 min), `.start(source: .app)` asks the app
/// to record with its own mic; if it can't from the background it answers `.needsApp` and the keyboard bounces.
///
/// Free Flow not running, keyboard model ready (or loading): no bounce. "Speech model in keyboard" (after Hex's
/// in-keyboard Parakeet): the web mic records into memory (and the request's stream file), and at stop the
/// keyboard transcribes with its own Parakeet (KBParakeet), runs the deterministic cleanup and saves the
/// dictation to history itself. When the model can't run (still compiling past the wait, short of memory,
/// longer than 90 s, an error) it hands the finished recording to the app instead: one trip through
/// `freeflow://session?transcribe=<id>`, and the text goes in when the keyboard is back on screen.
///
/// Free Flow not running, no keyboard model: Wispr-style bounce. `start` writes a pending start into the App Group and asks the
/// host (`openURL`) to open `freeflow://session?start=<id>`; the app starts the session and records that
/// request with its mic at once. When the keyboard reappears, `resume()` adopts the in-flight segment, and the
/// next tap stops it like any other. Later dictations use the keyboard mic again; no more app switches until
/// the app dies.
@MainActor
final class KBDictation {
    enum Phase: Equatable {
        case idle
        /// Waiting for the app to acknowledge a start (or to pick up a bounce), or for the mic to open.
        case starting
        /// Bounced into the app to start a session.
        case opening
        case listening
        /// Stopped before Parakeet finished loading; the app is waiting for it.
        case loadingModel
        case transcribing
        case inserted(words: Int)
        /// Informational outcome (not a failure), e.g. "Saved to history".
        case notice(String)
        case error(KBFailure)

        var isActive: Bool {
            switch self {
            case .starting, .opening, .listening, .loadingModel, .transcribing: return true
            default: return false
            }
        }

        var isProcessing: Bool { self == .loadingModel || self == .transcribing }
    }

    var onPhase: ((Phase) -> Void)?
    var onLevel: ((Float) -> Void)?
    /// Whether the keyboard can dictate without Free Flow running changed (`canDictateWithoutApp`).
    var onAvailabilityChanged: (() -> Void)?
    var insert: ((String) -> Void)?
    /// Opens a URL through the host app (the keyboard has no UIApplication of its own).
    var openURL: ((URL) -> Void)?

    private(set) var phase: Phase = .idle {
        didSet {
            guard phase != oldValue else { return }
            listeningSince = phase == .listening ? Date() : nil
            onPhase?(phase)
        }
    }
    private var listeningSince: Date?
    /// How long the current dictation has actually been listening (0 when not listening).
    var listeningSeconds: TimeInterval { listeningSince.map { Date().timeIntervalSince($0) } ?? 0 }

    /// Name of the mic recording right now (Listening, line 2), nil when unknown.
    var inputName: String? {
        switch source {
        case .keyboard: return keyboardInputName
        case .app: return FFSessionIPC.inputName
        }
    }

    private let log = Logger(subsystem: FFConstants.logSubsystem, category: "KBDictation")
    private let mic = KBWebMic.shared
    private weak var micHost: UIView?
    /// getUserMedia reported "unavailable" on consecutive starts (two in a row = the keyboard mic is broken).
    private static var unavailableStreak = 0
    private var requestID: String?
    /// Where the current request's audio comes from.
    private var source: FFAudioSource = .app
    private var writer: FFAudioStreamWriter?
    private var keyboardInputName: String?
    /// Keyboard-mic start: both must be true before listening (`micRunning` once the first real audio arrived,
    /// not when the page says it started: Hex shows Listening only once PCM flows, so early words aren't lost).
    private var micRunning = false
    private var appAcked = false
    /// The page said it started; waiting for the first audio chunk.
    private var awaitingFirstAudio = false
    /// The current keyboard-mic capture delivered at least one non-zero chunk (real sound, not a muted capture).
    private var heardAudio = false
    private var firstAudioWatchdog: Timer?
    /// The current dictation records for the keyboard's own model (no Free Flow session).
    private var local = false
    /// PCM16 of a local dictation, kept in memory for KBParakeet (capped at the keyboard model's 90 s).
    private var localPCM = Data()
    private var modelWarmScheduled = false
    private var levelMeter = FFLevelMeter()
    /// When the person tapped stop (for the stop -> text log line).
    private var stoppedAt: Date?
    private var pendingStop = false
    private var generation = 0
    private var work: Task<Void, Never>?
    private var levelTimer: Timer?
    private var resetTimer: Timer?
    #if DEBUG
    private var testFeed: KBTestAudioFeed?
    #endif

    // MARK: Public

    /// Where the web mic's hidden web view lives (call once, from viewDidLoad). Nothing is created here: the
    /// web view (and its WebContent process) is only made when the keyboard mic can actually be used, see
    /// `warmMicIfUseful` and `startKeyboardMic`.
    func setMicHost(_ view: UIView) {
        micHost = view
        mic.onAudio = { [weak self] pcm, rms in self?.micAudio(pcm, rms: rms) }
        mic.onInterrupted = { [weak self] reason in self?.micInterrupted(reason) }
        KBParakeet.shared.onChange = { [weak self] in self?.onAvailabilityChanged?() }
    }

    /// Full Access as the controller sees it. Without it the App Group is read-only (no audio stream) and
    /// dictation can't work, so the web mic is never created.
    var hasFullAccess = false

    /// Loads the capture page ahead of the first tap when the keyboard mic will be used: Full Access and a
    /// live Free Flow session. Idempotent.
    func warmMicIfUseful() {
        guard hasFullAccess, !FFSessionIPC.keyboardMicFailing, let micHost else { return }
        if !FFSessionIPC.isSessionAlive { scheduleModelWarmUp() }
        guard FFSessionIPC.isSessionAlive || KBParakeet.shared.canTakeDictation, Self.hasMemoryForMic else { return }
        // The session records with its own mic: the keyboard needs no capture page (saves its memory).
        if FFSessionIPC.isSessionAlive, FFSessionIPC.appMicOn { return }
        mic.attach(to: micHost)
    }

    /// The keyboard's own model loads after the keyboard's first frame (Hex: after launch work, off the main
    /// thread), only when no Free Flow session would transcribe instead. Debounced.
    private func scheduleModelWarmUp() {
        guard !modelWarmScheduled else { return }
        modelWarmScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.modelWarmScheduled = false
                guard self.hasFullAccess, !FFSessionIPC.isSessionAlive else { return }
                KBParakeet.shared.warmUp()
                if KBParakeet.shared.canTakeDictation, Self.hasMemoryForMic, let micHost = self.micHost {
                    self.mic.attach(to: micHost)
                }
            }
        }
    }

    /// The keyboard could dictate right now without Free Flow running (its own model is ready or loading).
    var canDictateWithoutApp: Bool { hasFullAccess && KBParakeet.shared.canTakeDictation && canUseKeyboardMic }

    /// Hex's guard: below this much free memory the keyboard doesn't start its capture (iOS would end it).
    static let micMemoryFloor = 24 * FFKeyboardModelBudget.megabyte
    static var hasMemoryForMic: Bool {
        let available = FFKeyboardModelBudget.memory().available
        return available == 0 || available >= micMemoryFloor
    }

    var canStart: Bool {
        switch phase {
        case .idle, .inserted, .notice, .error: return true
        default: return false
        }
    }

    func start() {
        guard canStart else { return }
        // A recent bounce the app is still recording for us: take it over instead of starting a new
        // segment (which would end that one and lose what was said into it).
        if let pending = FFSessionIPC.pendingStart, FFSessionIPC.currentRequestID == pending.requestID,
            FFSessionIPC.state == .recording, FFSessionIPC.isSessionAlive,
            Date().timeIntervalSince(pending.issuedAt) <= FFSessionIPC.pendingRecordingAdoptMaxAge
        {
            resume()
            return
        }
        generation += 1
        let gen = generation
        resetTimer?.invalidate()
        pendingStop = false
        local = false
        guard FFSessionIPC.isSessionAlive else {
            if canUseKeyboardMic, KBParakeet.shared.canTakeDictation {
                startLocal(gen: gen)
            } else {
                bounce()
            }
            return
        }
        // Primary path: the keyboard's own mic, on only while dictating. The app mic is used only when it is
        // already on (a bounce dictation in progress) or the keyboard's mic can't record (one-shot fallback).
        if FFSessionIPC.appMicOn || !canUseKeyboardMic {
            startAppMic(gen: gen)
        } else {
            startKeyboardMic(gen: gen)
        }
    }

    func stop() {
        switch phase {
        case .starting:
            pendingStop = true
        case .listening:
            stopListening()
        default:
            break
        }
    }

    func cancel() {
        generation += 1
        work?.cancel()
        work = nil
        stopLevelTimer()
        closeKeyboardMic(discard: true)
        if let id = requestID {
            if (phase == .listening || phase == .starting) && !local { FFSessionIPC.send(.cancel, requestID: id) }
            FFSessionIPC.clearPendingStart(requestID: id)
        }
        requestID = nil
        pendingStop = false
        local = false
        localPCM = Data()
        onLevel?(0)
        phase = .idle
    }

    /// The X during processing: stop waiting. The app still finishes the transcription and saves it to
    /// history (it records every dictation itself), so nothing is lost.
    func cancelProcessing() {
        guard phase.isProcessing else { return }
        generation += 1
        // A local dictation keeps transcribing in the keyboard and saves itself to history.
        if !local { work?.cancel() }
        work = nil
        local = false
        if let id = requestID { FFSessionIPC.clearPendingStart(requestID: id) }
        requestID = nil
        pendingStop = false
        notice("Saved to history")
    }

    /// The keyboard is going away. A bounce in progress keeps going in the app (it is picked up by
    /// `resume()` when the keyboard comes back); a keyboard-mic dictation stops (mic off) and the app saves
    /// what was said to history; a result being waited for is dropped here (the app still saves it).
    func keyboardWillDisappear() {
        switch phase {
        case .opening:
            generation += 1
            work?.cancel()
            work = nil
            requestID = nil
            phase = .idle
        case .starting, .listening:
            if let id = requestID, id == FFSessionIPC.pendingStart?.requestID {
                // A bounced segment: leave it running in the app; resume() adopts it again.
                generation += 1
                work?.cancel()
                work = nil
                stopLevelTimer()
                requestID = nil
                onLevel?(0)
                phase = .idle
            } else if phase == .listening, local {
                // No app to finish it: the keyboard transcribes what it has into history while it still runs.
                generation += 1
                work?.cancel()
                work = nil
                stopLevelTimer()
                mic.cancel(id: requestID)
                stopTestFeed()
                writer?.finish()
                writer = nil
                micRunning = false
                let id = requestID
                let pcm = localPCM
                localPCM = Data()
                local = false
                requestID = nil
                onLevel?(0)
                phase = .idle
                Task { await Self.transcribeIntoHistory(pcm, requestID: id) }
            } else if phase == .listening, let id = requestID {
                // Something was said: the app finishes it into history (nothing is lost on an app switch).
                generation += 1
                work?.cancel()
                work = nil
                stopLevelTimer()
                if source == .keyboard {
                    // The mic must not outlive the keyboard.
                    mic.cancel(id: requestID)
                    stopTestFeed()
                    let bytes = writer?.finish() ?? 0
                    writer = nil
                    micRunning = false
                    FFSessionIPC.send(.stop, requestID: id, audioBytes: bytes)
                } else {
                    // App mic (fallback, or an adopted bounce segment): the app stops its own mic.
                    FFSessionIPC.send(.stop, requestID: id)
                }
                requestID = nil
                onLevel?(0)
                phase = .idle
            } else {
                // Still starting: nothing recorded yet.
                cancel()
            }
        case .loadingModel, .transcribing:
            // Stop waiting so a late result can't be inserted into whatever field the proxy points at now.
            // The app still finishes the transcription and saves it to history (a local dictation keeps
            // transcribing in the keyboard and saves it itself, so its task is not cancelled).
            generation += 1
            if !local { work?.cancel() }
            work = nil
            local = false
            if let id = requestID { FFSessionIPC.clearPendingStart(requestID: id) }
            requestID = nil
            pendingStop = false
            phase = .idle
        default:
            break
        }
    }

    /// Call when the keyboard appears: adopts a bounced segment the app started for this keyboard, or
    /// reports how it ended.
    func resume() {
        guard canStart || phase == .opening, let pending = FFSessionIPC.pendingStart else { return }
        if phase == .opening {
            // The app picked up the bounce before the "couldn't open" timer gave up; stop that timer.
            work?.cancel()
            work = nil
        }
        let id = pending.requestID
        let age = Date().timeIntervalSince(pending.issuedAt)
        local = false
        guard age <= FFSessionIPC.pendingAdoptMaxAge else {
            FFSessionIPC.clearPendingStart(requestID: id)
            return
        }
        let insertsHere = pending.isHandoff ? age <= Self.handoffInsertMaxAge : age <= FFSessionIPC.pendingRecordingAdoptMaxAge
        if let result = FFSessionIPC.readResult(requestID: id) {
            // The segment already ended (cap reached, session ended, or the app refused it), or the app
            // finished transcribing a hand-off.
            FFSessionIPC.clearResult(requestID: id)
            FFSessionIPC.clearPendingStart(requestID: id)
            if let error = result.error, !error.isEmpty {
                fail(Self.failure(error, code: result.code))
            } else if !result.text.isEmpty {
                if pending.isHandoff, insertsHere {
                    generation += 1
                    requestID = nil
                    deliver(result.text, deferred: true)
                } else {
                    notice("That dictation was saved to history")
                }
            } else if phase == .opening {
                phase = .idle
            }
            return
        }
        let current = FFSessionIPC.currentRequestID == id ? FFSessionIPC.state : nil
        if pending.isHandoff {
            // The keyboard recorded it already; the app transcribes the stream file. Wait for the text.
            guard insertsHere else {
                FFSessionIPC.clearPendingStart(requestID: id)
                if phase == .opening { phase = .idle }
                notice("Your earlier dictation was saved to history")
                return
            }
            generation += 1
            let gen = generation
            resetTimer?.invalidate()
            requestID = id
            source = .app
            awaitResult(id, gen: gen)
            return
        }
        if age > FFSessionIPC.pendingRecordingAdoptMaxAge {
            // Too old to paste here (likely started from another app): let the app finish it into history.
            FFSessionIPC.clearPendingStart(requestID: id)
            generation += 1
            requestID = nil
            if current == .recording {
                log.info("bounced segment too old to adopt; stopping it into history")
                FFSessionIPC.send(.stop, requestID: id)
                notice("Your earlier dictation was saved to history")
            } else if current == .loadingModel || current == .transcribing {
                notice("Your earlier dictation was saved to history")
            } else if phase == .opening {
                phase = .idle
            }
            return
        }
        generation += 1
        let gen = generation
        resetTimer?.invalidate()
        pendingStop = false
        requestID = id
        source = .app
        switch current {
        case .recording:
            log.info("adopting bounced segment")
            beginListening()
        case .loadingModel, .transcribing:
            awaitResult(id, gen: gen)
        default:
            // The app may still be starting the session; give it a moment.
            phase = .starting
            work = Task { [weak self] in
                let ack = await FFSessionIPC.awaitStartAck(requestID: id, timeout: 4)
                guard let self, gen == self.generation else { return }
                switch ack {
                case .recording:
                    self.beginListening()
                case .rejected(let message, let code):
                    FFSessionIPC.clearResult(requestID: id)
                    FFSessionIPC.clearPendingStart(requestID: id)
                    self.requestID = nil
                    self.fail(Self.failure(message, code: code))
                case .timedOut:
                    FFSessionIPC.clearPendingStart(requestID: id)
                    self.requestID = nil
                    self.fail(KBFailure("Couldn't start. Tap the mic to try again."))
                }
            }
        }
    }

    /// Clears a finished state (inserted/notice/error) back to idle.
    func acknowledge() {
        switch phase {
        case .inserted, .notice, .error: phase = .idle
        default: break
        }
    }

    // MARK: Keyboard mic (normal path)

    private var canUseKeyboardMic: Bool {
        #if DEBUG
        if KBTestAudioFeed.isConfigured { return true }
        #endif
        return hasFullAccess && micHost != nil && !FFSessionIPC.keyboardMicFailing && Self.hasMemoryForMic
    }

    private func startKeyboardMic(gen: Int) {
        let id = FFSessionIPC.newRequestID()
        guard let w = FFAudioStreamWriter(requestID: id) else {
            log.error("couldn't create the audio stream; using the app's mic")
            startAppMic(gen: gen)
            return
        }
        if let micHost { mic.attach(to: micHost) }  // first press: create the capture page now
        phase = .starting
        requestID = id
        source = .keyboard
        writer = w
        micRunning = false
        appAcked = false
        levelMeter.reset()
        zeroAudioSeconds = 0
        heardAudio = false
        keyboardInputName = FFSessionIPC.keyboardMicName
        // Mic and app start together; audio that arrives before the ack is already in the stream file.
        FFSessionIPC.send(.start, requestID: id, source: .keyboard)
        #if DEBUG
        if let feed = KBTestAudioFeed.make() {
            log.info("DEBUG: feeding test audio into the keyboard stream instead of the web mic")
            testFeed = feed
            feed.onChunk = { [weak self] pcm, rms in self?.micAudio(pcm, rms: rms) }
            feed.start()
            micStarted(.started(label: "Test audio"), id: id, gen: gen)
        } else {
            startMicAfterChime(id: id, gen: gen)
        }
        #else
        startMicAfterChime(id: id, gen: gen)
        #endif
        work = Task { [weak self] in
            guard let ack = await self?.awaitAppAck(id, source: .keyboard) else { return }
            guard let self, gen == self.generation, self.requestID == id else { return }
            switch ack {
            case .recording:
                self.appAcked = true
                if self.micRunning { self.beginListening() }
            case .rejected(let message, let code):
                FFSessionIPC.clearResult(requestID: id)
                self.closeKeyboardMic(discard: true)
                self.requestID = nil
                self.fail(Self.failure(message, code: code))
            case .timedOut:
                // The heartbeat said alive but the app didn't answer (e.g. suspended): bounce instead.
                self.log.info("no start ack from app; bouncing")
                FFSessionIPC.send(.cancel, requestID: id)
                FFSessionIPC.clearResult(requestID: id)
                self.closeKeyboardMic(discard: true)
                self.requestID = nil
                self.bounce()
            }
        }
    }

    private func micStarted(_ result: KBWebMic.StartResult, id: String, gen: Int) {
        guard gen == generation, requestID == id, phase == .starting else { return }
        switch result {
        case .started(let label):
            keyboardInputName = label
            Self.unavailableStreak = 0
            FFSessionIPC.setKeyboardMicName(label)
            FFSessionIPC.setKeyboardMicFailed(nil)
            // Listening starts with the first real audio (micAudio), not with the page's word for it.
            awaitingFirstAudio = true
            firstAudioWatchdog?.invalidate()
            firstAudioWatchdog = Timer.scheduledTimer(withTimeInterval: Self.firstAudioTimeout, repeats: false) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.awaitingFirstAudio else { return }
                    self.awaitingFirstAudio = false
                    self.micStarted(.failed(reason: "no audio after start", kind: .transient), id: id, gen: gen)
                }
            }
        case .failed(let reason, let kind):
            let wasLocal = local
            work?.cancel()
            work = nil
            if !wasLocal { FFSessionIPC.send(.cancel, requestID: id) }
            closeKeyboardMic(discard: true)
            requestID = nil
            local = false
            localPCM = Data()
            switch kind {
            case .permissionDenied:
                // A real failure: say so (no silent fallback). Later taps use the app's mic for a while.
                log.error("keyboard mic: microphone permission is off (\(reason, privacy: .public))")
                Self.unavailableStreak = 0
                FFSessionIPC.setKeyboardMicFailed(Date())
                fail(KBFailure("Microphone is off for Free Flow", kind: .micDenied))
                return
            case .unavailable:
                Self.unavailableStreak += 1
                if Self.unavailableStreak >= 2 {
                    // Twice in a row: the web mic can't work here. Use the app's mic for a while.
                    log.error("keyboard mic unavailable twice (\(reason, privacy: .public)); app mic for 30 min")
                    FFSessionIPC.setKeyboardMicFailed(Date())
                } else {
                    log.error("keyboard mic unavailable (\(reason, privacy: .public)); app mic for this dictation")
                }
            case .transient:
                // Slow start, page not ready, WebContent crash: only this dictation uses the app's mic.
                log.error("keyboard mic didn't start (\(reason, privacy: .public)); app mic for this dictation")
            }
            if wasLocal {
                // No session whose mic could take over: say so plainly (no app switch, no error cue).
                keyboardMicFailed(reason)
            } else {
                startAppMic(gen: gen)
            }
        }
    }

    /// The page said it started but no audio came: treated like a slow start (Hex waits for real PCM too).
    static let firstAudioTimeout: TimeInterval = 3
    /// Exact-zero audio for this long = a muted capture, not a quiet room.
    static let digitalSilenceLimit: TimeInterval = 1.2
    private var zeroAudioSeconds: Double = 0

    /// The web mic records nothing but zeros: drop it for this dictation and record with the app's mic (the
    /// session's, or one bounce), marking the web mic as failing so the next dictations skip it too.
    private func webMicDeliversSilence() {
        guard let id = requestID else { return }
        let wasLocal = local
        log.error("keyboard mic delivers digital silence (muted capture)\(wasLocal ? "" : "; switching to the app's mic", privacy: .public)")
        FFTimingLog.append("\(ISO8601DateFormatter().string(from: Date())) keyboard: web mic delivered only zeros\(wasLocal ? "" : "; app mic instead")")
        // With a session its mic takes over for a while; without one the next tap simply tries again.
        if !wasLocal { FFSessionIPC.setKeyboardMicFailed(Date()) }
        let gen = generation
        work?.cancel()
        work = nil
        stopLevelTimer()
        if !wasLocal { FFSessionIPC.send(.cancel, requestID: id) }
        closeKeyboardMic(discard: true)
        requestID = nil
        local = false
        localPCM = Data()
        onLevel?(0)
        if wasLocal {
            keyboardMicFailed("only digital silence")
        } else if !FFSessionIPC.isSessionAlive {
            bounce()
        } else {
            startAppMic(gen: gen)
        }
    }

    /// The keyboard's own mic failed with no Free Flow session to fall back on: say so plainly, without the
    /// error cue and without switching apps. The next tap tries the keyboard mic again.
    private func keyboardMicFailed(_ detail: String) {
        log.error("keyboard mic failed (\(detail, privacy: .public)); no session to fall back on")
        fail(KBFailure("The keyboard mic isn't picking up sound. Tap the mic to try again.", kind: .noRetry), cue: false)
    }

    private func micAudio(_ pcm: Data, rms: Float) {
        guard source == .keyboard, let writer else { return }
        writer.append(pcm)
        // A capture WebKit muted (another process holds the mic, or the page isn't considered visible) delivers
        // exact zeros. Real mics never do for more than a moment: after `digitalSilenceLimit` of them the web
        // mic counts as broken for this dictation and the session's (or a bounced) app mic records instead.
        if rms > 0 { zeroAudioSeconds = 0 } else { zeroAudioSeconds += Double(pcm.count / 2) / Double(FFAudioStream.sampleRate) }
        if zeroAudioSeconds >= Self.digitalSilenceLimit, phase == .starting || phase == .listening {
            zeroAudioSeconds = 0
            webMicDeliversSilence()
            return
        }
        if local, localPCM.count < Self.localMaxBytes { localPCM.append(pcm) }
        if rms > 0 { heardAudio = true }
        // Listening starts with the first real (non-zero) audio: zeros come from a capture that isn't live yet
        // (or was muted), and the words spoken from here on are recorded.
        if awaitingFirstAudio, rms > 0 {
            awaitingFirstAudio = false
            firstAudioWatchdog?.invalidate()
            firstAudioWatchdog = nil
            micRunning = true
            if phase == .starting, appAcked || local { beginListening() }
        }
        // ~50 ms RMS windows from the keyboard's own PCM, dBFS -> height, fast attack / slow release
        // (FFLevelMeter, the same curve as the app's mic). Local and instant: no trip through the app.
        if let level = levelMeter.add(rms: rms, samples: pcm.count / 2, sampleRate: FFAudioStream.sampleRate),
            phase == .listening
        {
            onLevel?(level)
        }
    }

    /// The capture ended by itself mid-dictation (route change, call, page crash): keep what was said.
    private func micInterrupted(_ reason: String) {
        guard source == .keyboard else { return }
        log.info("keyboard mic ended while recording: \(reason, privacy: .public)")
        if phase == .listening { stopListening() }
    }

    /// Stops the web mic (or test feed) and closes the stream; `discard` deletes it (cancel).
    private func closeKeyboardMic(discard: Bool) {
        mic.cancel(id: requestID)
        stopTestFeed()
        if discard { writer?.discard() } else { writer?.finish() }
        writer = nil
        micRunning = false
        appAcked = false
        awaitingFirstAudio = false
        firstAudioWatchdog?.invalidate()
        firstAudioWatchdog = nil
    }

    private func stopTestFeed() {
        #if DEBUG
        testFeed?.stop()
        testFeed = nil
        #endif
    }

    // MARK: Keyboard's own model (no session)

    /// PCM16 bytes kept for a local dictation: the keyboard model's 90 s plus a second.
    static let localMaxBytes = Int(FFKeyboardModelBudget.longestAudio + 1) * FFAudioStream.sampleRate * 2
    /// How long a stop waits for the keyboard's model to finish loading (a first load compiles it for the
    /// Neural Engine: Hex measured 12-17 s) before the app takes the recording.
    static let localLoadWait: TimeInterval = 25
    /// A hand-off result still goes into the field the keyboard is back in up to this long after the tap.
    static let handoffInsertMaxAge: TimeInterval = 180

    /// No Free Flow session, but the keyboard's model is ready (or loading): record with the web mic into
    /// memory and the request's stream file (kept for a hand-off), no trip through the app.
    private func startLocal(gen: Int) {
        let id = FFSessionIPC.newRequestID()
        guard let w = FFAudioStreamWriter(requestID: id) else {
            bounce()
            return
        }
        if let micHost { mic.attach(to: micHost) }
        phase = .starting
        requestID = id
        source = .keyboard
        local = true
        localPCM = Data()
        writer = w
        micRunning = false
        appAcked = true
        levelMeter.reset()
        zeroAudioSeconds = 0
        heardAudio = false
        keyboardInputName = FFSessionIPC.keyboardMicName
        log.info("no Free Flow session: recording for the keyboard's own model (\(KBParakeet.shared.isReady ? "ready" : "loading", privacy: .public))")
        #if DEBUG
        if let feed = KBTestAudioFeed.make() {
            testFeed = feed
            feed.onChunk = { [weak self] pcm, rms in self?.micAudio(pcm, rms: rms) }
            feed.start()
            micStarted(.started(label: "Test audio"), id: id, gen: gen)
            return
        }
        #endif
        startMicAfterChime(id: id, gen: gen)
    }

    /// The start cue first, then the mic: a cue that overlaps WebKit's call-like capture session is cut or
    /// routed to the earpiece, and the capture's start can interrupt it (FFSound.ownsChimeSession). The cue is
    /// 0.18 s; the person speaks after it, so the mic still has the first word. Sounds off: the mic opens at once.
    private func startMicAfterChime(id: String, gen: Int) {
        FFSound.shared.play(.start) { [weak self] in
            guard let self, gen == self.generation, self.requestID == id, self.phase == .starting else { return }
            self.mic.start(id: id) { [weak self] result in self?.micStarted(result, id: id, gen: gen) }
        }
    }

    /// Plays a cue once no capture holds the audio route (WebKit releases its session shortly after the tracks
    /// stop), so it comes out of the loudspeaker or headphones, not the earpiece.
    private func playCueAfterCapture(_ cue: FFSound.Cue) {
        let sinceStop = mic.lastStoppedAt.map { Date().timeIntervalSince($0) } ?? 10
        let wait = mic.isActive ? Self.cueAfterCaptureDelay + 0.2 : max(0, Self.cueAfterCaptureDelay - sinceStop)
        guard wait > 0 else {
            FFSound.shared.play(cue)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { FFSound.shared.play(cue) }
    }

    /// How long after the capture stops a cue waits (WebKit deactivates its audio session asynchronously).
    static let cueAfterCaptureDelay: TimeInterval = 0.25

    /// After the mic stopped: transcribe in the keyboard, or hand the recording to the app.
    private func transcribeLocally(_ id: String, gen: Int) {
        let pcm = localPCM
        let heard = heardAudio
        localPCM = Data()
        let stoppedAt = self.stoppedAt ?? Date()
        work = Task { [weak self] in
            guard let self else { return }
            guard heard || pcm.count / 2 < FFAudioStream.sampleRate / 4 else {
                // Nothing but digital silence (the capture was muted or cut off): there is nothing to hand to
                // the app either, so say so instead of opening it.
                FFAudioStream.remove(requestID: id)
                guard gen == self.generation else { return }
                self.finishLocal()
                self.keyboardMicFailed("no non-zero audio in \(pcm.count / 2) samples")
                return
            }
            let parakeet = KBParakeet.shared
            var waitMs = 0
            if !parakeet.isReady, parakeet.isLoading {
                if gen == self.generation { self.phase = .loadingModel }
                let waitStart = Date()
                _ = await parakeet.waitUntilReady(timeout: Self.localLoadWait)
                waitMs = FFTiming.ms(waitStart)
                if gen == self.generation { self.phase = .transcribing }
            }
            let samples = FFAudioStream.floats(fromPCM16: pcm)
            let duration = Double(samples.count) / Double(FFAudioStream.sampleRate)
            guard duration >= 0.25 else {
                FFAudioStream.remove(requestID: id)
                guard gen == self.generation else { return }
                self.finishLocal()
                self.fail(KBFailure("Didn't catch that. Try again.", kind: .noRetry))
                return
            }
            let longerThanPCM = pcm.count >= Self.localMaxBytes
            let transcript = longerThanPCM ? nil : await parakeet.transcribe(samples)
            guard let transcript else {
                // The app transcribes the stream file (it has every sample, even past 90 s).
                guard gen == self.generation else {
                    FFSessionIPC.writePendingStart(id, handoff: true)  // picked up at the app's next session
                    return
                }
                self.finishLocal()
                self.handoff(id)
                return
            }
            FFAudioStream.remove(requestID: id)
            let final = FFDeterministicCleanup.run(transcript.text)
            Self.saveLocal(
                raw: transcript.text, final: final, duration: duration, transcript: transcript, waitMs: waitMs,
                totalMs: FFTiming.ms(stoppedAt))
            guard gen == self.generation else { return }
            self.finishLocal()
            guard !final.isEmpty else {
                self.fail(KBFailure("Didn't catch that. Try again.", kind: .noRetry))
                return
            }
            self.deliver(final)
        }
    }

    private func finishLocal() {
        local = false
        requestID = nil
        writer = nil
    }

    /// The keyboard went away mid-dictation with no app to finish it: transcribe what was said into history
    /// while the process still runs; otherwise leave it for the app's next session (pending hand-off).
    private static func transcribeIntoHistory(_ pcm: Data, requestID: String?) async {
        let samples = FFAudioStream.floats(fromPCM16: pcm)
        let duration = Double(samples.count) / Double(FFAudioStream.sampleRate)
        guard duration >= 0.25 else {
            if let requestID { FFAudioStream.remove(requestID: requestID) }
            return
        }
        let started = Date()
        if KBParakeet.shared.isLoading { _ = await KBParakeet.shared.waitUntilReady(timeout: 10) }
        guard pcm.count < localMaxBytes, let transcript = await KBParakeet.shared.transcribe(samples) else {
            if let requestID { FFSessionIPC.writePendingStart(requestID, handoff: true) }
            return
        }
        if let requestID { FFAudioStream.remove(requestID: requestID) }
        let final = FFDeterministicCleanup.run(transcript.text)
        saveLocal(raw: transcript.text, final: final, duration: duration, transcript: transcript, waitMs: 0, totalMs: FFTiming.ms(started))
    }

    /// History (and with it stats), the timing log and Settings' last-engine line, as the app does for its own.
    private static func saveLocal(
        raw: String, final: String, duration: Double, transcript: KBParakeet.Transcript, waitMs: Int, totalMs: Int
    ) {
        let timing = FFTiming(
            audioSeconds: duration, model: transcript.model, computeUnits: "keyboard-ane", modelWaitMs: waitMs,
            finalPassMs: Int(transcript.seconds * 1000), finalWholeSegment: true, cleanup: .deterministic,
            totalMs: totalMs, words: FFWordCounter.count(in: final))
        FFTimingLog.append(timing.logLine + " where=keyboard")
        FFKeyboardModelSettings.lastEngine = String(format: "keyboard %@ %.2f s", transcript.model, transcript.seconds)
        guard !final.isEmpty else { return }
        let record = FFDictation(
            rawText: raw, finalText: final, duration: duration, engine: .parakeet, model: transcript.model, timing: timing)
        DispatchQueue.global(qos: .utility).async { FFHistoryStore.shared.append(record) }
    }

    /// The keyboard recorded it but can't transcribe it: one trip through the app, which transcribes the
    /// stream file and writes the result; `resume()` inserts it once the keyboard is back (Hex's hand-off).
    private func handoff(_ id: String) {
        guard let openURL else {
            FFSessionIPC.writePendingStart(id, handoff: true)
            fail(KBFailure("Open Free Flow to finish this dictation."))
            return
        }
        requestID = id
        source = .app
        FFSessionIPC.writePendingStart(id, handoff: true)
        phase = .opening
        log.info("handing the recording to Free Flow")
        openURL(FFConstants.sessionTranscribeURL(requestID: id))
        let gen = generation
        work = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, gen == self.generation, self.phase == .opening else { return }
            if FFSessionIPC.isSessionAlive {
                self.resume()
                if self.phase != .opening { return }
            }
            // The pending hand-off stays: the app transcribes it into history when it next starts.
            self.requestID = nil
            self.fail(KBFailure("Couldn't open Free Flow. Open it to finish this dictation."))
        }
    }

    // MARK: App mic (fallback / bounce)

    private func startAppMic(gen: Int) {
        phase = .starting
        source = .app
        let id = FFSessionIPC.newRequestID()
        requestID = id
        FFSessionIPC.send(.start, requestID: id, source: .app)
        work = Task { [weak self] in
            guard let ack = await self?.awaitAppAck(id, source: .app) else { return }
            guard let self, gen == self.generation else { return }
            switch ack {
            case .recording:
                self.beginListening()
            case .rejected(let message, let code):
                FFSessionIPC.clearResult(requestID: id)
                self.requestID = nil
                if code == .needsApp {
                    // The app can't open its mic from the background: one bounce, then it keeps it.
                    self.log.info("app mic needs the foreground; bouncing")
                    self.bounce()
                } else {
                    self.fail(Self.failure(message, code: code))
                }
            case .timedOut:
                self.log.info("no start ack from app; bouncing")
                FFSessionIPC.send(.cancel, requestID: id)
                FFSessionIPC.clearResult(requestID: id)
                self.requestID = nil
                self.bounce()
            }
        }
    }

    /// Waits for the app to acknowledge a start. Darwin pings carry no data and can be merged, and the app
    /// may be busy for a moment (a model load starting), so with a fresh heartbeat the start is sent again
    /// at ~0.5 s and ~1.0 s and the wait lasts up to ~3 s before giving up (the caller bounces). A stale
    /// heartbeat gives up at once.
    private func awaitAppAck(_ id: String, source: FFAudioSource) async -> FFSessionIPC.StartAck {
        let started = Date()
        let waits: [TimeInterval] = [0.5, 0.5, 2.0]
        for (i, wait) in waits.enumerated() {
            if i > 0 {
                guard !Task.isCancelled, FFSessionIPC.isSessionAlive else { break }
                log.info("no start ack after \(Int(Date().timeIntervalSince(started) * 1000)) ms; sending start again")
                // A repeat of the same request: the app re-acks it if it already began.
                FFSessionIPC.send(.start, requestID: id, source: source)
            }
            let ack = await FFSessionIPC.awaitStartAck(requestID: id, timeout: wait)
            if ack != .timedOut { return ack }
        }
        if FFSessionIPC.isSessionAlive {
            let age = FFSessionIPC.heartbeatAge.map { String(format: "%.1f", $0) } ?? "-"
            log.error("ack timeout with fresh heartbeat (age \(age, privacy: .public) s); bouncing")
            FFTimingLog.append("\(ISO8601DateFormatter().string(from: Date())) keyboard: ack timeout with fresh heartbeat (age \(age) s, \(source.rawValue) mic)")
        }
        return .timedOut
    }

    // MARK: Bounce

    private func bounce() {
        guard let openURL else {
            fail(KBFailure("Open Free Flow to start a session."))
            return
        }
        let id = FFSessionIPC.newRequestID()
        requestID = id
        source = .app
        FFSessionIPC.writePendingStart(id)
        phase = .opening
        log.info("Free Flow isn't running; bouncing to the app")
        openURL(FFConstants.sessionStartURL(requestID: id))
        // If the host doesn't switch apps (e.g. the open failed), don't stay stuck.
        let gen = generation
        work = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, gen == self.generation, self.phase == .opening else { return }
            // viewWillDisappear may be late or never come on an app switch; the app may already be
            // recording this request. Take it over instead of failing.
            if FFSessionIPC.currentRequestID == id || FFSessionIPC.isSessionAlive {
                self.resume()
                if self.phase != .opening { return }
            }
            self.requestID = nil
            FFSessionIPC.clearPendingStart(requestID: id)
            self.fail(KBFailure("Couldn't open Free Flow. Open it and start a session."))
        }
    }

    // MARK: Listening

    private func beginListening() {
        phase = .listening
        // A bounced segment is ours now; nothing left to pick up.
        if let id = requestID { FFSessionIPC.clearPendingStart(requestID: id) }
        stopLevelTimer()
        var deadSince: Date?
        let readsAppLevel = source == .app
        // Only the app's mic needs the app alive while listening. A keyboard-mic dictation records into the stream
        // file whatever the app is doing (the keyboard's own capture interrupts the app's keep-alive audio for a
        // moment as it starts, so its heartbeat can lag); the app reads it when told to stop.
        let needsSession = !local && source == .app
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .listening else { return }
                // Keyboard mic: the level comes with each audio chunk (micAudio), also at 30 Hz.
                if readsAppLevel { self.onLevel?(FFSessionIPC.audioLevel) }
                if !needsSession || FFSessionIPC.isSessionAlive {
                    deadSince = nil
                } else if let d = deadSince {
                    if Date().timeIntervalSince(d) > 1.5 { self.sessionLost() }
                } else {
                    deadSince = Date()
                }
            }
        }
        if pendingStop {
            pendingStop = false
            stopListening()
        }
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    private func sessionLost() {
        stopLevelTimer()
        closeKeyboardMic(discard: true)
        requestID = nil
        onLevel?(0)
        fail(KBFailure("Free Flow stopped. Tap the mic to dictate again."))
    }

    private func stopListening() {
        guard let id = requestID else { return }
        stopLevelTimer()
        onLevel?(0)
        phase = .transcribing
        stoppedAt = Date()
        let gen = generation
        guard source == .keyboard else {
            // The app plays the stop cue.
            FFSessionIPC.send(.stop, requestID: id)
            awaitResult(id, gen: gen)
            return
        }
        stopTestFeed()
        let isLocal = local
        // Mic off now (indicator off); the page flushes its last samples first.
        mic.stop { [weak self] in
            guard let self, gen == self.generation, self.requestID == id else { return }
            let bytes = self.writer?.finish() ?? 0
            self.writer = nil
            self.micRunning = false
            // The keyboard mic's stop cue: only now that the capture is off (the app plays none for it).
            self.playCueAfterCapture(.stop)
            if isLocal {
                self.transcribeLocally(id, gen: gen)
                return
            }
            FFSessionIPC.send(.stop, requestID: id, audioBytes: bytes)
            self.awaitResult(id, gen: gen)
        }
    }

    private func awaitResult(_ id: String, gen: Int) {
        if !phase.isProcessing { phase = .transcribing }
        work = Task { [weak self] in
            let result = await FFSessionIPC.awaitResult(requestID: id) { state in
                guard let self, gen == self.generation else { return }
                switch state {
                case .loadingModel: self.phase = .loadingModel
                case .transcribing: self.phase = .transcribing
                default: break
                }
            }
            guard let self, gen == self.generation else { return }
            self.requestID = nil
            FFSessionIPC.clearPendingStart(requestID: id)
            guard let result else {
                self.fail(
                    KBFailure(
                        FFSessionIPC.isSessionAlive
                            ? "Free Flow took too long. Your dictation is in its history."
                            : "Free Flow stopped. Your dictation is in its history."))
                return
            }
            FFSessionIPC.clearResult(requestID: id)
            if let error = result.error, !error.isEmpty {
                self.fail(Self.failure(error, code: result.code))
                return
            }
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                self.fail(KBFailure("Didn't catch that. Try again.", kind: .noRetry))
                return
            }
            self.deliver(text)
        }
    }

    // MARK: Results

    /// `deferred`: the keyboard was just shown again (a hand-off): iOS often starts a new keyboard on the way
    /// back, and text inserted before its field is connected is lost (Hex, TestFlight build 115), so it goes in
    /// a moment later.
    private func deliver(_ text: String, deferred: Bool = false) {
        if deferred {
            let gen = generation
            phase = .transcribing
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    self.deliver(text)
                }
            }
            return
        }
        insert?(text)
        if let stoppedAt {
            let ms = Int(Date().timeIntervalSince(stoppedAt) * 1000)
            log.info("stop -> text inserted in \(ms) ms (\(self.source.rawValue, privacy: .public) mic)")
            self.stoppedAt = nil
        }
        phase = .inserted(words: FFWordCounter.count(in: text))
        scheduleReset(after: 1.8)
    }

    private func notice(_ message: String) {
        phase = .notice(message)
        scheduleReset(after: 4)
    }

    /// The only place an error cue plays (the app stays silent on errors), so it plays once.
    private func fail(_ failure: KBFailure, cue: Bool = true) {
        if cue { playCueAfterCapture(.error) }
        phase = .error(failure)
        scheduleReset(after: 4)
    }

    private func scheduleReset(after seconds: TimeInterval) {
        resetTimer?.invalidate()
        let gen = generation
        resetTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                self.acknowledge()
            }
        }
    }

    /// Maps an app error to the keyboard's UI by its code (no text matching).
    private static func failure(_ message: String, code: FFSessionErrorCode?) -> KBFailure {
        switch code {
        case .micDenied: return KBFailure("Microphone is off for Free Flow", kind: .micDenied)
        case .micBusy: return KBFailure("Another app is using the mic", kind: .micBusy)
        case .audioMissing: return KBFailure("Free Flow didn't get the audio. Try again.")
        case .needsApp: return KBFailure("Open Free Flow to dictate.")
        case .modelNotReady, .transcriptionFailed, nil:
            return KBFailure(message.count <= 90 ? message : "Something went wrong. Try again.")
        }
    }
}

#if DEBUG
/// DEBUG only: feeds a wav into the keyboard's audio stream instead of the web mic, paced in real time
/// (1/30 s chunks, then silence), so the whole keyboard -> App Group -> app path runs without a mic.
/// Configure with the group key `ff.debug.keyboardTestAudio` (absolute path or a file name in the group
/// container); remove the key to use the real mic.
@MainActor
final class KBTestAudioFeed {
    static let groupKey = "ff.debug.keyboardTestAudio"

    var onChunk: ((Data, Float) -> Void)?
    private let samples: [Float]
    private var offset = 0
    private var timer: Timer?

    private init(samples: [Float]) { self.samples = samples }

    static var isConfigured: Bool { path != nil }

    private static var path: String? {
        guard let value = FFGroup.defaults.string(forKey: groupKey), !value.isEmpty else { return nil }
        let p = value.hasPrefix("/") ? value : FFGroup.fileURL(value).path
        return FileManager.default.isReadableFile(atPath: p) ? p : nil
    }

    static func make() -> KBTestAudioFeed? {
        guard let path, let samples = load(path) else { return nil }
        return KBTestAudioFeed(samples: samples)
    }

    func start() {
        let chunk = FFAudioStream.sampleRate / 30
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let end = min(self.samples.count, self.offset + chunk)
                var piece = self.offset < end ? Array(self.samples[self.offset..<end]) : []
                if piece.count < chunk { piece += [Float](repeating: 0, count: chunk - piece.count) }
                self.offset += chunk
                var sum: Float = 0
                for v in piece { sum += v * v }
                self.onChunk?(FFAudioStream.pcm16(from: piece), (sum / Float(piece.count)).squareRoot())
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private static func load(_ path: String) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
            let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
            let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
            (try? file.read(into: inBuf)) != nil,
            let conv = AVAudioConverter(from: file.processingFormat, to: out),
            let outBuf = AVAudioPCMBuffer(
                pcmFormat: out,
                frameCapacity: AVAudioFrameCount(Double(inBuf.frameLength) * 16_000 / file.processingFormat.sampleRate + 1024))
        else { return nil }
        var fed = false
        var err: NSError?
        _ = conv.convert(to: outBuf, error: &err) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        guard err == nil, let d = outBuf.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: d[0], count: Int(outBuf.frameLength)))
    }
}
#endif
