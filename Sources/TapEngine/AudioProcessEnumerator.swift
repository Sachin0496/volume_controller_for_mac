import AppKit
import CoreAudio
import Foundation
import AudioCore

/// Discovers which processes Core Audio knows about and which are currently playing.
public struct AudioProcessEnumerator: Sendable {

    /// Processes we never show a strip for.
    ///
    /// `coreaudiod` is the audio server itself. VolMixer is excluded by bundle ID as well as
    /// by pid: the app renders every tapped app's audio, so it always looks like it is
    /// "playing", and a fader for the mixer inside the mixer controls everything at once.
    /// Excluding by bundle rather than only by pid also keeps `volmix-probe` — a different
    /// process — reporting the same list the panel shows.
    private static let excludedBundleIDs: Set<String> = [
        "com.apple.audio.coreaudiod",
        "com.volmixer.app",
    ]

    public init() {}

    public func snapshot() throws -> [AudioProcessSnapshot] {
        let objects = try CA.array(
            CA.systemObject,
            CA.address(kAudioHardwarePropertyProcessObjectList),
            "process object list",
            of: AudioObjectID.self
        )

        let knownApps = Self.runningAppBundleIDs()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var results: [AudioProcessSnapshot] = []
        results.reserveCapacity(objects.count)

        for object in objects {
            let pid: pid_t = (try? CA.value(
                object,
                CA.address(kAudioProcessPropertyPID),
                "process pid",
                default: pid_t(-1)
            )) ?? -1
            guard pid > 0, pid != ownPID else { continue }

            let isPlaying = ((try? CA.value(
                object,
                CA.address(kAudioProcessPropertyIsRunningOutput),
                "process is running output",
                default: UInt32(0)
            )) ?? 0) != 0

            let rawBundleID = Self.identity(object: object, pid: pid)
            guard !Self.excludedBundleIDs.contains(rawBundleID) else { continue }
            // Attribute a helper's audio to the app the user recognises.
            let bundleID = BundleIdentity.canonical(rawBundleID, knownApps: knownApps)

            results.append(AudioProcessSnapshot(
                key: ProcessKey(bundleID: bundleID),
                pid: pid,
                audioObjectID: object,
                isPlaying: isPlaying
            ))
        }

        return results
    }

    /// Bundle IDs of user-facing running applications.
    ///
    /// `.regular` only: agents and daemons are not things a person thinks of as apps with a
    /// volume, and listing forty of them would bury the six that matter.
    public static func runningAppBundleIDs() -> Set<String> {
        var result: Set<String> = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let bundleID = app.bundleIdentifier { result.insert(bundleID) }
        }
        return result
    }

    /// Every running app the mixer should offer a fader for, whether or not it is currently
    /// making a sound.
    public static func runningApps() -> [(bundleID: String, pid: pid_t)] {
        var seen: Set<String> = []
        var result: [(bundleID: String, pid: pid_t)] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bundleID = app.bundleIdentifier,
                  !excludedBundleIDs.contains(bundleID) else { continue }
            guard seen.insert(bundleID).inserted else { continue }
            result.append((bundleID: bundleID, pid: app.processIdentifier))
        }
        return result
    }

    /// The persistence key. Core Audio's bundle ID is preferred, but plenty of audio
    /// producers are not bundled (CLI tools, helper processes), so fall back to the
    /// executable name — still stable across launches, unlike a pid.
    static func identity(object: AudioObjectID, pid: pid_t) -> String {
        if let bundleID = try? CA.string(
            object,
            CA.address(kAudioProcessPropertyBundleID),
            "process bundle ID"
        ), !bundleID.isEmpty {
            return bundleID
        }
        if let app = NSRunningApplication(processIdentifier: pid), let bundleID = app.bundleIdentifier {
            return bundleID
        }
        if let name = executableName(pid: pid) {
            return "exec:\(name)"
        }
        return "pid:\(pid)"
    }

    static func executableName(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self)
        return name.isEmpty ? nil : name
    }
}

/// Display metadata for a channel strip. Kept out of `AudioProcessSnapshot` because it is
/// pure presentation and needs AppKit.
public struct ProcessDisplayInfo: Sendable {
    public let name: String
    public let iconPNGData: Data?
    /// False when we could not find a real name and fell back to the raw identifier.
    /// Callers should not cache an unresolved result — the app may become identifiable a
    /// moment later, and a list of `com.brave.Browser` rows looks broken.
    public let isResolved: Bool

    public init(name: String, iconPNGData: Data?, isResolved: Bool = true) {
        self.name = name
        self.iconPNGData = iconPNGData
        self.isResolved = isResolved
    }

    public static func lookup(pid: pid_t, bundleID: String) -> ProcessDisplayInfo {
        if let info = describe(NSRunningApplication(processIdentifier: pid), bundleID: bundleID) {
            return info
        }
        // The pid may belong to a helper process, which is not an `NSRunningApplication` at
        // all. The bundle ID still identifies the app the audio was attributed to.
        if let info = describe(
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
            bundleID: bundleID
        ) {
            return info
        }
        if bundleID.hasPrefix("exec:") {
            return ProcessDisplayInfo(
                name: String(bundleID.dropFirst(5)),
                iconPNGData: nil,
                isResolved: true
            )
        }
        return ProcessDisplayInfo(name: bundleID, iconPNGData: nil, isResolved: false)
    }

    private static func describe(_ app: NSRunningApplication?, bundleID: String) -> ProcessDisplayInfo? {
        guard let app, let name = app.localizedName, !name.isEmpty else { return nil }
        return ProcessDisplayInfo(
            name: name,
            iconPNGData: app.icon.flatMap(Self.pngData(from:)),
            isResolved: true
        )
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

@_silgen_name("proc_name")
private func proc_name(_ pid: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ size: UInt32) -> Int32
