import UIKit
import WebKit
import os

/// The keyboard's own microphone: `getUserMedia` in a hidden WKWebView, an AudioWorklet that hands the raw
/// samples to the page, resampled to 16 kHz mono Int16 there and posted to native code through a
/// WKScriptMessageHandler (~30 chunks a second).
///
/// Why a web view: AVAudioEngine / AudioQueue input inside a keyboard extension is not usable, but WebKit
/// captures in its own processes and only hands the keyboard PCM. The mic (and the system mic indicator)
/// is on only between `start` and `stop`: every dictation opens a fresh stream and closes all tracks and
/// the AudioContext at the end. A watchdog in the page also stops capture if the keyboard stops pinging it
/// (keyboard suspended or killed), so the mic can't be left on.
///
/// Approach after stephancill/ios-keyboard-dictation (MIT, Copyright (c) 2026 Stephan Cilliers); this is a
/// separate implementation (AudioWorklet instead of ScriptProcessor, streaming to the app).
///
///     let mic = KBWebMic.shared
///     mic.attach(to: view)                 // keeps the page loaded and warm
///     mic.onAudio = { pcm, rms in ... }    // 16 kHz mono Int16 LE
///     mic.start(id: id) { result in ... }  // .started(label) or .failed(reason, kind)
///     mic.stop { /* every sample was delivered */ }
///     mic.cancel(id: id)                   // or: stop at once
@MainActor
final class KBWebMic: NSObject {
    enum StartResult: Equatable {
        /// Capturing; `label` is the input's name ("iPhone Microphone").
        case started(label: String)
        /// Couldn't start; `kind` says whether it is worth trying the web mic again next time.
        case failed(reason: String, kind: FailureKind)
    }

    enum FailureKind: Equatable {
        /// Timeout, page not ready, WebContent crash, interruption: try the web mic again next dictation.
        case transient
        /// getUserMedia isn't available here (no mediaDevices, NotSupported/NotFound/SecurityError).
        case unavailable
        /// The microphone permission is off (NotAllowedError).
        case permissionDenied

        /// Maps a DOMException name from the page.
        static func from(errorName name: String?) -> FailureKind {
            switch name {
            case "NotAllowedError": return .permissionDenied
            case "NotSupportedError", "NotFoundError", "SecurityError", "TypeError": return .unavailable
            default: return .transient
            }
        }
    }

    static let sampleRate = 16_000
    private static let baseURL = URL(string: "https://keyboard-mic.freeflow.invalid/")
    private static let startTimeout: TimeInterval = 4
    /// Until the web mic has started once (no mic name stored yet) a permission prompt can appear; give the
    /// person time to answer it.
    private static let firstStartTimeout: TimeInterval = 20
    /// The page confirms within ~150 ms (worklet flush or its own fallback timer); the audio it posted before
    /// the confirmation arrives first (one ordered message channel). This only bounds a stuck web process: it is
    /// generous so a busy main thread or a slow IPC hop never cuts the last words (0.3 s did once in testing).
    private static let stopTimeout: TimeInterval = 0.8

    /// PCM chunks (16 kHz mono Int16 LE) and their RMS (0...1, before resampling).
    var onAudio: ((Data, Float) -> Void)?
    /// Capture ended on its own while recording (track ended, interruption, page crash).
    var onInterrupted: ((String) -> Void)?

    /// One capture page per keyboard process: every keyboard instance (iOS makes a new controller on most
    /// appearances) shares it, so there is one WebContent process, already warm, instead of one per instance.
    static let shared = KBWebMic()

    /// Concise capture diagnostics for device logs (`log stream --predicate 'category == "webmic"'`):
    /// context state, sample rate, first non-zero audio, RMS of the first second, stop reason.
    private let log = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "webmic")
    /// Per-capture audio stats for the log.
    private var audioSeconds: Double = 0
    private var firstSecondEnergy: Double = 0
    private var firstSecondSamples = 0
    private var firstSecondLogged = false
    private var nonZeroSeconds: Double = 0
    private var firstNonZeroLogged = false
    private var webView: WKWebView?
    private(set) var isReady = false
    private var readyWaiters: [CheckedContinuation<Bool, Never>] = []
    private var activeID: String?
    private var startCompletion: ((StartResult) -> Void)?
    private var stopCompletion: (() -> Void)?
    private var startRequestedAt = Date()
    private var stopRequestedAt: Date?
    private var startTimer: Timer?
    private var stopTimer: Timer?
    private var heartbeat: Timer?
    private(set) var isCapturing = false
    /// When the last capture ended (tracks stopped); cues wait a moment after it so WebKit's call-like audio
    /// session is released first.
    private(set) var lastStoppedAt: Date?
    /// A capture is running or starting.
    var isActive: Bool { activeID != nil }

    var isAttached: Bool { webView?.superview != nil }

    /// Adds the (invisible) web view to `view` and loads the capture page. The web view must stay in the
    /// keyboard's window: WebKit throttles detached web views and capture never starts.
    func attach(to view: UIView) {
        if let webView {
            if webView.superview !== view {
                view.addSubview(webView)
                view.sendSubviewToBack(webView)
            }
            return
        }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(KBWebMicMessageProxy(self), name: "ffmic")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        web.alpha = 0.01
        web.isOpaque = false
        web.backgroundColor = .clear
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        web.uiDelegate = self
        web.navigationDelegate = self
        view.addSubview(web)
        view.sendSubviewToBack(web)
        webView = web
        // An https base URL gives the page the secure context getUserMedia requires.
        web.loadHTMLString(Self.page, baseURL: Self.baseURL)
    }

    /// Starts a capture for `id`. `completion` gets exactly one result.
    func start(id: String, completion: @escaping (StartResult) -> Void) {
        if isCapturing, let old = activeID { finishCapture(id: old, reason: "replaced by a new start") }
        activeID = id
        audioSeconds = 0
        firstSecondEnergy = 0
        firstSecondSamples = 0
        firstSecondLogged = false
        nonZeroSeconds = 0
        firstNonZeroLogged = false
        startRequestedAt = Date()
        stopRequestedAt = nil
        startCompletion = completion
        startTimer?.invalidate()
        let timeout = FFSessionIPC.keyboardMicName == nil ? Self.firstStartTimeout : Self.startTimeout
        startTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.startFailed(id: id, reason: "start timed out", kind: .transient) }
        }
        Task { [weak self] in
            guard let self else { return }
            guard await self.waitUntilReady(), self.activeID == id, let web = self.webView else {
                self.startFailed(id: id, reason: "capture page not ready", kind: .transient)
                return
            }
            self.startHeartbeat(id: id)
            do {
                // "; 0" so the script returns a value the async API can bridge.
                _ = try await web.evaluateJavaScript("ffStart('\(id)'); 0")
            } catch {
                self.startFailed(id: id, reason: "start failed: \(error.localizedDescription)", kind: .transient)
            }
        }
    }

    /// Stops the capture: the page flushes its last samples (delivered through `onAudio` first), closes
    /// every track (mic indicator off) and confirms; `completion` runs then (or after a short timeout).
    func stop(completion: @escaping () -> Void) {
        guard let id = activeID else {
            completion()
            return
        }
        stopCompletion = completion
        stopRequestedAt = Date()
        stopTimer?.invalidate()
        stopTimer = Timer.scheduledTimer(withTimeInterval: Self.stopTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeID == id else { return }
                self.finishCapture(id: id, reason: "stop (page didn't confirm in time)")
            }
        }
        webView?.evaluateJavaScript("ffStop('\(id)'); 0", completionHandler: nil)
    }

    /// Stops capture `id` at once without waiting for the last samples (cancel). The mic is shared by every
    /// keyboard instance, so only the capture with this id is touched.
    func cancel(id: String?) {
        guard let id, id == activeID else { return }
        finishCapture(id: id, reason: "cancel")
    }

    // MARK: Private

    private func waitUntilReady() async -> Bool {
        if isReady { return true }
        guard webView != nil else { return false }
        return await withCheckedContinuation { c in
            readyWaiters.append(c)
            Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.resolveReadyWaiters(false) }
            }
        }
    }

    private func resolveReadyWaiters(_ value: Bool) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for w in waiters { w.resume(returning: value) }
    }

    private func startHeartbeat(id: String) {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeID == id else { return }
                self.webView?.evaluateJavaScript("ffPing('\(id)'); 0", completionHandler: nil)
            }
        }
    }

    private func startFailed(id: String, reason: String, kind: FailureKind) {
        guard activeID == id, let completion = startCompletion else { return }
        startCompletion = nil
        log.error("webmic start failed: \(reason, privacy: .public)")
        finishCapture(id: id, reason: "start failed: \(reason)")
        completion(.failed(reason: reason, kind: kind))
    }

    /// Ends the capture for `id` (tells the page to stop when it hasn't already). A pending `stop` completion
    /// runs either way. `reason` goes to the log with the capture's audio totals.
    private func finishCapture(id: String, reason: String) {
        guard activeID == id else { return }
        lastStoppedAt = Date()
        log.notice(
            "webmic stop reason=\(reason, privacy: .public) audio=\(String(format: "%.2f", self.audioSeconds), privacy: .public)s nonzero=\(String(format: "%.2f", self.nonZeroSeconds), privacy: .public)s"
        )
        activeID = nil
        isCapturing = false
        startTimer?.invalidate()
        startTimer = nil
        stopTimer?.invalidate()
        stopTimer = nil
        heartbeat?.invalidate()
        heartbeat = nil
        webView?.evaluateJavaScript("ffAbort('\(id)'); 0", completionHandler: nil)
        startCompletion = nil
        // A pending stop always completes (also when the capture ended another way meanwhile).
        let done = stopCompletion
        stopCompletion = nil
        done?()
    }

    fileprivate func handle(_ body: Any) {
        guard let msg = body as? [String: Any], let type = msg["type"] as? String else { return }
        if type == "ready" {
            isReady = true
            resolveReadyWaiters(true)
            return
        }
        guard let id = msg["id"] as? String, id == activeID else { return }
        switch type {
        case "started":
            isCapturing = true
            startTimer?.invalidate()
            startTimer = nil
            let label = Self.friendlyLabel(msg["label"] as? String)
            let rate = (msg["rate"] as? NSNumber)?.intValue ?? 0
            let ctxState = msg["ctx"] as? String ?? "?"
            let worklet = (msg["worklet"] as? Bool) ?? false
            let ms = Int(Date().timeIntervalSince(startRequestedAt) * 1000)
            log.notice(
                "webmic started ctx=\(ctxState, privacy: .public) sampleRate=\(rate) worklet=\(worklet) input=\(label, privacy: .public) \(ms) ms after start"
            )
            let completion = startCompletion
            startCompletion = nil
            completion?(.started(label: label))
        case "audio":
            guard let b64 = msg["data"] as? String, let data = Data(base64Encoded: b64) else { return }
            let rms = (msg["rms"] as? NSNumber)?.floatValue ?? 0
            noteAudio(samples: data.count / 2, rms: rms)
            onAudio?(data, rms)
        case "state":
            let cause = msg["cause"] as? String ?? "?"
            let ctxState = msg["ctx"] as? String ?? "?"
            let muted = (msg["muted"] as? Bool) ?? false
            let ended = (msg["ended"] as? Bool) ?? false
            log.notice("webmic state cause=\(cause, privacy: .public) ctx=\(ctxState, privacy: .public) muted=\(muted) ended=\(ended)")
        case "stopped":
            // All tracks are stopped and the AudioContext closed: the mic (and its indicator) is off.
            let ms = stopRequestedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
            finishCapture(id: id, reason: "stop (mic off \(ms) ms after the tap)")
        case "failed":
            let reason = msg["reason"] as? String ?? "unknown"
            let kind = FailureKind.from(errorName: msg["name"] as? String)
            if startCompletion != nil {
                startFailed(id: id, reason: reason, kind: kind)
            } else {
                finishCapture(id: id, reason: "failed: \(reason)")
                onInterrupted?(reason)
            }
        case "interrupted":
            let reason = msg["reason"] as? String ?? "interrupted"
            if startCompletion != nil {
                startFailed(id: id, reason: reason, kind: .transient)
            } else {
                finishCapture(id: id, reason: "interrupted: \(reason)")
                onInterrupted?(reason)
            }
        default:
            break
        }
    }

    fileprivate func pageTerminated() {
        isReady = false
        if let id = activeID {
            let wasStarting = startCompletion != nil
            if wasStarting {
                startFailed(id: id, reason: "web content process terminated", kind: .transient)
            } else {
                finishCapture(id: id, reason: "web content process terminated")
                onInterrupted?("web content process terminated")
            }
        }
        webView?.loadHTMLString(Self.page, baseURL: Self.baseURL)
    }

    /// Tallies one audio chunk (16 kHz samples) for the log: the first non-zero chunk's time after start, and
    /// the RMS over the first second of audio (0 = digital silence, i.e. a muted or interrupted capture).
    private func noteAudio(samples: Int, rms: Float) {
        let seconds = Double(samples) / Double(Self.sampleRate)
        audioSeconds += seconds
        if rms > 0 {
            nonZeroSeconds += seconds
            if !firstNonZeroLogged {
                firstNonZeroLogged = true
                let ms = Int(Date().timeIntervalSince(startRequestedAt) * 1000)
                log.notice("webmic first non-zero audio \(ms) ms after start (after \(String(format: "%.2f", self.audioSeconds - seconds), privacy: .public) s of zeros)")
            }
        }
        guard !firstSecondLogged else { return }
        // rms is per chunk (before resampling); weight it by the chunk's length.
        firstSecondEnergy += Double(rms * rms) * Double(samples)
        firstSecondSamples += samples
        if audioSeconds >= 1 {
            firstSecondLogged = true
            let value = firstSecondSamples > 0 ? (firstSecondEnergy / Double(firstSecondSamples)).squareRoot() : 0
            log.notice("webmic first second rms=\(String(format: "%.5f", value), privacy: .public) nonzero=\(String(format: "%.2f", self.nonZeroSeconds), privacy: .public)s")
        }
    }

    /// WebKit's labels for the built-in mic vary ("iPhone Microphone", "Default", "", "MicrophoneBuiltIn").
    private static func friendlyLabel(_ raw: String?) -> String {
        let label = (raw ?? "").trimmingCharacters(in: .whitespaces)
        let lower = label.lowercased()
        if label.isEmpty || lower == "default" || lower.contains("builtin") || lower.contains("built-in")
            || lower == "microphone" || lower.hasPrefix("iphone")
        {
            return "iPhone Microphone"
        }
        return label
    }

    // The capture page. The worklet batches ~1/30 s of input samples; the page resamples them to 16 kHz with a
    // box filter (exact for 48 kHz, fractional for 44.1 kHz), converts to Int16 and posts base64.
    private static let page = """
        <!doctype html><html><head><meta charset="utf-8"></head><body><script>
        'use strict';
        const TARGET = \(sampleRate);
        const post = m => window.webkit.messageHandlers.ffmic.postMessage(m);
        const workletCode = `
        class FFTap extends AudioWorkletProcessor {
          constructor(options) {
            super();
            this.size = (options.processorOptions && options.processorOptions.size) || 1600;
            this.buf = new Float32Array(this.size); this.n = 0;
            this.port.onmessage = e => {
              if (e.data === 'flush') { this.port.postMessage({ s: this.buf.slice(0, this.n), flush: true }); this.n = 0; }
            };
          }
          process(inputs) {
            const ch = inputs[0] && inputs[0][0];
            if (ch) {
              for (let i = 0; i < ch.length; i++) {
                this.buf[this.n++] = ch[i];
                if (this.n === this.size) { this.port.postMessage({ s: this.buf.slice(0) }); this.n = 0; }
              }
            }
            return true;
          }
        }
        registerProcessor('ff-tap', FFTap);`;
        const b64 = i16 => {
          const bytes = new Uint8Array(i16.buffer, i16.byteOffset, i16.length * 2);
          let s = '';
          for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          return btoa(s);
        };
        let cur = null;
        window.ffPing = id => { if (cur && cur.id === id) cur.ping = performance.now(); };
        window.ffAbort = id => { if (cur && cur.id === id) cur.teardown(); };
        window.ffStop = id => {
          if (!cur || cur.id !== id) { post({ type: 'stopped', id }); return; }
          cur.stop();
        };
        window.ffStart = async id => {
          if (cur) cur.teardown();
          const c = { id, ping: performance.now(), done: false };
          cur = c;
          let stream, ctx, src, node, sink, proc, watchdog;
          const as = navigator.audioSession;
          const prevType = as ? as.type : undefined;
          // resampler state
          let step = 3, pos = 0, acc = 0, cnt = 0;
          const emit = input => {
            if (!input || input.length === 0) return;
            const out = new Int16Array(Math.ceil(input.length / step) + 2);
            let w = 0, energy = 0;
            for (let i = 0; i < input.length; i++) {
              const v = input[i];
              energy += v * v; acc += v; cnt++; pos += 1;
              if (pos >= step) {
                pos -= step;
                const m = Math.max(-1, Math.min(1, acc / cnt));
                out[w++] = m < 0 ? m * 32768 : m * 32767;
                acc = 0; cnt = 0;
              }
            }
            if (w > 0) { c.chunks = (c.chunks || 0) + 1; post({ type: 'audio', id, data: b64(out.subarray(0, w)), rms: Math.sqrt(energy / input.length) }); }
          };
          c.teardown = () => {
            if (c.done) return;
            c.done = true;
            if (cur === c) cur = null;
            clearInterval(watchdog);
            try { if (node) { node.port.onmessage = null; node.disconnect(); } } catch (_) {}
            try { if (proc) { proc.onaudioprocess = null; proc.disconnect(); } } catch (_) {}
            try { if (src) src.disconnect(); } catch (_) {}
            try { if (sink) sink.disconnect(); } catch (_) {}
            if (stream) stream.getTracks().forEach(t => t.stop());
            if (ctx) ctx.close().catch(() => {});
            if (as && prevType !== undefined) { try { as.type = prevType; } catch (_) {} }
          };
          c.stop = () => {
            if (c.done) { post({ type: 'stopped', id }); return; }
            let finished = false;
            const finish = () => { if (finished) return; finished = true; c.teardown(); post({ type: 'stopped', id }); };
            if (node) {
              node.port.onmessage = e => { emit(e.data.s); if (e.data.flush) finish(); };
              node.port.postMessage('flush');
              setTimeout(finish, 150);
            } else {
              finish();
            }
          };
          const interrupted = reason => { if (!c.done) { c.teardown(); post({ type: 'interrupted', id, reason }); } };
          const state = cause => {
            const t = stream && stream.getAudioTracks()[0];
            post({ type: 'state', id, cause, ctx: ctx ? ctx.state : 'none', muted: !!(t && t.muted), ended: !t || t.readyState === 'ended' });
          };
          // The keyboard pings every 0.5 s; without pings (suspended / killed) the mic must not stay on.
          // Every 250 ms it also heals (after Hex): a context that isn't running is resumed, and only a context that
          // stays down, or a track that stays muted, for GRACE ms ends the capture (a short system sound or a route
          // change mutes WebKit's capture for a moment; that must not end the dictation).
          const GRACE = 2000;
          let downSince = 0, mutedSince = 0;
          watchdog = setInterval(() => {
            const now = performance.now();
            if (now - c.ping > 2500) { interrupted('keyboard-heartbeat-lost'); return; }
            if (!ctx) return;
            if (ctx.state === 'closed') { interrupted('context-closed'); return; }
            if (ctx.state !== 'running') {
              if (!downSince) downSince = now;
              ctx.resume().catch(() => {});
              if (now - downSince > GRACE) { interrupted('context-' + ctx.state); return; }
            } else downSince = 0;
            const t = stream && stream.getAudioTracks()[0];
            if (t && t.muted) {
              if (!mutedSince) mutedSince = now;
              if (now - mutedSince > GRACE) interrupted('track-muted');
            } else mutedSince = 0;
          }, 250);
          try {
            try { if (as) as.type = 'play-and-record'; } catch (_) {}
            // No voice processing (as Hex and the app's own mic): raw input starts faster and is what Parakeet wants.
            stream = await navigator.mediaDevices.getUserMedia({
              audio: { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false }
            });
            if (c.done) { stream.getTracks().forEach(t => t.stop()); return; }
            const track = stream.getAudioTracks()[0];
            track.onended = () => interrupted('track-ended');
            // A muted track delivers zeros (another process took the mic, or WebKit muted capture).
            if (track.muted) { c.teardown(); post({ type: 'failed', id, name: 'NotReadableError', reason: 'track muted at start' }); return; }
            track.onmute = () => { mutedSince = performance.now(); state('mute'); };
            track.onunmute = () => { mutedSince = 0; state('unmute'); };
            ctx = new AudioContext({ latencyHint: 'interactive' });
            ctx.onstatechange = () => state('statechange');
            // Resume and load the worklet at the same time (each costs a WebKit round trip).
            const wantsWorklet = !!(ctx.audioWorklet && window.AudioWorkletNode);
            let moduleURL = null;
            const loading = wantsWorklet ? (async () => {
              moduleURL = URL.createObjectURL(new Blob([workletCode], { type: 'application/javascript' }));
              await ctx.audioWorklet.addModule(moduleURL);
              return true;
            })().catch(() => false) : Promise.resolve(false);
            await Promise.all([ctx.resume().catch(() => {}), loading]);
            if (moduleURL) URL.revokeObjectURL(moduleURL);
            if (c.done) { c.teardown(); return; }
            // A context that didn't start delivers nothing: try again briefly before going on (the watchdog
            // keeps resuming it; the keyboard only listens once real audio arrives).
            for (let i = 0; i < 4 && ctx.state !== 'running'; i++) {
              await new Promise(r => setTimeout(r, 50));
              await ctx.resume().catch(() => {});
            }
            if (c.done) { c.teardown(); return; }
            step = ctx.sampleRate / TARGET;
            src = ctx.createMediaStreamSource(stream);
            // Nothing is connected to the speakers: a context that plays to its destination makes WebKit report
            // a Now Playing session (the system's audio-playing indicator) while the keyboard records. WebKit
            // pulls an AudioWorkletNode whose output goes nowhere; if no audio arrives that way the node is
            // connected through a muted gain after all (`pullFallback`).
            sink = ctx.createGain();
            sink.gain.value = 0;
            const connectSink = () => { if (!c.sinkConnected) { c.sinkConnected = true; sink.connect(ctx.destination); } };
            let usedWorklet = false;
            if (await loading) {
              try {
                node = new AudioWorkletNode(ctx, 'ff-tap', {
                  numberOfInputs: 1, numberOfOutputs: 1, outputChannelCount: [1],
                  processorOptions: { size: Math.round(ctx.sampleRate / 30) }
                });
                node.port.onmessage = e => emit(e.data.s);
                src.connect(node);
                usedWorklet = true;
                setTimeout(() => {
                  if (c.done || c.chunks) return;
                  node.connect(sink);
                  connectSink();
                  state('pull-fallback');
                }, 400);
              } catch (_) { node = undefined; }
            }
            if (!usedWorklet) {
              proc = ctx.createScriptProcessor(2048, 1, 1);
              proc.onaudioprocess = e => emit(e.inputBuffer.getChannelData(0));
              src.connect(proc);
              proc.connect(sink);
              connectSink();
            }
            if (as) as.onstatechange = () => { state('audio-session-' + as.state); };
            post({ type: 'started', id, rate: ctx.sampleRate, ctx: ctx.state, label: track.label || '', worklet: usedWorklet });
          } catch (e) {
            if (c.done) return;
            c.teardown();
            post({ type: 'failed', id, name: (e && e.name) || 'Error', reason: ((e && e.name) || 'Error') + ': ' + ((e && e.message) || '') });
          }
        };
        // No media controls / Now Playing for this page.
        try { if (navigator.mediaSession) { navigator.mediaSession.metadata = null; navigator.mediaSession.playbackState = 'none'; } } catch (_) {}
        post({ type: 'ready' });
        </script></body></html>
        """
}

extension KBWebMic: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        // Our own page only; the system microphone permission still applies. Never the camera.
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pageTerminated()
    }
}

/// Breaks the retain cycle WKUserContentController -> handler -> web view.
@MainActor
private final class KBWebMicMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: KBWebMic?

    init(_ target: KBWebMic) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handle(message.body)
    }
}
