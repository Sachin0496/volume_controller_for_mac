import AudioCore
import CoreAudio
import DriverControl
import MixerState
import SwiftUI
import TapEngine

/// The whole UI: a master section, a strip per playing app, and a footer.
struct MixerPanel: View {
    let model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            MasterSection(model: model)
            Divider()

            switch model.availability {
            case .ready:
                stripList
            case .needsPermission:
                PermissionNotice(model: model)
            case .needsInstall:
                DriverNotice()
            case .unsupported(let reason):
                EngineProblem(reason: reason)
            }

            Divider()
            footer
        }
        .frame(width: 320)
        .padding(.vertical, 8)
    }

    private var header: some View {
        HStack {
            Text("VolMixer")
                .font(.headline)
            Spacer()
            if model.isSoloActive {
                Button("Clear solo") { model.clearSolo() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var stripList: some View {
        if model.strips.isEmpty {
            VStack(spacing: 4) {
                Text("No apps running")
                    .foregroundStyle(.secondary)
                Text("Open an app and its fader appears here.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
        } else if estimatedHeight <= Self.maximumListHeight {
            // No ScrollView when everything fits. A ScrollView has no intrinsic height, and
            // a menu-bar window sizes itself to its content — the two together give the
            // scroll view a height of zero and the strips vanish, which is exactly the bug
            // this replaced.
            stripRows
        } else {
            ScrollView {
                stripRows
            }
            // A definite height, not `maxHeight`: same reason. The cap keeps a machine with
            // thirty apps open from producing a panel taller than the screen.
            .frame(height: Self.maximumListHeight)
        }
    }

    @ViewBuilder
    private var stripRows: some View {
        VStack(spacing: 2) {
            // Two sections rather than one flat list: what is audible right now is what you
            // came to adjust, and everything else is set-and-forget.
            let playing = model.strips.filter(\.isPlaying)
            let idle = model.strips.filter { !$0.isPlaying }

            if !playing.isEmpty {
                sectionHeader("Playing")
                ForEach(playing) { strip in
                    ChannelStripView(strip: strip, model: model)
                }
            }
            if !idle.isEmpty {
                sectionHeader(playing.isEmpty ? "Apps" : "Not playing")
                ForEach(idle) { strip in
                    ChannelStripView(strip: strip, model: model)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private static let maximumListHeight: CGFloat = 380
    private static let approximateRowHeight: CGFloat = 52
    private static let approximateHeaderHeight: CGFloat = 18

    /// Rough content height, used only to decide whether scrolling is needed at all.
    private var estimatedHeight: CGFloat {
        let sections = Set(model.strips.map(\.isPlaying)).count
        return CGFloat(model.strips.count) * Self.approximateRowHeight
            + CGFloat(sections) * Self.approximateHeaderHeight
            + 12
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }

    private var footer: some View {
        HStack {
            Text(backendLabel)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
            Button("Reset all") { model.resetAll() }
                .buttonStyle(.link)
                .font(.caption)
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.link)
                .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    private var backendLabel: String {
        switch model.backendKind {
        case .processTap: return "Process taps"
        case .virtualDriver: return "Virtual driver"
        }
    }
}

// MARK: - Master

private struct MasterSection: View {
    let model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    model.toggleMasterMute()
                } label: {
                    Image(systemName: model.isMasterMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.borderless)
                .help(model.isMasterMuted ? "Unmute output" : "Mute output")

                Slider(
                    value: Binding(
                        get: { Double(model.masterVolume) },
                        set: { model.setMasterVolume(Float($0)) }
                    ),
                    in: 0...1
                )
                .disabled(model.isMasterMuted)

                Text("\(Int(model.masterVolume * 100))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 26, alignment: .trailing)
            }

            if !model.outputDevices.isEmpty {
                Picker("Output", selection: outputSelection) {
                    ForEach(model.outputDevices) { device in
                        Text(device.name).tag(device.id as AudioObjectID?)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var outputSelection: Binding<AudioObjectID?> {
        Binding(
            get: { model.currentOutputDeviceID },
            set: { newValue in
                guard let newValue,
                      let device = model.outputDevices.first(where: { $0.id == newValue }) else { return }
                model.selectOutputDevice(device)
            }
        )
    }
}

// MARK: - Channel strip

private struct ChannelStripView: View {
    let strip: MixerModel.Strip
    let model: MixerModel

    var body: some View {
        HStack(spacing: 8) {
            icon

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(strip.name)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(isSilenced ? .secondary : .primary)
                    Spacer(minLength: 2)
                    if model.backendKind == .processTap { outputMenu }
                }

                HStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { Double(strip.state.volume) },
                            set: { model.setVolume(Float($0), for: strip.id) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.small)

                    Text("\(Int(strip.state.volume * 100))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 24, alignment: .trailing)
                }

                // An idle app has nothing to meter; an empty track would just look broken.
                if strip.isPlaying {
                    MeterBar(level: strip.meter, isSilenced: isSilenced)
                } else {
                    Color.clear.frame(height: 3)
                }
            }

            VStack(spacing: 2) {
                toggle("M", isOn: strip.state.isMuted, tint: .red) {
                    model.toggleMute(for: strip.id)
                }
                toggle("S", isOn: strip.state.isSoloed, tint: .yellow) {
                    model.toggleSolo(for: strip.id)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
    }

    private var outputMenu: some View {
        let selection = strip.state.outputUID
        let name = model.outputDevices.first { $0.uid == selection }?.name
        let failed = model.failedRoutes.contains(strip.id)
        let label = failed ? "Route failed" : name ?? (selection == nil ? "System" : "Offline · System")
        let hint = failed ? "Cannot mix this output. Audio may play on its original device."
            : selection != nil && name == nil ? "Using system output until the selected device reconnects"
            : "Output: \(label)"
        return Menu {
            Button {
                model.route(strip.id, to: nil)
            } label: {
                if selection == nil { Label("System output", systemImage: "checkmark") }
                else { Text("System output") }
            }
            ForEach(model.outputDevices) { device in
                Button {
                    model.route(strip.id, to: device.uid)
                } label: {
                    if device.uid == selection { Label(device.name, systemImage: "checkmark") }
                    else { Text(device.name) }
                }
            }
        } label: {
            Text(label).lineLimit(1).truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 100, alignment: .trailing)
        .controlSize(.mini)
        .accessibilityLabel("Output for \(strip.name)")
        .accessibilityValue(label)
        .help(hint)
    }

    /// Silenced covers both an explicit mute and being cut off by another app's solo —
    /// from the user's side they are the same "I can't hear this" state.
    private var isSilenced: Bool {
        strip.state.isMuted || (model.isSoloActive && !strip.state.isSoloed)
    }

    @ViewBuilder
    private var icon: some View {
        if let data = strip.iconData, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .frame(width: 26, height: 26)
                // Idle apps stay legible but visibly secondary, so the eye lands on
                // whatever is actually making noise.
                .opacity(strip.isPlaying ? 1 : 0.55)
        } else {
            Image(systemName: "app.dashed")
                .frame(width: 26, height: 26)
                .foregroundStyle(.tertiary)
        }
    }

    private func toggle(
        _ label: String,
        isOn: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 18, height: 13)
                .background(isOn ? tint.opacity(0.85) : Color.secondary.opacity(0.15))
                .foregroundStyle(isOn ? Color.black : Color.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
    }
}

private struct MeterBar: View {
    let level: Float
    let isSilenced: Bool

    var body: some View {
        GeometryReader { geometry in
            let position = CGFloat(MeterMath.barPosition(forAmplitude: level))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.15))
                Capsule()
                    .fill(color)
                    .frame(width: max(0, geometry.size.width * position))
            }
        }
        .frame(height: 3)
    }

    /// Green until it gets close to full scale, then amber: a mixer should warn before it
    /// clips, not after.
    private var color: Color {
        if isSilenced { return .secondary.opacity(0.45) }
        return MeterMath.barPosition(forAmplitude: level) > 0.92 ? .orange : .green
    }
}

// MARK: - Non-ready states

private struct PermissionNotice: View {
    let model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Permission needed", systemImage: "lock.fill")
                .font(.callout.bold())
            Text("VolMixer needs permission to capture system audio before it can control per-app volume.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Grant access") { model.requestPermissionAndRetry() }
                Button("Open Settings") { model.openPrivacySettings() }
                    .buttonStyle(.link)
            }
            .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct DriverNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Driver not installed", systemImage: "externaldrive.badge.plus")
                .font(.callout.bold())
            Text("The virtual-driver backend needs its audio plug-in installed. Run this in the project directory:")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(DriverInstaller.installCommand)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(6)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct EngineProblem: View {
    let reason: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Engine unavailable", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.bold())
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
