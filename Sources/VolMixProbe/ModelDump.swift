import AudioCore
import Foundation
import MixerState

/// Runs the real `MixerModel` — the exact object the panel binds to — and prints what it
/// exposes.
///
/// `strips` re-derives the list from the shared layout code, which proves the *rules* are
/// right but not that the model is actually feeding the UI. When the panel disagrees with
/// the rules, this is what tells them apart.
@MainActor
enum ModelDump {
    static func run() async {
        let model = MixerModel()
        model.start()

        // The engine needs a poll cycle before it has seen anything.
        try? await Task.sleep(for: .seconds(2.5))

        print("availability: \(model.availability)")
        print("backend:      \(model.backendKind)")
        print("message:      \(model.engineMessage ?? "none")")
        print("master:       \(Int(model.masterVolume * 100))% muted=\(model.isMasterMuted)")
        print("devices:      \(model.outputDevices.map(\.name).joined(separator: ", "))")
        print("strips:       \(model.strips.count)")
        for strip in model.strips {
            let state = strip.isPlaying ? "playing" : "idle"
            print("  [\(state)] \(strip.name) — \(strip.id.bundleID) vol=\(strip.state.volume) muted=\(strip.state.isMuted)")
        }
        model.stop()
    }
}
