import AppKit
import AudioCore
import CoreAudio
import Foundation
import Observation
import TapEngine

/// Everything the UI binds to.
///
/// Deliberately backend-agnostic: it talks to an `AudioInterceptor` and never learns
/// whether the audio is being intercepted by process taps or a virtual driver.
@MainActor
@Observable
public final class MixerModel {

    /// One channel strip's worth of state.
    public struct Strip: Identifiable, Sendable {
        public let id: ProcessKey
        public var name: String
        public var iconData: Data?
        public var isPlaying: Bool
        public var state: ChannelState
        public var meter: Float
    }

    // MARK: - Observable state

    public private(set) var strips: [Strip] = []
    public private(set) var availability: InterceptorAvailability = .ready
    public private(set) var backendKind: InterceptorKind = .processTap
    public private(set) var failedRoutes: Set<ProcessKey> = []
    public private(set) var engineMessage: String?

    public private(set) var masterVolume: Float = 1
    public private(set) var isMasterMuted: Bool = false
    public private(set) var outputDevices: [SystemAudio.OutputDevice] = []
    public private(set) var currentOutputDeviceID: AudioObjectID?

    // MARK: - Internals

    private let coordinator: BackendCoordinator
    private let store: LevelStore
    private var channels: [ProcessKey: ChannelState] = [:]
    private var processes: [AudioProcessSnapshot] = []
    private var displayInfo: [ProcessKey: ProcessDisplayInfo] = [:]
    private var meters: [ProcessKey: MeterSmoother] = [:]
    private var lastMeterTick = Date()
    private var meterTimer: Timer?
    private var saveTask: Task<Void, Never>?
    private var systemListener: AudioObjectPropertyListenerBlock?
    private let listenerQueue = DispatchQueue(label: "com.volmixer.systemaudio")

    public init(store: LevelStore = LevelStore(), coordinator: BackendCoordinator = BackendCoordinator()) {
        self.store = store
        self.coordinator = coordinator
        self.channels = store.channels(from: store.load())
    }

    // MARK: - Lifecycle

    public func start() {
        coordinator.onProcessesChanged = { [weak self] snapshots in
            Task { @MainActor in self?.ingest(snapshots) }
        }
        applyBackendResult(coordinator.start())
        coordinator.apply(channels: channels)
        refreshMaster()
        startMeterTimer()
        observeSystemAudio()
    }

    public func stop() {
        meterTimer?.invalidate()
        meterTimer = nil
        if let systemListener {
            SystemAudio.removeChangeListener(systemListener, queue: listenerQueue)
            self.systemListener = nil
        }
        coordinator.stop()
        flushSave()
    }

    /// Ask for the audio-capture grant, then retry the backend.
    ///
    /// Deliberately user-initiated: probing is what triggers the system prompt, and a
    /// prompt the user did not ask for reads as malware.
    public func requestPermissionAndRetry() {
        _ = ProcessTapInterceptor.probePermission()
        applyBackendResult(coordinator.restart())
        coordinator.apply(channels: channels)
    }

    public func openPrivacySettings() {
        // The audio-capture grant lives under Screen & System Audio Recording.
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        if let url { NSWorkspace.shared.open(url) }
    }

    private func applyBackendResult(_ result: BackendCoordinator.StartResult) {
        availability = result.availability
        backendKind = result.kind
        engineMessage = result.message
    }

    // MARK: - Channel control

    public func setVolume(_ volume: Float, for key: ProcessKey) {
        var state = channels[key] ?? .default
        state.volume = ChannelState.clampVolume(volume)
        // Moving a fader off zero is an unmute: leaving it muted would make the slider
        // look broken.
        if state.volume > 0 { state.isMuted = false }
        update(state, for: key)
    }

    public func route(_ key: ProcessKey, to outputUID: String?) {
        guard backendKind == .processTap else { return }
        var state = channels[key] ?? .default
        state.outputUID = outputUID
        update(state, for: key)
    }

    public func toggleMute(for key: ProcessKey) {
        var state = channels[key] ?? .default
        state.isMuted.toggle()
        update(state, for: key)
    }

    public func toggleSolo(for key: ProcessKey) {
        var state = channels[key] ?? .default
        state.isSoloed.toggle()
        update(state, for: key)
    }

    public func clearSolo() {
        for (key, var state) in channels where state.isSoloed {
            state.isSoloed = false
            channels[key] = state
        }
        pushAndRefresh()
    }

    public var isSoloActive: Bool {
        channels.values.contains { $0.isSoloed }
    }

    public func resetAll() {
        channels = [:]
        pushAndRefresh()
    }

    private func update(_ state: ChannelState, for key: ProcessKey) {
        channels[key] = state
        pushAndRefresh()
    }

    private func pushAndRefresh() {
        coordinator.apply(channels: channels)
        rebuildStrips()
        scheduleSave()
    }

    // MARK: - Master section

    public func setMasterVolume(_ volume: Float) {
        masterVolume = min(max(volume, 0), 1)
        SystemAudio.setMasterVolume(masterVolume)
        if masterVolume > 0 && isMasterMuted {
            isMasterMuted = false
            SystemAudio.setMasterMuted(false)
        }
    }

    public func toggleMasterMute() {
        isMasterMuted.toggle()
        SystemAudio.setMasterMuted(isMasterMuted)
    }

    public func selectOutputDevice(_ device: SystemAudio.OutputDevice) {
        try? SystemAudio.selectOutputDevice(device.id)
        refreshMaster()
    }

    private func refreshMaster() {
        masterVolume = SystemAudio.masterVolume() ?? masterVolume
        isMasterMuted = SystemAudio.isMasterMuted()
        outputDevices = (try? SystemAudio.outputDevices()) ?? []
        currentOutputDeviceID = (try? SystemAudio.currentOutputDevice())?.id
    }

    private func observeSystemAudio() {
        systemListener = SystemAudio.addChangeListener(queue: listenerQueue) { [weak self] in
            Task { @MainActor in self?.refreshMaster() }
        }

        // Launching or quitting an app changes the strip list even though no audio changed,
        // so react to those directly instead of waiting for the next audio poll.
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rebuildStrips() }
            }
        }
    }

    // MARK: - Process ingestion

    private func ingest(_ snapshots: [AudioProcessSnapshot]) {
        failedRoutes = coordinator.failedRoutes
        processes = snapshots
        // Names are resolved in `rebuildStrips`, which knows each channel's best pid.
        // Looking them up here as well would cache a helper process's failed lookup under
        // the parent app's key, and the app would show as a raw bundle ID.
        rebuildStrips()
    }

    private func rebuildStrips() {
        // Every running app gets a fader, not just the ones making noise right now — you
        // should be able to turn an app down *before* it surprises you. Silent apps keep
        // their level in the store and the engine applies it the moment they start playing.
        //
        // Running applications only, never the raw Core Audio process list: that list is
        // mostly system daemons (mediaremoted, universalaccessd, PowerChime) which nobody
        // thinks of as having a volume.
        // Whatever is playing goes to the top — that is what you reached for the mixer to
        // adjust. Everything else stays in a stable alphabetical order so faders do not
        // move around under the pointer. The ordering itself lives in `MixerLayout` so the
        // probe reports exactly what the panel shows.
        let playing = processes.filter(\.isPlaying)
        let apps = AudioProcessEnumerator.runningApps()

        // Names have to be resolved before sorting, and resolving needs a pid. The running
        // application's pid wins over the audio process's: audio often comes from a helper
        // process, which has no name or icon of its own.
        var pids: [ProcessKey: pid_t] = [:]
        for snapshot in playing { pids[snapshot.key] = snapshot.pid }
        for app in apps { pids[ProcessKey(bundleID: app.bundleID)] = app.pid }
        for (key, pid) in pids where displayInfo[key]?.isResolved != true {
            // Retry unresolved entries instead of caching them: an app that could not be
            // named on one pass is usually nameable on the next, and a cached failure would
            // leave a raw bundle ID on screen forever.
            displayInfo[key] = ProcessDisplayInfo.lookup(pid: pid, bundleID: key.bundleID)
        }

        let entries = MixerLayout.entries(
            playing: playing,
            runningApps: apps,
            displayName: { [displayInfo] key in displayInfo[key]?.name ?? key.bundleID }
        )
        strips = entries.map { strip(for: $0.key, pid: $0.pid, isPlaying: $0.isPlaying) }
    }

    private func strip(for key: ProcessKey, pid: pid_t, isPlaying: Bool) -> Strip {
        if displayInfo[key] == nil {
            displayInfo[key] = ProcessDisplayInfo.lookup(pid: pid, bundleID: key.bundleID)
        }
        let info = displayInfo[key]
        return Strip(
            id: key,
            name: info?.name ?? key.bundleID,
            iconData: info?.iconPNGData,
            isPlaying: isPlaying,
            state: channels[key] ?? .default,
            meter: isPlaying ? (meters[key]?.value ?? 0) : 0
        )
    }

    // MARK: - Metering

    private func startMeterTimer() {
        // 30 Hz: smooth to the eye without waking the CPU more than necessary for a
        // menu-bar utility.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickMeters() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func tickMeters() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastMeterTick)
        lastMeterTick = now

        let peaks = coordinator.drainPeaks()
        var changed = false
        for index in strips.indices {
            let key = strips[index].id
            var smoother = meters[key] ?? MeterSmoother()
            let level = smoother.update(peak: peaks[key] ?? 0, elapsed: elapsed)
            meters[key] = smoother
            if strips[index].meter != level {
                strips[index].meter = level
                changed = true
            }
        }
        // Drop smoothers for apps that no longer have a strip so the dictionary cannot
        // grow without bound over a long uptime.
        if meters.count > strips.count * 2 {
            let live = Set(strips.map(\.id))
            meters = meters.filter { live.contains($0.key) }
        }
        _ = changed
    }

    // MARK: - Persistence

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = store.snapshot(from: channels)
        let store = self.store
        // Debounce: dragging a slider produces a change per pixel, and each one would
        // otherwise be a disk write.
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            try? store.save(snapshot)
        }
    }

    private func flushSave() {
        saveTask?.cancel()
        try? store.save(store.snapshot(from: channels))
    }
}
