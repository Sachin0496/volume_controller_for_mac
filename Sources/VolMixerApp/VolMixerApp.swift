import AppKit
import MixerState
import SwiftUI

@main
struct VolMixerApp: App {
    /// One model for the whole process.
    ///
    /// Created here rather than in a `@State` initializer because SwiftUI may initialize an
    /// `App` struct more than once: each extra `init` would build another `MixerModel` and
    /// start another audio engine, and two engines tapping the same processes fight over
    /// them. A single shared instance cannot drift from what the UI is bound to.
    private let model = AppServices.shared.model

    var body: some Scene {
        MenuBarExtra {
            MixerPanel(model: model)
        } label: {
            // The icon reflects state at a glance: a slash when something is muted or
            // soloed, so the menu bar answers "why is this app silent?" without a click.
            Image(systemName: model.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)
    }

    init() {
        // A mixer that stole focus and put a Dock icon next to real apps would be wrong
        // for something you touch for two seconds at a time.
        NSApplication.shared.setActivationPolicy(.accessory)
        AppServices.shared.startIfNeeded()

        if let path = Self.panelRenderPath() {
            PanelSnapshot.render(model: AppServices.shared.model, to: path)
        }
    }

    /// `--render-panel <path>` draws the panel to a PNG and exits.
    ///
    /// The panel lives in a menu-bar popover, which is awkward to inspect and impossible to
    /// screenshot from a script. Rendering it directly means "what does the UI actually
    /// show?" can be answered without a human clicking anything.
    private static func panelRenderPath() -> String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--render-panel"), index + 1 < arguments.count else {
            return nil
        }
        return arguments[index + 1]
    }
}

/// Process-wide singletons. Keeps the `App` struct free of lifecycle side effects that must
/// happen exactly once.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let model = MixerModel()
    private var started = false

    private init() {}

    func startIfNeeded() {
        guard !started else { return }
        started = true
        model.start()

        // Levels are flushed on quit; without this a fader moved in the last second before
        // quitting would be lost.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [model] _ in
            MainActor.assumeIsolated { model.stop() }
        }
    }
}

extension MixerModel {
    var menuBarSymbol: String {
        if isMasterMuted { return "speaker.slash.fill" }
        if isSoloActive { return "speaker.wave.2.circle.fill" }
        if strips.contains(where: { $0.state.isMuted }) { return "speaker.wave.1.fill" }
        return "slider.horizontal.3"
    }
}
