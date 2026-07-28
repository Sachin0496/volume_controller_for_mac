import AudioCore
import CoreAudio
import Foundation

/// Carries audio from the virtual device to real hardware.
///
/// The HAL plugin is not a sound card — audio written to it goes nowhere on its own. This
/// makes the virtual device the system default output, then pulls its loopback stream and
/// pushes it to the previously-selected hardware device, so the user still hears
/// everything while the driver applies per-app gain on the way through.
final class DriverPump {

    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var previousDefault: AudioObjectID?
    private var running = false

    /// Where the audio should end up. Captured before we hijack the default output, since
    /// afterwards the "default" is our own virtual device.
    private(set) var destination = AudioObjectID(kAudioObjectUnknown)

    func start(virtualDevice: AudioObjectID) throws {
        stop()

        let currentDefault = try defaultOutputDevice()
        guard currentDefault != virtualDevice else {
            // Our device is already the default, which means a previous run left it that
            // way. Without a real destination the pump would feed itself.
            throw InterceptorError.coreAudio(
                kAudioHardwareIllegalOperationError,
                "the VolMixer device is already the default output; select real hardware first"
            )
        }
        destination = currentDefault
        previousDefault = currentDefault

        aggregate = try makeAggregate(input: virtualDevice, output: currentDefault)
        try startIO()
        // Only take over the default output once audio is actually flowing, so there is no
        // window where the system plays into a device nobody is draining.
        try setDefaultOutputDevice(virtualDevice)
        running = true
    }

    func stop() {
        if let ioProcID {
            AudioDeviceStop(aggregate, ioProcID)
            AudioDeviceDestroyIOProcID(aggregate, ioProcID)
            self.ioProcID = nil
        }
        if aggregate != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        // Hand the user's output device back. Leaving the system pointed at a virtual
        // device with no pump is total silence, which is the worst possible failure mode.
        if let previousDefault {
            try? setDefaultOutputDevice(previousDefault)
            self.previousDefault = nil
        }
        running = false
    }

    var isRunning: Bool { running }

    // MARK: - Graph

    private func makeAggregate(input: AudioObjectID, output: AudioObjectID) throws -> AudioObjectID {
        let inputUID = try deviceUID(input)
        let outputUID = try deviceUID(output)
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VolMixer Pump",
            kAudioAggregateDeviceUIDKey: "com.volmixer.pump.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [
                // Drift compensation on the virtual device: it runs on the driver's clock
                // and the hardware on its own, so they slowly diverge.
                [kAudioSubDeviceUIDKey: inputUID, kAudioSubDeviceDriftCompensationKey: 1],
                [kAudioSubDeviceUIDKey: outputUID],
            ],
        ]

        var device = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else {
            throw InterceptorError.coreAudio(status, "creating pump aggregate device")
        }
        return device
    }

    private func startIO() throws {
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, nil) {
            _, inputData, _, outputData, _ in
            DriverPump.copy(input: inputData, output: outputData)
        }
        guard status == noErr, let procID else {
            throw InterceptorError.coreAudio(status, "creating pump IOProc")
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregate, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregate, procID)
            ioProcID = nil
            throw InterceptorError.coreAudio(startStatus, "starting pump")
        }
    }

    /// Straight copy on the render thread — the driver has already applied per-app gain,
    /// so the pump must not touch the samples.
    @inline(__always)
    private static func copy(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>
    ) {
        let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputList = UnsafeMutableAudioBufferListPointer(output)
        guard inputList.count > 0, outputList.count > 0 else { return }

        let source = inputList[0]
        let sink = outputList[0]
        guard let sourceData = source.mData, let sinkData = sink.mData else { return }

        let bytes = min(Int(source.mDataByteSize), Int(sink.mDataByteSize))
        memcpy(sinkData, sourceData, bytes)
        // If the destination expects more than the loopback provided, silence the rest
        // rather than leaving the device's previous buffer contents to be played.
        if Int(sink.mDataByteSize) > bytes {
            memset(sinkData.advanced(by: bytes), 0, Int(sink.mDataByteSize) - bytes)
        }
    }

    // MARK: - Device helpers

    private func defaultOutputDevice() throws -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device
        )
        guard status == noErr else {
            throw InterceptorError.coreAudio(status, "reading default output device")
        }
        return device
    }

    private func setDefaultOutputDevice(_ device: AudioObjectID) throws {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = device
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioObjectID>.size),
            &value
        )
        guard status == noErr else {
            throw InterceptorError.coreAudio(status, "setting default output device")
        }
    }

    private func deviceUID(_ device: AudioObjectID) throws -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: CFString? = nil
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else {
            throw InterceptorError.coreAudio(status, "reading device UID")
        }
        return value as String
    }
}
