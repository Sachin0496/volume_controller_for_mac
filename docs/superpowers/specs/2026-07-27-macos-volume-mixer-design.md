# VolMixer — per-app volume mixer for macOS

Date: 2026-07-27
Target: macOS 26.5.1 (Darwin 25.5.0), arm64, Swift 6.2, Command Line Tools only (no Xcode), no code-signing identity.

## Goal

A menu-bar app that shows one channel strip per running application and lets the user set
that app's volume independently of every other app. Levels persist by bundle ID and are
re-applied automatically the next time the app plays.

Strips cover *running* apps, not only audible ones: a fader that appears the moment an app
starts making noise is a fader you cannot reach in time. Apps currently playing sort to the
top with live meters. The list comes from running applications rather than Core Audio's raw
process list, which is mostly system daemons nobody thinks of as having a volume. Audio from
helper processes is attributed to the parent app (`com.brave.Browser.helper` →
`com.brave.Browser`), so a browser gets one working fader instead of an idle strip beside a
helper strip. `MixerLayout` owns that ordering and `BundleIdentity` that attribution; both
are pure and tested, and `volmix-probe strips` prints the result so the diagnostic cannot
disagree with the panel.

## v1 scope

- Per-app volume slider and mute
- Solo (mute everything else)
- Live peak meter per app
- Persistence keyed by bundle ID
- Master volume slider + default-output-device picker
- Two interception backends (see below), user-overridable

Deferred to phase 2: **per-app output device routing** (Spotify to headphones while Zoom
stays on speakers). The engine is designed to accept it — one aggregate device per
destination — but it is not in v1.

## Architecture

```
        MenuBarExtra UI (SwiftUI)
                 │
          MixerState  ──── levels.json (bundleID → volume/mute)
                 │
        AudioInterceptor  ◄── protocol seam
           ╱          ╲
  TapEngine          DriverControl ──► VolMixerDriver.driver
  (CoreAudio          (userland pump    (C++ AudioServerPlugIn in
   process taps)       + control props)  /Library/Audio/Plug-Ins/HAL)
```

| Target | Responsibility | CoreAudio |
|---|---|---|
| `AudioCore` | `ProcessKey`, `ChannelState`, mute/solo gain resolution, meter decay, level persistence | no — pure, unit-tested |
| `TapEngine` | Process-tap backend | yes |
| `DriverControl` | Driver install/uninstall, custom-property control, loopback pump | yes |
| `VolMixerDriver` | The `.driver` bundle (C++, built by Makefile, outside SPM) | yes |
| `MixerState` | Store, persistence wiring, backend selection and fallback | no |
| `VolMixerApp` | Menu-bar UI | no |
| `volmix-probe` | Headless diagnostic CLI (tap a PID, report frames/peak) | yes |

`AudioInterceptor` is the only thing the UI layer knows about:

```swift
protocol AudioInterceptor: AnyObject {
    var availability: InterceptorAvailability { get }   // ready / needsPermission / needsInstall / unsupported
    func start() throws
    func stop()
    var onProcessesChanged: (([AudioProcessSnapshot]) -> Void)? { get set }
    func apply(_ channels: [ProcessKey: ChannelState])
    func peaks() -> [ProcessKey: Float]
}
```

## Backend A — Core Audio process taps (primary)

1. Enumerate `kAudioHardwarePropertyProcessObjectList`, filter on
   `kAudioProcessPropertyIsRunningOutput`, read `kAudioProcessPropertyPID` and
   `kAudioProcessPropertyBundleID`.
2. Create one `CATapDescription(stereoMixdownOfProcesses:)` per controlled app with
   `muteBehavior = .mutedWhenTapped`, so the app's own path to the device is cut and ours
   is the only one. `privateTap = true` keeps them out of other apps' device lists.
3. Create **one** private aggregate device (`kAudioAggregateDeviceIsPrivateKey`) whose
   sub-device is the current default output device and whose
   `kAudioAggregateDeviceTapListKey` holds every tap, each with drift compensation.
4. One IOProc: input buffer *i* is tap *i*; apply gain, mute and solo, sum into the
   output buffer, record per-channel peak.

One aggregate device rather than N gives a single clock, no inter-device drift, and no
resampling between taps. Process appearance/disappearance updates
`kAudioAggregateDevicePropertyTapList` in place; a default-device change rebuilds the
aggregate around the new device.

**Real-time discipline in the IOProc:** no locks, no allocation, no Swift/ObjC
refcounting. Control state lives in a preallocated `RTChannelTable` of plain
`UnsafeMutablePointer` slots; gains are ramped over one buffer to avoid zipper noise;
meters are peaks the UI polls at 30 Hz.

**Permission:** taps require the audio-capture TCC grant
(`NSAudioCaptureUsageDescription`). Tap creation failing is a first-class UI state
("Grant permission", with a button that opens the Privacy pane), never a crash.

## Backend B — virtual audio driver (fallback)

A HAL plugin *does* see per-app audio: `kAudioServerPlugInIOOperationProcessOutput` is
invoked per client before mixing, and `AddDeviceClient` supplies that client's pid and
bundle ID. This is how BackgroundMusic implements app volumes.

- `VolMixerDriver.driver` presents a virtual output device with a loopback input, tracks
  clients, and applies per-client gain in `ProcessOutput`.
- Control channel: custom device properties (`vmx…` selectors) read/written by
  `DriverControl`, carrying **binary property lists** — CoreFoundation parses those
  natively inside coreaudiod, whereas JSON would mean hand-rolling a parser in the audio
  server.
- Because a HAL device is not hardware, `DriverControl` runs a **pump**: it reads the
  loopback and plays to the real output device, and makes the virtual device the system
  default output while active. The previous default is restored on quit, and a watchdog
  restores it after an unclean exit.
- Install: `make install-driver` → `sudo cp` into `/Library/Audio/Plug-Ins/HAL` +
  `sudo killall coreaudiod`. This machine already hosts three third-party HAL drivers,
  so the route is known-good here.

Backend selection: taps when supported and permitted, driver when installed, user
override in settings. `MixerState` never learns which one is active.

## Build, signing, permissions

No Xcode, so SPM builds the binaries and a Makefile assembles the bundle:

- `make app` — `swift build` + `VolMixer.app` bundle (Info.plist with `LSUIElement`,
  `NSAudioCaptureUsageDescription`) + codesign
- `make cert` — creates a **stable self-signed** code-signing identity. This matters:
  TCC binds the audio-capture grant to the signature, and ad-hoc signatures change on
  every build, which would re-prompt after each rebuild.
- `make driver` / `make install-driver` / `make uninstall-driver`
- `make test`, `make probe`, `make run`

Not distributable to other machines (no Developer ID); local use only.

## Testing

- **Unit (swift-testing, headless):** gain/mute/solo resolution, meter decay, persistence
  round-trip and atomic write, process-list diffing, and the render mix loop driven with
  synthetic `AudioBufferList`s.

  The suite is an *executable* target, not an SPM test target: `swift test` builds an
  `.xctest` bundle and hands it to the `xctest` runner, which ships only with full Xcode —
  on this machine the tests would build and silently never run. `Sources/VolMixTests/Runner.swift`
  calls swift-testing's entry point directly instead, and `make test` runs it.
- **Integration:** `volmix-probe` creates a real tap on a PID and reports frame counts and
  peak levels — verifies CoreAudio wiring with no GUI. `afplay` on a fixture WAV is the
  deterministic audio source under test.
- **Driver:** probe subcommands install, round-trip custom properties, pump audio, and
  uninstall.
- **UI:** `make check-ui` renders the real panel with the real model via `ImageRenderer` and
  fails if the strip region is blank. Added after a bug the unit suite could not see — the
  strip list inside a `ScrollView` (no intrinsic height) collapsed to zero height in a
  self-sizing menu-bar window, so the panel drew a master slider and nothing else while the
  model reported every strip. A height assertion does not catch it, because `ImageRenderer`
  resolves that layout to a normal size and simply draws an empty band; the check counts
  non-background pixels in the strip region instead.

## Risks

- Tap input-buffer ordering is assumed to follow tap-list order; verified empirically by
  the probe, and asserted at startup against the aggregate device's input stream
  configuration.
- Apps that begin playing after tap creation are picked up on the next process-list
  notification, so there is a brief window at their untapped volume.
- The driver backend is roughly half of v1's effort and the part most exposed to
  coreaudiod behaviour changes. It is sequenced last so a working mixer exists first.
