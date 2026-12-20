import Foundation

/// Persists per-app levels keyed by bundle ID.
///
/// Writes are atomic (temp file + replace) because the app is a menu-bar utility that can
/// be killed at any moment; a truncated JSON file would lose every level the user set.
public final class LevelStore: @unchecked Sendable {
    public struct Snapshot: Codable, Sendable, Equatable {
        public var channels: [String: ChannelState]
        public var version: Int

        public init(channels: [String: ChannelState] = [:], version: Int = 1) {
            self.channels = channels
            self.version = version
        }
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("VolMixer/levels.json")
    }

    private let url: URL
    private let lock = NSLock()

    public init(url: URL = LevelStore.defaultURL()) {
        self.url = url
    }

    public func load() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return Snapshot() }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            // A corrupt file should not stop the mixer from running; start clean.
            return Snapshot()
        }
        return snapshot
    }

    public func save(_ snapshot: Snapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        let temp = dir.appendingPathComponent(".levels.\(UUID().uuidString).tmp")
        try data.write(to: temp, options: .atomic)
        // replaceItemAt is the atomic swap; it also removes the temp file on success.
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
    }

    public func channels(from snapshot: Snapshot) -> [ProcessKey: ChannelState] {
        var out: [ProcessKey: ChannelState] = [:]
        for (bundleID, state) in snapshot.channels {
            out[ProcessKey(bundleID: bundleID)] = state
        }
        return out
    }

    public func snapshot(from channels: [ProcessKey: ChannelState]) -> Snapshot {
        var out: [String: ChannelState] = [:]
        for (key, state) in channels {
            // Don't persist defaults — keeps the file to apps the user actually adjusted.
            guard state.volume != 1 || state.isMuted || state.outputUID != nil else { continue }
            out[key.bundleID] = state
        }
        return Snapshot(channels: out)
    }
}
