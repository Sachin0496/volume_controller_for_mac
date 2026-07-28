import Testing
import Foundation
import AudioCore

@Suite("Meter smoothing")
struct MeterSmootherTests {
    @Test("Rises instantly to a new peak")
    func instantAttack() {
        var meter = MeterSmoother()
        #expect(meter.update(peak: 0.9, elapsed: 0.001) == 0.9)
    }

    @Test("Falls back gradually rather than snapping to zero")
    func gradualRelease() {
        var meter = MeterSmoother(decayPerSecond: 2)
        _ = meter.update(peak: 1, elapsed: 0)
        let after = meter.update(peak: 0, elapsed: 0.1)
        #expect(abs(after - 0.8) < 0.0001)
        #expect(after > 0)
    }

    @Test("Decays to silence eventually")
    func reachesZero() {
        var meter = MeterSmoother(decayPerSecond: 2)
        _ = meter.update(peak: 1, elapsed: 0)
        #expect(meter.update(peak: 0, elapsed: 5) == 0)
    }

    @Test("Garbage peaks do not corrupt the level")
    func rejectsGarbage() {
        var meter = MeterSmoother()
        #expect(meter.update(peak: .nan, elapsed: 0.1) == 0)
        // Above full scale reads as full scale rather than overflowing the bar.
        #expect(meter.update(peak: 4, elapsed: 0.1) == 1)
        // A negative peak is treated as silence, but the meter still only falls as fast as
        // its decay allows — with no time elapsed it holds, which is correct.
        #expect(meter.update(peak: -1, elapsed: 0) == 1)
        #expect(meter.update(peak: -1, elapsed: 10) == 0)
    }

    @Test("Negative elapsed time cannot make the meter rise")
    func negativeElapsed() {
        var meter = MeterSmoother()
        _ = meter.update(peak: 0.5, elapsed: 0)
        #expect(meter.update(peak: 0, elapsed: -10) == 0.5)
    }
}

@Suite("Meter bar scaling")
struct MeterMathTests {
    @Test("Silence is empty, unity is full")
    func endpoints() {
        #expect(MeterMath.barPosition(forAmplitude: 0) == 0)
        #expect(MeterMath.barPosition(forAmplitude: 1) == 1)
    }

    @Test("Quiet material is still visible on the bar")
    func quietIsVisible() {
        // -40 dBFS is quiet but audible; a linear bar would show ~1% and look dead.
        let position = MeterMath.barPosition(forAmplitude: 0.01)
        #expect(position > 0.2)
    }

    @Test("Below the floor reads as empty")
    func floor() {
        #expect(MeterMath.barPosition(forAmplitude: 0.000001) == 0)
    }
}
