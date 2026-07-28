import Testing
import Foundation
import AudioCore

@Suite("Fader mapping")
struct FaderTests {
    @Test("Extremes map to silence and unity")
    func extremes() {
        #expect(MixResolver.amplitude(forFaderPosition: 0) == 0)
        #expect(MixResolver.amplitude(forFaderPosition: 1) == 1)
    }

    @Test("Out-of-range and non-finite input is clamped, not propagated")
    func clamping() {
        #expect(MixResolver.amplitude(forFaderPosition: -3) == 0)
        #expect(MixResolver.amplitude(forFaderPosition: 12) == 1)
        // A non-finite fader position means something upstream is broken. Failing to
        // silence is safer than failing to full volume, so NaN and infinity both go quiet.
        #expect(MixResolver.amplitude(forFaderPosition: .nan) == 0)
        #expect(MixResolver.amplitude(forFaderPosition: .infinity) == 0)
        #expect(MixResolver.amplitude(forFaderPosition: -.infinity) == 0)
    }

    @Test("Mapping is monotonic")
    func monotonic() {
        var previous: Float = -1
        for step in 0...100 {
            let amp = MixResolver.amplitude(forFaderPosition: Float(step) / 100)
            #expect(amp > previous)
            previous = amp
        }
    }

    @Test("Halfway fader sits near -30 dB, not -6 dB")
    func perceptualCurve() {
        // The point of the dB mapping: the middle of the fader must be a genuine cut.
        let amp = MixResolver.amplitude(forFaderPosition: 0.5)
        let db = 20 * log10(amp)
        #expect(abs(db - -30) < 0.001)
    }

    @Test("Fader position round-trips through amplitude")
    func roundTrip() {
        for step in 1...100 {
            let position = Float(step) / 100
            let back = MixResolver.faderPosition(forAmplitude: MixResolver.amplitude(forFaderPosition: position))
            #expect(abs(back - position) < 0.0001)
        }
    }

    @Test("Amplitudes below the floor collapse to zero position")
    func belowFloor() {
        #expect(MixResolver.faderPosition(forAmplitude: 0) == 0)
        #expect(MixResolver.faderPosition(forAmplitude: 0.0000001) == 0)
    }
}

@Suite("Mute and solo resolution")
struct GainResolutionTests {
    let spotify = ProcessKey(bundleID: "com.spotify.client")
    let zoom = ProcessKey(bundleID: "us.zoom.xos")
    let music = ProcessKey(bundleID: "com.apple.Music")

    @Test("Mute overrides the fader")
    func muteWins() {
        let state = ChannelState(volume: 0.8, isMuted: true)
        #expect(MixResolver.gain(for: state, soloActive: false) == 0)
    }

    @Test("Solo silences every other channel")
    func soloSilencesOthers() {
        let gains = MixResolver.gains(for: [
            spotify: ChannelState(volume: 1, isSoloed: true),
            zoom: ChannelState(volume: 1),
            music: ChannelState(volume: 0.5),
        ])
        #expect(gains[spotify] == 1)
        #expect(gains[zoom] == 0)
        #expect(gains[music] == 0)
    }

    @Test("An explicit mute survives being soloed")
    func mutedSoloStaysSilent() {
        let gains = MixResolver.gains(for: [
            spotify: ChannelState(volume: 1, isMuted: true, isSoloed: true),
            zoom: ChannelState(volume: 1),
        ])
        #expect(gains[spotify] == 0)
        #expect(gains[zoom] == 0)
    }

    @Test("No solo anywhere leaves faders alone")
    func noSolo() {
        let gains = MixResolver.gains(for: [
            spotify: ChannelState(volume: 1),
            zoom: ChannelState(volume: 0),
        ])
        #expect(gains[spotify] == 1)
        #expect(gains[zoom] == 0)
    }

    @Test("Multiple solos all pass")
    func multipleSolos() {
        let gains = MixResolver.gains(for: [
            spotify: ChannelState(volume: 1, isSoloed: true),
            zoom: ChannelState(volume: 1, isSoloed: true),
            music: ChannelState(volume: 1),
        ])
        #expect(gains[spotify] == 1)
        #expect(gains[zoom] == 1)
        #expect(gains[music] == 0)
    }
}
