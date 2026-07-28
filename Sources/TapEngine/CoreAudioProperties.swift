
import CoreAudio
import Foundation
import AudioCore

/// Thin, throwing wrappers over the `AudioObjectGetPropertyData` family.
///
/// The raw C API needs a size probe, a mutable address struct and a scratch buffer for
/// every single read. Doing that inline everywhere is where Core Audio code goes to die,
/// so it lives here once.
enum CA {
    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var addr = addr
        return AudioObjectHasProperty(object, &addr)
    }

    static func dataSize(
        _ object: AudioObjectID,
        _ addr: AudioObjectPropertyAddress,
        _ context: String
    ) throws -> UInt32 {
        var addr = addr
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size)
        guard status == noErr else { throw InterceptorError.coreAudio(status, "size of \(context)") }
        return size
    }

    static func value<T>(
        _ object: AudioObjectID,
        _ addr: AudioObjectPropertyAddress,
        _ context: String,
        default defaultValue: T
    ) throws -> T {
        var addr = addr
        var size = UInt32(MemoryLayout<T>.size)
        var value = defaultValue
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, pointer)
        }
        guard status == noErr else { throw InterceptorError.coreAudio(status, context) }
        return value
    }

    static func array<T>(
        _ object: AudioObjectID,
        _ addr: AudioObjectPropertyAddress,
        _ context: String,
        of type: T.Type
    ) throws -> [T] {
        let size = try dataSize(object, addr, context)
        let count = Int(size) / MemoryLayout<T>.size
        guard count > 0 else { return [] }
        var addr = addr
        var mutableSize = size
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { buffer.deallocate() }
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &mutableSize, buffer)
        guard status == noErr else { throw InterceptorError.coreAudio(status, context) }
        return Array(UnsafeBufferPointer(start: buffer, count: Int(mutableSize) / MemoryLayout<T>.size))
    }

    static func string(
        _ object: AudioObjectID,
        _ addr: AudioObjectPropertyAddress,
        _ context: String
    ) throws -> String {
        var addr = addr
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: CFString? = nil
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, pointer)
        }
        guard status == noErr else { throw InterceptorError.coreAudio(status, context) }
        guard let value else { throw InterceptorError.coreAudio(kAudioHardwareUnknownPropertyError, context) }
        return value as String
    }

    static func setValue<T>(
        _ object: AudioObjectID,
        _ addr: AudioObjectPropertyAddress,
        _ value: T,
        _ context: String
    ) throws {
        var addr = addr
        var value = value
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), pointer)
        }
        guard status == noErr else { throw InterceptorError.coreAudio(status, "set \(context)") }
    }

    // MARK: - Devices

    static var systemObject: AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }

    static func defaultOutputDevice() throws -> AudioObjectID {
        try value(
            systemObject,
            address(kAudioHardwarePropertyDefaultOutputDevice),
            "default output device",
            default: AudioObjectID(kAudioObjectUnknown)
        )
    }

    static func setDefaultOutputDevice(_ device: AudioObjectID) throws {
        try setValue(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice), device, "default output device")
    }

    static func deviceUID(_ device: AudioObjectID) throws -> String {
        try string(device, address(kAudioDevicePropertyDeviceUID), "device UID")
    }

    static func deviceName(_ device: AudioObjectID) -> String {
        (try? string(device, address(kAudioObjectPropertyName), "device name")) ?? "Unknown device"
    }

    static func allDevices() throws -> [AudioObjectID] {
        try array(systemObject, address(kAudioHardwarePropertyDevices), "device list", of: AudioObjectID.self)
    }

    /// A device is an output if it has at least one channel in the output scope.
    static func isOutputDevice(_ device: AudioObjectID) -> Bool {
        outputChannelCount(device) > 0
    }

    static func outputChannelCount(_ device: AudioObjectID) -> Int {
        channelCount(device, scope: kAudioObjectPropertyScopeOutput)
    }

    static func channelCount(_ object: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        let addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        guard let size = try? dataSize(object, addr, "stream configuration"), size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        var mutableAddr = addr
        var mutableSize = size
        guard AudioObjectGetPropertyData(object, &mutableAddr, 0, nil, &mutableSize, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double {
        (try? value(device, address(kAudioDevicePropertyNominalSampleRate), "sample rate", default: Double(0))) ?? 0
    }

    /// Elements to try for a device's output volume.
    ///
    /// Some devices publish a single main volume control; others only publish one per
    /// channel and have no main element at all. Trying main first and falling back to the
    /// stereo pair covers both without needing the deprecated
    /// `AudioHardwareService` shim, which the SDK marks "no longer supported".
    private static let volumeElements: [AudioObjectPropertyElement] = [
        kAudioObjectPropertyElementMain, 1, 2,
    ]

    /// The output device's volume, 0...1. Not every device exposes one (aggregate devices
    /// and some USB interfaces do not), hence the optional.
    static func virtualMainVolume(_ device: AudioObjectID) -> Float? {
        var total: Float = 0
        var count = 0
        for element in volumeElements {
            let addr = address(
                kAudioDevicePropertyVolumeScalar,
                scope: kAudioObjectPropertyScopeOutput,
                element: element
            )
            guard has(device, addr) else { continue }
            guard let value: Float32 = try? self.value(device, addr, "device volume", default: Float32(0)) else {
                continue
            }
            if element == kAudioObjectPropertyElementMain { return value }
            total += value
            count += 1
        }
        guard count > 0 else { return nil }
        return total / Float(count)
    }

    static func setVirtualMainVolume(_ volume: Float, device: AudioObjectID) {
        let clamped = Float32(min(max(volume, 0), 1))
        for element in volumeElements {
            let addr = address(
                kAudioDevicePropertyVolumeScalar,
                scope: kAudioObjectPropertyScopeOutput,
                element: element
            )
            guard has(device, addr) else { continue }
            var settable = DarwinBoolean(false)
            var mutableAddr = addr
            guard AudioObjectIsPropertySettable(device, &mutableAddr, &settable) == noErr,
                  settable.boolValue else {
                continue
            }
            try? setValue(device, addr, clamped, "device volume")
            // A main control governs the whole device; per-channel controls all need setting.
            if element == kAudioObjectPropertyElementMain { return }
        }
    }

    static func isMuted(_ device: AudioObjectID) -> Bool? {
        let addr = address(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        guard has(device, addr) else { return nil }
        let muted: UInt32? = try? value(device, addr, "device mute", default: UInt32(0))
        return muted.map { $0 != 0 }
    }

    static func setMuted(_ muted: Bool, device: AudioObjectID) {
        let addr = address(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        guard has(device, addr) else { return }
        try? setValue(device, addr, UInt32(muted ? 1 : 0), "device mute")
    }
}
