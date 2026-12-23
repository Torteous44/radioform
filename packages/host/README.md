# Radioform Host

`RadioformHost` is the background audio process used by Radioform on macOS.
It discovers physical output devices, creates shared-memory endpoints for the HAL
driver, runs DSP, and renders audio to the selected physical device.

The package is split into:

- `RadioformHostCore` (library): all host logic.
- `RadioformHost` (executable): thin `main.swift` entry point.
- `RadioformHostTests`: swift-testing test target.
- `CRadioformAudio` / `CRadioformDSP`: C interfaces.

## Pipeline (fixed 48 kHz stereo)

The driver's proxy device exposes a fixed 48 kHz stereo stream. To keep the
pipeline simple and drift-free, the host **always** uses 48 kHz stereo float32:

- shared-memory rings: 48 kHz, 2 channels, `RF_FORMAT_FLOAT32`, 100 ms capacity
- DSP engine: 48 kHz
- AUHAL input-scope stream format: 48 kHz, 2 channels, non-interleaved float32

AUHAL converts from 48 kHz to whatever rate the physical output device uses
(high-quality sample-rate conversion). The host no longer queries the physical
device rate for shared memory or introduces a "HiFi" mode.

### Realtime render path

Each render callback is allocation-free and lock-free:

1. `rf_render_state_begin()` atomically loads the published generation and
   active `RFRenderTarget` and acknowledges the generation it observed.
2. Reads frames straight into the `AudioBufferList` (planar `mNumberBuffers >= 2`
   via `rf_ring_read_planar`; single interleaved buffer via `rf_ring_read`).
   Shortfalls are zero-filled; a nil target outputs silence.
3. Runs the DSP in place (`radioform_dsp_process_planar` /
   `radioform_dsp_process_interleaved`), unless bypassed.
4. Never touches Swift arrays, strings, locks, dictionaries, device/proxy state,
   or logging. `RF_TEST_TONE=1` and `RF_BYPASS_DSP=1` are read once at init.

### Mapping lifetime

`SharedMemoryManager` owns all ring mappings. Device removal unlinks the
shared-memory path immediately but keeps the mapping alive until the render
thread has acknowledged a newer generation (retired mappings are reclaimed by
the heartbeat timer) or until the audio unit is stopped and cleanup forces
reclamation. This prevents unmapping memory a render callback is still reading.

## Shared memory and security model

- Shared memory path: `<shmDirectory>/<shmPrefix><sanitized-uid>`, defaults to
  `/tmp/radioform-<sanitized-uid>` where `:` `/` and space become `_`.
- Creation: `lstat` the path first. An existing regular file owned by the
  current user is unlinked; a symlink, directory, or foreign-owned file is
  refused. The file is then created with
  `open(O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR, 0600)` and `fchmod(0600)`.
- ACL: an `ACL_EXTENDED_ALLOW` entry grants user `_coreaudiod` read + write
  data (`ACL_READ_DATA | ACL_WRITE_DATA`) via `acl_set_fd`. The mode stays 0600
  (no group/other bits). If the ACL cannot be applied, creation fails for that
  device and the file is removed — there is no 0666 fallback.
- Control file: `/tmp/radioform-devices.txt`, mode 0644, written atomically
  (unique temp file in the same directory created `O_EXCL | O_NOFOLLOW` at
  0644, fully written, then renamed over the destination). Lines are `name|uid`;
  the driver splits on the **last** `|`. The host strips `\n`/`\r` from names
  and replaces `|` with `_`.
- `HostPaths` makes the shared-memory directory/prefix and control-file path
  injectable; tests use temp directories and never touch `/tmp/radioform-*`.

The shared-memory header (`RFSharedAudio.h`, protocol `0x00030000`, 512 bytes,
cache-line separated SPSC indices) is written only by the host at creation time
(`rf_shared_audio_init(mem, 48000, 2, RF_FORMAT_FLOAT32, 100)`), then attached
via `rf_ring_attach` to get an `RFRing` geometry snapshot. All ring I/O goes
through the validated snapshot. The host is the sole writer of `read_index` and
consumer statistics, and updates `rf_update_host_heartbeat(mem)` once per second.

## Presets

Preset file: `~/Library/Application Support/Radioform/preset.json` (written
atomically by the app). Contract:

```json
{
  "name": "String",
  "bands": [
    {
      "frequency_hz": 1000.0,
      "gain_db": 0.0,
      "q_factor": 1.0,
      "filter_type": 0,
      "enabled": true
    }
  ],
  "preamp_db": 0.0,
  "limiter_enabled": false,
  "limiter_threshold_db": -0.1,
  "bypass": false
}
```

- `filter_type`: 0 peak, 1 low shelf, 2 high shelf, 3 low pass, 4 high pass,
  5 notch, 6 band pass. Decoded as `Int` and clamped to 0...6 (negative values
  never trap).
- 0..10 bands are used (extra bands ignored).
- Numeric values are clamped to DSP limits: frequency 20..20000 Hz, gain
  -12..12 dB, Q 0.1..10, preamp -12..12 dB, limiter threshold -6..0 dB.
  Non-finite values reject the preset.
- Per-band `enabled` is honored as given (never derived from gain).
- Empty `bands` applies a flat response (all bands disabled).
- `name` is copied into the 63-byte field, truncated on a Character boundary.
- `bypass` is optional (default `false`). It calls
  `radioform_dsp_set_bypass(engine, bypass)` while still applying the band data,
  so un-bypassing restores the curve.

`PresetMonitor` listens for the Darwin notification
`com.radioform.preset.changed` (posted by the app after each atomic write) on
its serial queue and also polls every 1.0 s as a fallback. Change detection
uses `(mtime, size, inode)` inequality. The file identity is recorded only
after a successful load + apply, so partial/failed reads are retried on the next
notification or poll. Applying a preset happens off the render thread.

## Device and proxy handling

- Physical devices are enumerated excluding Radioform proxies (UID suffix
  `-radioform`), Netcat, and virtual/aggregate transports.
- Proxy UID mapping: `proxyUID = physicalUID + "-radioform"`; mapping back strips
  the suffix. No name matching is used.
- On startup the host polls for the proxy device up to 3.0 s (instead of a fixed
  sleep), then auto-selects it.
- On `kAudioHardwarePropertyDevices` / default-output changes, CoreAudio
  notification callbacks hop to the main queue; all registry, proxy, and active
  ring state is mutated on the main queue. The render thread only reads the
  atomic ring target. When the device list changes and the current default is a
  physical device whose proxy has appeared, the host retries the auto-switch
  through the existing `isAutoSwitching`/cooldown guards.
- Switching the AUHAL output device returns to the previous device if selecting,
  configuring, or starting the new one fails. Output resumes on the new device
  even if the old one was unplugged and stopped the unit first.

## Shutdown contract

On `SIGTERM` or `SIGINT` the host:

1. restores the physical default output device if the current default is our
   proxy,
2. stops and disposes the audio unit,
3. removes the control file,
4. sets `host_connected = 0` in each shared-memory header, then unmaps and
   unlinks the shared-memory files.

Signals are handled from the moment the host starts creating shared state, and
the startup wait for the proxy device stops early when one arrives.

This completes in well under 1 s (the only delay is a 0.05 s post-switch
settle). `coreaudiod` is never killed/restarted by the host. The app sends
`SIGTERM` and waits up to 3 s before falling back to `SIGKILL`.

## Configuration (`Constants.swift`)

| Setting | Value |
|---|---|
| `sampleRate` | 48000 Hz (fixed pipeline) |
| `channels` | 2 |
| `format` | `RF_FORMAT_FLOAT32` |
| `durationMs` | 100 |
| `heartbeatInterval` | 1.0 s |
| `presetMonitorInterval` | 1.0 s (fallback poll; notification-driven otherwise) |
| `presetNotificationName` | `com.radioform.preset.changed` |
| `proxyWaitTimeout` | 3.0 s |
| `proxyPollInterval` | 0.1 s |
| `deviceSwitchCooldown` | 0.5 s |
| `physicalDeviceSwitchDelay` | 0.05 s |

## Logging

`stdout` is line-buffered (`setvbuf(..., _IOLBF, 0)`) and redirected by the app
to `~/Library/Logs/Radioform/host.log`. Device enumeration is quiet; device
list changes log one line per added/removed device, shared-memory creation logs
one line per device, and each preset apply logs one line.

## Build and test

Build the DSP static library first (CMake):

```bash
cd packages/dsp
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8
```

Then build the host (the Package.swift resolves `../dsp/build` relative to the
manifest, so any working directory works):

```bash
cd packages/host
swift build
swift build -c release --triple arm64-apple-macosx
swift build -c release --triple x86_64-apple-macosx
```

Run tests (swift-testing; uses temp directories, never `/tmp/radioform-*`):

```bash
cd packages/host
swift test
```

`start_host.sh` launches `.build/release/RadioformHost` when available,
otherwise `.build/debug/RadioformHost`.

## Dependencies

- `CRadioformAudio` (shared-memory ring protocol + `RFHostSupport.h`: atomics,
  secure shm/ACL helpers, Darwin notifications, allocation counter)
- `CRadioformDSP` (DSP C API)
- `libradioform_dsp.a` from `packages/dsp/build`
- Apple frameworks: `CoreAudio`, `AudioToolbox`, `CoreFoundation`, `IOKit`,
  `Accelerate`
