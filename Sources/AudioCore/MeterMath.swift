import Foundation

/// Smoothing for the level meters.
///
/// The render thread reports the raw peak it saw in one buffer. Displaying that directly
/// flickers badly — buffers are only a few milliseconds long. The meter rises instantly
/// to a new peak and falls back on a fixed decay, which is how hardware peak meters read.
public struct MeterSmoother: Sendable {
    /// How far the level falls per second, in normalized units.
    public var decayPerSecond: Float
    private var level: Float = 0

    public init(decayPerSecond: Float = 2.2) {
        self.decayPerSecond = decayPerSecond
    }

    public var value: Float { level }

    public mutating func update(peak: Float, elapsed: TimeInterval) -> Float {
        let clean = peak.isFinite ? min(max(peak, 0), 1) : 0
        if clean >= level {
            level = clean
        } else {
            let decay = decayPerSecond * Float(max(elapsed, 0))
            level = max(clean, level - decay)
        }
        return level
    }

    public mutating func reset() {
        level = 0
    }
}

public enum MeterMath {
    /// Amplitude to a 0...1 bar position on a dB scale, so quiet material is still visible.
    public static func barPosition(forAmplitude amplitude: Float, floorDecibels: Float = -54) -> Float {
        guard amplitude > 0, amplitude.isFinite else { return 0 }
        let db = 20 * log10(min(amplitude, 1))
        guard db > floorDecibels else { return 0 }
        return min(1, 1 - db / floorDecibels)
    }
}
