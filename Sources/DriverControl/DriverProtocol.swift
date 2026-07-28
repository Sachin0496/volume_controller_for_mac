import CoreAudio
import Foundation

/// The contract between VolMixer and its HAL plugin.
///
/// Both sides must agree exactly: these selectors are mirrored in the C++ driver's
/// `VolMixerProtocol.h`. Change one without the other and the app talks to a driver that
/// does not answer.
public enum DriverProtocol {

    /// Bundle identifier and install location of the HAL plugin.
    public static let bundleID = "com.volmixer.driver"
    public static let bundleName = "VolMixerDriver.driver"
    public static let installDirectory = "/Library/Audio/Plug-Ins/HAL"

    /// Device UID the driver publishes, used to find it among the system's devices.
    public static let deviceUID = "VolMixerDevice_UID"

    /// Custom device properties. Four-character codes in the `vmx…` space so they cannot
    /// collide with Apple's selectors.
    public enum Selector {
        /// Read: driver version. Also the liveness check — if this answers, the driver is
        /// loaded and speaking our protocol.
        public static let version = fourCharCode("vmxv")
        /// Write: a serialized `ClientGainCommand` setting one client's gain.
        public static let clientGain = fourCharCode("vmxg")
        /// Read: serialized `[ClientReport]`, the clients the driver currently sees.
        public static let clientList = fourCharCode("vmxc")
        /// Read: serialized `[ClientPeak]`, per-client peak since the last read.
        public static let clientPeaks = fourCharCode("vmxp")
    }

    /// Sent to the driver to set one client's gain. Bundle ID rather than pid: the driver
    /// tracks clients by both, and bundle ID survives an app relaunch.
    public struct ClientGainCommand: Codable, Sendable {
        public var bundleID: String
        public var gain: Float

        public init(bundleID: String, gain: Float) {
            self.bundleID = bundleID
            self.gain = gain
        }
    }

    public struct ClientReport: Codable, Sendable {
        public var bundleID: String
        public var pid: pid_t
        public var isActive: Bool

        public init(bundleID: String, pid: pid_t, isActive: Bool) {
            self.bundleID = bundleID
            self.pid = pid
            self.isActive = isActive
        }
    }

    public struct ClientPeak: Codable, Sendable {
        public var bundleID: String
        public var peak: Float

        public init(bundleID: String, peak: Float) {
            self.bundleID = bundleID
            self.peak = peak
        }
    }

    static func fourCharCode(_ string: StaticString) -> AudioObjectPropertySelector {
        let bytes = Array(String(describing: string).utf8)
        precondition(bytes.count == 4, "four-character codes must be exactly four bytes")
        return AudioObjectPropertySelector(
            UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        )
    }
}
