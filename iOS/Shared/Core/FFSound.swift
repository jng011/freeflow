import AVFoundation
import Foundation

/// Start/stop/error cues from Shared/Resources/Sounds. Respects FFSettings.soundsEnabled.
/// In the app the engine owns the audio session (always .mixWithOthers, .defaultToSpeaker with the mic); the
/// keyboard extension sets `ownsChimeSession` (see there).
@MainActor
public final class FFSound {
    public enum Cue: String, CaseIterable, Sendable {
        case start = "flow_default_start"
        case stop = "flow_default_stop"
        case error = "flow_default_notify_error"
    }

    public static let shared = FFSound()

    private var players: [Cue: AVAudioPlayer] = [:]
    public var volume: Float = 1.0

    /// Keyboard extension only: each cue plays in the keyboard's own .playback + .mixWithOthers session,
    /// activated just for the cue and released after it.
    ///
    /// Device history: with no category the keyboard played in .soloAmbient (non-mixable), and the start cue
    /// interrupted WebKit's mic capture ~20 ms in (only zeros arrived). With .ambient the cue played while
    /// WebKit's call-like PlayAndRecord capture held the route, so it came out of the earpiece, nearly
    /// inaudible (and .ambient obeys the silent switch). So: cues never overlap a capture (the keyboard plays
    /// the start cue first and opens the mic when it ends, and the stop cue only after the capture is released),
    /// and they play in a mixable playback session, which routes to the loudspeaker (or the connected
    /// headphones) and can't interrupt anyone.
    public var ownsChimeSession = false

    private var releaseWork: DispatchWorkItem?

    private init() {}

    /// Loads the players ahead of time so the first cue has no delay.
    public func preload() {
        for cue in Cue.allCases where players[cue] == nil {
            guard let url = FlowResources.url(cue.rawValue, ext: "wav", folder: "Sounds"),
                let player = try? AVAudioPlayer(contentsOf: url)
            else { continue }
            player.prepareToPlay()
            players[cue] = player
        }
    }

    /// Plays `cue` (when sounds are on). `completion` runs when it has finished (at once when nothing plays).
    public func play(_ cue: Cue, completion: (() -> Void)? = nil) {
        guard FFSettings.soundsEnabled else {
            completion?()
            return
        }
        if players[cue] == nil { preload() }
        guard let player = players[cue] else {
            completion?()
            return
        }
        if ownsChimeSession { activateChimeSession() }
        player.volume = volume
        player.currentTime = 0
        let started = player.play()
        let length = started ? player.duration : 0
        if ownsChimeSession { scheduleChimeSessionRelease(after: length + 0.05) }
        guard let completion else { return }
        if length <= 0 {
            completion()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + length + 0.02) { completion() }
        }
    }

    private func activateChimeSession() {
        releaseWork?.cancel()
        releaseWork = nil
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || !session.categoryOptions.contains(.mixWithOthers) {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setActive(true)
    }

    private func scheduleChimeSessionRelease(after seconds: TimeInterval) {
        releaseWork?.cancel()
        let work = DispatchWorkItem {
            try? AVAudioSession.sharedInstance().setActive(false)
        }
        releaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, seconds), execute: work)
    }
}
