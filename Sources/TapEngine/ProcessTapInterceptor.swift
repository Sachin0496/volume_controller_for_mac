import CoreAudio
import Foundation
import AudioCore

/// The process-tap backend: primary on macOS 14.2+, no installer, no system extension.
public final class ProcessTapInterceptor: AudioInterceptor, @unchecked Sendable {

    public let kind: InterceptorKind = .processTap
    public private(set) var availability: InterceptorAvailability = .ready
    public var onProcessesChanged: (@Sendable ([AudioProcessSnapshot]) -> Void)?

    /// Surfaced so the UI can explain a failed rebuild instead of silently doing nothing.
    public private(set) var lastError: Error?

    private struct Destination {
        let graph: TapGraph
        let slots: [ProcessKey: [Int]]
    }

    private var destinations: [AudioObjectID: Destination] = [:]
    private var activeRoutes = OutputRoutes()
    private var pendingRoutes: OutputRoutes?
    private var failedPlan: OutputRoutes?
    private var retryAfter = DispatchTime.now()
    private var failedKeys: Set<ProcessKey> = []

    public var failedRoutes: Set<ProcessKey> { queue.sync { failedKeys } }

    private let enumerator = AudioProcessEnumerator()
    private let queue = DispatchQueue(label: "com.volmixer.tapengine", qos: .userInitiated)

    private var channels: [ProcessKey: ChannelState] = [:]
    private var pollTimer: DispatchSourceTimer?
    private var rebuildWork: DispatchWorkItem?
    private var started = false
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    public init() {}

    public static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    // MARK: - Lifecycle

    public func start() throws {
        guard Self.isSupported else {
            availability = .unsupported("Process taps require macOS 14.2 or later.")
            throw InterceptorError.unsupportedOS
        }
        queue.sync {
            guard !started else { return }
            started = true
            installListeners()
            startPolling()
        }
        refresh(force: true)
        if case .needsPermission = availability {
            throw InterceptorError.permissionDenied
        }
    }

    public func stop() {
        queue.sync {
            started = false
            rebuildWork?.cancel()
            rebuildWork = nil
            pollTimer?.cancel()
            pollTimer = nil
            removeListeners()
            for destination in destinations.values { destination.graph.teardown() }
            destinations.removeAll()
            pendingRoutes = nil
            activeRoutes = OutputRoutes()
            failedPlan = nil
            failedKeys = []
        }
    }

    deinit {
        stop()
    }

    // MARK: - Control

    public func apply(channels: [ProcessKey: ChannelState]) {
        queue.async { [weak self] in
            guard let self else { return }
            let reroute = self.channels.compactMapValues(\.outputUID) != channels.compactMapValues(\.outputUID)
            self.channels = channels
            self.pushGains()
            if reroute { self.refreshOnQueue(force: false) }
        }
    }

    private func pushGains() {
        let gains = MixResolver.gains(for: channels)
        for destination in destinations.values {
            for (key, slots) in destination.slots {
                for slot in slots {
                    destination.graph.table.setTargetGain(gains[key] ?? 1, slot: slot)
                }
            }
        }
    }

    public func drainPeaks() -> [ProcessKey: Float] {
        queue.sync {
            var out: [ProcessKey: Float] = [:]
            for destination in destinations.values {
                for (key, slots) in destination.slots {
                    for slot in slots {
                        let peak = destination.graph.table.takePeak(slot: slot)
                        out[key] = max(out[key] ?? 0, peak)
                    }
                }
            }
            return out
        }
    }

    // MARK: - Process tracking

    /// Poll as well as listen: Core Audio notifies on the process *list*, but a process
    /// starting or stopping playback changes only its own `IsRunningOutput` property, and
    /// subscribing per process would mean churning listeners constantly.
    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.refreshOnQueue(force: false)
        }
        timer.resume()
        pollTimer = timer
    }

    private func installListeners() {
        // The listener is registered against `queue`, so it is already running on it —
        // calling the `queue.sync` variant here would trap libdispatch.
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshOnQueue(force: false)
        }
        listenerBlock = block
        for selector in [
            kAudioHardwarePropertyProcessObjectList,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDevices,
        ] {
            var addr = CA.address(selector)
            AudioObjectAddPropertyListenerBlock(CA.systemObject, &addr, queue, block)
        }
    }

    private func removeListeners() {
        guard let listenerBlock else { return }
        for selector in [
            kAudioHardwarePropertyProcessObjectList,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDevices,
        ] {
            var addr = CA.address(selector)
            AudioObjectRemovePropertyListenerBlock(CA.systemObject, &addr, queue, listenerBlock)
        }
        self.listenerBlock = nil
    }

    private func refresh(force: Bool) {
        queue.sync { refreshOnQueue(force: force) }
    }

    private func refreshOnQueue(force: Bool) {
        guard started else { return }
        guard let processes = try? enumerator.snapshot() else { return }

        DispatchQueue.main.async { [weak self] in
            self?.onProcessesChanged?(processes)
        }

        var devices: [String: AudioObjectID] = [:]
        if channels.values.contains(where: { $0.outputUID != nil }) {
            guard let connected = try? CA.allDevices() else { return }
            for id in connected where CA.isOutputDevice(id) {
                guard let uid = try? CA.deviceUID(id), !uid.hasPrefix("com.volmixer.") else { continue }
                devices[uid] = id
            }
        }
        let routes = OutputRoutes(processes: processes, channels: channels, devices: devices,
                                  defaultDevice: (try? CA.defaultOutputDevice()) ?? 0)
        guard force || routes != pendingRoutes else { return }
        rebuildWork?.cancel()
        pendingRoutes = nil
        if routes != failedPlan {
            failedPlan = nil
            failedKeys.removeAll()
        } else if DispatchTime.now() < retryAfter {
            // Private aggregate creation/removal also sends a device notification.
            // Do not spin rebuilding a device that rejected this exact layout.
            return
        }
        guard force || routes != activeRoutes else { return }

        // Collapse process/device churn, including a route change undone during the debounce.
        pendingRoutes = routes
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started, self.pendingRoutes == routes else { return }
            self.pendingRoutes = nil
            self.performRebuild(routes)
        }
        rebuildWork = work
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func performRebuild(_ routes: OutputRoutes) {
        let changed = routes.changedDevices(from: activeRoutes)
        // Release old taps first: a moving process must never be owned by two graphs.
        for id in changed {
            destinations.removeValue(forKey: id)?.graph.teardown()
        }
        let gains = MixResolver.gains(for: channels)
        activeRoutes = routes
        failedKeys.removeAll()
        failedPlan = nil
        lastError = nil
        setAvailability(.ready)
        for id in changed {
            guard let processes = routes.groups[id] else { continue }
            let graph = TapGraph()
            do {
                try graph.rebuild(for: processes, gains: gains, device: id)
                destinations[id] = Destination(graph: graph, slots: graph.slotsByKey)
            } catch {
                graph.teardown()
                activeRoutes.removeDevice(id)
                failedKeys.formUnion(processes.map(\.key))
                failedPlan = routes
                retryAfter = .now() + 3
                lastError = error
                if case InterceptorError.permissionDenied = error {
                    setAvailability(.needsPermission)
                } else if availability != .needsPermission {
                    setAvailability(.unsupported(error.localizedDescription))
                }
                Log.engine.error("Output graph rebuild failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func setAvailability(_ value: InterceptorAvailability) {
        availability = value
    }

    // MARK: - Permission

    /// Probe the audio-capture grant by creating and immediately destroying a tap.
    ///
    /// This is also what triggers the system permission prompt the first time, so it is
    /// called deliberately from a user action rather than at launch.
    @discardableResult
    public static func probePermission() -> Bool {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "VolMixer permission probe"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        if status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            return true
        }
        return false
    }
}
