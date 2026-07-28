import Foundation

/// Turns user-facing channel state into the linear gains the render thread multiplies by.
///
/// Kept pure and separate from the audio engine so the rules — how solo interacts with
/// mute, how a fader position maps to amplitude — can be tested without Core Audio.
public enum MixResolver {

    /// Fader position (0...1) to linear amplitude.
    ///
    /// A linear fader feels wrong because loudness perception is roughly logarithmic: the
    /// top of a linear fader barely changes anything and the bottom drops off a cliff. We
    /// map the position onto a decibel range instead, matching how hardware faders behave.
    public static let minimumDecibels: Float = -60

    public static func amplitude(forFaderPosition position: Float) -> Float {
        let p = ChannelState.clampVolume(position)
        if p <= 0 { return 0 }
        if p >= 1 { return 1 }
        let db = minimumDecibels * (1 - p)
        return pow(10, db / 20)
    }

    public static func faderPosition(forAmplitude amplitude: Float) -> Float {
        guard amplitude > 0 else { return 0 }
        if amplitude >= 1 { return 1 }
        let db = 20 * log10(amplitude)
        guard db > minimumDecibels else { return 0 }
        return 1 - db / minimumDecibels
    }

    /// Effective linear gain per channel, accounting for mute and solo.
    ///
    /// Solo wins over everything: if any channel is soloed, non-soloed channels are
    /// silent regardless of their fader. A soloed channel that is also muted stays
    /// muted — an explicit mute is a stronger statement than an implicit solo bypass.
    public static func gains(for channels: [ProcessKey: ChannelState]) -> [ProcessKey: Float] {
        let soloActive = channels.values.contains { $0.isSoloed }
        var result: [ProcessKey: Float] = [:]
        result.reserveCapacity(channels.count)
        for (key, state) in channels {
            result[key] = gain(for: state, soloActive: soloActive)
        }
        return result
    }

    public static func gain(for state: ChannelState, soloActive: Bool) -> Float {
        if state.isMuted { return 0 }
        if soloActive && !state.isSoloed { return 0 }
        return amplitude(forFaderPosition: state.volume)
    }
}
