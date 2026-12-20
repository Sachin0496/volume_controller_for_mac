import AudioCore
import DriverControl
import Foundation
import TapEngine

/// Chooses and owns the active interception backend.
///
/// The preference is a *preference*, not a command: if the preferred backend cannot run
/// (no permission, driver not installed) the coordinator falls back rather than leaving
/// the user with a mixer that silently does nothing.
public final class BackendCoordinator {

    public struct StartResult {
        public let kind: InterceptorKind
        public let availability: InterceptorAvailability
        public let message: String?
    }

    public enum Preference: String, Codable, CaseIterable, Sendable {
        case automatic
        case processTap
        case virtualDriver
    }

    public var onProcessesChanged: (@Sendable ([AudioProcessSnapshot]) -> Void)?

    private var active: (any AudioInterceptor)?
    private let defaults: UserDefaults
    private let preferenceKey = "com.volmixer.backendPreference"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var preference: Preference {
        get {
            guard let raw = defaults.string(forKey: preferenceKey),
                  let value = Preference(rawValue: raw) else { return .automatic }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: preferenceKey) }
    }

    // MARK: - Lifecycle

    @discardableResult
    public func start() -> StartResult {
        stop()
        for kind in candidateOrder() {
            let interceptor = make(kind)
            interceptor.onProcessesChanged = onProcessesChanged
            do {
                try interceptor.start()
                active = interceptor
                return StartResult(kind: kind, availability: interceptor.availability, message: nil)
            } catch {
                // Keep the failed backend's diagnosis if it is the last candidate, so the
                // UI can explain what went wrong instead of showing an empty mixer.
                interceptor.stop()
                if kind == candidateOrder().last {
                    return StartResult(
                        kind: kind,
                        availability: interceptor.availability,
                        message: error.localizedDescription
                    )
                }
            }
        }
        return StartResult(
            kind: .processTap,
            availability: .unsupported("No usable audio backend."),
            message: "No usable audio backend."
        )
    }

    @discardableResult
    public func restart() -> StartResult {
        start()
    }

    public func stop() {
        active?.stop()
        active = nil
    }

    // MARK: - Passthrough

    public func apply(channels: [ProcessKey: ChannelState]) {
        active?.apply(channels: channels)
    }

    public func drainPeaks() -> [ProcessKey: Float] {
        active?.drainPeaks() ?? [:]
    }

    public var failedRoutes: Set<ProcessKey> {
        (active as? ProcessTapInterceptor)?.failedRoutes ?? []
    }

    public var activeKind: InterceptorKind? { active?.kind }

    // MARK: - Selection

    private func candidateOrder() -> [InterceptorKind] {
        switch preference {
        case .processTap:
            return [.processTap]
        case .virtualDriver:
            return [.virtualDriver]
        case .automatic:
            // Taps first: no install, no admin password, nothing left behind if VolMixer
            // is deleted. The driver is the fallback for systems taps cannot serve.
            return ProcessTapInterceptor.isSupported ? [.processTap, .virtualDriver] : [.virtualDriver]
        }
    }

    private func make(_ kind: InterceptorKind) -> any AudioInterceptor {
        switch kind {
        case .processTap:
            return ProcessTapInterceptor()
        case .virtualDriver:
            return DriverInterceptor()
        }
    }
}
