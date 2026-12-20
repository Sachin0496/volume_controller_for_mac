import Foundation

/// Stable identity for a channel. Bundle ID is the persistence key; pid identifies the
/// live process. Two instances of the same app share one strip.
public struct ProcessKey: Hashable, Sendable, Codable, CustomStringConvertible {
    public let bundleID: String

    public init(bundleID: String) {
        self.bundleID = bundleID
    }

    public var description: String { bundleID }
}

/// A process currently known to Core Audio, as reported by an interceptor.
public struct AudioProcessSnapshot: Hashable, Sendable {
    public let key: ProcessKey
    public let pid: pid_t
    public let audioObjectID: UInt32
    public let isPlaying: Bool

    public init(key: ProcessKey, pid: pid_t, audioObjectID: UInt32, isPlaying: Bool) {
        self.key = key
        self.pid = pid
        self.audioObjectID = audioObjectID
        self.isPlaying = isPlaying
    }
}

/// User-controlled state for one channel. `volume` is a 0...1 fader position, not a
/// linear gain — see `MixResolver`.
public struct ChannelState: Hashable, Sendable, Codable {
    public var volume: Float
    public var isMuted: Bool
    public var isSoloed: Bool
    /// A stable Core Audio UID. Nil follows the system output.
    public var outputUID: String?

    public static let `default` = ChannelState(volume: 1, isMuted: false, isSoloed: false)

    public init(volume: Float = 1, isMuted: Bool = false, isSoloed: Bool = false, outputUID: String? = nil) {
        self.volume = ChannelState.clampVolume(volume)
        self.isMuted = isMuted
        self.isSoloed = isSoloed
        self.outputUID = outputUID
    }

    public static func clampVolume(_ v: Float) -> Float {
        guard v.isFinite else { return 0 }
        return min(max(v, 0), 1)
    }

    /// Solo is deliberately not persisted: it is a transient monitoring state, and
    /// restoring it at launch would silence apps the user forgot about.
    private enum CodingKeys: String, CodingKey {
        case volume, isMuted, outputUID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.volume = ChannelState.clampVolume(try c.decodeIfPresent(Float.self, forKey: .volume) ?? 1)
        self.isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        self.isSoloed = false
        self.outputUID = try c.decodeIfPresent(String.self, forKey: .outputUID)
    }
}
