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

    private let graph = TapGraph()
    private let enumerator = AudioProcessEnumerator()
    private let queue = DispatchQueue(label: "com.volmixer.tapengine", qos: .userInitiated)

    private var channels: [ProcessKey: ChannelState] = [:]
    private var tapped: [AudioProcessSnapshot] = []
    private var slots: [ProcessKey: [Int]] = [:]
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
            graph.teardown()
            tapped = []
            slots = [:]
        }
    }

    deinit {
        stop()
    }

    // MARK: - Control

    public func apply(channels: [ProcessKey: ChannelState]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.channels = channels
            self.pushGains()
        }
    }

    private func pushGains() {
        let gains = MixResolver.gains(for: channels)
        for (key, slotList) in slots {
            let gain = gains[key] ?? 1
            // Every tap on this channel, not just the first: one strip can own several
            // processes (a browser's helpers), and they must all follow its fader.
            for slot in slotList {
                graph.table.setTargetGain(gain, slot: slot)
            }
        }
    }

    public func drainPeaks() -> [ProcessKey: Float] {
        queue.sync {
            var out: [ProcessKey: Float] = [:]
            out.reserveCapacity(slots.count)
            for (key, slotList) in slots {
                // The loudest of the channel's processes is what the meter should show.
                var peak: Float = 0
                for slot in slotList {
                    peak = max(peak, graph.table.takePeak(slot: slot))
                }
                out[key] = peak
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

        let playing = processes.filter(\.isPlaying)
        let diff = ProcessDiff.between(old: tapped, new: playing)
        let deviceChanged = graph.isRunning && graph.outputDevice != ((try? CA.defaultOutputDevice()) ?? graph.outputDevice)

        let all = processes
        DispatchQueue.main.async { [weak self] in
            self?.onProcessesChanged?(all)
        }

        guard force || deviceChanged || !diff.isEmpty else { return }

        // Debounce: an app starting playback often churns the process list several times
        // in quick succession, and each rebuild costs an audible gap.
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.performRebuild(with: playing)
        }
        rebuildWork = work
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func performRebuild(with playing: [AudioProcessSnapshot]) {
        guard started else { return }
        let gains = MixResolver.gains(for: channels)
        do {
            try graph.rebuild(for: playing, gains: gains)
            tapped = playing
            slots = graph.slotsByKey
            lastError = nil
            setAvailability(.ready)
            Log.engine.info("Tap graph rebuilt: \(playing.count, privacy: .public) tap(s), running=\(self.graph.isRunning, privacy: .public)")
        } catch InterceptorError.permissionDenied {
            tapped = []
            slots = [:]
            lastError = InterceptorError.permissionDenied
            setAvailability(.needsPermission)
            Log.engine.error("Tap creation denied — missing audio-capture permission.")
        } catch {
            tapped = []
            slots = [:]
            lastError = error
            setAvailability(.unsupported(error.localizedDescription))
            Log.engine.error("Tap graph rebuild failed: \(error.localizedDescription, privacy: .public)")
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
