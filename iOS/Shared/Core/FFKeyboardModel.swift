import Darwin
import Foundation

// "Speech model in keyboard": the keyboard transcribes with Parakeet in its own process when Free Flow isn't
// running, so a cold start needs no trip through the app. Adopted from Hex (github.com/anomalyco/hex, MIT,
// HEXKeyboard/KeyboardParakeet.swift + HEXShared/KeyboardParakeetSettings.swift at 052ae25), which measured it
// on an iPhone 17 Pro: the model lives on the Neural Engine, outside the keyboard's footprint, and the keyboard
// peaked at 72-96 MB while transcribing. Free Flow keeps Parakeet only (never Apple speech): whenever the
// keyboard can't run the model it falls back to the app (warm session, or one bounce).
//
// Shared by the app (Settings, model files, the hand-off) and the keyboard (KBParakeet). No FluidAudio here.

/// Where the Parakeet models live. ONE canonical folder, in the App Group so the app (which downloads them)
/// and the keyboard (which loads them for "Speech model in keyboard") read the same files:
/// `<group>/Library/Application Support/FreeFlow/Models/<FluidAudio repo folder>`.
///
/// Under Library on purpose: `devicectl device info files` only lists a group's Library, so the files can be
/// checked on a real iPhone (the earlier `<group>/Models` was invisible to it). Excluded from backup.
///
/// Older builds kept the models elsewhere; `migrateLegacy(extraLegacyRoots:)` moves every complete copy here
/// (a rename on the same volume: no copy, no new download) and never deletes a copy unless an identical,
/// complete one is already in place.
public enum FFModelStore {
    /// The canonical root, created on first use.
    public static var root: URL {
        let url = FFGroup.containerURL
            .appendingPathComponent("Library/Application Support/FreeFlow/Models", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var u = url
            try? u.setResourceValues(values)
        }
        return url
    }

    /// The model folder for FluidAudio's repo folder name (e.g. "parakeet-tdt-0.6b-v3-coreml").
    public static func directory(repoFolder: String) -> URL {
        root.appendingPathComponent(repoFolder, isDirectory: true)
    }

    /// Roots older builds used inside the App Group (both targets can see these).
    public static var groupLegacyRoots: [URL] {
        [FFGroup.containerURL.appendingPathComponent("Models", isDirectory: true)]
    }

    /// Bytes of regular files under `url` (0 when absent).
    public static func folderSize(_ url: URL) -> Int64 {
        guard
            let e = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in e {
            let v = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true { total += Int64(v?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    /// Moves every model folder from the legacy roots (the group ones plus `extraLegacyRoots`, e.g. the app's
    /// own `Application Support/FluidAudio/Models`) into `root`. `isComplete(folderURL)` says whether a folder
    /// holds a loadable model (nil: unknown, e.g. a helper folder; then size decides). Rules:
    /// - nothing in `root` yet: rename the legacy folder in.
    /// - `root` has an incomplete copy and the legacy one is complete: the legacy one replaces it.
    /// - `root` has a complete copy: the legacy copy is removed only when it is no bigger (a duplicate);
    ///   otherwise it is left alone.
    /// Returns one line per action, for the log.
    @discardableResult
    public static func migrateLegacy(extraLegacyRoots: [URL] = [], isComplete: (URL) -> Bool?) -> [String] {
        let fm = FileManager.default
        let target = root
        var notes: [String] = []
        for legacy in groupLegacyRoots + extraLegacyRoots {
            guard legacy.standardizedFileURL != target.standardizedFileURL,
                let children = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)
            else { continue }
            for child in children where !child.lastPathComponent.hasPrefix(".") {
                let dest = target.appendingPathComponent(child.lastPathComponent, isDirectory: true)
                do {
                    if !fm.fileExists(atPath: dest.path) {
                        try fm.moveItem(at: child, to: dest)
                        notes.append("moved \(child.lastPathComponent) from \(legacy.path)")
                        continue
                    }
                    let destOK = isComplete(dest) ?? (folderSize(dest) > 0)
                    let srcOK = isComplete(child) ?? (folderSize(child) > 0)
                    if !destOK, srcOK {
                        try fm.removeItem(at: dest)
                        try fm.moveItem(at: child, to: dest)
                        notes.append("replaced incomplete \(child.lastPathComponent) with the copy from \(legacy.path)")
                    } else if destOK, folderSize(child) <= folderSize(dest) {
                        try fm.removeItem(at: child)
                        notes.append("removed duplicate \(child.lastPathComponent) in \(legacy.path)")
                    } else {
                        notes.append("left \(child.lastPathComponent) in \(legacy.path) (not a duplicate)")
                    }
                } catch {
                    notes.append("couldn't move \(child.lastPathComponent): \(error.localizedDescription)")
                }
            }
            // An emptied legacy root goes too.
            if (try? fm.contentsOfDirectory(atPath: legacy.path))?.isEmpty == true { try? fm.removeItem(at: legacy) }
        }
        return notes
    }
}

/// Leftovers of an earlier test app that used the same bundle IDs and App Group (Hex): its group-defaults keys
/// and its half-downloaded typing language model. Removed once so nothing can read them by mistake.
public enum FFLegacyCleanup {
    private static let doneKey = "ff.migrations.hexLeftovers.v1"
    /// Keys Free Flow never writes (all of Free Flow's keys start with "ff.").
    static let hexKeys = [
        "app.microphoneAllowed", "model.installed", "keyboard.snapshot", "migrations.typingLogsOff.v1",
    ]
    static let hexKeyPrefixes = ["settings.warmDuration", "settings.dictationLanguage", "hex.", "HEX"]

    /// Idempotent; cheap after the first run.
    public static func run() {
        let d = FFGroup.defaults
        guard !d.bool(forKey: doneKey) else { return }
        for key in d.dictionaryRepresentation().keys
        where hexKeys.contains(key) || hexKeyPrefixes.contains(where: { key.hasPrefix($0) }) {
            d.removeObject(forKey: key)
        }
        let fm = FileManager.default
        let hexModels = FFGroup.containerURL.appendingPathComponent("Library/Application Support/models", isDirectory: true)
        if let files = try? fm.contentsOfDirectory(at: hexModels, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("HexTypingLM") { try? fm.removeItem(at: f) }
            if (try? fm.contentsOfDirectory(atPath: hexModels.path))?.isEmpty == true { try? fm.removeItem(at: hexModels) }
        }
        d.set(true, forKey: doneKey)
    }
}

/// Group-defaults settings and state of the keyboard's own model.
public enum FFKeyboardModelSettings {
    private static var d: UserDefaults { FFGroup.defaults }

    enum K {
        static let enabled = "ff.keyboardModel.enabled"  // Bool, default true
        static let state = "ff.keyboardModel.state"  // String (State raw), written by the keyboard
        static let reason = "ff.keyboardModel.reason"  // String (Reason raw), with .unavailable
        static let stateAt = "ff.keyboardModel.stateAt"  // Double epoch
        static let stateModel = "ff.keyboardModel.stateModel"  // String model id ("ultra" / "small")
        static let limit = "ff.keyboardModel.limit"  // Int bytes: keyboard footprint + available at its last open
        static let free = "ff.keyboardModel.free"  // Int bytes: what was free when it was short of memory
        static let lastEngine = "ff.keyboardModel.lastEngine"  // String, e.g. "keyboard ultra 0.31 s"
    }

    public enum State: String, Sendable {
        case preparing, ready, unavailable
    }

    public enum Reason: String, Sendable {
        /// The selected model isn't in `FFModelStore` (not downloaded yet, or still downloading).
        case notDownloaded
        /// iOS sent the keyboard a memory warning (while loading or shortly before): no load for 5 minutes.
        case memoryWarning
        /// Too little memory left when the keyboard last opened (it tries again next time).
        case shortOfMemory
        /// The keyboard's memory limit is under `FFKeyboardModelBudget.requiredLimit`.
        case smallLimit
        /// No Neural Engine (the model is never run on the CPU inside the keyboard).
        case noNeuralEngine
        /// The load failed, or ended the keyboard twice in a row.
        case loadFailed
        /// Parakeet Small failed its Neural Engine self-test on this iPhone (it runs on the CPU in the app).
        case cpuOnly
    }

    /// Settings › Transcription › "Speech model in keyboard". On unless turned off.
    public static var isEnabled: Bool {
        get { d.object(forKey: K.enabled) as? Bool ?? true }
        set {
            d.set(newValue, forKey: K.enabled)
            FFDarwin.post(FFConstants.Note.settingsChanged)
        }
    }

    public struct Status: Sendable, Equatable {
        public var state: State
        public var reason: Reason?
        public var model: String?
        public var at: Date
        public var free: Int?
    }

    public static var status: Status? {
        guard let raw = d.string(forKey: K.state), let state = State(rawValue: raw) else { return nil }
        let at = Date(timeIntervalSince1970: d.double(forKey: K.stateAt))
        let free = d.object(forKey: K.free) as? Int
        return Status(
            state: state, reason: d.string(forKey: K.reason).flatMap(Reason.init(rawValue:)),
            model: d.string(forKey: K.stateModel), at: at, free: free)
    }

    /// Keyboard: what it is doing with the model (nil clears it).
    public static func setStatus(_ state: State?, model: String? = nil, reason: Reason? = nil, free: Int? = nil) {
        if let state {
            d.set(state.rawValue, forKey: K.state)
            d.set(model, forKey: K.stateModel)
            d.set(reason?.rawValue, forKey: K.reason)
            d.set(free, forKey: K.free)
            d.set(Date().timeIntervalSince1970, forKey: K.stateAt)
        } else {
            for k in [K.state, K.stateModel, K.reason, K.free, K.stateAt] { d.removeObject(forKey: k) }
        }
        FFDarwin.post(FFConstants.Note.settingsChanged)
    }

    /// The keyboard's memory limit (footprint + available) at its last open; nil before it opened.
    public static var keyboardLimit: Int? {
        let v = d.integer(forKey: K.limit)
        return v > 0 ? v : nil
    }

    public static func recordKeyboardLimit(_ bytes: Int) {
        guard bytes > 0, abs(bytes - (keyboardLimit ?? 0)) > FFKeyboardModelBudget.megabyte else { return }
        d.set(bytes, forKey: K.limit)
    }

    /// Diagnostics: the engine of the keyboard's last dictation.
    public static var lastEngine: String? {
        get { d.string(forKey: K.lastEngine) }
        set { d.set(newValue, forKey: K.lastEngine) }
    }

    /// One line for Settings, given whether the selected model is downloaded.
    public static func summary(downloaded: Bool, modelName: String) -> String {
        guard isEnabled else { return "Off. With Free Flow closed, the keyboard opens it to dictate." }
        guard downloaded else { return "Downloads with \(modelName)." }
        if let limit = keyboardLimit, limit < FFKeyboardModelBudget.requiredLimit {
            return "This iPhone's keyboard has \(limit / FFKeyboardModelBudget.megabyte) MB; the model needs \(FFKeyboardModelBudget.requiredLimit / FFKeyboardModelBudget.megabyte) MB. Free Flow transcribes instead."
        }
        guard let status else { return "Gets ready the next time the keyboard opens." }
        switch status.state {
        case .preparing:
            return Date().timeIntervalSince(status.at) < 180
                ? "Getting ready in the keyboard. The first time takes up to a minute."
                : "Gets ready the next time the keyboard opens."
        case .ready:
            return "Ready. The keyboard dictates even when Free Flow is closed."
        case .unavailable:
            switch status.reason {
            case .notDownloaded:
                return "\(modelName) isn't downloaded yet. Download it above; the keyboard loads it the next time it opens."
            case .memoryWarning:
                return "iOS asked the keyboard to free memory while it loaded the model. Free Flow transcribes instead; the keyboard tries again in a few minutes."
            case .shortOfMemory:
                if let free = status.free {
                    return "The keyboard had \(free / FFKeyboardModelBudget.megabyte) MB free when it last opened; loading needs \(FFKeyboardModelBudget.loadHeadroom / FFKeyboardModelBudget.megabyte) MB. It tries again the next time it opens."
                }
                return "The keyboard was short of memory when it last opened. It tries again the next time it opens."
            case .smallLimit:
                return "This iPhone's keyboard doesn't have the memory for it. Free Flow transcribes instead."
            case .noNeuralEngine:
                return "This iPhone has no Neural Engine for the keyboard. Free Flow transcribes instead."
            case .cpuOnly:
                return "\(modelName) runs on the CPU on this iPhone, too big for the keyboard. Free Flow transcribes instead."
            case .loadFailed, nil:
                return "The keyboard couldn't load it. It tries again tomorrow, or turn this off and on."
            }
        }
    }
}

/// Hex's measured memory budget for a speech model inside a keyboard extension
/// (HEXShared/KeyboardParakeetSettings.swift, `KeyboardParakeetBudget`, same numbers).
public enum FFKeyboardModelBudget {
    public static let megabyte = 1_048_576
    /// Hex's keyboard recorded at up to 91 MB with the model loaded.
    public static let recordingFootprint = 91 * megabyte
    public static let margin = 24 * megabyte
    public static let transcriptionRise = 16 * megabyte
    public static let loadRise = 42 * megabyte

    /// The keyboard's memory limit must be at least this (131 MB) for the model to load at all.
    public static var requiredLimit: Int { recordingFootprint + transcriptionRise + margin }
    public static var loadHeadroom: Int { loadRise + 16 * megabyte }
    public static var transcribeHeadroom: Int { transcriptionRise + 8 * megabyte }
    /// 16 kHz Float32 is 64 KB/s, counted at 128 KB/s for working headroom.
    public static let audioCostPerSecond = megabyte / 8
    /// The longest recording the keyboard transcribes itself; longer ones go to the app.
    public static let longestAudio: TimeInterval = 90

    public static func transcribeHeadroom(audioSeconds: Double) -> Int {
        transcribeHeadroom + Int(max(0, audioSeconds) * Double(audioCostPerSecond))
    }

    /// `available` 0 is a process iOS sets no limit for (the simulator): it may.
    public static func allowsLoad(footprint: Int, available: Int) -> Bool {
        guard available > 0 else { return true }
        return footprint + available >= requiredLimit && available >= loadHeadroom
    }

    public static func limitTooSmall(footprint: Int, available: Int) -> Bool {
        available > 0 && footprint + available < requiredLimit
    }

    public static func allowsTranscription(footprint: Int, available: Int, audioSeconds: Double) -> Bool {
        guard audioSeconds <= longestAudio else { return false }
        guard available > 0 else { return true }
        return footprint + available >= requiredLimit && available >= transcribeHeadroom(audioSeconds: audioSeconds)
    }

    /// Footprint and what iOS still allows this process (0 where it sets no limit), in bytes.
    public static func memory() -> (footprint: Int, available: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let available = Int(os_proc_available_memory())
        return (result == KERN_SUCCESS ? Int(info.phys_footprint) : 0, available)
    }

    public static func describe(_ m: (footprint: Int, available: Int)) -> String {
        String(
            format: "[limit %.0f MB, footprint %.1f MB, available %.1f MB]",
            Double(m.footprint + m.available) / Double(megabyte), Double(m.footprint) / Double(megabyte),
            Double(m.available) / Double(megabyte))
    }
}

/// A load or transcription that iOS ended the keyboard during (past its memory limit) leaves its "began"
/// mark behind; the next keyboard counts it. Two in a row keep the model out of the keyboard for a day on this
/// build, so a keyboard doesn't load it again and die the same way each time it opens. After Hex's
/// `KeyboardParakeetKillGuard` / `ParakeetLoadGuard`.
public enum FFKeyboardModelKillGuard {
    private static var d: UserDefaults { FFGroup.defaults }
    private static let beganKey = "ff.keyboardModel.guard.began"  // Double epoch while a load/run is in flight
    private static let killsKey = "ff.keyboardModel.guard.kills"  // Int consecutive
    private static let setAsideKey = "ff.keyboardModel.guard.setAsideAt"  // Double epoch
    private static let buildKey = "ff.keyboardModel.guard.build"  // String build that set it aside
    public static let setAsideFor: TimeInterval = 24 * 3600

    private static var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "-"
    }

    /// Once per keyboard process: a mark left by the last process means it died mid-load or mid-run.
    public static func noteLaunch() {
        guard d.double(forKey: beganKey) > 0 else { return }
        d.removeObject(forKey: beganKey)
        let kills = d.integer(forKey: killsKey) + 1
        d.set(kills, forKey: killsKey)
        if kills >= 2 {
            d.set(Date().timeIntervalSince1970, forKey: setAsideKey)
            d.set(build, forKey: buildKey)
        }
    }

    public static func begin() { d.set(Date().timeIntervalSince1970, forKey: beganKey) }

    public static func end(ok: Bool) {
        d.removeObject(forKey: beganKey)
        if ok { d.set(0, forKey: killsKey) }
    }

    public static var isSetAside: Bool {
        let at = d.double(forKey: setAsideKey)
        guard at > 0, d.string(forKey: buildKey) == build else { return false }
        return Date().timeIntervalSince1970 - at < setAsideFor
    }

    /// Settings toggled off and on: forget it.
    public static func forget() {
        for k in [beganKey, killsKey, setAsideKey, buildKey] { d.removeObject(forKey: k) }
    }
}
