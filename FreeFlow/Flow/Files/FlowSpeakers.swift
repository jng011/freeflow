import FluidAudio
import Foundation
import os

/// Settings for file transcripts (Files page). Plain UserDefaults keys so the manager can read them off-main.
enum FlowFilesSettings {
    static let detectSpeakersKey = "FlowFilesDetectSpeakers"  // Bool, default true
    static let speakerCountKey = "FlowFilesSpeakerCount"  // Int, 0 = auto
    static let autoSummaryKey = "FlowFilesAutoSummary"  // Bool, default true
    static let summaryStyleKey = "FlowFilesSummaryStyle"  // String FlowSummaryStyle.rawValue
    static let summaryModelKey = "FlowFilesSummaryModel"  // String Ollama tag
    static let summaryInstructionsKey = "FlowFilesSummaryInstructions"  // String, extra instructions

    static var detectSpeakers: Bool { UserDefaults.standard.object(forKey: detectSpeakersKey) as? Bool ?? true }
    static var speakerCount: Int { UserDefaults.standard.integer(forKey: speakerCountKey) }
    static var autoSummary: Bool { UserDefaults.standard.object(forKey: autoSummaryKey) as? Bool ?? true }
}

/// One stretch of speech by one speaker.
struct FlowSpeakerTurn: Codable, Hashable, Identifiable {
    var id: Int { index }
    let index: Int
    let speaker: Int  // 1-based, in order of first appearance
    let start: Double
    let end: Double
    var text: String  // raw (after dictionary replacements)
    var cleaned: String?  // AI cleanup, when it ran

    var bestText: String { cleaned?.isEmpty == false ? cleaned! : text }
}

/// Everything about a file transcript that the Transcription model doesn't hold: speaker turns,
/// speaker names and the summary. Stored as JSON next to the Files queue, keyed by transcription id.
struct FlowFileExtras: Codable {
    var turns: [FlowSpeakerTurn] = []
    var speakerNames: [Int: String] = [:]
    /// Generated or user-set name for the recording; nil = use the file name.
    var title: String?
    var titleIsCustom: Bool?
    /// The user's own notes for this recording.
    var notes: String?
    var summary: String?
    var summaryStyle: String?
    var summaryModel: String?
    var summaryCreatedAt: Date?
    var summaryError: String?

    var speakerCount: Int { Set(turns.map(\.speaker)).count }
    var hasSpeakers: Bool { speakerCount > 1 }

    func name(for speaker: Int) -> String {
        let custom = speakerNames[speaker]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? "Speaker \(speaker)" : custom
    }

    /// "Speaker 1 [00:00]: text" blocks.
    func labeledTranscript(cleaned: Bool) -> String {
        turns.map { turn in
            "\(name(for: turn.speaker)) [\(FlowSpeakerFormat.timestamp(turn.start))]: \(cleaned ? turn.bestText : turn.text)"
        }
        .joined(separator: "\n\n")
    }
}

enum FlowFileExtrasStore {
    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.jaydenghiyam.FreeFlow")
            .appendingPathComponent("FileExtras")
    }

    private static func url(for id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }

    static func load(_ id: UUID) -> FlowFileExtras? {
        guard let data = try? Data(contentsOf: url(for: id)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(FlowFileExtras.self, from: data)
    }

    static func save(_ extras: FlowFileExtras, for id: UUID) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(extras) else { return }
        try? data.write(to: url(for: id), options: .atomic)
    }

    static func delete(_ id: UUID) { try? FileManager.default.removeItem(at: url(for: id)) }
}

enum FlowSpeakerFormat {
    static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

/// Offline speaker diarization: pyannote Community-1 segmentation + WeSpeaker embeddings + VBx
/// clustering (FluidAudio's OfflineDiarizerManager), tuned for accuracy over speed.
actor FlowSpeakerDiarizer {
    static let shared = FlowSpeakerDiarizer()
    private let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "FlowSpeakers")
    private var manager: OfflineDiarizerManager?
    private var managerSpeakerCount: Int?

    /// Speaker segments for 16 kHz mono samples. `speakers` = 0 lets the clustering pick the count.
    func segments(samples: [Float], speakers: Int) async throws -> [TimedSpeakerSegment] {
        let start = Date()
        if manager == nil || managerSpeakerCount != speakers {
            var config = OfflineDiarizerConfig.default
            // Most accurate settings in FluidAudio's own benchmark (finer step, keep short segments);
            // ~2x slower than the default, still hundreds of times faster than real time.
            config.segmentation.stepRatio = 0.1
            config.embedding.minSegmentDurationSeconds = 0
            if speakers > 0 { config.clustering.numSpeakers = speakers }
            let fresh = OfflineDiarizerManager(config: config)
            try await fresh.prepareModels()
            manager = fresh
            managerSpeakerCount = speakers
        }
        guard let manager else { return [] }
        let result = try await manager.process(audio: samples)
        logger.notice(
            "Diarized \(Double(samples.count) / 16_000, format: .fixed(precision: 0), privacy: .public)s audio into \(Set(result.segments.map(\.speakerId)).count, privacy: .public) speakers in \(Date().timeIntervalSince(start), format: .fixed(precision: 2), privacy: .public)s"
        )
        return result.segments.sorted { $0.startTimeSeconds < $1.startTimeSeconds }
    }

    /// Frees the Core ML models once a batch of files is done.
    func release() { manager = nil; managerSpeakerCount = nil }
}

enum FlowSpeakerAligner {
    /// Gives every word the speaker whose segment overlaps it most, then groups runs of the same
    /// speaker into turns. Words in gaps take the nearest segment; tiny flickers are smoothed out.
    static func turns(words: [TimedWord], segments: [TimedSpeakerSegment]) -> [FlowSpeakerTurn] {
        guard !words.isEmpty else { return [] }
        guard !segments.isEmpty else {
            return [FlowSpeakerTurn(index: 0, speaker: 1, start: words[0].startTime,
                                    end: words[words.count - 1].endTime,
                                    text: words.map(\.text).joined(separator: " "), cleaned: nil)]
        }

        // 1. Raw speaker id per word.
        var labels: [String] = []
        labels.reserveCapacity(words.count)
        var cursor = 0
        for word in words {
            let ws = word.startTime
            let we = max(word.endTime, ws + 0.01)
            while cursor < segments.count - 1, Double(segments[cursor].endTimeSeconds) < ws - 5 { cursor += 1 }
            var best: (id: String, overlap: Double)?
            var nearest: (id: String, distance: Double)?
            var i = max(0, cursor - 2)
            while i < segments.count {
                let seg = segments[i]
                let ss = Double(seg.startTimeSeconds)
                let se = Double(seg.endTimeSeconds)
                if ss > we + 5 { break }
                let overlap = min(we, se) - max(ws, ss)
                if overlap > 0, overlap > (best?.overlap ?? 0) { best = (seg.speakerId, overlap) }
                let distance = overlap > 0 ? 0 : min(abs(ss - we), abs(ws - se))
                if distance < (nearest?.distance ?? .infinity) { nearest = (seg.speakerId, distance) }
                i += 1
            }
            labels.append(best?.id ?? nearest?.id ?? labels.last ?? segments[0].speakerId)
        }

        // 2. Smooth: a run of <= 2 words between two runs of the same speaker joins them.
        var runs: [(id: String, range: Range<Int>)] = []
        var runStart = 0
        for i in 1...labels.count where i == labels.count || labels[i] != labels[runStart] {
            runs.append((labels[runStart], runStart..<i))
            runStart = i
        }
        if runs.count > 2 {
            for r in 1..<(runs.count - 1) where runs[r].range.count <= 2 && runs[r - 1].id == runs[r + 1].id {
                for i in runs[r].range { labels[i] = runs[r - 1].id }
            }
        }

        // 3. Number speakers by first appearance and build turns.
        var numbering: [String: Int] = [:]
        var turns: [FlowSpeakerTurn] = []
        var startIndex = 0
        for i in 1...labels.count where i == labels.count || labels[i] != labels[startIndex] {
            let id = labels[startIndex]
            let speaker = numbering[id] ?? {
                let n = numbering.count + 1
                numbering[id] = n
                return n
            }()
            let slice = words[startIndex..<i]
            turns.append(
                FlowSpeakerTurn(
                    index: turns.count, speaker: speaker,
                    start: slice.first!.startTime, end: slice.last!.endTime,
                    text: slice.map(\.text).joined(separator: " "), cleaned: nil))
            startIndex = i
        }
        return turns
    }
}
