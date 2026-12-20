/// Resolve persistent device UIDs to live IDs outside the real-time render callback.
public struct OutputRoutes: Equatable, Sendable {
    public private(set) var groups: [UInt32: [AudioProcessSnapshot]] = [:]

    public init() {}

    public init(processes: [AudioProcessSnapshot], channels: [ProcessKey: ChannelState],
                devices: [String: UInt32], defaultDevice: UInt32) {
        // Ignore enumeration order. Rebuilding a graph costs a brief interruption.
        for process in processes.sorted(by: { $0.audioObjectID < $1.audioObjectID }) where process.isPlaying {
            let preferred = channels[process.key]?.outputUID.flatMap { devices[$0] }
            let device = preferred ?? defaultDevice
            guard device != 0 else { continue }
            groups[device, default: []].append(process)
        }
    }

    public func changedDevices(from old: Self) -> Set<UInt32> {
        Set(groups.keys).union(old.groups.keys).filter { groups[$0] != old.groups[$0] }
    }

    /// A failed graph stays absent so the next poll can retry just that device.
    public mutating func removeDevice(_ device: UInt32) {
        groups[device] = nil
    }
}
