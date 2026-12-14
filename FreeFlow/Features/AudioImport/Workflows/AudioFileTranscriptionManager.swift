import AVFoundation
import Foundation
import SwiftData
import SwiftUI
import os

@MainActor
class AudioTranscriptionManager: ObservableObject {
    static let shared = AudioTranscriptionManager()

    // MARK: - Published State

    @Published var queue: [AudioFileQueueItem] = []
    @Published var isProcessingQueue = false
    @Published var lastCompletedItemId: UUID?

    // MARK: - Private

    private var processingTask: Task<Void, Never>?
    private var processingGeneration: UInt64 = 0
    private let audioProcessor = AudioProcessor()
    private let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "AudioTranscriptionManager")

    private init() {}

    // MARK: - Queue Management

    /// Add one or more audio file URLs to the queue. Invalid files are silently skipped.
    func addToQueue(urls: [URL]) {
        for url in urls {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard SupportedMedia.isSupported(url: url) else { continue }

            // Avoid adding the same file path twice if it's already pending/processing
            let path = url.standardizedFileURL.path
            if queue.contains(where: { $0.url.standardizedFileURL.path == path && !$0.status.isTerminal }) {
                continue
            }

            let item = AudioFileQueueItem(url: url)
            queue.append(item)
        }
    }

    /// Remove a pending item from the queue.
    func removeFromQueue(id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let item = queue[index]

        // Only allow removing pending items
        guard case .pending = item.status else { return }

        queue.remove(at: index)
    }

    /// Clear all items from the queue, cancelling any in-progress work.
    func clearAll() {
        cancelProcessing()
        queue.removeAll()
        lastCompletedItemId = nil
    }

    /// Retry a failed item by resetting it to pending and re-enqueuing.
    func retryItem(id: UUID) {
        guard let item = queue.first(where: { $0.id == id }),
            case .failed = item.status
        else { return }

        item.status = .pending
    }

    /// Start processing pending items in the queue sequentially.
    func startProcessing(modelContext: ModelContext, engine: FreeFlowEngine, mode: ModeConfig) {
        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        processingGeneration &+= 1
        let generation = processingGeneration

        processingTask = Task { [weak self] in
            guard let self else { return }

            while let item = self.nextPendingItem() {
                guard !Task.isCancelled else { break }
                await self.processItem(item, modelContext: modelContext, engine: engine, mode: mode)
            }

            if self.processingGeneration == generation {
                self.isProcessingQueue = false
            }
        }
    }

    func cancelProcessing() {
        processingTask?.cancel()
        processingTask = nil
        isProcessingQueue = false

        // Reset any in-progress items back to pending
        for item in queue {
            if case .processing = item.status {
                item.status = .pending
            }
        }
    }

    var hasPendingItems: Bool {
        queue.contains {
            if case .pending = $0.status { return true }
            return false
        }
    }

    // MARK: - Private

    private func nextPendingItem() -> AudioFileQueueItem? {
        queue.first {
            if case .pending = $0.status { return true }
            return false
        }
    }

    private func processItem(
        _ item: AudioFileQueueItem, modelContext: ModelContext, engine: FreeFlowEngine, mode: ModeConfig
    ) async {
        let serviceRegistry = TranscriptionServiceRegistry(
            modelProvider: engine.whisperModelManager,
            modelsDirectory: engine.whisperModelManager.modelsDirectory,
            modelContext: modelContext
        )

        do {
            guard
                let transcriptionConfiguration = ModeRuntimeResolver.transcriptionConfiguration(
                    mode: mode,
                    transcriptionModelManager: engine.transcriptionModelManager
                )
            else {
                throw TranscriptionError.noModelSelected
            }
            let currentModel = transcriptionConfiguration.model

            // Phase: Loading
            item.status = .processing(phase: .loading)
            try Task.checkCancellation()

            // Phase: Processing Audio
            item.status = .processing(phase: .processingAudio)

            let accessing = item.url.startAccessingSecurityScopedResource()
            defer { if accessing { item.url.stopAccessingSecurityScopedResource() } }

            let audioAsset = AVURLAsset(url: item.url)
            let duration = CMTimeGetSeconds(try await audioAsset.load(.duration))
            if duration.isFinite, duration > 0 {
                item.audioDuration = duration
            }
            if let audioTracks = try? await audioAsset.loadTracks(withMediaType: .audio), audioTracks.isEmpty {
                throw AudioImportError.noAudioTrack
            }
            try Task.checkCancellation()

            let samples = try await audioProcessor.processAudioToSamples(item.url)
            try Task.checkCancellation()

            let recordingsDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[
                0
            ]
            .appendingPathComponent("com.jaydenghiyam.FreeFlow")
            .appendingPathComponent("Recordings")

            let fileName = "transcribed_\(UUID().uuidString).wav"
            let permanentURL = recordingsDirectory.appendingPathComponent(fileName)

            try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            try audioProcessor.saveSamplesAsWav(samples: samples, to: permanentURL)
            try Task.checkCancellation()

            // Phase: Transcribing
            item.status = .processing(phase: .transcribing)
            let transcriptionStart = Date()
            // Speaker labels: Parakeet with word timestamps + offline diarization, when the model supports it.
            var turns: [FlowSpeakerTurn] = []
            var text: String
            if FlowFilesSettings.detectSpeakers, currentModel.provider == .fluidAudio,
                let timed = try await serviceRegistry.fluidAudioTranscriptionService.transcribeWords(
                    samples: samples, model: currentModel, context: transcriptionConfiguration.requestContext)
            {
                text = timed.text
                do {
                    try Task.checkCancellation()
                    let segments = try await FlowSpeakerDiarizer.shared.segments(
                        samples: samples, speakers: FlowFilesSettings.speakerCount)
                    let aligned = FlowSpeakerAligner.turns(words: timed.words, segments: segments)
                    if Set(aligned.map(\.speaker)).count > 1 { turns = aligned }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logger.error("Speaker detection failed, keeping plain transcript: \(error, privacy: .public)")
                }
            } else {
                text = try await serviceRegistry.transcribe(
                    audioURL: permanentURL,
                    model: currentModel,
                    context: transcriptionConfiguration.requestContext
                )
            }
            let transcriptionDuration = Date().timeIntervalSince(transcriptionStart)
            text = TranscriptionOutputFilter.filter(text)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)

            let modeMetadata = transcriptionConfiguration.metadata
            let formattingConfiguration = ModeRuntimeResolver.transcriptionFormattingConfiguration(mode: mode)

            var extras = FlowFileExtras()
            if !turns.isEmpty {
                for i in turns.indices {
                    turns[i].text = WordReplacementService.shared.applyReplacements(
                        to: TranscriptionOutputFilter.filter(turns[i].text), using: modelContext)
                }
                extras.turns = turns
                text = extras.labeledTranscript(cleaned: false)
            } else {
                if formattingConfiguration.isTextFormattingEnabled {
                    text = ParagraphFormatter.format(text)
                }
                text = WordReplacementService.shared.applyReplacements(to: text, using: modelContext)
            }
            let cleanedText = text
            try Task.checkCancellation()

            // Handle enhancement if enabled
            var transcription: Transcription

            let enhancementConfiguration = engine.enhancementService
                .flatMap { enhancementService in
                    enhancementService.getAIService().map { aiService in
                        ModeRuntimeResolver.currentEnhancementConfiguration(
                            mode: mode,
                            enhancementService: enhancementService,
                            aiService: aiService
                        )
                    }
                }

            if !item.skipEnhancement,
                let enhancementService = engine.enhancementService,
                let enhancementConfiguration,
                enhancementConfiguration.isEnabled,
                enhancementService.isConfigured(for: enhancementConfiguration)
            {
                item.status = .processing(phase: .enhancing)
                do {
                    let enhancementResult: AIEnhancementResult
                    if extras.hasSpeakers {
                        // Clean each speaker turn on its own so speakers never get merged.
                        let cleanupStart = Date()
                        var sample: AIEnhancementResult?
                        for i in extras.turns.indices {
                            try Task.checkCancellation()
                            let raw = extras.turns[i].text
                            guard raw.split(whereSeparator: \.isWhitespace).count >= 4 else { continue }
                            if let result = try? await enhancementService.enhance(raw, configuration: enhancementConfiguration) {
                                extras.turns[i].cleaned = result.text
                                if sample == nil { sample = result }
                            }
                        }
                        enhancementResult = AIEnhancementResult(
                            text: extras.labeledTranscript(cleaned: true),
                            duration: Date().timeIntervalSince(cleanupStart),
                            promptName: sample?.promptName,
                            systemMessage: sample?.systemMessage,
                            userMessage: sample?.userMessage)
                    } else {
                        enhancementResult = try await enhancementService.enhance(
                            text,
                            configuration: enhancementConfiguration
                        )
                    }
                    transcription = Transcription(
                        text: cleanedText,
                        duration: duration,
                        enhancedText: enhancementResult.text,
                        audioFileURL: permanentURL.absoluteString,
                        transcriptionModelName: currentModel.displayName,
                        aiEnhancementModelName: enhancementConfiguration.modelName
                            ?? enhancementConfiguration.provider?.defaultModel,
                        promptName: enhancementResult.promptName
                            ?? enhancementConfiguration.prompt?.title,
                        transcriptionDuration: transcriptionDuration,
                        enhancementDuration: enhancementResult.duration,
                        aiRequestSystemMessage: enhancementResult.systemMessage,
                        aiRequestUserMessage: enhancementResult.userMessage,
                        modeName: modeMetadata.name,
                        modeEmoji: modeMetadata.emoji
                    )
                } catch {
                    let failureMessage = EnhancementFailureFormatter.message(for: error)
                    transcription = Transcription(
                        text: cleanedText,
                        duration: duration,
                        enhancedText: failureMessage,
                        audioFileURL: permanentURL.absoluteString,
                        transcriptionModelName: currentModel.displayName,
                        aiEnhancementModelName: enhancementConfiguration.modelName
                            ?? enhancementConfiguration.provider?.defaultModel,
                        promptName: enhancementConfiguration.prompt?.title,
                        transcriptionDuration: transcriptionDuration,
                        modeName: modeMetadata.name,
                        modeEmoji: modeMetadata.emoji
                    )
                }
            } else {
                transcription = Transcription(
                    text: cleanedText,
                    duration: duration,
                    audioFileURL: permanentURL.absoluteString,
                    transcriptionModelName: currentModel.displayName,
                    promptName: nil,
                    transcriptionDuration: transcriptionDuration,
                    modeName: modeMetadata.name,
                    modeEmoji: modeMetadata.emoji
                )
            }

            modelContext.insert(transcription)
            try modelContext.save()
            if extras.hasSpeakers { FlowFileExtrasStore.save(extras, for: transcription.id) }
            // Flow Files listens for this to mark the job finished. Posted before the
            // generic notifications so the transcription id is already known to be a
            // file transcription when history observers react.
            postFileFinished(item: item, transcriptionID: transcription.id, error: nil)
            NotificationCenter.default.post(name: .transcriptionCreated, object: transcription)
            NotificationCenter.default.post(name: .transcriptionCompleted, object: transcription)

            item.transcription = transcription
            item.status = .completed
            lastCompletedItemId = item.id

        } catch {
            if Task.isCancelled || error is CancellationError {
                item.status = .pending
            } else {
                logger.error("Transcription error: \(error, privacy: .public)")
                item.status = .failed(message: error.localizedDescription)
                postFileFinished(item: item, transcriptionID: nil, error: error.localizedDescription)
            }
        }

        await serviceRegistry.cleanup()
    }

    private func postFileFinished(item: AudioFileQueueItem, transcriptionID: UUID?, error: String?) {
        var userInfo: [String: Any] = ["itemID": item.id]
        if let transcriptionID { userInfo["transcriptionID"] = transcriptionID }
        if let error { userInfo["error"] = error }
        NotificationCenter.default.post(name: .flowFileTranscriptionFinished, object: nil, userInfo: userInfo)
    }
}

enum AudioImportError: Error, LocalizedError {
    case noAudioTrack

    var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            return String(localized: "This file has no audio")
        }
    }
}

enum TranscriptionError: Error, LocalizedError {
    case noModelSelected
    case transcriptionCancelled

    var errorDescription: String? {
        switch self {
        case .noModelSelected:
            return String(localized: "No transcription model selected")
        case .transcriptionCancelled:
            return String(localized: "Transcription was cancelled")
        }
    }
}
