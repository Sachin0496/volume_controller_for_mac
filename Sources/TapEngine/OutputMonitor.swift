import CoreAudio
import Foundation
import AudioCore

/// Measures what is actually reaching the speakers, minus a set of excluded processes.
///
/// This exists to answer the one question that cannot be answered by reading code: does
/// moving a fader really change loudness? Point it at everything *except* the app that is
/// playing, and whatever it hears is VolMixer's re-rendered output. Silence with the fader
/// down and signal with it up proves the whole chain — muted tap, gain, mix, device.
public final class OutputMonitor {

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)

    public init() {
        peak.initialize(to: 0)
    }

    deinit {
        stop()
        peak.deallocate()
    }

    /// - Parameters:
    ///   - processObjectIDs: processes whose audio must not be counted.
    ///   - excludeSelf: whether to also exclude this process. Pass `false` when *we* are
    ///     the renderer under test and our own output is precisely what should be
    ///     measured; pass `true` when watching another process do the mixing.
    public func start(excluding processObjectIDs: [AudioObjectID], excludeSelf: Bool = true) throws {
        stop()

        var exclusions = processObjectIDs
        if excludeSelf, let ownProcess = Self.ownProcessObject(), !exclusions.contains(ownProcess) {
            exclusions.append(ownProcess)
        }

        let description = CATapDescription(
            stereoGlobalTapButExcludeProcesses: exclusions.map { $0 }
        )
        description.name = "VolMixer output monitor"
        description.isPrivate = true
        // Unmuted: the monitor observes, it must not alter what the user hears.
        description.muteBehavior = .unmuted

        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw TapGraph.tapError(status)
        }

        let outputDevice = try CA.defaultOutputDevice()
        let outputUID = try CA.deviceUID(outputDevice)
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VolMixer Monitor",
            kAudioAggregateDeviceUIDKey: "com.volmixer.monitor.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true],
            ],
        ]

        var device = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary,
            &device
        )
        guard aggregateStatus == noErr else {
            throw InterceptorError.coreAudio(aggregateStatus, "creating monitor aggregate device")
        }
        aggregate = device

        let peak = self.peak
        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil) {
            _, inputData, _, outputData, _ in
            OutputMonitor.observe(input: inputData, output: outputData, peak: peak)
        }
        guard procStatus == noErr, let procID else {
            throw InterceptorError.coreAudio(procStatus, "creating monitor IOProc")
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregate, procID)
        guard startStatus == noErr else {
            throw InterceptorError.coreAudio(startStatus, "starting monitor")
        }
    }

    public func stop() {
        if let ioProcID {
            AudioDeviceStop(aggregate, ioProcID)
            AudioDeviceDestroyIOProcID(aggregate, ioProcID)
            self.ioProcID = nil
        }
        if aggregate != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// Our own process as Core Audio sees it, or nil if it has no audio object yet.
    static func ownProcessObject() -> AudioObjectID? {
        var addr = CA.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &pid) { pidPointer in
            AudioObjectGetPropertyData(
                CA.systemObject,
                &addr,
                UInt32(MemoryLayout<pid_t>.size),
                pidPointer,
                &size,
                &object
            )
        }
        guard status == noErr, object != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return object
    }

    public func takePeak() -> Float {
        let value = peak[0]
        peak[0] = 0
        return value
    }

    /// Render thread: read the tap, write silence to the device.
    ///
    /// Writing silence rather than passing audio through is deliberate — the monitor is one
    /// more client of the output device, and echoing what it hears would double every
    /// sound on the machine.
    @inline(__always)
    private static func observe(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>,
        peak: UnsafeMutablePointer<Float>
    ) {
        let outputList = UnsafeMutableAudioBufferListPointer(output)
        for index in 0..<outputList.count {
            if let data = outputList[index].mData {
                memset(data, 0, Int(outputList[index].mDataByteSize))
            }
        }

        let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var observed: Float = 0
        for index in 0..<inputList.count {
            let buffer = inputList[index]
            guard let raw = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = raw.assumingMemoryBound(to: Float.self)
            for sample in 0..<count {
                let magnitude = abs(samples[sample])
                // Non-finite samples are junk, not signal; counting them would report a
                // wall of noise where there is silence.
                if magnitude.isFinite && magnitude > observed { observed = magnitude }
            }
            // Clear what we just read. When no process feeds the tap, Core Audio does not
            // zero the buffer, so the same stale bytes would be measured cycle after cycle
            // and silence would read as loud. Wiping means anything we see next cycle was
            // genuinely delivered.
            memset(raw, 0, Int(buffer.mDataByteSize))
        }
        if observed > peak[0] { peak[0] = observed }
    }
}
