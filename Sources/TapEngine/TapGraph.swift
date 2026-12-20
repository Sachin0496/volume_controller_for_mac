import CoreAudio
import Foundation
import AudioCore

/// Owns the live Core Audio graph: one muted process tap per app, one private aggregate
/// device wrapping one selected output device, one IOProc that applies gain and mixes.
///
/// Not thread-safe by design — the interceptor drives it from one serial queue. The only
/// thing the render thread touches is `RTChannelTable`, through raw pointers.
final class TapGraph {

    struct Tap {
        let key: ProcessKey
        let tapID: AudioObjectID
        let uid: String
        let slot: Int
    }

    private(set) var taps: [Tap] = []
    private(set) var outputDevice: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDevice = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var running = false

    let table = RTChannelTable()

    /// All render slots belonging to each channel.
    ///
    /// One key can own several slots: a browser plays from more than one helper process, and
    /// they are collapsed onto a single strip. Every one of those taps has to follow that
    /// strip's fader, so this deliberately is not a one-to-one map.
    var slotsByKey: [ProcessKey: [Int]] {
        var result: [ProcessKey: [Int]] = [:]
        for tap in taps {
            result[tap.key, default: []].append(tap.slot)
        }
        return result
    }

    var isRunning: Bool { running }
    var tapCount: Int { taps.count }

    // MARK: - Lifecycle

    /// Tear down and rebuild the whole graph for a new set of processes.
    ///
    /// A full rebuild rather than an in-place tap-list update: the tap list determines the
    /// input stream layout the render callback depends on, and rebuilding is the only way
    /// to guarantee the callback and the layout never disagree. The gap is a few
    /// milliseconds, and the interceptor debounces process churn so it is rare.
    func rebuild(for processes: [AudioProcessSnapshot], gains: [ProcessKey: Float], device: AudioObjectID) throws {
        teardown()

        guard !processes.isEmpty else { return }

        guard device != AudioObjectID(kAudioObjectUnknown) else {
            throw InterceptorError.coreAudio(kAudioHardwareBadDeviceError, "no output device")
        }
        outputDevice = device
        let deviceUID = try CA.deviceUID(device)

        var created: [Tap] = []
        for (index, process) in processes.prefix(RTChannelTable.capacity).enumerated() {
            do {
                let tap = try makeTap(for: process, slot: index)
                created.append(tap)
                table.resetGain(gains[process.key] ?? 1, slot: index)
            } catch {
                // One uncooperative process must not take the whole mixer down; the rest
                // of the apps still get their faders.
                destroy(taps: created)
                throw error
            }
        }
        taps = created

        do {
            aggregateDevice = try makeAggregateDevice(outputUID: deviceUID, taps: created)
            try startIO()
        } catch {
            teardown()
            throw error
        }
    }

    func teardown() {
        stopIO()
        destroy(taps: taps)
        taps = []
        if aggregateDevice != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDevice)
            aggregateDevice = AudioObjectID(kAudioObjectUnknown)
        }
        outputDevice = AudioObjectID(kAudioObjectUnknown)
    }

    private func destroy(taps: [Tap]) {
        for tap in taps {
            AudioHardwareDestroyProcessTap(tap.tapID)
        }
    }

    // MARK: - Taps

    private func makeTap(for process: AudioProcessSnapshot, slot: Int) throws -> Tap {
        let description = CATapDescription(stereoMixdownOfProcesses: [AudioObjectID(process.audioObjectID)])
        description.name = "VolMixer: \(process.key.bundleID)"
        // Private keeps the tap out of other apps' device lists.
        description.isPrivate = true
        // The whole point: cut the app's own path to the speakers so our mixed, gained
        // output is the only one that reaches the device.
        description.muteBehavior = .mutedWhenTapped

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw Self.tapError(status)
        }
        return Tap(key: process.key, tapID: tapID, uid: description.uuid.uuidString, slot: slot)
    }

    /// Core Audio reports a missing audio-capture grant as a generic "illegal operation",
    /// which is indistinguishable from other failures by code alone — but in practice it
    /// is overwhelmingly the permission case, and reporting it as such gives the user
    /// something actionable instead of a hex code.
    static func tapError(_ status: OSStatus) -> InterceptorError {
        switch status {
        case kAudioHardwareIllegalOperationError, kAudioHardwareNotRunningError:
            return .permissionDenied
        default:
            return .coreAudio(status, "creating process tap")
        }
    }

    // MARK: - Aggregate device

    private func makeAggregateDevice(outputUID: String, taps: [Tap]) throws -> AudioObjectID {
        let uid = "com.volmixer.aggregate.\(UUID().uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VolMixer Output",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            // Private: never appears in Sound settings or other apps' device pickers.
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID, kAudioSubDeviceInputChannelsKey: 0],
            ],
            kAudioAggregateDeviceTapListKey: taps.map { tap in
                [
                    kAudioSubTapUIDKey: tap.uid,
                    // Taps run on their process's clock, the device on its own; without
                    // drift compensation they slowly slip and you hear dropouts.
                    kAudioSubTapDriftCompensationKey: true,
                ]
            },
        ]

        var device = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else {
            throw InterceptorError.coreAudio(status, "creating aggregate device")
        }
        return device
    }

    // MARK: - IO

    private func startIO() throws {
        // RenderMixer expects one input per tap and one interleaved output.
        // Some duplex interfaces expose microphone streams even when we request
        // zero hardware inputs. Never treat that signal as a process tap.
        let inputs: [AudioStreamID] = try CA.array(
            aggregateDevice, CA.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput),
            "aggregate input streams", of: AudioStreamID.self
        )
        let outputs: [AudioStreamID] = try CA.array(
            aggregateDevice, CA.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput),
            "aggregate output streams", of: AudioStreamID.self
        )
        guard inputs.count == taps.count, outputs.count == 1 else {
            throw InterceptorError.coreAudio(kAudioHardwareUnsupportedOperationError, "unsupported output stream layout")
        }
        let handles = table.handles
        let tapCount = taps.count

        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateDevice, nil) {
            _, inputData, _, outputData, _ in
            RenderMixer.mix(
                input: inputData,
                output: outputData,
                tapCount: tapCount,
                handles: handles
            )
        }
        guard status == noErr, let procID else {
            throw InterceptorError.coreAudio(status, "creating IOProc")
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateDevice, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateDevice, procID)
            ioProcID = nil
            throw InterceptorError.coreAudio(startStatus, "starting aggregate device")
        }
        running = true
    }

    private func stopIO() {
        guard let ioProcID else { running = false; return }
        AudioDeviceStop(aggregateDevice, ioProcID)
        AudioDeviceDestroyIOProcID(aggregateDevice, ioProcID)
        self.ioProcID = nil
        running = false
    }
}
