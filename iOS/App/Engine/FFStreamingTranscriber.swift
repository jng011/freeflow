import FluidAudio
import Foundation
import os

/// Append-only 16 kHz mono Float32 audio of one segment. The audio thread appends (FFSegmentTap);
/// the main actor reads slices. Nothing is ever dropped before the segment ends, so a segment that
/// starts while Parakeet is still loading keeps every sample for the model to catch up on.
final class FFSampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float]
    let maxSamples: Int

    init(prefill: [Float] = [], maxSamples: Int) {
        self.maxSamples = maxSamples
        samples = prefill
        samples.reserveCapacity(16_000 * 30)
    }

    /// Called on the audio thread. Drops audio past `maxSamples`.
    func append(_ chunk: [Float]) {
        lock.lock(); defer { lock.unlock() }
        let room = maxSamples - samples.count
        guard room > 0 else { return }
        if chunk.count <= room { samples.append(contentsOf: chunk) } else { samples.append(contentsOf: chunk.prefix(room)) }
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return samples.count
    }

    var isFull: Bool { count >= maxSamples }

    var duration: TimeInterval { Double(count) / 16_000 }

    /// Samples from `start` (absolute index) to the end; empty when `start` is past the end.
    func slice(from start: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let s = max(0, start)
        guard s < samples.count else { return [] }
        return Array(samples[s...])
    }

    func all() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return samples
    }

    /// Samples `[start, end)` (clamped).
    func slice(from start: Int, to end: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let s = max(0, start), e = min(samples.count, end)
        guard s < e else { return [] }
        return Array(samples[s..<e])
    }

    /// RMS of each `window`-sample block in `[start, end)`.
    func windowRMS(from start: Int, to end: Int, window: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        var out: [Float] = []
        var i = max(0, start)
        let e = min(samples.count, end)
        while i + window <= e {
            var sum: Float = 0
            for j in i..<(i + window) { sum += samples[j] * samples[j] }
            out.append((sum / Float(window)).squareRoot())
            i += window
        }
        return out
    }
}

/// Streams one segment into Parakeet while the person talks, the way the Mac app's
/// FluidAudioStreamingProvider does, but only for Ultra and only past `streamingMinimumSeconds` (shorter
/// segments, and every Small segment, get one whole-segment pass at stop). Every second (longer when passes
/// are slow) it re-transcribes the audio after the last confirmed word, and FFWordAgreement confirms words that stayed the same over several passes
/// (at sentence boundaries). While Parakeet is still loading it just waits; the first pass after the
/// load catches up on the whole backlog. At stop only the unconfirmed tail is left to transcribe.
///
///     let s = FFStreamingTranscriber(buffer: buffer, parakeet: .shared)
///     s.onConfirmed = { liveCleanup.receive($0) }
///     s.start()
///     let out = try await s.finish(loadTimeout: 120) { /* now waiting for the model */ }
@MainActor
final class FFStreamingTranscriber {
    struct Output {
        /// Full raw transcript.
        var text: String
        /// Confirmed text handed to `onConfirmed` during speech (a prefix of `text`), "" when none.
        var stable: String
        /// `text` after `stable` (what live cleanup still has to clean).
        var tail: String
        var stats = Stats()
    }

    /// Where the time went (for FFTiming).
    struct Stats {
        var passes = 0
        var passMs = 0
        /// Stop -> the streaming pass that was still running finished.
        var drainMs = 0
        /// Stop -> model in memory (0 when already loaded).
        var modelWaitMs = 0
        var finalMs = 0
        var finalWhole = true
        /// The text came from a speculative pass made during the pause before the stop (no pass at stop).
        var speculative = false
    }

    /// Streaming passes run only for Ultra, and only once the segment is longer than this. Below it one
    /// whole-segment pass at stop is cheap (Ultra on the Neural Engine, Small at all lengths), more accurate,
    /// and nothing competes with it for the CPU / Neural Engine or with cleanup. From 10 s on, streaming
    /// confirms words while the person talks, so live cleanup cleans finished sentences before the stop and
    /// only the tail is left to transcribe and clean.
    static let streamingMinimumSeconds: TimeInterval = 10

    let buffer: FFSampleBuffer
    /// Each newly confirmed chunk of transcript, during speech.
    var onConfirmed: ((String) -> Void)?
    /// A speculative whole-segment transcript made while the person paused (see "Speculation"); the engine
    /// may start cleaning it so a stop right after the pause has the text ready.
    var onSpeculation: ((String) -> Void)?
    /// The person talked again after a speculation: it is void.
    var onSpeculationVoid: (() -> Void)?

    private let parakeet: FFParakeet
    private let agreement = FFWordAgreement()
    private let config = FFAgreementConfig()
    private let log = Logger(subsystem: FFConstants.logSubsystem, category: "Streaming")
    private var loop: Task<Void, Never>?
    private var confirmed: [String] = []
    private var lastPassSampleCount = 0
    private var cancelled = false
    private var stats = Stats()
    private var lastPassSeconds: Double = 0
    /// Speculation: (samples covered, text) of the last speculative pass.
    private var speculation: (samples: Int, text: String)?
    private var peakWindowRMS: Float = 0
    private var peakScanned = 0

    private static let sampleRate = 16_000.0
    private static let minimumSamples = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
    /// The Mac falls back to one whole-segment pass when fewer chunks were confirmed while talking:
    /// short dictations are more accurate with full context, and fast anyway.
    private static let minimumConfirmedForStreamingFinalization = 3
    /// Synthetic decoder padding so short tails and final punctuation come out (Mac value).
    private static let tailPadding = [Float](repeating: 0, count: 16_000)

    init(buffer: FFSampleBuffer, parakeet: FFParakeet) {
        self.buffer = buffer
        self.parakeet = parakeet
    }

    var stableText: String { confirmed.joined(separator: " ") }

    /// Starts the pass loop. Passes run only once Parakeet is loaded.
    func start() {
        guard loop == nil, !cancelled else { return }
        let interval = config.transcribeIntervalSeconds
        loop = Task { [weak self] in
            var lastPass = Date()
            while !Task.isCancelled {
                // A short tick so a pause is noticed quickly (speculation); streaming passes keep their own
                // pace and back off when slow so they never take most of the device's time.
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { break }
                if Date().timeIntervalSince(lastPass) >= max(interval, self.lastPassSeconds * 2) {
                    await self.runPass()
                    lastPass = Date()
                }
                guard !Task.isCancelled else { break }
                await self.speculate()
            }
        }
    }

    /// Stops streaming without a result.
    func cancel() {
        cancelled = true
        loop?.cancel()
        loop = nil
        onConfirmed = nil
        onSpeculation = nil
        onSpeculationVoid = nil
    }

    /// Ends streaming (the buffer must be complete) and returns the transcript. Waits up to `loadTimeout`
    /// for Parakeet when it isn't loaded yet, calling `onWaitingForModel` first.
    /// `onModelReady` runs once the model is in memory, right before the final pass.
    func finish(
        loadTimeout: TimeInterval, onWaitingForModel: () -> Void, onModelReady: () -> Void = {}
    ) async throws -> Output {
        let stopAt = Date()
        loop?.cancel()
        if let loop {
            await loop.value  // a pass in flight can't be interrupted; never run two at once
            stats.drainMs = FFTiming.ms(stopAt)
        }
        loop = nil
        let manager: AsrManager
        if let loaded = parakeet.loadedManager {
            manager = loaded
        } else {
            onWaitingForModel()
            let waitStart = Date()
            manager = try await parakeet.waitUntilLoaded(timeout: loadTimeout)
            stats.modelWaitMs = FFTiming.ms(waitStart)
        }
        guard !cancelled else { return Output(text: "", stable: "", tail: "", stats: stats) }
        onModelReady()

        if confirmed.count < Self.minimumConfirmedForStreamingFinalization {
            if let spec = speculation, isSilent(from: spec.samples, to: buffer.count) {
                // Nothing but silence since the speculative pass: its text is the whole segment's text.
                stats.finalMs = 0
                stats.finalWhole = true
                stats.speculative = true
                log.info(
                    "final: speculative pass reused (\(Double(spec.samples) / Self.sampleRate, format: .fixed(precision: 1))s of \(self.buffer.duration, format: .fixed(precision: 1))s, rest silent)"
                )
                return Output(text: spec.text, stable: "", tail: spec.text, stats: stats)
            }
            let started = Date()
            let text = try await FFParakeet.transcribe(manager, buffer.all()).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            stats.finalMs = FFTiming.ms(started)
            stats.finalWhole = true
            log.info(
                "final: whole segment \(self.buffer.duration, format: .fixed(precision: 1))s in \(Date().timeIntervalSince(started), format: .fixed(precision: 2))s (confirmed chunks \(self.confirmed.count), passes \(self.stats.passes))"
            )
            return Output(text: text, stable: "", tail: text, stats: stats)
        }

        let started = Date()
        let remainder = buffer.slice(from: seekSample)
        var tail = ""
        if !remainder.isEmpty {
            tail = try await FFParakeet.transcribe(manager, remainder + Self.tailPadding).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        stats.finalMs = FFTiming.ms(started)
        stats.finalWhole = false
        let stable = stableText
        let text = [stable, tail].filter { !$0.isEmpty }.joined(separator: " ")
        log.info(
            "final: tail \(Double(remainder.count) / Self.sampleRate, format: .fixed(precision: 1))s of \(self.buffer.duration, format: .fixed(precision: 1))s in \(Date().timeIntervalSince(started), format: .fixed(precision: 2))s"
        )
        return Output(text: text, stable: stable, tail: tail, stats: stats)
    }

    /// Re-transcribes the whole segment with `manager` (after Small was moved to the CPU).
    func retranscribeWhole(with manager: AsrManager) async throws -> Output {
        let started = Date()
        let text = try await FFParakeet.transcribe(manager, buffer.all()).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        stats.finalMs += FFTiming.ms(started)
        stats.finalWhole = true
        return Output(text: text, stable: "", tail: text, stats: stats)
    }

    // MARK: Speculation

    /*
     Speculation (segments that end with one whole-segment pass: Small, and Ultra below
     `streamingMinimumSeconds`): people pause before they tap stop. Once the last `speculationPause` of audio is
     silent, the audio so far is transcribed in the background. If only silence follows until the stop, that
     text IS the result and no pass runs at the stop; the engine may already have cleaned it. Any sound after
     the pass voids it. Silence = every 50 ms block below 10% of the segment's loudest block (clamped to
     0.004...0.015 RMS), so a quiet last word is never cut off.
     */
    static let speculationPause: TimeInterval = 0.5
    /// Ultra segments that confirmed fewer than `minimumConfirmedForStreamingFinalization` chunks end with a
    /// whole-segment pass anyway, so speculating during a pause only moves that pass earlier. The cap keeps a
    /// very long dictation from re-running multi-second whole passes at every pause. (Was 30 s: a 57 s Ultra
    /// dictation then ran its 3.6 s whole pass after the stop, 7.2 s stop -> text in the simulator.)
    static let speculationMaxUltraSeconds: TimeInterval = 120
    private static let silenceWindow = 800  // 50 ms

    private func silenceThreshold() -> Float {
        let total = buffer.count
        if total > peakScanned {
            for r in buffer.windowRMS(from: peakScanned, to: total, window: Self.silenceWindow) {
                peakWindowRMS = max(peakWindowRMS, r)
            }
            peakScanned = total - (total - peakScanned) % Self.silenceWindow
        }
        return min(0.015, max(0.004, peakWindowRMS * 0.1))
    }

    private func isSilent(from start: Int, to end: Int) -> Bool {
        guard end > start else { return true }
        let threshold = silenceThreshold()
        let blocks = buffer.windowRMS(from: start, to: end, window: Self.silenceWindow)
        // A partial last block (< 50 ms) is checked too.
        let covered = start + blocks.count * Self.silenceWindow
        let rest = buffer.windowRMS(from: covered, to: end, window: max(1, end - covered))
        return (blocks + rest).allSatisfy { $0 < threshold }
    }

    private func speculate() async {
        guard !cancelled, let manager = parakeet.loadedManager else { return }
        let total = buffer.count
        // Segments that will finish with confirmed text + tail don't need it; nor very long Ultra segments
        // (a whole pass each pause would compete with the streaming passes).
        if confirmed.count >= Self.minimumConfirmedForStreamingFinalization { return }
        if parakeet.loadedModel == .ultra, Double(total) / Self.sampleRate >= Self.speculationMaxUltraSeconds { return }
        if let spec = speculation {
            if isSilent(from: spec.samples, to: total) { return }  // still valid
            speculation = nil
            onSpeculationVoid?()
        }
        let pause = Int(Self.speculationPause * Self.sampleRate)
        guard total >= Self.minimumSamples + pause, isSilent(from: total - pause, to: total),
            !isSilent(from: 0, to: total - pause)
        else { return }
        let started = Date()
        do {
            // Its own task: a stop that cancels the loop mid-pass still gets this pass's result (finish() waits
            // for the loop, and the loop for this), instead of throwing it away.
            let audio = buffer.slice(from: 0, to: total)
            let pass = Task { try await FFParakeet.transcribe(manager, audio).text }
            let text = try await pass.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cancelled, !text.isEmpty else { return }
            // Sound arrived while the pass ran: don't offer it.
            guard isSilent(from: total, to: buffer.count) else { return }
            speculation = (total, text)
            log.info(
                "speculative pass: \(Double(total) / Self.sampleRate, format: .fixed(precision: 1))s in \(Date().timeIntervalSince(started), format: .fixed(precision: 2))s"
            )
            onSpeculation?(text)
        } catch {
            return
        }
    }

    // MARK: Passes

    /// Start of the first unconfirmed word, as an absolute sample index.
    private var seekSample: Int {
        let seekTime = agreement.hypothesisStartTime > 0 ? agreement.hypothesisStartTime : agreement.confirmedEndTime
        return max(0, Int(seekTime * Self.sampleRate))
    }

    private func runPass() async {
        guard !cancelled, let manager = parakeet.loadedManager, parakeet.loadedModel == .ultra else { return }
        let total = buffer.count
        guard Double(total) / Self.sampleRate >= Self.streamingMinimumSeconds else { return }
        guard total - lastPassSampleCount >= Self.minimumSamples, total >= Self.minimumSamples else { return }
        let seek = seekSample
        let slice = buffer.slice(from: seek)
        guard slice.count >= Self.minimumSamples else { return }
        let passStart = Date()
        defer {
            lastPassSeconds = Date().timeIntervalSince(passStart)
            stats.passes += 1
            stats.passMs += FFTiming.ms(passStart)
        }
        do {
            let result = try await FFParakeet.transcribe(manager, slice + Self.tailPadding)
            guard !cancelled else { return }
            lastPassSampleCount = total
            guard let timings = result.tokenTimings, !timings.isEmpty else {
                #if DEBUG
                log.debug("pass: no token timings (\(result.text.count) chars)")
                #endif
                return
            }
            let words = FFWordAgreement.mergeTokensToWords(timings, timeOffset: Double(seek) / Self.sampleRate)
            let outcome = agreement.processTranscriptionResult(words: words, resultConfidence: result.confidence)
            #if DEBUG
            log.debug(
                "pass: seek \(Double(seek) / Self.sampleRate, format: .fixed(precision: 1))s of \(Double(total) / Self.sampleRate, format: .fixed(precision: 1))s, \(words.count) words, conf \(result.confidence, format: .fixed(precision: 2)), confirmed \(outcome.newlyConfirmedText.isEmpty ? "-" : "yes", privacy: .public)"
            )
            #endif
            let newly = outcome.newlyConfirmedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newly.isEmpty {
                confirmed.append(newly)
                onConfirmed?(newly)
            }
        } catch is CancellationError {
            // finish() cancelled the loop mid-pass; the final pass covers this audio.
        } catch {
            log.error("pass failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Port of the Mac app's FlowLiveCleanup: cleans confirmed text while the person is still talking.
/// Confirmed text is buffered until it ends a sentence and has enough words, then cleaned with the last
/// ~500 characters of already-cleaned text as context. At stop only the remainder is left. Any failure
/// turns it off for this dictation and the normal full cleanup runs.
@MainActor
final class FFLiveCleanup {
    typealias Cleaner = (_ text: String, _ preceding: String) async -> String?

    private static let minimumWords = 12
    private static let contextCharacters = 500

    private let cleaner: Cleaner
    private var pendingRaw = ""
    private var cleanedParts: [String] = []
    private var chain: Task<Void, Never>?
    private var failed = false

    init(cleaner: @escaping Cleaner) {
        self.cleaner = cleaner
    }

    func receive(_ locked: String) {
        guard !failed else { return }
        pendingRaw = pendingRaw.isEmpty ? locked : pendingRaw + " " + locked
        let trimmed = pendingRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FFWordCounter.count(in: trimmed) >= Self.minimumWords, let last = trimmed.last, ".?!".contains(last)
        else { return }
        let raw = trimmed
        pendingRaw = ""
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            guard let self, !self.failed else { return }
            // Deterministic first, like the final pass: no fillers ("Um,"), and an explicit "scratch that"
            // applied here instead of hoping the on-device model catches it. A chunk that opens with the
            // command takes back the last sentence already cleaned.
            var piece = FFTranscriptFilter.filter(raw)
            if let crossed = FFBacktrack.applyAcrossBoundary(
                cleanedStart: self.cleanedParts.joined(separator: " "), rawRest: piece)
            {
                self.cleanedParts = crossed.start.isEmpty ? [] : [crossed.start]
                piece = crossed.rest
            }
            piece = FFBacktrack.apply(to: piece)
            // Everything in the chunk was taken back: nothing to add (not a failure).
            guard !piece.isEmpty else { return }
            let preceding = String(self.cleanedParts.joined(separator: " ").suffix(Self.contextCharacters))
            let cleaned = await self.cleaner(piece, preceding)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let cleaned, !cleaned.isEmpty { self.cleanedParts.append(cleaned) } else { self.failed = true }
        }
    }

    /// Waits briefly for in-flight cleanup. Returns the cleaned text so far and the raw text still to
    /// clean, or nil when the normal full cleanup should run.
    func finish(tail: String, timeout: TimeInterval) async -> (cleanedPrefix: String, rawRemainder: String)? {
        if let chain {
            // A hard deadline: whichever finishes first resumes the continuation. (A task group would
            // wait for the chain anyway, since awaiting a Task's value ignores cancellation.)
            let gate = FFDeadlineRace()
            let finished = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                gate.set(continuation)
                Task.detached {
                    await chain.value
                    gate.resume(true)
                }
                let timer = Task.detached {
                    try? await Task.sleep(for: .seconds(max(0, timeout)))
                    gate.resume(false)
                }
                gate.onFinish { timer.cancel() }
            }
            if !finished { failed = true }
        }
        guard !failed, !cleanedParts.isEmpty else { return nil }
        let remainder = [pendingRaw, tail]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return (cleanedParts.joined(separator: " "), remainder)
    }
}

/// Resume-once race between the live-cleanup chain and a deadline (same pattern as FFLoadRace).
private final class FFDeadlineRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false
    private var finishHandler: (@Sendable () -> Void)?

    func set(_ c: CheckedContinuation<Bool, Never>) {
        lock.lock(); defer { lock.unlock() }
        continuation = c
    }

    /// Runs `handler` once the race is decided (immediately if it already is).
    func onFinish(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            handler()
            return
        }
        finishHandler = handler
        lock.unlock()
    }

    func resume(_ value: Bool) {
        lock.lock()
        guard !finished, let c = continuation else {
            lock.unlock()
            return
        }
        finished = true
        continuation = nil
        let handler = finishHandler
        finishHandler = nil
        lock.unlock()
        c.resume(returning: value)
        handler?()
    }
}
