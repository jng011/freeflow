import SwiftUI

/// On-device transcription models Free Flow offers, filtered to what this Mac can
/// run comfortably and ranked so the best fit is recommended. Hardware is read
/// silently; people only see the result.
struct FlowLocalModelOption: Identifiable, Equatable {
    enum Kind: Equatable { case whisper, parakeet }

    let key: String
    let title: String
    let note: String
    let size: String?
    let ramGB: Double
    let kind: Kind
    var id: String { key }
}

enum FlowLocalModelCatalog {
    /// Curated list (superseded and niche models from the original app are left out).
    static let all: [FlowLocalModelOption] = [
        .init(key: "parakeet-ultra", title: "Parakeet Ultra", note: "Fast and very accurate", size: "640 MB", ramGB: 0.8, kind: .parakeet),
        .init(key: "ggml-large-v3-turbo", title: "Whisper Large v3 Turbo", note: "Most accurate, many languages", size: "1.5 GB", ramGB: 1.8, kind: .whisper),
        .init(key: "parakeet-tdt-0.6b-v3", title: "Parakeet V3", note: "Fast, English and European languages", size: "494 MB", ramGB: 0.8, kind: .parakeet),
        .init(key: "ggml-large-v3-turbo-q5_0", title: "Whisper Turbo Compact", note: "Accurate, smaller download", size: "547 MB", ramGB: 1.0, kind: .whisper),
        .init(key: "ggml-large-v3", title: "Whisper Large v3", note: "Highest accuracy, slower", size: "2.9 GB", ramGB: 3.9, kind: .whisper),
        .init(key: "ggml-base", title: "Whisper Base", note: "Tiny and quick", size: "142 MB", ramGB: 0.5, kind: .whisper),
    ]

    static func option(forKey key: String) -> FlowLocalModelOption? { all.first { $0.key == key } }

    /// Models that run comfortably here: leave most memory for the system and apps.
    static var compatible: [FlowLocalModelOption] {
        let budget = Double(FlowDeviceProfile.memoryGB) * 0.3
        return all.filter { $0.ramGB <= budget }
    }

    static var recommended: FlowLocalModelOption {
        let key = FlowDeviceProfile.memoryGB >= 32 ? "ggml-large-v3-turbo" : "parakeet-ultra"
        return compatible.first { $0.key == key } ?? compatible.first ?? all.last!
    }

    static var others: [FlowLocalModelOption] {
        compatible.filter { $0.key != recommended.key }
    }
}

/// Switches to a model automatically once its download finishes.
@MainActor
enum FlowLocalModelAutoSelect {
    private static var pending: String?

    static func watch(_ key: String) { pending = key }

    static func modelsChanged(downloaded keys: Set<String>) {
        guard let key = pending, keys.contains(key) else { return }
        FlowTranscriptionEngine.shared.localModelKey = key
        pending = nil
    }
}
