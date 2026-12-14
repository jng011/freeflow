import Foundation

/// Shared identifiers for the app and the keyboard. The App Group is the only channel
/// between the two processes (defaults + files + Darwin notifications).
public enum FFConstants {
    public static let appGroupID = "group.com.jaydenghiyam.FreeFlow"
    public static let urlScheme = "freeflow"
    /// Opened by the keyboard ("start session") to launch the app into a warm session.
    public static let sessionURL = URL(string: "freeflow://session")!

    /// Opened by the keyboard's mic when no session is alive (Wispr-style bounce): the app starts the
    /// session and immediately begins a segment for `requestID` (which must match
    /// `FFSessionIPC.pendingStart`, so other apps can't start the mic with a bare link).
    public static func sessionStartURL(requestID: String) -> URL {
        var c = URLComponents()
        c.scheme = urlScheme
        c.host = "session"
        c.queryItems = [URLQueryItem(name: "start", value: requestID)]
        return c.url ?? sessionURL
    }

    /// Opened by the keyboard when it recorded a dictation itself but can't transcribe it (its own model not
    /// ready, short of memory, too long): the app starts the session and transcribes the finished stream file
    /// of `requestID` (which must match `FFSessionIPC.pendingStart`), then writes the result for it. The
    /// keyboard inserts it when it is back on screen (Hex's cold-start hand-off).
    public static func sessionTranscribeURL(requestID: String) -> URL {
        var c = URLComponents()
        c.scheme = urlScheme
        c.host = "session"
        c.queryItems = [URLQueryItem(name: "transcribe", value: requestID)]
        return c.url ?? sessionURL
    }
    public static let bundleIDApp = "com.jaydenghiyam.FreeFlow.iOS"
    public static let bundleIDKeyboard = "com.jaydenghiyam.FreeFlow.iOS.Keyboard"
    public static let logSubsystem = "com.jaydenghiyam.FreeFlow.iOS"

    /// Darwin notification names (no payload; read the group defaults after receiving one).
    public enum Note {
        /// Keyboard -> app: a new command is in `Keys.sessionCommand`.
        public static let command = "com.jaydenghiyam.FreeFlow.session.command"
        /// App -> keyboard: `Keys.sessionState` changed.
        public static let stateChanged = "com.jaydenghiyam.FreeFlow.session.state"
        /// App -> keyboard: a result for some request id is ready.
        public static let resultReady = "com.jaydenghiyam.FreeFlow.session.result"
        /// App -> keyboard: the session started or ended (heartbeat set or cleared).
        public static let sessionChanged = "com.jaydenghiyam.FreeFlow.session.changed"
        /// Either side: settings changed.
        public static let settingsChanged = "com.jaydenghiyam.FreeFlow.settings"
        /// Either side: history file changed.
        public static let historyChanged = "com.jaydenghiyam.FreeFlow.history"
        /// Either side: dictionary file changed.
        public static let dictionaryChanged = "com.jaydenghiyam.FreeFlow.dictionary"
    }

    /// Keys in the group UserDefaults.
    public enum Keys {
        public static let heartbeat = "ff.session.heartbeat"  // Double, epoch seconds; 0/absent = no session
        public static let sessionStartedAt = "ff.session.startedAt"  // Double, epoch seconds
        public static let sessionState = "ff.session.state"  // String (FFSessionState raw)
        public static let sessionRequestID = "ff.session.requestID"  // String, request the state refers to
        public static let sessionError = "ff.session.error"  // String?
        public static let sessionLevel = "ff.session.level"  // Double 0...1
        public static let sessionCommand = "ff.session.command"  // Data (JSON FFSessionCommand)
        public static let resultPrefix = "ff.session.result."  // + requestID -> Data (JSON FFSessionResult)
        public static let pendingStart = "ff.session.pendingStart"  // Data (JSON FFPendingStart), keyboard bounce
        public static let orphanHandoffs = "ff.session.orphanHandoffs"  // Data (JSON [FFPendingStart]), hand-offs a newer pending start replaced
        public static let modelLoadStartedAt = "ff.session.modelLoadStartedAt"  // Double, epoch s; 0 = not loading
        public static let sessionInputName = "ff.session.inputName"  // String?, mic the session records from ("iPhone Microphone", "AirPods Pro")
        public static let sessionAppMicOn = "ff.session.appMicOn"  // Bool, the app's own mic engine is running (fallback path)
        /// Keyboard: when its web mic last failed to start (Double, epoch s). While recent, the keyboard uses
        /// the app's mic instead (FFSessionIPC.keyboardMicFallbackWindow).
        public static let keyboardMicFailedAt = "ff.keyboard.micFailedAt"
        /// Keyboard: the name of the mic its web capture used last ("iPhone Microphone"), for Listening line 2.
        public static let keyboardMicName = "ff.keyboard.micName"
        public static let keyboardVisibleAt = "ff.keyboard.visibleAt"  // Double (epoch), set while shown
        /// Written by the app, read by the keyboard (KBParakeet): Core ML compute units that passed the Parakeet Small self-test on this device ("ane" | "cpu");
        /// absent = not tested yet.
        public static let smallComputeUnits = "ff.settings.smallComputeUnits"
        public static let sessionMinutes = "ff.settings.sessionMinutes"
        public static let cleanupEnabled = "ff.settings.cleanupEnabled"
        public static let soundsEnabled = "ff.settings.soundsEnabled"
        public static let onboardingDone = "ff.settings.onboardingDone"
        public static let parakeetModel = "ff.settings.parakeetModel"  // String: "ultra" (default) | "small"
        /// Keyboard -> app status (written by the keyboard each time it appears).
        /// Note: a keyboard without Full Access cannot write the App Group, so these only
        /// update while Full Access is on; `keyboardFullAccess` false means it was turned off later.
        public static let keyboardSeen = "ff.keyboard.seen"  // Bool, the keyboard has appeared at least once
        public static let keyboardLastSeen = "ff.keyboard.lastSeen"  // Double, epoch seconds
        public static let keyboardFullAccess = "ff.keyboard.hasFullAccess"  // Bool, last value seen by the keyboard
        #if DEBUG
        /// DEBUG only: path of a wav (absolute, or a file name in the group container) that the app's
        /// session feeds into each segment instead of the mic. Set by FF_TEST_AUDIO or a test harness.
        public static let debugTestAudio = "ff.debug.testAudio"
        #endif
    }

    /// File names inside the group container.
    public enum Files {
        public static let history = "history.json"
        /// Folder of keyboard-mic stream files (`<requestID>.pcm`, 16 kHz mono Int16 little-endian).
        public static let audioStreams = "audio"
        public static let dictionary = "dictionary.json"
    }
}

/// App Group storage helpers.
public enum FFGroup {
    /// Group defaults (falls back to .standard if the entitlement is missing, e.g. unsigned builds).
    public static var defaults: UserDefaults {
        UserDefaults(suiteName: FFConstants.appGroupID) ?? .standard
    }

    /// Group container root (falls back to Application Support when the group is unavailable).
    public static var containerURL: URL {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FFConstants.appGroupID) {
            return url
        }
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFlowGroup", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    public static func fileURL(_ name: String) -> URL { containerURL.appendingPathComponent(name) }

    /// Coordinated read of a file in the container; nil when missing.
    public static func coordinatedRead(_ url: URL) -> Data? {
        var result: Data?
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &error) { readURL in
            result = try? Data(contentsOf: readURL)
        }
        return result
    }

    /// Coordinated atomic write of a file in the container.
    @discardableResult
    public static func coordinatedWrite(_ data: Data, to url: URL) -> Bool {
        var ok = false
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &error) {
            writeURL in
            ok = (try? data.write(to: writeURL, options: .atomic)) != nil
        }
        return ok && error == nil
    }

    /// Coordinated read-modify-write so two processes never interleave.
    public static func coordinatedUpdate(_ url: URL, _ transform: (Data?) -> Data?) {
        var error: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forMerging, error: &error) {
            writeURL in
            let current = try? Data(contentsOf: writeURL)
            if let next = transform(current) {
                try? next.write(to: writeURL, options: .atomic)
            }
        }
    }
}
