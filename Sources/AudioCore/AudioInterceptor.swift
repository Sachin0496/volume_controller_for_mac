import Foundation

/// Why a backend can or cannot run right now.
public enum InterceptorAvailability: Equatable, Sendable {
    case ready
    /// Core Audio process taps need the audio-capture TCC grant.
    case needsPermission
    /// The virtual driver is not installed in /Library/Audio/Plug-Ins/HAL.
    case needsInstall
    /// This OS is too old for the backend, or the backend failed irrecoverably.
    case unsupported(String)
}

public enum InterceptorKind: String, Equatable, Sendable, Codable, CaseIterable {
    case processTap
    case virtualDriver
}

/// The seam between the mixer and however we happen to be intercepting audio.
///
/// Everything above this protocol — store, persistence, UI — is backend-agnostic, which
/// is what lets the process-tap and virtual-driver backends coexist and be swapped at
/// runtime without touching the rest of the app.
public protocol AudioInterceptor: AnyObject {
    var kind: InterceptorKind { get }
    var availability: InterceptorAvailability { get }

    /// Called on the main thread whenever the set of audio-playing processes changes.
    var onProcessesChanged: (@Sendable ([AudioProcessSnapshot]) -> Void)? { get set }

    func start() throws
    func stop()

    /// Push the full desired state. Idempotent — the engine diffs internally.
    func apply(channels: [ProcessKey: ChannelState])

    /// Consume the peak level seen since the last call, per channel.
    func drainPeaks() -> [ProcessKey: Float]
}

public enum InterceptorError: Error, LocalizedError {
    case permissionDenied
    case coreAudio(OSStatus, String)
    case notInstalled
    case unsupportedOS

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "VolMixer needs permission to record system audio."
        case .coreAudio(let status, let context):
            return "Core Audio error \(status) (\(fourCC(status))) during \(context)."
        case .notInstalled:
            return "The VolMixer audio driver is not installed."
        case .unsupportedOS:
            return "This backend requires a newer version of macOS."
        }
    }
}

/// Core Audio error codes are usually packed four-character codes; printing them raw
/// makes debugging needlessly hard.
public func fourCC(_ value: OSStatus) -> String {
    let bytes = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
    let printable = bytes.allSatisfy { $0 >= 32 && $0 < 127 }
    guard printable else { return "\(value)" }
    return String(decoding: bytes, as: UTF8.self)
}
