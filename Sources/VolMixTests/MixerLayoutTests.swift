import Testing
import Foundation
import AudioCore

@Suite("Channel strip layout")
struct MixerLayoutTests {
    private func playing(_ bundleID: String, pid: pid_t = 100) -> AudioProcessSnapshot {
        AudioProcessSnapshot(
            key: ProcessKey(bundleID: bundleID),
            pid: pid,
            audioObjectID: UInt32(pid),
            isPlaying: true
        )
    }

    private func names(_ pairs: [String: String]) -> (ProcessKey) -> String {
        { pairs[$0.bundleID] ?? $0.bundleID }
    }

    @Test("Running apps get a strip even when silent")
    func idleAppsAppear() {
        // The whole point: you can turn an app down before it makes a sound.
        let entries = MixerLayout.entries(
            playing: [],
            runningApps: [("com.apple.Music", 10), ("com.apple.finder", 11)],
            displayName: names(["com.apple.Music": "Music", "com.apple.finder": "Finder"])
        )
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { !$0.isPlaying })
    }

    @Test("Playing apps sort above idle ones")
    func playingFirst() {
        let entries = MixerLayout.entries(
            playing: [playing("com.zoom.us", pid: 20)],
            runningApps: [("com.apple.Music", 10), ("com.zoom.us", 20)],
            displayName: names(["com.apple.Music": "Music", "com.zoom.us": "Zoom"])
        )
        #expect(entries.first?.key.bundleID == "com.zoom.us")
        #expect(entries.first?.isPlaying == true)
        #expect(entries.last?.isPlaying == false)
    }

    @Test("An app that is both running and playing appears once")
    func noDuplicates() {
        let entries = MixerLayout.entries(
            playing: [playing("com.apple.Music", pid: 10)],
            runningApps: [("com.apple.Music", 10)],
            displayName: names(["com.apple.Music": "Music"])
        )
        #expect(entries.count == 1)
        #expect(entries[0].isPlaying == true)
    }

    @Test("Idle apps are ordered by display name, not bundle ID")
    func sortsByDisplayName() {
        // Sorting on bundle IDs would file Music under "com.apple…" and put every Apple app
        // together, which reads as random to anyone looking at app names.
        let entries = MixerLayout.entries(
            playing: [],
            runningApps: [("com.apple.Music", 10), ("com.spotify.client", 11), ("us.zoom.xos", 12)],
            displayName: names([
                "com.apple.Music": "Music",
                "com.spotify.client": "Spotify",
                "us.zoom.xos": "Zoom",
            ])
        )
        #expect(entries.map { $0.key.bundleID } == ["com.apple.Music", "com.spotify.client", "us.zoom.xos"])
    }

    @Test("A non-app audio source still gets a strip while it plays")
    func unbundledSourceIsShown() {
        // A command-line player is not a running application, but it is audible — and a
        // fader you cannot see is a fader you cannot use.
        let entries = MixerLayout.entries(
            playing: [playing("exec:afplay", pid: 30)],
            runningApps: [("com.apple.finder", 11)],
            displayName: names(["exec:afplay": "afplay", "com.apple.finder": "Finder"])
        )
        #expect(entries.first?.key.bundleID == "exec:afplay")
        #expect(entries.count == 2)
    }

    @Test("Ordering is stable across rebuilds")
    func stableOrder() {
        // Faders must not jump around under the pointer while the panel is open.
        let apps = [("com.apple.Music", pid_t(10)), ("com.spotify.client", pid_t(11))]
        let resolve = names(["com.apple.Music": "Music", "com.spotify.client": "Spotify"])
        let first = MixerLayout.entries(playing: [], runningApps: apps, displayName: resolve)
        let second = MixerLayout.entries(playing: [], runningApps: apps.reversed(), displayName: resolve)
        #expect(first == second)
    }

    @Test("Nothing running produces no strips")
    func empty() {
        #expect(MixerLayout.entries(playing: [], runningApps: [], displayName: { $0.bundleID }).isEmpty)
    }
}
