import Testing
import Foundation
import AudioCore

@Suite("Level persistence")
struct LevelStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("volmix-tests-\(UUID().uuidString)")
            .appendingPathComponent("levels.json")
    }

    @Test("Round-trips levels by bundle ID")
    func roundTrip() throws {
        let store = LevelStore(url: tempURL())
        let channels: [ProcessKey: ChannelState] = [
            ProcessKey(bundleID: "com.spotify.client"): ChannelState(volume: 0.42),
            ProcessKey(bundleID: "us.zoom.xos"): ChannelState(volume: 1, isMuted: true),
        ]
        try store.save(store.snapshot(from: channels))

        let loaded = store.channels(from: store.load())
        #expect(loaded[ProcessKey(bundleID: "com.spotify.client")]?.volume == 0.42)
        #expect(loaded[ProcessKey(bundleID: "us.zoom.xos")]?.isMuted == true)
    }

    @Test("Missing file loads as empty instead of throwing")
    func missingFile() {
        let store = LevelStore(url: tempURL())
        #expect(store.load().channels.isEmpty)
    }

    @Test("Corrupt file loads as empty instead of throwing")
    func corruptFile() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("this is not json {{{".utf8).write(to: url)
        #expect(LevelStore(url: url).load().channels.isEmpty)
    }

    @Test("Untouched channels are not written to disk")
    func skipsDefaults() throws {
        let store = LevelStore(url: tempURL())
        let snapshot = store.snapshot(from: [
            ProcessKey(bundleID: "com.apple.Music"): .default,
            ProcessKey(bundleID: "com.spotify.client"): ChannelState(volume: 0.3),
        ])
        #expect(snapshot.channels.keys.sorted() == ["com.spotify.client"])
    }

    @Test("Solo is not persisted across launches")
    func soloIsTransient() throws {
        let store = LevelStore(url: tempURL())
        try store.save(store.snapshot(from: [
            ProcessKey(bundleID: "com.spotify.client"): ChannelState(volume: 0.5, isSoloed: true),
        ]))
        let loaded = store.channels(from: store.load())
        #expect(loaded[ProcessKey(bundleID: "com.spotify.client")]?.isSoloed == false)
    }

    @Test("Saving twice replaces rather than corrupts")
    func repeatedSaves() throws {
        let store = LevelStore(url: tempURL())
        let key = ProcessKey(bundleID: "com.spotify.client")
        for volume in [Float(0.1), 0.2, 0.3] {
            try store.save(store.snapshot(from: [key: ChannelState(volume: volume)]))
        }
        #expect(store.channels(from: store.load())[key]?.volume == 0.3)
    }

    @Test("Out-of-range volumes on disk are clamped on load")
    func clampsOnLoad() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"channels":{"x":{"volume":9.5,"isMuted":false}}}"#.utf8).write(to: url)
        #expect(LevelStore(url: url).channels(from: LevelStore(url: url).load())[ProcessKey(bundleID: "x")]?.volume == 1)
    }
}

@Suite("Process list diffing")
struct ProcessDiffTests {
    private func snap(_ id: UInt32, _ bundle: String) -> AudioProcessSnapshot {
        AudioProcessSnapshot(key: ProcessKey(bundleID: bundle), pid: pid_t(id), audioObjectID: id, isPlaying: true)
    }

    @Test("Identical lists produce no work")
    func noChange() {
        let list = [snap(1, "a"), snap(2, "b")]
        #expect(ProcessDiff.between(old: list, new: list).isEmpty)
    }

    @Test("Reordering alone produces no work")
    func reorderIsNotAChange() {
        let a = snap(1, "a"), b = snap(2, "b")
        #expect(ProcessDiff.between(old: [a, b], new: [b, a]).isEmpty)
    }

    @Test("Detects arrivals and departures")
    func arrivalsAndDepartures() {
        let diff = ProcessDiff.between(old: [snap(1, "a"), snap(2, "b")], new: [snap(2, "b"), snap(3, "c")])
        #expect(diff.added.map(\.audioObjectID) == [3])
        #expect(diff.removed.map(\.audioObjectID) == [1])
    }

    @Test("A relaunched app counts as a new tap")
    func relaunchNeedsNewTap() {
        // Same bundle ID, new audio object: the old tap is dead and must be replaced.
        let diff = ProcessDiff.between(old: [snap(1, "a")], new: [snap(9, "a")])
        #expect(diff.added.map(\.audioObjectID) == [9])
        #expect(diff.removed.map(\.audioObjectID) == [1])
    }
}

@Suite("Render-thread channel table")
struct RTChannelTableTests {
    @Test("Gains round-trip through slots")
    func gains() {
        let table = RTChannelTable()
        table.setTargetGain(0.25, slot: 3)
        #expect(table.targetGain(slot: 3) == 0.25)
    }

    @Test("Out-of-bounds slots are ignored, not crashes")
    func boundsSafety() {
        let table = RTChannelTable()
        table.setTargetGain(0.5, slot: -1)
        table.setTargetGain(0.5, slot: RTChannelTable.capacity)
        #expect(table.takePeak(slot: RTChannelTable.capacity) == 0)
    }

    @Test("Peaks accumulate as a maximum and clear when read")
    func peakReadAndClear() {
        let table = RTChannelTable()
        table.reportPeak(0.3, slot: 0)
        table.reportPeak(0.7, slot: 0)
        table.reportPeak(0.5, slot: 0)
        #expect(table.takePeak(slot: 0) == 0.7)
        #expect(table.takePeak(slot: 0) == 0)
    }

    @Test("Reassigning a slot clears the previous occupant's state")
    func slotReuse() {
        let table = RTChannelTable()
        table.setTargetGain(0.1, slot: 5)
        table.reportPeak(0.9, slot: 5)
        table.resetGain(1, slot: 5)
        #expect(table.targetGain(slot: 5) == 1)
        #expect(table.currentGain(slot: 5) == 1)
        #expect(table.takePeak(slot: 5) == 0)
    }

    @Test("Non-finite gains are rejected so the render thread never sees NaN")
    func rejectsNaN() {
        let table = RTChannelTable()
        table.setTargetGain(.nan, slot: 0)
        #expect(table.targetGain(slot: 0) == 0)
    }
}
