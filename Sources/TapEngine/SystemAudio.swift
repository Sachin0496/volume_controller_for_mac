import CoreAudio
import Foundation
import AudioCore

/// The master section: system output volume and output-device selection.
///
/// Separate from the interceptors because it is the same on both backends — it talks to
/// whatever the real output device is, not to anything VolMixer creates.
public enum SystemAudio {

    public struct OutputDevice: Identifiable, Hashable, Sendable {
        public let id: AudioObjectID
        public let uid: String
        public let name: String
        public let channelCount: Int
        public let sampleRate: Double
        public let volume: Float?
        public let isMuted: Bool?
    }

    public static func outputDevices() throws -> [OutputDevice] {
        try CA.allDevices()
            .filter(CA.isOutputDevice)
            .compactMap(describe(device:))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func currentOutputDevice() throws -> OutputDevice? {
        let device = try CA.defaultOutputDevice()
        guard device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return describe(device: device)
    }

    private static func describe(device: AudioObjectID) -> OutputDevice? {
        guard let uid = try? CA.deviceUID(device) else { return nil }
        // The private aggregate devices VolMixer creates must never show up in the
        // device picker — selecting one would route our own output back into itself.
        guard !uid.hasPrefix("com.volmixer.") else { return nil }
        return OutputDevice(
            id: device,
            uid: uid,
            name: CA.deviceName(device),
            channelCount: CA.outputChannelCount(device),
            sampleRate: CA.nominalSampleRate(device),
            volume: CA.virtualMainVolume(device),
            isMuted: CA.isMuted(device)
        )
    }

    public static func selectOutputDevice(_ device: AudioObjectID) throws {
        try CA.setDefaultOutputDevice(device)
    }

    public static func masterVolume() -> Float? {
        guard let device = try? CA.defaultOutputDevice() else { return nil }
        return CA.virtualMainVolume(device)
    }

    public static func setMasterVolume(_ volume: Float) {
        guard let device = try? CA.defaultOutputDevice() else { return }
        CA.setVirtualMainVolume(volume, device: device)
    }

    public static func isMasterMuted() -> Bool {
        guard let device = try? CA.defaultOutputDevice() else { return false }
        return CA.isMuted(device) ?? false
    }

    public static func setMasterMuted(_ muted: Bool) {
        guard let device = try? CA.defaultOutputDevice() else { return }
        CA.setMuted(muted, device: device)
    }

    /// Watch for output-device or volume changes made outside VolMixer (the menu bar
    /// slider, a keyboard volume key, plugging in headphones) so the UI stays honest.
    public static func addChangeListener(
        queue: DispatchQueue,
        _ handler: @escaping @Sendable () -> Void
    ) -> AudioObjectPropertyListenerBlock {
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        for selector in [
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDevices,
        ] {
            var addr = CA.address(selector)
            AudioObjectAddPropertyListenerBlock(CA.systemObject, &addr, queue, block)
        }
        return block
    }

    public static func removeChangeListener(
        _ block: @escaping AudioObjectPropertyListenerBlock,
        queue: DispatchQueue
    ) {
        for selector in [
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDevices,
        ] {
            var addr = CA.address(selector)
            AudioObjectRemovePropertyListenerBlock(CA.systemObject, &addr, queue, block)
        }
    }
}
