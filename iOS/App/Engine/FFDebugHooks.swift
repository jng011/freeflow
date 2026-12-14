#if DEBUG
import AVFoundation
import Foundation
import os
import UIKit

/// DEBUG-only test hooks (compiled out of Release).
///
/// - Test audio: the session feeds a wav into each segment instead of the mic (paced by the mic clock,
///   then silence), so streaming, the Parakeet load wait and cleanup all run for real. Source, first hit:
///   `FF_TEST_AUDIO=<wav path>` (environment variable, or launch argument `-FF_TEST_AUDIO <path>`), then
///   the App Group key `ff.debug.testAudio` (absolute path or a file name in the group container).
///   Launching with FF_TEST_AUDIO writes the group key so later launches without the variable (e.g. the
///   keyboard's bounce URL) keep using it; launching with `FF_TEST_AUDIO=` (empty) clears it.
/// - `freeflow://debug/dictate?hold=<s>` simulates the keyboard with a live session: `start` command,
///   wait `hold` seconds (default 1.5), `stop`, log the result.
/// - `freeflow://debug/bounce?hold=<s>` simulates the keyboard's bounce: writes a pending start and opens
///   `freeflow://session?start=<id>` handling in-process (session + segment at once, Parakeet loading in
///   the background), then `stop` after `hold` seconds and logs the states and the result.
/// - Model: `model=ultra|small` on any debug URL (e.g. `freeflow://debug/dictate?hold=8&model=small`) picks
///   that Parakeet model first, like the Settings picker (a running session swaps in the background; the
///   segment waits for the load). `freeflow://debug/model?model=small` only picks it. Launch argument
///   `-FF_MODEL small` (or env FF_MODEL) picks it at launch. The model must already be on disk.
/// - `freeflow://debug/handoff[?orphan=1]` simulates the keyboard's hand-off of a recording it couldn't
///   transcribe itself (test audio -> stream file -> `freeflow://session?transcribe=<id>`), or with
///   `orphan=1` one left for the next session start; logs the result and the history count.
/// - `freeflow://debug/end` sends the keyboard's `end` command (ends the session).
/// - Launch arguments `-FF_AUTORUN "bounce?hold=9&model=small" -FF_RUNS 3 -FF_GAP 21` run a debug URL
///   in-process after launch (simctl openurl shows an "Open in Free Flow?" prompt each time).
enum FFDebugHooks {
    static let groupKey = FFConstants.Keys.debugTestAudio
    private static let log = Logger(subsystem: FFConstants.logSubsystem, category: "Debug")

    /// FF_TEST_AUDIO from the environment or launch arguments; "" means "explicitly cleared".
    private static var launchValue: String? {
        if let env = ProcessInfo.processInfo.environment["FF_TEST_AUDIO"] { return env }
        return UserDefaults.standard.string(forKey: "FF_TEST_AUDIO")
    }

    /// Resolved test audio path, or nil to use the mic.
    static var testAudioPath: String? {
        let value: String?
        if let launch = launchValue {
            value = launch
        } else {
            value = FFGroup.defaults.string(forKey: groupKey)
        }
        guard let value, !value.isEmpty else { return nil }
        let path = value.hasPrefix("/") ? value : FFGroup.fileURL(value).path
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }

    /// Called once at launch: persists (or clears) the launch value in the group key, and applies FF_MODEL.
    static func configureAtLaunch() {
        let model = ProcessInfo.processInfo.environment["FF_MODEL"] ?? UserDefaults.standard.string(forKey: "FF_MODEL")
        if let model, let choice = FFParakeetModel(rawValue: model) {
            FFSettings.parakeetModel = choice.rawValue
            log.info("model at launch: \(choice.rawValue, privacy: .public)")
            Task { @MainActor in FFParakeet.shared.reloadSelection() }
        }
        // -FF_AUTORUN "bounce?hold=9&model=small" [-FF_RUNS 3] [-FF_GAP 12]: runs that debug URL in-process
        // after launch (no "Open in Free Flow?" prompt), FF_RUNS times, FF_GAP seconds apart (simulator timing).
        if let auto = UserDefaults.standard.string(forKey: "FF_AUTORUN"), !auto.isEmpty,
            let url = URL(string: "freeflow://debug/\(auto)")
        {
            let runs = max(1, UserDefaults.standard.integer(forKey: "FF_RUNS"))
            let gap = UserDefaults.standard.double(forKey: "FF_GAP")
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                for i in 0..<runs {
                    log.info("autorun \(i + 1)/\(runs): \(url.absoluteString, privacy: .public)")
                    _ = handle(url: url)
                    try? await Task.sleep(for: .seconds(gap > 0 ? gap : 20))
                }
            }
        }
        guard let launch = launchValue else { return }
        if launch.isEmpty {
            FFGroup.defaults.removeObject(forKey: groupKey)
        } else {
            FFGroup.defaults.set(launch, forKey: groupKey)
            log.info("test audio: \(launch, privacy: .public)")
        }
    }

    /// 16 kHz mono Float32 samples of the test file, or nil when no test audio is configured.
    static func testSamples() -> [Float]? {
        guard let path = testAudioPath else { return nil }
        let url = URL(fileURLWithPath: path)
        do {
            let file = try AVAudioFile(forReading: url)
            let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
            else { return nil }
            try file.read(into: inBuf)
            if file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
                file.processingFormat.commonFormat == .pcmFormatFloat32, let d = inBuf.floatChannelData
            {
                return Array(UnsafeBufferPointer(start: d[0], count: Int(inBuf.frameLength)))
            }
            guard let conv = AVAudioConverter(from: file.processingFormat, to: out) else { return nil }
            let cap = AVAudioFrameCount(Double(inBuf.frameLength) * 16_000 / file.processingFormat.sampleRate + 1024)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: cap) else { return nil }
            var fed = false
            var err: NSError?
            _ = conv.convert(to: outBuf, error: &err) { _, status in
                if fed { status.pointee = .endOfStream; return nil }
                fed = true
                status.pointee = .haveData
                return inBuf
            }
            guard err == nil, let d = outBuf.floatChannelData else { return nil }
            return Array(UnsafeBufferPointer(start: d[0], count: Int(outBuf.frameLength)))
        } catch {
            log.error("test audio read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Handles `freeflow://debug/...`. Returns true when the URL was a debug URL.
    @MainActor
    static func handle(url: URL) -> Bool {
        guard url.scheme?.lowercased() == FFConstants.urlScheme, url.host?.lowercased() == "debug" else { return false }
        if url.path.lowercased().hasPrefix("/rotate") {
            // freeflow://debug/rotate?o=landscape|portrait (the simulator has no rotate CLI).
            let o = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "o" })?.value
            let mask: UIInterfaceOrientationMask = o == "portrait" ? .portrait : .landscapeRight
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                    log.error("rotate failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            return true
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let raw = items.first(where: { $0.name == "model" })?.value {
            if let model = FFParakeetModel(rawValue: raw), FFParakeet.shared.isDownloaded(model) {
                FFParakeet.shared.select(model)
                FFSessionEngine.shared.modelSelectionChanged()
                log.info("debug model=\(model.rawValue, privacy: .public)")
            } else {
                log.error("debug model=\(raw, privacy: .public): unknown or not downloaded")
            }
        }
        if url.path.lowercased().hasPrefix("/model") { return true }
        if url.path.lowercased().hasPrefix("/end") {
            // Simulates the keyboard menu's End session (the `end` IPC command).
            log.info("debug end: input=\(FFSessionIPC.inputName ?? "-", privacy: .public) running=\(FFSessionEngine.shared.isRunning, privacy: .public)")
            FFSessionIPC.sendEnd()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                log.info("debug end: running=\(FFSessionEngine.shared.isRunning, privacy: .public) alive=\(FFSessionIPC.isSessionAlive, privacy: .public)")
            }
            return true
        }
        let hold = items.first(where: { $0.name == "hold" })?.value.flatMap(Double.init) ?? 1.5
        if url.path.lowercased().hasPrefix("/dictate") {
            Task { @MainActor in
                let id = FFSessionIPC.newRequestID()
                log.info("debug dictate start \(id, privacy: .public)")
                FFSessionIPC.send(.start, requestID: id)
                let ack = await FFSessionIPC.awaitStartAck(requestID: id)
                log.info("debug dictate ack=\(String(describing: ack), privacy: .public)")
                try? await Task.sleep(for: .seconds(hold))
                FFSessionIPC.send(.stop, requestID: id)
                await logResult(id, label: "dictate")
            }
        } else if url.path.lowercased().hasPrefix("/handoff") {
            // Simulates the keyboard's hand-off (Keyboard/KBDictation `handoff`): the test audio is written as a
            // finished stream file, a pending hand-off is recorded and `freeflow://session?transcribe=<id>` is
            // handled in-process; `orphan=1` instead leaves it for the next session start (pickUpPendingHandoff).
            Task { @MainActor in
                guard let samples = testSamples() else {
                    log.error("debug handoff: no test audio (FF_TEST_AUDIO)")
                    return
                }
                let id = FFSessionIPC.newRequestID()
                guard let writer = FFAudioStreamWriter(requestID: id) else { return }
                writer.append(FFAudioStream.pcm16(from: samples))
                let bytes = writer.finish()
                let orphan = items.first(where: { $0.name == "orphan" })?.value == "1"
                let before = FFHistoryStore.shared.load().count
                log.info("debug handoff \(id, privacy: .public) bytes=\(bytes) orphan=\(orphan, privacy: .public)")
                FFSessionIPC.writePendingStart(id, handoff: true)
                if orphan {
                    FFSessionEngine.shared.stop()
                    await FFSessionEngine.shared.start()
                } else {
                    FFSessionEngine.shared.handle(url: FFConstants.sessionTranscribeURL(requestID: id))
                }
                await logResult(id, label: "handoff")
                FFSessionIPC.clearPendingStart(requestID: id)
                try? await Task.sleep(for: .milliseconds(500))
                let after = FFHistoryStore.shared.load()
                log.info(
                    "debug handoff history \(before) -> \(after.count) newest=\(after.first?.finalText ?? "-", privacy: .public) streamLeft=\(FileManager.default.fileExists(atPath: FFAudioStream.url(for: id).path), privacy: .public) modelDir=\(FFParakeet.shared.cacheDirectory.path, privacy: .public)"
                )
            }
        } else if url.path.lowercased().hasPrefix("/bounce") {
            Task { @MainActor in
                let id = FFSessionIPC.newRequestID()
                log.info("debug bounce start \(id, privacy: .public)")
                FFSessionIPC.writePendingStart(id)
                FFSessionEngine.shared.handle(url: FFConstants.sessionStartURL(requestID: id))
                let ack = await FFSessionIPC.awaitStartAck(requestID: id, timeout: 10)
                log.info(
                    "debug bounce ack=\(String(describing: ack), privacy: .public) model=\(FFParakeet.shared.selected.rawValue, privacy: .public) parakeetLoaded=\(FFParakeet.shared.isLoaded, privacy: .public)"
                )
                try? await Task.sleep(for: .seconds(hold))
                FFSessionIPC.send(.stop, requestID: id)
                await logResult(id, label: "bounce")
                FFSessionIPC.clearPendingStart(requestID: id)
            }
        }
        return true
    }

    @MainActor
    private static func logResult(_ id: String, label: String) async {
        let stopped = Date()
        var lastState: FFSessionState?
        let result = await FFSessionIPC.awaitResult(requestID: id) { state in
            if state != lastState {
                lastState = state
                log.info("debug \(label, privacy: .public) state=\(state.rawValue, privacy: .public)")
            }
        }
        if let r = result {
            log.info(
                "debug \(label, privacy: .public) model=\(r.model ?? FFParakeet.shared.loadedModel?.rawValue ?? FFParakeet.shared.selected.rawValue, privacy: .public) result after \(Date().timeIntervalSince(stopped), format: .fixed(precision: 2))s err=\(r.error ?? "-", privacy: .public) raw=\(r.rawText, privacy: .public) final=\(r.text, privacy: .public)"
            )
            FFSessionIPC.clearResult(requestID: id)
        } else {
            log.error("debug \(label, privacy: .public): no result")
        }
    }
}
#endif
