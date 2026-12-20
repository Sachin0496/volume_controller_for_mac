import AudioCore
import Foundation
import Testing

@Suite("Per-app output routing")
struct OutputRouteTests {
    let music = ProcessKey(bundleID: "app.music")
    let call = ProcessKey(bundleID: "app.call")

    private func process(_ key: ProcessKey, _ id: UInt32, playing: Bool = true) -> AudioProcessSnapshot {
        AudioProcessSnapshot(key: key, pid: Int32(id), audioObjectID: id, isPlaying: playing)
    }

    @Test("All helpers follow their app and idle apps do not create graphs")
    func groups() {
        let processes = [process(music, 8), process(call, 4), process(music, 2), process(call, 9, playing: false)]
        let routes = OutputRoutes(processes: processes, channels: [music: ChannelState(outputUID: "usb")],
                                  devices: ["usb": 20], defaultDevice: 10)
        #expect(routes.groups[20] == [process(music, 2), process(music, 8)])
        #expect(routes.groups[10] == [process(call, 4)])
        let reordered = OutputRoutes(processes: processes.reversed(), channels: [music: ChannelState(outputUID: "usb")],
                                     devices: ["usb": 20], defaultDevice: 10)
        #expect(reordered == routes)
    }

    @Test("A disconnected device falls back, then reconnects at a new object ID")
    func hotplug() {
        let channels = [music: ChannelState(outputUID: "usb")]
        func routes(_ devices: [String: UInt32], _ current: UInt32) -> OutputRoutes {
            OutputRoutes(processes: [process(music, 1), process(call, 2)], channels: channels,
                         devices: devices, defaultDevice: current)
        }
        #expect(routes([:], 4).groups[4]?.count == 2)
        #expect(routes(["usb": 12], 4).groups[12] == [process(music, 1)])
        #expect(routes(["usb": 99], 5).groups[99] == [process(music, 1)])
        #expect(routes(["usb": 99], 5).groups[5] == [process(call, 2)])
        #expect(routes([:], 0).groups.isEmpty)
    }

    @Test("Rerouting rebuilds only affected destinations, gain changes rebuild none")
    func changes() {
        func routes(_ output: String, volume: Float = 1) -> OutputRoutes {
            OutputRoutes(processes: [process(music, 1), process(call, 2)],
                         channels: [music: ChannelState(volume: volume, outputUID: output)],
                         devices: ["headphones": 11, "usb": 12], defaultDevice: 7)
        }
        let first = routes("usb")
        #expect(first.changedDevices(from: routes("headphones")) == [11, 12])
        #expect(first.changedDevices(from: routes("usb", volume: 0.3)).isEmpty)
    }

    @Test("Route-only preferences survive restart and old level files follow the default")
    func persistence() throws {
        let legacy = try JSONDecoder().decode(ChannelState.self, from: Data(#"{"volume":0.5,"isMuted":true}"#.utf8))
        #expect(legacy.outputUID == nil)
        #expect(legacy.isMuted)
        let store = LevelStore()
        let saved = store.snapshot(from: [music: ChannelState(isSoloed: true, outputUID: "usb")])
        let data = try JSONEncoder().encode(saved)
        let loaded = try JSONDecoder().decode(LevelStore.Snapshot.self, from: data)
        #expect(store.channels(from: loaded)[music]?.outputUID == "usb")
        #expect(store.channels(from: loaded)[music]?.isSoloed == false)
        #expect(store.snapshot(from: [music: .default]).channels.isEmpty)
    }
}
