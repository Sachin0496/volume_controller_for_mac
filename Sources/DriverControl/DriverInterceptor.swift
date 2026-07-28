import AudioCore
import CoreAudio
import Foundation

/// The virtual-driver backend.
///
/// Unlike the tap backend this one cannot bootstrap itself: the HAL plugin has to be
/// installed into /Library with admin rights first. Until then it reports `needsInstall`
/// so the coordinator can fall back and the UI can say what is missing.
public final class DriverInterceptor: AudioInterceptor, @unchecked Sendable {

    public let kind: InterceptorKind = .virtualDriver
    public private(set) var availability: InterceptorAvailability = .needsInstall
    public var onProcessesChanged: (@Sendable ([AudioProcessSnapshot]) -> Void)?

    private let pump = DriverPump()
    private let queue = DispatchQueue(label: "com.volmixer.drivercontrol", qos: .userInitiated)
    private var device: AudioObjectID?
    private var pollTimer: DispatchSourceTimer?
    private var channels: [ProcessKey: ChannelState] = [:]
    private var started = false

    public init() {
        availability = Self.availability(for: DriverInstaller.status())
    }

    static func availability(for status: DriverInstaller.Status) -> InterceptorAvailability {
        switch status {
        case .ready:
            return .ready
        case .installedNotLoaded:
            return .unsupported("The VolMixer driver is installed but not loaded. Restart coreaudiod or log out and back in.")
        case .notInstalled:
            return .needsInstall
        }
    }

    // MARK: - Lifecycle

    public func start() throws {
        let status = DriverInstaller.status()
        availability = Self.availability(for: status)
        guard case .ready = status, let device = DriverInstaller.findDevice() else {
            throw InterceptorError.notInstalled
        }

        try queue.sync {
            self.device = device
            try pump.start(virtualDevice: device)
            started = true
            startPolling()
        }
        pollClients()
    }

    public func stop() {
        queue.sync {
            started = false
            pollTimer?.cancel()
            pollTimer = nil
            pump.stop()
            device = nil
        }
    }

    deinit { stop() }

    // MARK: - Control

    public func apply(channels: [ProcessKey: ChannelState]) {
        queue.async { [weak self] in
            guard let self, let device = self.device else { return }
            self.channels = channels
            let gains = MixResolver.gains(for: channels)
            for (key, gain) in gains {
                let command = DriverProtocol.ClientGainCommand(bundleID: key.bundleID, gain: gain)
                DriverIPC.write(command, selector: DriverProtocol.Selector.clientGain, device: device)
            }
        }
    }

    public func drainPeaks() -> [ProcessKey: Float] {
        queue.sync {
            guard let device else { return [:] }
            let peaks: [DriverProtocol.ClientPeak] = DriverIPC.read(
                selector: DriverProtocol.Selector.clientPeaks,
                device: device
            ) ?? []
            return Dictionary(
                peaks.map { (ProcessKey(bundleID: $0.bundleID), $0.peak) },
                uniquingKeysWith: max
            )
        }
    }

    // MARK: - Client tracking

    /// The driver knows its clients; poll it the same way the tap backend polls Core Audio
    /// so both backends present the same behaviour to the model.
    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in self?.pollClientsOnQueue() }
        timer.resume()
        pollTimer = timer
    }

    private func pollClients() {
        queue.sync { pollClientsOnQueue() }
    }

    private func pollClientsOnQueue() {
        guard started, let device else { return }
        let clients: [DriverProtocol.ClientReport] = DriverIPC.read(
            selector: DriverProtocol.Selector.clientList,
            device: device
        ) ?? []
        let snapshots = clients.map {
            AudioProcessSnapshot(
                key: ProcessKey(bundleID: $0.bundleID),
                pid: $0.pid,
                // The driver has no Core Audio process object for its clients; the pid is
                // the only stable numeric identity available here.
                audioObjectID: UInt32(bitPattern: $0.pid),
                isPlaying: $0.isActive
            )
        }
        let handler = onProcessesChanged
        DispatchQueue.main.async { handler?(snapshots) }
    }
}
