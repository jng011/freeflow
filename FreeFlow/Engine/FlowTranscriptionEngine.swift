import Combine
import Foundation

// MARK: - Device profile

/// What kind of Mac Free Flow is running on, used to pick the default local model.
enum FlowDeviceProfile {
    /// M2 Max with 32 GB or more: Whisper large-v3 turbo by default.
    case onDevice
    /// Everything else: Parakeet Ultra (or the best compatible model).
    case standard

    static let current: FlowDeviceProfile = {
        let chip = sysctlString("machdep.cpu.brand_string") ?? ""
        let memory = sysctlUInt64("hw.memsize")
        if chip.contains("M2 Max") && memory >= 32 * 1_073_741_824 {
            return .onDevice
        }
        return .standard
    }()

    static var chipName: String { sysctlString("machdep.cpu.brand_string") ?? "Mac" }
    static var memoryGB: Int { Int(sysctlUInt64("hw.memsize") / 1_073_741_824) }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func sysctlUInt64(_ name: String) -> UInt64 {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : 0
    }
}

// MARK: - Engine

/// Local transcription settings: which on-device model dictation uses.
@MainActor
final class FlowTranscriptionEngine: ObservableObject {
    static let shared = FlowTranscriptionEngine()

    /// Whisper model used for on-device transcription on an M2 Max with 32 GB.
    static let onDeviceWhisperModelName = "ggml-large-v3-turbo"

    private init() {}

    /// Model dictation transcribes with. Chosen in Settings > Transcription; defaults
    /// to the best fit for this hardware. Apple Speech is not offered; a stored
    /// "apple-speech" choice from older builds moves to the recommended model.
    @Published var localModelKey: String = FlowTranscriptionEngine.initialModelKey()
    {
        didSet {
            UserDefaults.standard.set(localModelKey, forKey: "FlowLocalModel")
            NotificationCenter.default.post(name: .flowTranscriptionEngineDidChange, object: nil)
        }
    }

    private static func initialModelKey() -> String {
        if let stored = UserDefaults.standard.string(forKey: "FlowLocalModel"),
            FlowLocalModelCatalog.option(forKey: stored) != nil
        {
            return stored
        }
        return FlowDeviceProfile.current == .onDevice
            ? onDeviceWhisperModelName : FlowLocalModelCatalog.recommended.key
    }

    /// On an M2 Max with 32 GB: start downloading the on-device Whisper model in the
    /// background (during onboarding or on first launch). Any downloaded Parakeet
    /// model covers dictation until it finishes.
    static func prepareOnDeviceModelIfNeeded(whisperModelManager: WhisperModelManager) {
        guard FlowDeviceProfile.current == .onDevice else { return }
        let name = onDeviceWhisperModelName
        guard !whisperModelManager.availableModels.contains(where: { $0.name == name }),
            whisperModelManager.downloadProgress[name] == nil,
            let model = TranscriptionModelRegistry.models.first(where: { $0.name == name }) as? WhisperModel
        else { return }
        whisperModelManager.startDownload(model)
    }
}

extension Notification.Name {
    static let flowTranscriptionEngineDidChange = Notification.Name("FlowTranscriptionEngineDidChange")
}
