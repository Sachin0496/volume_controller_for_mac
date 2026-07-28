import Foundation

/// Decides which channel strips exist and in what order.
///
/// Pure and shared: the menu-bar panel and `volmix-probe strips` both call this, so the
/// diagnostic can never disagree with what the app is showing — which is the whole point of
/// having a diagnostic.
public enum MixerLayout {

    public struct Entry: Equatable, Sendable {
        public let key: ProcessKey
        public let pid: pid_t
        public let isPlaying: Bool

        public init(key: ProcessKey, pid: pid_t, isPlaying: Bool) {
            self.key = key
            self.pid = pid
            self.isPlaying = isPlaying
        }
    }

    /// - Parameters:
    ///   - playing: Core Audio processes currently producing output.
    ///   - runningApps: user-facing running applications, whether or not they make sound.
    ///   - displayName: resolves a bundle ID to the name shown, used for ordering. Sorting
    ///     on the bundle ID instead would put "com.apple.Music" under C.
    public static func entries(
        playing: [AudioProcessSnapshot],
        runningApps: [(bundleID: String, pid: pid_t)],
        displayName: (ProcessKey) -> String
    ) -> [Entry] {
        var seen = Set<ProcessKey>()
        var result: [Entry] = []

        // Anything audible right now, first — including sources that are not "apps" at all
        // (a command-line player, a helper with no parent), because a fader you cannot see
        // is a fader you cannot use.
        for snapshot in playing where seen.insert(snapshot.key).inserted {
            result.append(Entry(key: snapshot.key, pid: snapshot.pid, isPlaying: true))
        }

        // Then every running app, so a level can be set before the app makes a sound.
        for app in runningApps {
            let key = ProcessKey(bundleID: app.bundleID)
            guard seen.insert(key).inserted else { continue }
            result.append(Entry(key: key, pid: app.pid, isPlaying: false))
        }

        return result.sorted { left, right in
            if left.isPlaying != right.isPlaying { return left.isPlaying }
            return displayName(left.key).localizedStandardCompare(displayName(right.key)) == .orderedAscending
        }
    }
}
