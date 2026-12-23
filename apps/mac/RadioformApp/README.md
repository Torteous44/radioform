# `RadioformApp`

Menu bar app for Radioform on macOS. Built with SwiftUI + AppKit.

Last reviewed: December 23, 2026.

## Purpose

`RadioformApp` is the control plane for Radioform:

- Presents onboarding and the menu bar EQ controls.
- Manages EQ and preset state.
- Starts `RadioformHost` when needed.
- Coordinates driver install/update prompts.

It does not run real-time DSP processing.

## Key Capabilities

- 10-band EQ controls with per-band frequency, Q, and filter type.
- Bundled presets plus user presets persisted as JSON.
- First-run onboarding and driver installation flow.
- Sparkle-powered update checks.
- Menu bar-only interaction model.

## Prerequisites

- macOS 13 or newer.
- Xcode command line tools (`xcode-select --install`).
- Built host binary at one of the expected host paths (recommended: `packages/host/.build/release/RadioformHost`).
- Driver bundle available for install/update flows (`RadioformDriver.driver` from `packages/driver`).

## Build

```bash
cd apps/mac/RadioformApp
swift build
```

Release build:

```bash
cd apps/mac/RadioformApp
swift build -c release
```

## Run (Development)

Recommended flow from repo root:

```bash
cd packages/host
swift build -c release

cd ../../apps/mac/RadioformApp
swift run
```

If host discovery fails, the app prompts with:

```bash
cd packages/host && swift build -c release
```

## Runtime Behavior

- On first launch, onboarding is shown until completed.
- On normal launch after onboarding, the app runs as a menu bar accessory app.
- The app launches `RadioformHost` if it is not already running. If the installed driver uses a
  different shared-memory protocol, the host waits until the driver is updated; until then sound
  plays normally without EQ.
- On app termination, cleanup runs and host processes are terminated.

## Data and State Paths

- IPC preset file: `~/Library/Application Support/Radioform/preset.json`
- User presets directory: `~/Library/Application Support/Radioform/Presets/`
- App log: `~/Library/Logs/Radioform/app.log`
- Host log: `~/Library/Logs/Radioform/host.log`
- Driver install target: `/Library/Audio/Plug-Ins/HAL/RadioformDriver.driver`

## Developer Flags and Environment

- `--reset-onboarding`: clears onboarding state before app startup.
- `RADIOFORM_ROOT`: optional root path used during host binary discovery.
- Development resource/host discovery walks upward from the executable and current directory
  looking for `packages/host/Package.swift`, and checks SwiftPM `.build` layouts
  (`<triple>/debug`, `<triple>/release`, `debug`, `release`, `universal/release`).

## Test Utility

`test-presets.sh` cycles all JSON presets in `Sources/Resources/Presets/` by atomically writing each one to `~/Library/Application Support/Radioform/preset.json` and posting the `com.radioform.preset.changed` Darwin notification. It backs up the existing live preset and restores it when the script exits.

Run:

```bash
cd apps/mac/RadioformApp
./test-presets.sh
```

## Troubleshooting

- Host not found:
  - Build host in `packages/host` and relaunch app.
- Driver install/update fails:
  - Ensure the driver bundle exists and grant admin privileges when prompted.
- Presets not loading:
  - Verify bundled JSON files exist under `Sources/Resources/Presets`.
  - Check user preset JSON validity in `~/Library/Application Support/Radioform/Presets/`.
