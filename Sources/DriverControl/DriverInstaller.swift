import CoreAudio
import Foundation

/// Finds out whether the HAL plugin is installed and loaded.
///
/// Installing itself is a privileged copy into /Library plus a coreaudiod restart, which
/// needs an admin password — that is `make install-driver`, not something the app does
/// behind the user's back.
public enum DriverInstaller {

    public enum Status: Equatable, Sendable {
        /// Bundle present and answering our protocol.
        case ready(version: String)
        /// Bundle present but coreaudiod has not loaded it — needs a restart.
        case installedNotLoaded
        case notInstalled
    }

    public static var bundlePath: String {
        "\(DriverProtocol.installDirectory)/\(DriverProtocol.bundleName)"
    }

    public static func status() -> Status {
        let installed = FileManager.default.fileExists(atPath: bundlePath)
        guard let device = findDevice() else {
            return installed ? .installedNotLoaded : .notInstalled
        }
        guard let version = readVersion(device: device) else {
            return .installedNotLoaded
        }
        return .ready(version: version)
    }

    /// Locate the driver's device by UID rather than by name — names are localizable and
    /// users can rename devices, UIDs cannot change.
    public static func findDevice() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid = DriverProtocol.deviceUID as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &uid) { uidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                UInt32(MemoryLayout<CFString>.size),
                uidPointer,
                &size,
                &device
            )
        }
        guard status == noErr, device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return device
    }

    static func readVersion(device: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: DriverProtocol.Selector.version,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: CFString? = nil
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }

    /// The commands the user has to run themselves. Surfaced in the UI verbatim so nobody
    /// has to guess what VolMixer wants to do with sudo.
    public static var installCommand: String { "make install-driver" }
    public static var uninstallCommand: String { "make uninstall-driver" }
}
