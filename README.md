# VolMixer

A per-app volume mixer for macOS. A fader for every running app in the menu bar — not just
the ones currently making noise — with mute, solo, level meters, and levels remembered by
bundle ID.

Apps that are playing sort to the top with live meters; everything else sits below, so a
level can be set *before* an app surprises you. Audio from helper processes (browsers,
Electron apps) is attributed to the parent app, so one fader controls it.

Built for macOS 26.5 with Command Line Tools only — no Xcode required.

## Quick start

```bash
make test      # 70 unit tests
make check-ui  # render the panel and verify it actually draws the strips
make run       # build VolMixer.app and launch it
```

The first time the mixer tries to control an app it needs permission to capture system
audio. macOS will ask; if you miss the prompt, the panel shows a **Grant access** button.

Before anything else, do this once:

```bash
make cert
```

It creates a stable self-signed signing identity. Without it the app is signed ad-hoc,
the signature changes on every build, and macOS re-asks for the audio permission each
time. It asks for your admin password once (to trust the certificate).

## Route apps to different devices

On the process-tap backend, open the output menu next to an app name.
Choose a device to pin the app and its helpers there, or **System output** to
follow macOS. The master selector still changes the system output. A pin is
saved with the app's levels, even if that app is silent. **Reset all** clears pins too.

If a pinned device disconnects, **Offline · System** means playback follows the
system output until the device returns. This can move headphone audio to speakers.
**Route failed** means the selected graph could not start. Audio may continue
on the original device without mixer controls. Choose another output to recover.

## How it works

macOS has no per-app volume API, so VolMixer intercepts audio itself. There are two
backends behind one interface, and the UI does not know which is running.

**Process taps** (default, macOS 14.2+) — a muted `CATapDescription` tap per playing app,
grouped into a private aggregate device per active destination. Each destination has
its own render callback, gains and meters. Moving an app rebuilds only the affected outputs.

**Virtual driver** (fallback) — a HAL plugin that presents a virtual output device and
scales each client's samples in `kAudioServerPlugInIOOperationProcessOutput`, before
mixing. The app pumps its loopback to real hardware. Needs a one-time privileged install.

```
        MenuBarExtra UI (SwiftUI)
                 │
          MixerState  ──── levels.json (bundleID → volume/mute)
                 │
        AudioInterceptor  ◄── the seam
           ╱          ╲
  TapEngine          DriverControl ──► VolMixerDriver.driver
```

Design doc: [docs/superpowers/specs/2026-07-27-macos-volume-mixer-design.md](docs/superpowers/specs/2026-07-27-macos-volume-mixer-design.md)

## Diagnostics

The GUI is a bad place to debug Core Audio, so everything the engine does is checkable
from the terminal:

```bash
make probe
./.build/debug/volmix-probe list                  # who is playing
./.build/debug/volmix-probe devices               # output devices
./.build/debug/volmix-probe permission            # audio-capture grant
./.build/debug/volmix-probe tap --seconds 5       # tap everything, show peaks
./.build/debug/volmix-probe verify --app afplay   # full acceptance test
./.build/debug/volmix-probe strips                # the strips the panel will show
./.build/debug/volmix-probe driver-status         # HAL plugin state
./.build/debug/volmix-probe monitor --only VolMixer   # watch the running app's output
```

`verify` is the one that matters. It taps the target app through the real engine, then
listens to the output device with a second tap that *excludes* the target — so everything
it hears is VolMixer's re-rendered audio. Fader up must produce signal, fader down must
produce silence:

```
$ afplay -v 0.15 tone.wav &
$ volmix-probe verify --app afplay
  fader at 100%: output peak 0.0549
  fader at 0%:   output peak 0.0000
PASS — per-app volume control is working end to end.
```

`verify` builds its own engine, so it cannot run while VolMixer.app is running — two
processes cannot both be the mixer for one app. To test the app itself, `monitor` only
listens:

```bash
volmix-probe monitor --only VolMixer --seconds 3
```

### Checking the UI

`make check-ui` runs the app with `--render-panel`, which draws the real panel with the real
model to `build/panel.png` and then verifies the strip region contains pixels.

This exists because of a bug that every unit test passed through: the strip list sat in a
`ScrollView`, which has no intrinsic height, and a menu-bar window sizes itself to its
content — so the list rendered at zero height. The panel showed a master slider and nothing
else while the model correctly reported every strip. Checking the panel's *height* does not
catch it either (`ImageRenderer` resolves that layout to a normal size and draws an empty
band), which is why the check counts non-background pixels instead.

Runtime logging:

```bash
log stream --predicate 'subsystem == "com.volmixer"' --level debug
```

## Virtual driver

The driver compiles with `make driver`. Installing it is a privileged operation that
copies into `/Library/Audio/Plug-Ins/HAL` and restarts `coreaudiod` — audio on the whole
machine cuts out for a second:

```bash
make install-driver     # asks for your admin password
./.build/debug/volmix-probe driver-status
make uninstall-driver
```

The tap backend is preferred whenever it works; the driver exists for systems taps cannot
serve. Choose explicitly by setting `com.volmixer.backendPreference` to `processTap` or
`virtualDriver` in defaults.

## Layout

| Path | What |
|---|---|
| `Sources/AudioCore` | Pure logic: fader curve, mute/solo, meters, persistence, render mix loop. No devices, fully tested. |
| `Sources/TapEngine` | Process-tap backend, process enumeration, master volume, output monitor. |
| `Sources/DriverControl` | Driver install detection, control protocol, loopback pump. |
| `Sources/MixerState` | Store, persistence, backend selection. |
| `Sources/VolMixerApp` | Menu-bar UI. |
| `Sources/VolMixProbe` | `volmix-probe` diagnostics. |
| `Sources/VolMixTests` | Test suite (an executable — see the design doc). |
| `Driver/` | The C++ HAL plugin. |

## Limitations

- Not distributable: signed locally, no Developer ID, no notarization.
- Per-app routing requires process taps. The virtual driver has one mixed output.
- The mixer requires an aggregate with a single output stream and one input stream
  per tap. It refuses extra hardware inputs or split output streams.
- An app that starts playing is picked up on the next process-list notification, so there
  is a brief window at its previous volume.
