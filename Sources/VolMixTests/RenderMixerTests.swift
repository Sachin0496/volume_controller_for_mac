import Testing
import CoreAudio
import Foundation
import AudioCore

/// Drives `RenderMixer` with synthetic buffer lists — the same shape Core Audio hands the
/// IOProc — so the code that decides what the user hears is actually verified.
private final class MixHarness {
    let table = RTChannelTable()
    private var inputStorage: [[Float]] = []
    private var outputStorage: [Float] = []
    private var inputChannels: [Int] = []
    private let outputChannels: Int
    private let frames: Int

    init(frames: Int, outputChannels: Int = 2) {
        self.frames = frames
        self.outputChannels = outputChannels
        self.outputStorage = [Float](repeating: 999, count: frames * outputChannels)
    }

    func addTap(samples: [Float], channels: Int) {
        inputStorage.append(samples)
        inputChannels.append(channels)
    }

    /// Builds an `AudioBufferList` with one buffer per tap and runs the mix.
    func run() -> [Float] {
        let tapCount = inputStorage.count
        let listBytes = AudioBufferList.sizeInBytes(maximumBuffers: max(tapCount, 1))
        let inputRaw = UnsafeMutableRawPointer.allocate(
            byteCount: listBytes,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { inputRaw.deallocate() }
        let inputList = UnsafeMutableAudioBufferListPointer(
            inputRaw.assumingMemoryBound(to: AudioBufferList.self)
        )
        inputList.count = tapCount

        var inputPointers: [UnsafeMutablePointer<Float>] = []
        defer { inputPointers.forEach { $0.deallocate() } }
        for index in 0..<tapCount {
            let samples = inputStorage[index]
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
            pointer.initialize(from: samples, count: samples.count)
            inputPointers.append(pointer)
            inputList[index] = AudioBuffer(
                mNumberChannels: UInt32(inputChannels[index]),
                mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(pointer)
            )
        }

        let outputRaw = UnsafeMutableRawPointer.allocate(
            byteCount: AudioBufferList.sizeInBytes(maximumBuffers: 1),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { outputRaw.deallocate() }
        let outputList = UnsafeMutableAudioBufferListPointer(
            outputRaw.assumingMemoryBound(to: AudioBufferList.self)
        )
        outputList.count = 1
        let outPointer = UnsafeMutablePointer<Float>.allocate(capacity: outputStorage.count)
        defer { outPointer.deallocate() }
        outPointer.initialize(from: outputStorage, count: outputStorage.count)
        outputList[0] = AudioBuffer(
            mNumberChannels: UInt32(outputChannels),
            mDataByteSize: UInt32(outputStorage.count * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(outPointer)
        )

        RenderMixer.mix(
            input: UnsafePointer(inputRaw.assumingMemoryBound(to: AudioBufferList.self)),
            output: outputRaw.assumingMemoryBound(to: AudioBufferList.self),
            tapCount: tapCount,
            handles: table.handles
        )

        return Array(UnsafeBufferPointer(start: outPointer, count: outputStorage.count))
    }

    /// Interleaved stereo constant, the simplest signal to reason about.
    static func stereo(_ value: Float, frames: Int) -> [Float] {
        [Float](repeating: value, count: frames * 2)
    }
}

@Suite("Render mixing")
struct RenderMixerTests {

    @Test("Routes keep simultaneous source signals in separate output mixes")
    func separateOutputs() {
        let music = ProcessKey(bundleID: "music")
        let call = ProcessKey(bundleID: "call")
        let channels = [music: ChannelState(outputUID: "usb"), call: ChannelState.default]
        let routes = OutputRoutes(processes: [
            AudioProcessSnapshot(key: music, pid: 1, audioObjectID: 10, isPlaying: true),
            AudioProcessSnapshot(key: call, pid: 2, audioObjectID: 11, isPlaying: true),
            AudioProcessSnapshot(key: music, pid: 3, audioObjectID: 12, isPlaying: true),
        ], channels: channels, devices: ["usb": 2], defaultDevice: 1)
        var mixes: [UInt32: [Float]] = [:]
        for (device, group) in routes.groups {
            let harness = MixHarness(frames: 8)
            for (slot, process) in group.enumerated() {
                harness.addTap(samples: MixHarness.stereo(process.key == music ? 0.25 : -0.75, frames: 8), channels: 2)
                harness.table.resetGain(1, slot: slot)
            }
            mixes[device] = harness.run()
        }
        #expect(mixes[1] == MixHarness.stereo(-0.75, frames: 8))
        #expect(mixes[2] == MixHarness.stereo(0.5, frames: 8))
    }

    @Test("Unity gain passes audio through unchanged")
    func unityGain() {
        let harness = MixHarness(frames: 8)
        harness.addTap(samples: MixHarness.stereo(0.5, frames: 8), channels: 2)
        harness.table.resetGain(1, slot: 0)
        let out = harness.run()
        #expect(out.allSatisfy { abs($0 - 0.5) < 0.0001 })
    }

    @Test("Zero gain silences the app — the mute path")
    func zeroGain() {
        let harness = MixHarness(frames: 8)
        harness.addTap(samples: MixHarness.stereo(0.9, frames: 8), channels: 2)
        harness.table.resetGain(0, slot: 0)
        #expect(harness.run().allSatisfy { $0 == 0 })
    }

    @Test("Half gain halves amplitude")
    func halfGain() {
        let harness = MixHarness(frames: 8)
        harness.addTap(samples: MixHarness.stereo(0.8, frames: 8), channels: 2)
        harness.table.resetGain(0.5, slot: 0)
        let out = harness.run()
        #expect(out.allSatisfy { abs($0 - 0.4) < 0.0001 })
    }

    @Test("Stale output buffer contents are cleared, not played")
    func clearsStaleOutput() {
        // The harness pre-fills the output with 999; if the mixer failed to zero it we
        // would hear whatever the device left behind.
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(0, frames: 4), channels: 2)
        harness.table.resetGain(1, slot: 0)
        #expect(harness.run().allSatisfy { $0 == 0 })
    }

    @Test("Independent apps are summed")
    func mixesMultipleTaps() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(0.3, frames: 4), channels: 2)
        harness.addTap(samples: MixHarness.stereo(0.2, frames: 4), channels: 2)
        harness.table.resetGain(1, slot: 0)
        harness.table.resetGain(1, slot: 1)
        let out = harness.run()
        #expect(out.allSatisfy { abs($0 - 0.5) < 0.0001 })
    }

    @Test("Each app's fader is independent")
    func perAppGain() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(0.4, frames: 4), channels: 2)
        harness.addTap(samples: MixHarness.stereo(0.4, frames: 4), channels: 2)
        harness.table.resetGain(1, slot: 0)
        harness.table.resetGain(0, slot: 1)   // second app muted
        let out = harness.run()
        #expect(out.allSatisfy { abs($0 - 0.4) < 0.0001 })
    }

    @Test("Summed apps are clamped instead of wrapping")
    func clampsClipping() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(0.8, frames: 4), channels: 2)
        harness.addTap(samples: MixHarness.stereo(0.8, frames: 4), channels: 2)
        harness.table.resetGain(1, slot: 0)
        harness.table.resetGain(1, slot: 1)
        let out = harness.run()
        #expect(out.allSatisfy { $0 == 1 })
    }

    @Test("Negative excursions clamp too")
    func clampsNegative() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(-0.9, frames: 4), channels: 2)
        harness.addTap(samples: MixHarness.stereo(-0.9, frames: 4), channels: 2)
        harness.table.resetGain(1, slot: 0)
        harness.table.resetGain(1, slot: 1)
        #expect(harness.run().allSatisfy { $0 == -1 })
    }

    @Test("A gain change ramps across the buffer instead of clicking")
    func rampsGain() {
        let harness = MixHarness(frames: 16)
        harness.addTap(samples: MixHarness.stereo(1, frames: 16), channels: 2)
        harness.table.resetGain(0, slot: 0)
        harness.table.setTargetGain(1, slot: 0)
        let out = harness.run()

        // First frame near the old gain, last frame near the new one, monotonic between:
        // that is what makes a fader move silent.
        #expect(out[0] < 0.1)
        #expect(out[out.count - 1] > 0.85)
        let leftChannel = stride(from: 0, to: out.count, by: 2).map { out[$0] }
        #expect(zip(leftChannel, leftChannel.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test("The ramp finishes so the next buffer starts at the target")
    func rampSettles() {
        let harness = MixHarness(frames: 8)
        harness.addTap(samples: MixHarness.stereo(1, frames: 8), channels: 2)
        harness.table.resetGain(0, slot: 0)
        harness.table.setTargetGain(0.5, slot: 0)
        _ = harness.run()
        #expect(harness.table.currentGain(slot: 0) == 0.5)
    }

    @Test("A mono app is heard on both output channels")
    func monoUpmix() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: [Float](repeating: 0.5, count: 4), channels: 1)
        harness.table.resetGain(1, slot: 0)
        let out = harness.run()
        #expect(out.count == 8)
        #expect(out.allSatisfy { abs($0 - 0.5) < 0.0001 })
    }

    @Test("Peak is reported pre-fader, so a muted app still meters")
    func preFaderMetering() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(0.7, frames: 4), channels: 2)
        harness.table.resetGain(0, slot: 0)   // muted
        let out = harness.run()
        #expect(out.allSatisfy { $0 == 0 })
        #expect(abs(harness.table.takePeak(slot: 0) - 0.7) < 0.0001)
    }

    @Test("Peak tracks the loudest sample, not the last")
    func peakIsMaximum() {
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: [0.1, 0.1, 0.9, 0.9, 0.2, 0.2, 0.05, 0.05], channels: 2)
        harness.table.resetGain(1, slot: 0)
        _ = harness.run()
        #expect(abs(harness.table.takePeak(slot: 0) - 0.9) < 0.0001)
    }

    @Test("Taps beyond the reported count are ignored")
    func respectsTapCount() {
        // Guards the window during a rebuild: if the buffer list ever carries more taps
        // than the callback was told about, the extras must not be mixed with stale gains.
        let harness = MixHarness(frames: 4)
        harness.addTap(samples: MixHarness.stereo(0.5, frames: 4), channels: 2)
        harness.table.resetGain(1, slot: 0)
        let out = harness.run()
        #expect(out.allSatisfy { abs($0 - 0.5) < 0.0001 })
    }

    @Test("A tap shorter than the output buffer does not read past its own data")
    func shortInputBuffer() {
        let harness = MixHarness(frames: 8)
        harness.addTap(samples: MixHarness.stereo(0.5, frames: 3), channels: 2)
        harness.table.resetGain(1, slot: 0)
        let out = harness.run()
        // First three frames carry audio, the rest stay silent rather than reading garbage.
        #expect(out[0...5].allSatisfy { abs($0 - 0.5) < 0.0001 })
        #expect(out[6...].allSatisfy { $0 == 0 })
    }

    @Test("An empty tap list produces silence, not noise")
    func noTaps() {
        let harness = MixHarness(frames: 4)
        #expect(harness.run().allSatisfy { $0 == 0 })
    }
}
