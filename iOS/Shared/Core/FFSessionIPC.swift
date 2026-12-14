import Foundation
import Synchronization

/*
 FFSessionIPC — the warm-session protocol between the Free Flow app and the keyboard.
 It is the ONLY interface between the two processes. Transport: App Group UserDefaults
 (FFGroup.defaults) for small values + Darwin notifications (FFDarwin) as doorbells + stream files
 (FFAudioStream) for the keyboard's microphone audio.

 Roles
   App ("session host", "Free Flow is ready"): while a session is alive it stays running in the background
   WITHOUT the microphone: an AVAudioSession in .playback + mixWithOthers plays silence, and Parakeet (plus the
   cleanup model) stays loaded. All speech recognition happens here (Parakeet only).
   Keyboard ("client"): records the mic itself while the person talks (hidden WKWebView getUserMedia,
   Keyboard/Mic), streams the PCM to the app through FFAudioStream, sends commands and inserts results.
   The mic indicator is on only while a dictation records.

 Audio sources (FFAudioSource, on the start command)
   .keyboard (default when the keyboard's web mic works): the app transcribes the stream file of the request.
   .app (fallback: the web mic failed to start or failed recently): the app records with its own mic. It
     starts the mic in the background if iOS allows it; otherwise it refuses with code `.needsApp` and the
     keyboard bounces into the app, which records in the foreground (start-and-talk) like the first bounce.
     While the keyboard's web mic keeps failing the app keeps its mic on for the session (`appMicOn`);
     otherwise it turns the mic off right after the segment.

 Liveness
   - App calls `writeHeartbeat()` every 1 s while the session is alive (Keys.heartbeat = now).
   - Keyboard treats the session as alive iff `isSessionAlive` (heartbeat age <= heartbeatFreshness, 2.5 s).
   - On session end the app calls `endSession()` (clears heartbeat, state = idle, posts sessionChanged).
   - App calls `beginSession()` on start (sets startedAt + heartbeat, posts sessionChanged).

 State (app writes, keyboard reads; app posts Note.stateChanged on each change)
   idle -> recording -> [loadingModel ->] transcribing -> idle (result written)   | error (with `lastError`)
   `loadingModel` = the user stopped before Parakeet finished loading; the app is waiting for it (first
   load after install / reboot compiles for the Neural Engine and can take up to a minute). Nothing is
   lost: every sample since the segment started is buffered. `modelLoadStartedAt` says since when.
   `currentRequestID` is the request the state refers to.
   `audioLevel` (0...1) is written by the app at 30 Hz while its OWN mic records, without a notification;
   the keyboard polls it (~30 Hz) for the waveform. With the keyboard mic the keyboard uses its own level.
   `inputName` is the mic the app records from ("iPhone Microphone", "AirPods Pro"), nil when the app's mic
   is off; with the keyboard mic the keyboard shows the name its capture reported (Keys.keyboardMicName).

 Commands (keyboard -> app), session alive
   Keyboard: `let id = FFSessionIPC.newRequestID()`, create `FFAudioStreamWriter(requestID: id)`, start the
   web mic, `FFSessionIPC.send(.start, requestID: id, source: .keyboard)`; at stop finish the writer and send
   `.stop` with `audioBytes`; `.cancel` discards. `FFSessionIPC.sendEnd()` ends the whole session (no app
   switch). `send` writes Keys.sessionCommand (JSON FFSessionCommand) and posts Note.command.
   App: observes Note.command (and polls the slot at 30 Hz as a backstop), calls `readCommand()`; it ignores
   a command whose `id` it has already handled and any command older than `commandMaxAge` (5 s).
   Start ack: app sets state .recording with the same requestID within `startAckTimeout` (1.5 s), or
   writes an error result (with an FFSessionErrorCode, e.g. `.modelNotReady`, `.micBusy`, `.needsApp`).

 Bounce start (keyboard -> app), no session alive (first use, after a reboot, or the app was killed)
   Keyboard: `writePendingStart(id)` then opens `FFConstants.sessionStartURL(requestID: id)`.
   App: on that URL starts the session and, if `pendingStart` matches the id and is younger than
   `pendingStartMaxAge`, immediately begins an app-mic segment for it (the user can talk right away while
   Parakeet loads). When the keyboard reappears it adopts the in-flight segment (state recording for
   `pendingStart.requestID`), then stops it like any other; it clears the pending start once adopted.
   After that segment the app turns its mic off and stays ready; later dictations use the keyboard mic.
   If nobody comes back, the app ends the segment at its safety cap and saves it to history.

 Keyboard's own model, no session ("Speech model in keyboard", after Hex; FFKeyboardModel, Keyboard/Mic/KBParakeet)
   When no session is alive but the keyboard has Parakeet loaded (or loading) from the App Group model folder
   (FFModelStore), it records with its web mic and transcribes in its own process: no app switch. It runs
   the deterministic cleanup (FFDeterministicCleanup) and appends the dictation to FFHistoryStore itself.
   Hand-off: when it can't transcribe (model still compiling, short of memory, > 90 s, error), it calls
   `writePendingStart(id, handoff: true)` and opens `FFConstants.sessionTranscribeURL(requestID: id)`; the app
   starts the session, transcribes the finished stream file of `id` with full cleanup, writes the result and
   saves it to history; the keyboard inserts it once it is back on screen (resume()). A hand-off the app never
   got (couldn't open, keyboard went away) is transcribed into history when the next session starts.

 Results (app -> keyboard)
   App: `writeResult(FFSessionResult(...))` stores JSON at Keys.resultPrefix + requestID, sets state
   idle, posts Note.resultReady. Errors use `result.error != nil` (text empty) plus `result.code`.
   Keyboard: `awaitResult(requestID:onState:)` waits (Note.resultReady wakes it; 15 ms polling as a
   backstop); it waits `resultTimeout` (20 s) after the last sign of progress, keeps waiting while the app
   reports loadingModel (the app itself gives up on the model after `modelLoadTimeout`), and never longer
   than `maxResultWait`. After inserting the text it calls `clearResult(requestID:)`. The app records every
   dictation into FFHistoryStore itself. Error sounds are played by the keyboard only (once).

 Idle
   App ends the session after FFSettings.sessionMinutes (60 or 480) without dictation; 0 = always ready.
*/

public enum FFSessionState: String, Codable, Sendable {
    case idle, recording, loadingModel, transcribing, error
}

/// A keyboard mic tap that bounced into the app to start a session (see "Bounce start").
public struct FFPendingStart: Codable, Sendable, Equatable {
    public var requestID: String
    public var issuedAt: Date
    /// A hand-off (`FFConstants.sessionTranscribeURL`): the keyboard already recorded the dictation into the
    /// request's stream file and the app only transcribes it. nil/false for a start-and-talk bounce.
    public var handoff: Bool?

    public init(requestID: String, issuedAt: Date = Date(), handoff: Bool? = nil) {
        self.requestID = requestID
        self.issuedAt = issuedAt
        self.handoff = handoff
    }

    public var isHandoff: Bool { handoff == true }
}

/// Where a segment's audio comes from.
public enum FFAudioSource: String, Codable, Sendable {
    /// The keyboard's own web mic, streamed through FFAudioStream (default).
    case keyboard
    /// The app's mic (fallback, and the bounce segment).
    case app
}

/// Machine-readable reason of an error result (the keyboard maps it to its UI; no text matching).
public enum FFSessionErrorCode: String, Codable, Sendable {
    /// Microphone permission is off for Free Flow.
    case micDenied
    /// Another app holds the mic, or an interruption (call) is in progress.
    case micBusy
    /// The app can't start its mic from the background; the keyboard should bounce into the app.
    case needsApp
    /// Parakeet isn't downloaded, or didn't load in time.
    case modelNotReady
    /// The keyboard's audio stream never arrived.
    case audioMissing
    /// Parakeet failed on this audio.
    case transcriptionFailed
}

public enum FFSessionCommandKind: String, Codable, Sendable {
    case start, stop, cancel
    /// End the whole Flow session (mic off, Parakeet unloaded), like the app's End button. A segment that is
    /// recording is finished and saved. `requestID` is ignored (send "").
    case end
}

public struct FFSessionCommand: Codable, Sendable, Equatable {
    public var id: UUID
    public var kind: FFSessionCommandKind
    public var requestID: String
    public var issuedAt: Date
    /// `.start` only: where the audio comes from (nil = `.app`, the pre-stream protocol).
    public var source: FFAudioSource?
    /// `.stop` of a keyboard-mic segment: total bytes the keyboard wrote to the stream file.
    public var audioBytes: Int?

    public init(
        id: UUID = UUID(), kind: FFSessionCommandKind, requestID: String, issuedAt: Date = Date(),
        source: FFAudioSource? = nil, audioBytes: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.requestID = requestID
        self.issuedAt = issuedAt
        self.source = source
        self.audioBytes = audioBytes
    }
}

public struct FFSessionResult: Codable, Sendable, Equatable {
    public var requestID: String
    /// Final text to insert (cleaned + dictionary applied). Empty on error or silence.
    public var text: String
    public var rawText: String
    public var engine: FFEngine
    public var duration: TimeInterval
    public var error: String?
    /// Why it failed (set with `error`).
    public var code: FFSessionErrorCode?
    /// Parakeet model that produced the text ("ultra" / "small"), nil when none ran.
    public var model: String?
    public var createdAt: Date

    public init(
        requestID: String, text: String, rawText: String, engine: FFEngine = .parakeet, duration: TimeInterval,
        error: String? = nil, code: FFSessionErrorCode? = nil, model: String? = nil, createdAt: Date = Date()
    ) {
        self.requestID = requestID
        self.text = text
        self.rawText = rawText
        self.engine = engine
        self.duration = duration
        self.error = error
        self.code = code
        self.model = model
        self.createdAt = createdAt
    }
}

public enum FFSessionIPC {
    // MARK: Timeouts

    public static let heartbeatInterval: TimeInterval = 1
    public static let heartbeatFreshness: TimeInterval = 2.5
    public static let startAckTimeout: TimeInterval = 1.5
    /// Keyboard: how long to wait for a result after the last sign of progress.
    public static let resultTimeout: TimeInterval = 20
    /// App: how long a stop waits for Parakeet to finish loading (first-run Neural Engine compile).
    public static let modelLoadTimeout: TimeInterval = 120
    /// Keyboard: absolute cap on waiting for one result.
    public static let maxResultWait: TimeInterval = modelLoadTimeout + 30
    public static let commandMaxAge: TimeInterval = 5
    /// App: a bounce start URL is honoured only this soon after the keyboard wrote the pending start.
    public static let pendingStartMaxAge: TimeInterval = 30
    /// Keyboard: a pending start older than this is stale (the segment has long ended).
    public static let pendingAdoptMaxAge: TimeInterval = 600
    /// Keyboard: a bounced segment still recording is taken over only this soon after the bounce. Older,
    /// it is most likely from another host app (the keyboard can't tell which), so it is stopped and
    /// saved to history instead of being pasted here.
    public static let pendingRecordingAdoptMaxAge: TimeInterval = 60
    /// App: a hand-off the keyboard left behind (its recording is already in the stream file) is still
    /// transcribed into history this long after it was written, so a late app launch loses nothing.
    public static let handoffAdoptMaxAge: TimeInterval = 24 * 60 * 60
    /// At most this many replaced hand-offs are kept for the app to pick up (oldest dropped first).
    public static let maxOrphanHandoffs = 8
    /// Keyboard: after its web mic failed to start, use the app's mic for this long before trying again.
    public static let keyboardMicFallbackWindow: TimeInterval = 30 * 60
    /// App: a keyboard-mic segment whose stream hasn't grown for this long lost its keyboard (it records
    /// continuously, silence included); the segment is finished into history.
    public static let streamStallTimeout: TimeInterval = 4
    /// App: the same before any audio arrived. The keyboard's web mic may wait for the first-use permission
    /// prompt (KBWebMic's first start allows 20 s); a failed start sends `.cancel` long before this.
    public static let streamFirstDataTimeout: TimeInterval = 25

    private static var d: UserDefaults { FFGroup.defaults }
    private typealias K = FFConstants.Keys

    // MARK: Shared reads

    public static var heartbeat: Date? {
        let t = d.double(forKey: K.heartbeat)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    public static var heartbeatAge: TimeInterval? { heartbeat.map { Date().timeIntervalSince($0) } }

    public static var isSessionAlive: Bool {
        guard let age = heartbeatAge else { return false }
        return age >= -1 && age <= heartbeatFreshness
    }

    public static var sessionStartedAt: Date? {
        let t = d.double(forKey: K.sessionStartedAt)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    public static var state: FFSessionState {
        FFSessionState(rawValue: d.string(forKey: K.sessionState) ?? "") ?? .idle
    }

    public static var currentRequestID: String? { d.string(forKey: K.sessionRequestID) }
    public static var lastError: String? { d.string(forKey: K.sessionError) }
    public static var audioLevel: Float { Float(d.double(forKey: K.sessionLevel)) }
    /// Name of the mic the app records from, nil when its mic is off or no session.
    public static var inputName: String? { d.string(forKey: K.sessionInputName) }

    /// True while the app's own mic engine runs (fallback path / bounce segment).
    public static var appMicOn: Bool { d.bool(forKey: K.sessionAppMicOn) }

    /// When the keyboard's web mic last failed to start, nil when never (or cleared after a success).
    public static var keyboardMicFailedAt: Date? {
        let t = d.double(forKey: K.keyboardMicFailedAt)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// The keyboard's web mic failed recently: use the app's mic.
    public static var keyboardMicFailing: Bool {
        guard let at = keyboardMicFailedAt else { return false }
        let age = Date().timeIntervalSince(at)
        return age >= -60 && age < keyboardMicFallbackWindow
    }

    /// Keyboard: records (or clears, with nil) a web-mic start failure.
    public static func setKeyboardMicFailed(_ date: Date?) {
        if let date { d.set(date.timeIntervalSince1970, forKey: K.keyboardMicFailedAt) } else {
            d.removeObject(forKey: K.keyboardMicFailedAt)
        }
    }

    /// Name of the mic the keyboard's capture used last.
    /// The keyboard is on screen (it sets this on appear, clears it on disappear). The app polls its command
    /// slot at 10 Hz meanwhile. Stale after 30 min in case the keyboard died without clearing it.
    public static var isKeyboardVisible: Bool {
        let t = d.double(forKey: K.keyboardVisibleAt)
        guard t > 0 else { return false }
        return Date().timeIntervalSince1970 - t < 30 * 60
    }

    public static func setKeyboardVisible(_ visible: Bool) {
        if visible { d.set(Date().timeIntervalSince1970, forKey: K.keyboardVisibleAt) } else {
            d.removeObject(forKey: K.keyboardVisibleAt)
        }
    }

    public static var keyboardMicName: String? { d.string(forKey: K.keyboardMicName) }

    public static func setKeyboardMicName(_ name: String?) {
        if let name, !name.isEmpty { d.set(name, forKey: K.keyboardMicName) } else {
            d.removeObject(forKey: K.keyboardMicName)
        }
    }

    /// When the app started loading Parakeet for the current wait (nil when not loading).
    public static var modelLoadStartedAt: Date? {
        let t = d.double(forKey: K.modelLoadStartedAt)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// The keyboard's latest bounce start, if any.
    public static var pendingStart: FFPendingStart? {
        guard let data = d.data(forKey: K.pendingStart) else { return nil }
        return try? JSONDecoder().decode(FFPendingStart.self, from: data)
    }

    // MARK: App side

    public static func beginSession() {
        let now = Date().timeIntervalSince1970
        d.set(now, forKey: K.sessionStartedAt)
        d.set(now, forKey: K.heartbeat)
        setState(.idle, requestID: nil)
        FFDarwin.post(FFConstants.Note.sessionChanged)
    }

    public static func writeHeartbeat(_ date: Date = Date()) {
        d.set(date.timeIntervalSince1970, forKey: K.heartbeat)
    }

    public static func endSession() {
        d.removeObject(forKey: K.heartbeat)
        d.removeObject(forKey: K.sessionStartedAt)
        d.set(0.0, forKey: K.sessionLevel)
        d.removeObject(forKey: K.sessionInputName)
        d.set(false, forKey: K.sessionAppMicOn)
        setState(.idle, requestID: nil)
        FFDarwin.post(FFConstants.Note.sessionChanged)
    }

    /// Publishes the session's input device name (nil clears it).
    public static func setInputName(_ name: String?) {
        if let name, !name.isEmpty { d.set(name, forKey: K.sessionInputName) } else {
            d.removeObject(forKey: K.sessionInputName)
        }
    }

    /// Publishes whether the app's own mic engine runs.
    public static func setAppMicOn(_ on: Bool) {
        d.set(on, forKey: K.sessionAppMicOn)
    }

    /// Sets state (+ request id, + error for .error) and posts Note.stateChanged.
    public static func setState(_ state: FFSessionState, requestID: String?, error: String? = nil) {
        d.set(state.rawValue, forKey: K.sessionState)
        if let requestID { d.set(requestID, forKey: K.sessionRequestID) } else { d.removeObject(forKey: K.sessionRequestID) }
        if let error { d.set(error, forKey: K.sessionError) } else { d.removeObject(forKey: K.sessionError) }
        FFDarwin.post(FFConstants.Note.stateChanged)
    }

    /// Marks (or clears) when the app started loading Parakeet.
    public static func setModelLoadStartedAt(_ date: Date?) {
        if let date { d.set(date.timeIntervalSince1970, forKey: K.modelLoadStartedAt) } else {
            d.removeObject(forKey: K.modelLoadStartedAt)
        }
    }

    /// True when `requestID` is the keyboard's pending bounce start and still fresh enough to honour.
    public static func isFreshPendingStart(_ requestID: String) -> Bool {
        guard let p = pendingStart, p.requestID == requestID else { return false }
        let age = Date().timeIntervalSince(p.issuedAt)
        return age >= -5 && age <= pendingStartMaxAge
    }

    /// 0...1 mic level; no notification (keyboard polls).
    public static func setAudioLevel(_ level: Float) {
        d.set(Double(max(0, min(1, level))), forKey: K.sessionLevel)
    }

    /// Latest command, or nil when none or older than `commandMaxAge`.
    public static func readCommand() -> FFSessionCommand? {
        guard let data = d.data(forKey: K.sessionCommand),
            let cmd = try? JSONDecoder().decode(FFSessionCommand.self, from: data),
            Date().timeIntervalSince(cmd.issuedAt) <= commandMaxAge
        else { return nil }
        return cmd
    }

    /// Stores the result for its request id, sets state idle, posts Note.resultReady.
    public static func writeResult(_ result: FFSessionResult) {
        if let data = try? JSONEncoder().encode(result) {
            d.set(data, forKey: K.resultPrefix + result.requestID)
        }
        d.set(0.0, forKey: K.sessionLevel)
        setState(result.error == nil ? .idle : .error, requestID: result.requestID, error: result.error)
        FFDarwin.post(FFConstants.Note.resultReady)
        // After the result is out: pruning decodes every stored result and must not delay the insert.
        pruneStaleResults(keeping: result.requestID)
    }

    /// Removes per-request results nobody can adopt any more (older than `pendingAdoptMaxAge`),
    /// e.g. an old bounce the keyboard stopped into history.
    private static func pruneStaleResults(keeping keep: String) {
        let cutoff = Date().addingTimeInterval(-pendingAdoptMaxAge)
        for (key, value) in d.dictionaryRepresentation() where key.hasPrefix(K.resultPrefix) {
            if key == K.resultPrefix + keep { continue }
            guard let data = value as? Data,
                let old = try? JSONDecoder().decode(FFSessionResult.self, from: data)
            else {
                d.removeObject(forKey: key)
                continue
            }
            if old.createdAt < cutoff { d.removeObject(forKey: key) }
        }
    }

    // MARK: Keyboard side

    public static func newRequestID() -> String { UUID().uuidString }

    /// Records a bounce start before opening `FFConstants.sessionStartURL(requestID:)` (or, `handoff`, before
    /// `FFConstants.sessionTranscribeURL(requestID:)`).
    public static func writePendingStart(_ requestID: String, handoff: Bool = false) {
        // A hand-off the app hasn't transcribed yet must not be lost when a newer start replaces it.
        if let old = pendingStart, old.isHandoff, old.requestID != requestID, readResult(requestID: old.requestID) == nil {
            var list = orphanHandoffs.filter { $0.requestID != old.requestID }
            list.append(old)
            if list.count > maxOrphanHandoffs { list.removeFirst(list.count - maxOrphanHandoffs) }
            writeOrphanHandoffs(list)
        }
        if let data = try? JSONEncoder().encode(FFPendingStart(requestID: requestID, handoff: handoff ? true : nil)) {
            d.set(data, forKey: K.pendingStart)
        }
    }

    /// Hand-offs a newer pending start replaced before the app transcribed them (oldest first).
    public static var orphanHandoffs: [FFPendingStart] {
        guard let data = d.data(forKey: K.orphanHandoffs) else { return [] }
        return (try? JSONDecoder().decode([FFPendingStart].self, from: data)) ?? []
    }

    public static func removeOrphanHandoff(requestID: String) {
        let list = orphanHandoffs
        guard list.contains(where: { $0.requestID == requestID }) else { return }
        writeOrphanHandoffs(list.filter { $0.requestID != requestID })
    }

    private static func writeOrphanHandoffs(_ list: [FFPendingStart]) {
        if list.isEmpty {
            d.removeObject(forKey: K.orphanHandoffs)
        } else if let data = try? JSONEncoder().encode(list) {
            d.set(data, forKey: K.orphanHandoffs)
        }
    }

    /// Request ids whose stream files hold a hand-off recording still waiting for the app (never stale).
    public static var pendingHandoffIDs: Set<String> {
        var ids = Set(orphanHandoffs.map(\.requestID))
        if let p = pendingStart, p.isHandoff { ids.insert(p.requestID) }
        return ids
    }

    /// Clears the pending start (only if it is still `requestID`, when given).
    public static func clearPendingStart(requestID: String? = nil) {
        if let requestID, pendingStart?.requestID != requestID { return }
        d.removeObject(forKey: K.pendingStart)
    }

    @discardableResult
    public static func send(
        _ kind: FFSessionCommandKind, requestID: String, source: FFAudioSource? = nil, audioBytes: Int? = nil
    ) -> FFSessionCommand {
        let cmd = FFSessionCommand(kind: kind, requestID: requestID, source: source, audioBytes: audioBytes)
        if let data = try? JSONEncoder().encode(cmd) { d.set(data, forKey: K.sessionCommand) }
        FFDarwin.post(FFConstants.Note.command)
        return cmd
    }

    /// Ends the whole Flow session from the keyboard (the app finishes and saves a recording segment).
    @discardableResult
    public static func sendEnd() -> FFSessionCommand { send(.end, requestID: "") }

    public static func readResult(requestID: String) -> FFSessionResult? {
        guard let data = d.data(forKey: K.resultPrefix + requestID) else { return nil }
        return try? JSONDecoder().decode(FFSessionResult.self, from: data)
    }

    public static func clearResult(requestID: String) {
        d.removeObject(forKey: K.resultPrefix + requestID)
    }

    /// A heartbeat gap this long while waiting for a result means the app is gone. Generous: the keyboard's own
    /// capture interrupts the app's keep-alive audio at each dictation, which can delay heartbeats for a moment
    /// while the app is still transcribing.
    public static let resultDeadGrace: TimeInterval = 8

    /// Waits for the result (Note.resultReady wakes it at once; 15 ms polling of a UserDefaults read as a
    /// backstop). Returns nil when the session dies (heartbeat stale for `resultDeadGrace`)
    /// or on timeout: `resultTimeout` after the last progress, extended while the app reports
    /// `.loadingModel` for this request, never beyond `maxResultWait`. Does not clear the result.
    /// `onState` gets the app's state for this request on every poll.
    @MainActor
    public static func awaitResult(
        requestID: String, onState: ((FFSessionState) -> Void)? = nil
    ) async -> FFSessionResult? {
        let started = Date()
        var deadline = started.addingTimeInterval(resultTimeout)
        var deadSince: Date?
        let bell = FFResultBell()
        let observation = FFDarwin.observe(FFConstants.Note.resultReady) { bell.ring() }
        defer { observation.cancel() }
        while !Task.isCancelled {
            if let result = readResult(requestID: requestID) { return result }
            let now = Date()
            if currentRequestID == requestID {
                let s = state
                onState?(s)
                if s == .loadingModel { deadline = max(deadline, now.addingTimeInterval(resultTimeout)) }
            }
            deadline = min(deadline, started.addingTimeInterval(maxResultWait))
            if now >= deadline { break }
            if isSessionAlive {
                deadSince = nil
            } else if let since = deadSince {
                if now.timeIntervalSince(since) > resultDeadGrace { break }
            } else {
                deadSince = now
            }
            await bell.wait(upTo: .milliseconds(15))
        }
        return readResult(requestID: requestID)
    }

    public enum StartAck: Sendable, Equatable {
        /// The app is recording this request.
        case recording
        /// The app refused (error result or error state); the message is user-facing, the code says why.
        case rejected(String, FFSessionErrorCode?)
        /// No answer in time.
        case timedOut
    }

    /// Waits until the app acknowledges `start` (state recording/loadingModel/transcribing for requestID),
    /// returns at once when the app rejects it (error state or error result, e.g. "Model not ready").
    @MainActor
    public static func awaitStartAck(requestID: String, timeout: TimeInterval = startAckTimeout) async -> StartAck {
        func check() -> StartAck? {
            if let result = readResult(requestID: requestID), let error = result.error {
                return .rejected(error, result.code)
            }
            guard currentRequestID == requestID else { return nil }
            switch state {
            case .recording, .loadingModel, .transcribing: return .recording
            case .error: return .rejected(lastError ?? "Something went wrong", readResult(requestID: requestID)?.code)
            case .idle: return nil
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let ack = check() { return ack }
            if Task.isCancelled { return .timedOut }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return check() ?? .timedOut
    }
}

/// Wakes `awaitResult` as soon as Note.resultReady arrives (main actor only).
@MainActor
private final class FFResultBell {
    private var rung = false
    private var waiter: CheckedContinuation<Void, Never>?

    func ring() {
        rung = true
        if let w = waiter {
            waiter = nil
            w.resume()
        }
    }

    /// Returns when rung (since the last wait) or after `limit`.
    func wait(upTo limit: Duration) async {
        if rung {
            rung = false
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiter = c
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: limit)
                self?.ring()
            }
        }
        rung = false
    }
}
