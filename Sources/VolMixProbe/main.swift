import AudioCore
import Foundation
import CoreAudio
import DriverControl
import TapEngine

/// Headless diagnostics for the audio backends.
///
/// The GUI is a bad place to debug Core Audio: permission prompts, aggregate devices and
/// tap formats all fail in ways that are much easier to read as text. Every claim the app
/// makes about the engine should be verifiable through this tool.
enum Probe {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let command = arguments.first ?? "help"

        switch command {
        case "list":
            list()
        case "devices":
            devices()
        case "permission":
            permission()
        case "tap":
            tap(arguments: Array(arguments.dropFirst()))
        case "verify":
            verify(arguments: Array(arguments.dropFirst()))
        case "driver-status":
            driverStatus()
        case "monitor":
            monitor(arguments: Array(arguments.dropFirst()))
        case "strips":
            strips()
        case "model":
            // The model is MainActor-bound, so the main run loop has to keep turning for
            // its work to execute. Blocking on a semaphore here would deadlock against the
            // very actor we are waiting for.
            Task { @MainActor in
                await ModelDump.run()
                exit(0)
            }
            RunLoop.main.run()
        default:
            help()
        }
    }

    static func help() {
        print("""
        volmix-probe — VolMixer engine diagnostics

          list                    Processes Core Audio knows about, and which are playing
          devices                 Output devices, channel counts, sample rates
          permission              Check (and if needed request) the audio-capture grant
          tap [--seconds N]       Tap every playing process and report frames and peaks
                  [--gain X]      Apply this gain to every tapped app while running
          verify --app NAME       Acceptance test: prove the fader changes what reaches
                                  the speakers, by measuring output with the app's gain
                                  up and then down
          driver-status           Whether the HAL plugin is installed, loaded and talking
          strips                  The channel strips the menu-bar panel will show
          model                   Run the real MixerModel and dump what the panel binds to
          monitor --only NAME     Measure what reaches the output device from NAME alone,
                  [--exclude N]   ignoring every other source. Creates no taps of its own,
                  [--seconds N]   so it can watch the VolMixer app work without competing
                                  with it. --exclude is the inverse: ignore just NAME.
        """)
    }

    static func list() {
        do {
            let processes = try AudioProcessEnumerator().snapshot()
            guard !processes.isEmpty else { print("No audio processes."); return }
            print("PLAYING  PID     OBJECT  NAME / BUNDLE ID")
            for process in processes.sorted(by: { $0.isPlaying && !$1.isPlaying }) {
                let info = ProcessDisplayInfo.lookup(pid: process.pid, bundleID: process.key.bundleID)
                let flag = process.isPlaying ? "  ●    " : "       "
                print("\(flag)  \(pad(process.pid, 6))  \(pad(process.audioObjectID, 6))  \(info.name) — \(process.key.bundleID)")
            }
        } catch {
            fail(error)
        }
    }

    static func devices() {
        do {
            let all = try SystemAudio.outputDevices()
            let current = try? SystemAudio.currentOutputDevice()
            for device in all {
                let marker = device.id == current?.id ? "→" : " "
                let volume = device.volume.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a"
                print("\(marker) [\(device.id)] \(device.name) — \(device.channelCount)ch @ \(Int(device.sampleRate))Hz, volume \(volume)")
            }
        } catch {
            fail(error)
        }
    }

    static func permission() {
        if ProcessTapInterceptor.probePermission() {
            print("✓ Audio capture permission granted — process taps are usable.")
        } else {
            print("""
            ✗ Could not create a process tap.

            Grant VolMixer permission to record system audio, then run this again:
              System Settings → Privacy & Security → Screen & System Audio Recording
            """)
            exit(1)
        }
    }

    static func tap(arguments: [String]) {
        let seconds = doubleFlag("--seconds", in: arguments) ?? 5
        let gain = Float(doubleFlag("--gain", in: arguments) ?? 1)

        let interceptor = ProcessTapInterceptor()
        let names = NameCache()
        interceptor.onProcessesChanged = { processes in
            names.record(processes)
        }

        do {
            try interceptor.start()
        } catch {
            fail(error)
        }

        // Applying a non-unity gain to everything is the fastest end-to-end check that the
        // render callback is really in the signal path: you hear it immediately.
        do {
            let processes = try AudioProcessEnumerator().snapshot().filter(\.isPlaying)
            guard !processes.isEmpty else {
                print("Nothing is playing audio. Start some playback and try again.")
                interceptor.stop()
                exit(1)
            }
            let state = ChannelState(volume: MixResolver.faderPosition(forAmplitude: gain))
            interceptor.apply(channels: Dictionary(uniqueKeysWithValues: processes.map { ($0.key, state) }))
            print("Tapping \(processes.count) process(es) at gain \(gain) for \(seconds)s…\n")
        } catch {
            fail(error)
        }

        let deadline = Date().addingTimeInterval(seconds)
        var observed: [ProcessKey: Float] = [:]
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            for (key, peak) in interceptor.drainPeaks() where peak > (observed[key] ?? 0) {
                observed[key] = peak
            }
        }

        print("PEAK    APP")
        for (key, peak) in observed.sorted(by: { $0.value > $1.value }) {
            let bar = String(repeating: "█", count: Int(MeterMath.barPosition(forAmplitude: peak) * 24))
            print(String(format: "%6.3f  %@ %@", peak, names.name(for: key), bar))
        }

        if observed.values.allSatisfy({ $0 == 0 }) {
            print("""

            No audio reached the render callback. Either nothing was actually playing, or
            the audio-capture permission is missing — run `volmix-probe permission`.
            """)
        }

        interceptor.stop()
    }

    /// Measure output without interfering.
    ///
    /// `verify` creates its own taps, which means it cannot be used while the VolMixer app
    /// is running — two processes cannot both be the mixer for one app. This command only
    /// listens, so it can check what the real app is doing.
    static func monitor(arguments: [String]) {
        let seconds = doubleFlag("--seconds", in: arguments) ?? 4
        let playing = ((try? AudioProcessEnumerator().snapshot()) ?? []).filter(\.isPlaying)
        var excluded: [AudioObjectID] = []

        if let name = stringFlag("--only", in: arguments) {
            // Everything except this app is excluded, so unrelated audio — a browser tab,
            // a notification — cannot be mistaken for the app under test.
            let kept = playing.filter { $0.key.bundleID.localizedCaseInsensitiveContains(name) }
            excluded = playing
                .filter { !$0.key.bundleID.localizedCaseInsensitiveContains(name) }
                .map { AudioObjectID($0.audioObjectID) }
            print("Measuring only \(kept.count) process(es) matching '\(name)', ignoring \(excluded.count) other(s)")
        } else if let name = stringFlag("--exclude", in: arguments) {
            let matches = playing.filter { $0.key.bundleID.localizedCaseInsensitiveContains(name) }
            excluded = matches.map { AudioObjectID($0.audioObjectID) }
            print("Excluding \(matches.count) process(es) matching '\(name)'")
        }

        let monitor = OutputMonitor()
        do {
            try monitor.start(excluding: excluded)
        } catch {
            fail(error)
        }
        defer { monitor.stop() }

        Thread.sleep(forTimeInterval: 0.3)
        _ = monitor.takePeak()

        var peak: Float = 0
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            peak = max(peak, monitor.takePeak())
        }
        print("Output peak: \(fmt(peak))")
    }

    /// Print the strip list the app builds, using the same shared layout code, so a
    /// disagreement between this output and the panel is impossible.
    static func strips() {
        let playing = ((try? AudioProcessEnumerator().snapshot()) ?? []).filter(\.isPlaying)
        let apps = AudioProcessEnumerator.runningApps()
        var names: [ProcessKey: String] = [:]
        for app in apps {
            let key = ProcessKey(bundleID: app.bundleID)
            names[key] = ProcessDisplayInfo.lookup(pid: app.pid, bundleID: app.bundleID).name
        }
        for process in playing where names[process.key] == nil {
            names[process.key] = ProcessDisplayInfo.lookup(pid: process.pid, bundleID: process.key.bundleID).name
        }

        let entries = MixerLayout.entries(
            playing: playing,
            runningApps: apps,
            displayName: { names[$0] ?? $0.bundleID }
        )
        guard !entries.isEmpty else { print("No strips — no running apps and nothing playing."); return }

        print("STATE    APP                            BUNDLE ID")
        for entry in entries {
            let state = entry.isPlaying ? "playing" : "idle   "
            print("\(state)  \(pad(names[entry.key] ?? entry.key.bundleID, 30)) \(entry.key.bundleID)")
        }
        print("\n\(entries.filter(\.isPlaying).count) playing, \(entries.filter { !$0.isPlaying }.count) idle")
    }

    static func driverStatus() {
        print("Bundle path: \(DriverInstaller.bundlePath)")
        switch DriverInstaller.status() {
        case .ready(let version):
            print("✓ Installed, loaded, and answering — driver version \(version)")
            if let device = DriverInstaller.findDevice() {
                print("  Device object ID: \(device)")
            }
        case .installedNotLoaded:
            print("""
            ⚠ The bundle is in place but coreaudiod has not loaded it.
              sudo killall coreaudiod
            """)
            exit(1)
        case .notInstalled:
            print("""
            ✗ Not installed. From the project directory:
              \(DriverInstaller.installCommand)
            """)
            exit(1)
        }
    }

    /// End-to-end proof that the mixer controls loudness.
    ///
    /// Tap the target app through the real engine, then listen to the output device with a
    /// second tap that *excludes* the target — so everything it hears is VolMixer's
    /// re-rendered audio. Fader up must produce signal; fader down must produce silence.
    /// If muting the original path or applying gain were broken, one of those two fails.
    static func verify(arguments: [String]) {
        guard let appFilter = stringFlag("--app", in: arguments) else {
            print("usage: volmix-probe verify --app <name-or-bundle-fragment>")
            exit(2)
        }

        let processes: [AudioProcessSnapshot]
        do {
            processes = try AudioProcessEnumerator().snapshot().filter(\.isPlaying)
        } catch {
            fail(error)
        }

        guard let target = processes.first(where: { $0.key.bundleID.localizedCaseInsensitiveContains(appFilter) }) else {
            print("No playing process matching '\(appFilter)'. Playing now: \(processes.map(\.key.bundleID).joined(separator: ", "))")
            exit(1)
        }
        print("Target: \(target.key.bundleID) (pid \(target.pid))\n")

        let interceptor = ProcessTapInterceptor()
        let monitor = OutputMonitor()
        do {
            try interceptor.start()
            // Exclude every playing process — including the target — and keep ourselves in,
            // because our own re-rendered output is exactly what should be measured. This
            // also stops unrelated audio (a browser tab, a notification) from being
            // counted as the app under test.
            let others = processes.map { AudioObjectID($0.audioObjectID) }
            try monitor.start(excluding: others, excludeSelf: false)
        } catch {
            interceptor.stop()
            monitor.stop()
            fail(error)
        }
        defer {
            monitor.stop()
            interceptor.stop()
        }

        let loud = measure(interceptor: interceptor, monitor: monitor, target: target,
                           others: processes, fader: 1, label: "fader at 100%")
        let quiet = measure(interceptor: interceptor, monitor: monitor, target: target,
                            others: processes, fader: 0, label: "fader at 0%")

        print("")
        var passed = true
        if loud > 0.001 {
            print("✓ Audio reaches the output device when the fader is up (peak \(fmt(loud)))")
        } else {
            print("✗ Nothing reached the output device with the fader up — the render path is broken")
            passed = false
        }
        if quiet < loud / 8 {
            print("✓ Output drops when the fader is down (peak \(fmt(quiet)))")
        } else {
            print("✗ Output did not drop with the fader down (peak \(fmt(quiet)) vs \(fmt(loud))) — gain or tap muting is not working")
            passed = false
        }
        print(passed ? "\nPASS — per-app volume control is working end to end." : "\nFAIL")
        if !passed { exit(1) }
    }

    private static func measure(
        interceptor: ProcessTapInterceptor,
        monitor: OutputMonitor,
        target: AudioProcessSnapshot,
        others: [AudioProcessSnapshot],
        fader: Float,
        label: String
    ) -> Float {
        // Silence every other app through the mixer, so the only thing our render path can
        // contribute is the target. Without this, another app playing at the same time (a
        // browser tab, a music player) is re-rendered by us too and swamps the measurement.
        var channels: [ProcessKey: ChannelState] = [:]
        for process in others where process.key != target.key {
            channels[process.key] = ChannelState(volume: 0)
        }
        channels[target.key] = ChannelState(volume: fader)
        interceptor.apply(channels: channels)
        // Let the gain ramp settle and the tap graph pick the change up before measuring.
        Thread.sleep(forTimeInterval: 0.6)
        _ = monitor.takePeak()

        var peak: Float = 0
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.1)
            peak = max(peak, monitor.takePeak())
        }
        print("  \(label): output peak \(fmt(peak))")
        return peak
    }

    static func fmt(_ value: Float) -> String {
        String(format: "%.4f", value)
    }

    // MARK: - Helpers

    static func stringFlag(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static func doubleFlag(_ name: String, in arguments: [String]) -> Double? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return Double(arguments[index + 1])
    }

    static func pad(_ value: some CustomStringConvertible, _ width: Int) -> String {
        let text = value.description
        return text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    /// Process names arrive on a Core Audio callback thread and are read on the main
    /// thread when the run finishes, so they need a lock.
    final class NameCache: @unchecked Sendable {
        private var storage: [ProcessKey: String] = [:]
        private let lock = NSLock()

        func record(_ processes: [AudioProcessSnapshot]) {
            for process in processes {
                lock.lock()
                let known = storage[process.key] != nil
                lock.unlock()
                guard !known else { continue }
                let name = ProcessDisplayInfo.lookup(pid: process.pid, bundleID: process.key.bundleID).name
                lock.lock()
                storage[process.key] = name
                lock.unlock()
            }
        }

        func name(for key: ProcessKey) -> String {
            lock.lock()
            defer { lock.unlock() }
            return storage[key] ?? key.bundleID
        }
    }

    static func fail(_ error: Error) -> Never {
        FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

Probe.main()
