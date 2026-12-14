@preconcurrency import AVFoundation
import Foundation

/// Keeps the app running in the background WITHOUT the microphone while Free Flow is "ready": a looping
/// AVAudioPlayer plays digital silence in an AVAudioSession that the engine sets to .playback +
/// .mixWithOthers (other apps' audio is never interrupted or ducked, and no mic indicator is shown).
/// iOS keeps a process that is playing audio alive, so Parakeet stays in memory and the keyboard's
/// commands and audio streams are handled at once. Private app: App Review's background-audio rules don't apply.
@MainActor
final class FFKeepAlive {
    private var player: AVAudioPlayer?

    var isPlaying: Bool { player?.isPlaying ?? false }

    /// Starts (or resumes) the silent loop. The audio session must already be active.
    func start() throws {
        if player == nil {
            let p = try AVAudioPlayer(data: Self.silence, fileTypeHint: AVFileType.wav.rawValue)
            p.numberOfLoops = -1
            p.volume = 1  // the samples are zeros; a real (non-muted) player keeps the session "playing"
            p.prepareToPlay()
            player = p
        }
        guard let player else { return }
        if !player.isPlaying, !player.play() {
            throw NSError(
                domain: "FreeFlow", code: 2, userInfo: [NSLocalizedDescriptionKey: "The silent keep-alive audio didn't start"])
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }

    /// One second of 8 kHz mono 16-bit silence as a WAV file.
    private static let silence: Data = {
        let rate: UInt32 = 8_000
        let samples = Int(rate)
        let dataBytes = UInt32(samples * 2)
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.append(Data(count: Int(dataBytes)))
        return d
    }()
}
