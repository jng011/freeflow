import Foundation
import os

/// Encapsulates a single recording-to-transcription lifecycle (streaming or file-based).
@MainActor
protocol TranscriptionSession: AnyObject {
    /// Prepares the session. Returns an audio chunk callback for streaming, or nil for file-based.
    func prepare(configuration: TranscriptionRuntimeConfiguration) async throws -> ((Data) -> Void)?

    /// Called after recording stops. Returns the final transcribed text.
    func transcribe(audioURL: URL) async throws -> String

    /// Cancel the session and clean up resources.
    func cancel()
}

/// A session that can clean up text while the person is still talking. The engine sets `liveCleaner`
/// before `prepare` (when AI cleanup is on); the pipeline reads `liveCleanupResult()` after stop to
/// paste the pre-cleaned prefix plus a freshly cleaned tail instead of cleaning the whole message.
@MainActor
protocol LiveCleanupProviding: AnyObject {
    var liveCleaner: FlowLiveCleanup.Cleaner? { get set }
    func liveCleanupResult() async -> (cleanedPrefix: String, rawRemainder: String)?
}

// MARK: - File-Based Session

/// File-based session: records to file, uploads after stop.
@MainActor
final class FileTranscriptionSession: TranscriptionSession {
    private let service: TranscriptionService
    private var model: (any TranscriptionModel)?
    private var context: TranscriptionRequestContext = .currentDefaults

    init(service: TranscriptionService) {
        self.service = service
    }

    func prepare(configuration: TranscriptionRuntimeConfiguration) async throws -> ((Data) -> Void)? {
        self.model = configuration.model
        self.context = configuration.requestContext.scoped(to: configuration.model)
        return nil
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard let model = model else {
            throw FreeFlowEngineError.transcriptionFailed
        }
        return try await service.transcribe(audioURL: audioURL, model: model, context: context)
    }

    func cancel() {
        // No-op for file-based transcription
    }
}

// MARK: - Streaming Session

/// Streaming session with automatic fallback to file-based upload on failure.
@MainActor
final class StreamingTranscriptionSession: TranscriptionSession, LiveCleanupProviding {
    private let streamingService: StreamingTranscriptionService
    private let fallbackService: TranscriptionService
    private var model: (any TranscriptionModel)?
    private var context: TranscriptionRequestContext = .currentDefaults
    private var streamingFailed = false
    private var startupTask: Task<Void, Never>?
    private var startupTaskID: UUID?
    private let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "StreamingTranscriptionSession")

    /// Set by the engine when AI cleanup is on, before `prepare`; enables live cleanup during speech.
    var liveCleaner: FlowLiveCleanup.Cleaner?
    private var liveCleanup: FlowLiveCleanup?
    private var lastFinalText: String?

    init(streamingService: StreamingTranscriptionService, fallbackService: TranscriptionService) {
        self.streamingService = streamingService
        self.fallbackService = fallbackService
    }

    func prepare(configuration: TranscriptionRuntimeConfiguration) async throws -> ((Data) -> Void)? {
        let model = configuration.model
        let context = configuration.requestContext.scoped(to: model)

        self.model = model
        self.context = context
        logger.notice("Streaming session prepare model=\(model.displayName, privacy: .public)")

        // Clean settled sentences while the user keeps talking, so only a short tail is left at stop.
        if let liveCleaner {
            let live = FlowLiveCleanup(cleaner: liveCleaner)
            liveCleanup = live
            streamingService.onStableSegment = { [weak live] segment in
                live?.receive(segment)
            }
        }

        // Return callback immediately; WebSocket connects in background
        let service = streamingService
        let callback: (Data) -> Void = { [weak service] data in
            service?.sendAudioChunk(data)
        }

        startupTask?.cancel()
        let taskID = UUID()
        startupTaskID = taskID
        startupTask = Task { [weak self] in
            guard let self = self else { return }
            defer {
                if self.startupTaskID == taskID {
                    self.startupTask = nil
                    self.startupTaskID = nil
                }
            }
            guard !Task.isCancelled else { return }

            do {
                let start = Date()
                try await self.streamingService.startStreaming(model: model, context: context)
                guard !Task.isCancelled else {
                    self.streamingService.cancel()
                    return
                }
                self.logger.notice(
                    "Streaming session connected model=\(model.displayName, privacy: .public) elapsed=\(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public)s"
                )
            } catch is CancellationError {
                self.streamingService.cancel()
            } catch {
                guard !Task.isCancelled else { return }
                let desc = error.localizedDescription
                self.logger.error("❌ Failed to start streaming, will fall back to batch: \(desc, privacy: .public)")
                self.streamingFailed = true
            }
        }

        return callback
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard let model = model else {
            throw FreeFlowEngineError.transcriptionFailed
        }

        if !streamingFailed {
            do {
                let start = Date()
                logger.notice("Streaming stop/transcribe started model=\(model.displayName, privacy: .public)")
                let result = try await streamingService.stopAndFinalize()
                switch result {
                case .finalized(let text):
                    logger.notice(
                        "Streaming transcript received elapsed=\(Date().timeIntervalSince(start), format: .fixed(precision: 3), privacy: .public)s chars=\(text.count, privacy: .public)"
                    )
                    lastFinalText = text
                    return text
                case .requiresBatchFallback:
                    logger.notice("Streaming provider requested full batch transcription")
                }
            } catch {
                logger.error("❌ Streaming failed, falling back to batch: \(error, privacy: .public)")
                startupTask?.cancel()
                startupTask = nil
                startupTaskID = nil
                streamingService.cancel()
            }
        } else {
            startupTask?.cancel()
            startupTask = nil
            startupTaskID = nil
            streamingService.cancel()
        }

        let fallbackStart = Date()
        logger.notice(
            "Using batch fallback for \(model.displayName, privacy: .public) file=\(audioURL.lastPathComponent, privacy: .public)"
        )
        let text = try await fallbackService.transcribe(audioURL: audioURL, model: model, context: context)
        logger.notice(
            "Batch fallback completed elapsed=\(Date().timeIntervalSince(fallbackStart), format: .fixed(precision: 3), privacy: .public)s chars=\(text.count, privacy: .public)"
        )
        return text
    }

    /// Cleaned-so-far text plus the still-to-clean tail, when live cleanup kept up with speech.
    /// Returns nil (so the pipeline runs the normal full cleanup) when nothing was pre-cleaned, the
    /// locked prefix drifted from the final transcript, or streaming fell back to batch.
    func liveCleanupResult() async -> (cleanedPrefix: String, rawRemainder: String)? {
        guard let liveCleanup, !streamingFailed, streamingService.stabilizationIntact,
            let finalText = lastFinalText
        else { return nil }
        let stable = streamingService.stableEmittedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTrimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail: String
        if stable.isEmpty {
            // Nothing locked during speech (e.g. a short one-sentence dictation): no gain, run full.
            return nil
        } else if finalTrimmed == stable {
            tail = ""
        } else if finalTrimmed.hasPrefix(stable) {
            tail = String(finalTrimmed.dropFirst(stable.count))
        } else {
            // Locked prefix no longer matches the final transcript; fall back to full cleanup.
            return nil
        }
        return await liveCleanup.finish(tail: tail)
    }

    func cancel() {
        startupTask?.cancel()
        startupTask = nil
        startupTaskID = nil
        streamingService.onStableSegment = nil
        liveCleanup = nil
        streamingService.cancel()
    }
}
