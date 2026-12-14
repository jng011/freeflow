import Foundation

/// Mic level -> waveform height (0...1), the same on every path (keyboard mic, app mic, keyboard stream read
/// by the app). RMS over ~50 ms windows, in dBFS, mapped -58 dB -> 0 and -30 dB -> 1 on a gentle perceptual
/// curve, then fast attack / slower release so normal speech fills the bars and pauses fall off smoothly.
/// (The Mac recorder maps -60...0 dB linearly from a meter that already includes its own AGC; raw iPhone input
/// sits ~20 dB lower, so the window is shifted down.)
public struct FFLevelMeter: Sendable {
    public static let floorDb: Float = -58
    public static let ceilingDb: Float = -30
    /// Window the RMS is taken over.
    public static let window: TimeInterval = 0.05

    private var energy: Double = 0
    private var count = 0
    public private(set) var level: Float = 0

    public init() {}

    /// Height for one RMS value (0...1), before smoothing.
    public static func height(rms: Float) -> Float {
        let db = 20 * log10(max(rms, 1e-7))
        let norm = max(0, min(1, (db - floorDb) / (ceilingDb - floorDb)))
        // Slightly ease the bottom (room noise stays low) while keeping speech (-35...-20 dB) at 0.4-0.8.
        return pow(norm, 0.9)
    }

    /// Fast attack, slower release, per window.
    public static func smooth(_ previous: Float, toward next: Float) -> Float {
        previous + (next - previous) * (next > previous ? 0.65 : 0.18)
    }

    /// Adds a chunk (its RMS over `samples` samples at `sampleRate`). Returns the new smoothed level each time a
    /// ~50 ms window completes, else nil.
    public mutating func add(rms: Float, samples: Int, sampleRate: Int) -> Float? {
        guard samples > 0 else { return nil }
        energy += Double(rms * rms) * Double(samples)
        count += samples
        guard Double(count) >= Self.window * Double(sampleRate) else { return nil }
        let windowRMS = Float((energy / Double(count)).squareRoot())
        energy = 0
        count = 0
        level = Self.smooth(level, toward: Self.height(rms: windowRMS))
        return level
    }

    public mutating func reset() {
        energy = 0
        count = 0
        level = 0
    }
}
