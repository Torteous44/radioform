# Radioform HAL Driver

A CoreAudio HAL (Hardware Abstraction Layer) plugin for macOS that creates virtual proxy output devices. When an app sends audio to a proxy device, the driver writes it into shared memory. The host process reads from shared memory, runs DSP, and renders to the real hardware device.

The driver is loaded by `coreaudiod` and runs as user `_coreaudiod` in its own helper process (`Core Audio Driver (RadioformDriver.driver)`). When installed at `/Library/Audio/Plug-Ins/HAL/RadioformDriver.driver`, macOS loads it as a system audio plugin.

## How it works

```
Application audio
    |
    v
+--------------------------+
| macOS CoreAudio (HAL)    |
| routes output to proxy   |
+-----------+--------------+
            |
            v
+--------------------------+
| RadioformDriver          |
| (this plugin)            |
|                          |
| OnWriteMixedOutput()     |
| - format conversion      |
| - drift-compensating SRC|
| - ring buffer write      |
+-----------+--------------+
            | shared memory (mmap)
            | /tmp/radioform-<uid>
            v
+--------------------------+
| RadioformHost            |
| - ring buffer read       |
| - DSP processing         |
| - hardware output        |
+--------------------------+
```

## Files

| File | Purpose |
|---|---|
| `src/Plugin.cpp` | Plugin factory, proxy device lifecycle, IO handler, monitor thread |
| `src/DriverWritePath.h` | Realtime write path: format conversion, timestamp gap/overlap handling, drift controller, resampling, ring write |
| `src/SincResampler.h` | Streaming 32-tap Kaiser-windowed sinc resampler (bit-transparent at ratio 1.0) |
| `src/ShmConnection.h` | Control-file parsing, file security checks, validated shared-memory mappings |
| `include/RFSharedAudio.h` | Shared memory protocol and SPSC ring helpers (**single canonical copy**; the host's `Sources/CRadioformAudio/include/RFSharedAudio.h` is a symlink to it) |
| `tests/` | Standalone unit tests for the above (no libASPL needed) |
| `CMakeLists.txt` | Build config for `RadioformDriver.driver` |
| `Info.plist` | Bundle metadata, factory UUID, bundle identifier (`com.radioform.driver`) |
| `vendor/libASPL/` | Third-party C++ wrapper around CoreAudio HAL plugin APIs |

## Entry point

```cpp
extern "C" void* RadioformDriverPluginFactory(CFAllocatorRef allocator, CFUUIDRef typeUUID)
```

If `typeUUID` matches `kAudioServerPlugInTypeUUID`, this function lazily creates global driver state and returns the plugin reference. The factory UUID is `B3F04000-8F04-4F84-A72E-B2D4F8E6F1DA` (declared in `Info.plist`).

## Threads

| Thread | Work | Rules |
|---|---|---|
| HAL IO thread | `OnWriteMixedOutput()` | Realtime: `try_lock` only (drops one buffer if a reconnect is in progress), no allocation, no logging, no syscalls |
| HAL control threads | `OnStartIO()` / `OnStopIO()` | Never sleep. StartIO tries to connect once and always succeeds; if the host isn't reachable yet the monitor thread retries and the device outputs silence meanwhile |
| Monitor thread | `MonitorLoop()` | Every 100 ms: maintain connections for devices with active IO (reconnect when the shared-memory file is replaced, e.g. after a host restart — detected by inode). Every 1 s: `SyncDevices()`. Every 30 s: stats via `os_log` |

## Device lifecycle

### Control file: `/tmp/radioform-devices.txt`

One device per line: `DeviceName|DeviceUID`. The UID is everything after the **last** `|`, so device names may contain `|`.

`SyncDevices()` (1 Hz):

- Adds a proxy when the UID is listed, the host heartbeat for that UID is fresh and the UID is not in the 5 s re-add cooldown.
- Removes a proxy when the UID is no longer listed or its heartbeat is stale (no change for 5 s).

### Proxy device

- Name `"<OriginalName> (Radioform)"`, UID `"<OriginalUID>-radioform"`, manufacturer `Radioform`
- 48 kHz, 2 channels, mixing enabled, presentation latency 512 frames, safety offset 128 frames
- `RadioformDevice` overrides `GetZeroTimeStamp` to compute elapsed periods from an anchor (keeps the clock monotonic even when the HAL polls late)

## Security model

The driver runs as `_coreaudiod`; the host runs as the logged-in user.

- **Control file** must be a regular file (opened with `O_NOFOLLOW`) that is not writable by group/other. Its owner becomes the expected owner of all shared-memory files.
- **Shared-memory files** (`/tmp/radioform-<sanitized-uid>`, `:`/`/`/space → `_`) must be regular files owned by that user with **no group/other permission bits**. The host grants `_coreaudiod` read/write with an ACL entry, so other local users cannot read the audio stream or tamper with the ring.
- Headers are validated against the real file size (`rf_shared_audio_validate`) and the geometry is snapshotted into an `RFRing` (`rf_ring_attach`). Ring I/O only uses the snapshot, so a corrupt or hostile header cannot cause out-of-bounds access in the driver process.
- Heartbeat probing (`HostHeartbeatFresh`) reads the header with `pread` instead of mapping the file.
- Residual risk: a process running as the same user as the host can still write garbage audio into the ring or truncate the file (which would crash only this driver's helper process). That user already controls the host.

## Audio path (`OnWriteMixedOutput` → `rf::WritePath::Write`)

1. Heartbeat (`rf_update_driver_heartbeat`).
2. Validate the stream format (interleaved linear PCM: float32/float64, int16/int24/int32; 1–8 channels). Unsupported formats are counted and dropped.
3. Timestamp continuity: gaps insert silence (≤ half a ring), overlaps skip frames.
4. Drift control (`rf::DriftController`): keeps the ring ~50% full. Starts correcting beyond ±8% of capacity, stops within ±2%, max ±1500 ppm, slewed by ≤20 ppm per callback so corrections are inaudible.
5. Resample with `rf::SincResampler` at `nominal_ratio * (1 + ppm·1e-6)`. The resampler is always in the path; at ratio 1.0 it is bit-transparent, so there are no path switches (which used to click). Measured SNR vs. analytic sine at ±1500 ppm: 91–108 dB for 1–18 kHz (the old linear interpolator: 7–56 dB).
6. Large callbacks are processed in 1024-frame chunks into preallocated buffers.
7. `rf_ring_write`: if the ring is full the **newest** frames are dropped and `overrun_count` is incremented. The producer never modifies `read_index` (strict SPSC).

On (re)connect the ring is primed with silence up to the 50% target so the host never starts empty.

Latency: ~50 ms ring target + 512 frames presentation latency + 128 frames safety offset ≈ 60 ms at 48 kHz, plus the output device's own buffering.

## Shared memory layout (`RFSharedAudio`, protocol `0x00030000`)

512-byte header (verified by static asserts), payload at offset 512. Producer- and consumer-owned fields live on separate 128-byte cache lines.

| Offset | Fields | Owner |
|---|---|---|
| 0 | `protocol_version`, `header_size` (512), `sample_rate`, `channels`, `format`, `bytes_per_sample`, `bytes_per_frame`, `ring_capacity_frames`, `ring_duration_ms`, capability flags, `creation_timestamp`, `format_change_counter` | host, immutable after init |
| 128 | `write_index`, `total_frames_written`, `overrun_count`, `driver_heartbeat`, `driver_connected` | driver |
| 256 | `read_index`, `total_frames_read`, `underrun_count`, `format_mismatch_count`, `host_heartbeat`, `host_connected` | host |
| 384 | `_reserved[128]` | — |
| 512 | `audio_data[]` (`ring_capacity_frames * bytes_per_frame`) | ring |

Example at 48 kHz, 2 channels, float32, 100 ms: `512 + 4800 * 2 * 4 = 38912` bytes.

Ring API: `rf_ring_attach`, `rf_ring_write`, `rf_ring_write_silence`, `rf_ring_read`, `rf_ring_read_planar` (deinterleaves straight into a planar `AudioBufferList`), `rf_ring_used`. Indices are monotonically increasing 64-bit frame counters with acquire/release ordering.

## Building

```sh
cd packages/driver
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
```

Output bundle: `build/RadioformDriver.driver`.

## Tests

```sh
cmake -S packages/driver/tests -B packages/driver/tests/build
cmake --build packages/driver/tests/build -j
ctest --test-dir packages/driver/tests/build --output-on-failure

# Sanitizers
cmake -S packages/driver/tests -B packages/driver/tests/build-asan -DRF_SANITIZE=address
cmake -S packages/driver/tests -B packages/driver/tests/build-tsan -DRF_SANITIZE=thread
```

Covers: header layout (C and C++), init/validation rejection cases, wraparound, overflow (drop newest, `read_index` untouched), underrun zero-fill, planar reads, format round-trips, header tampering after attach, index corruption resync, a threaded SPSC stress test with sequence checking, resampler transparency / block-split invariance / quality / passband flatness, write-path passthrough, gaps/overlaps, chunking, format rejection, zero allocations, a 10-minute ±300/±1000 ppm drift simulation, control-file parsing and file security checks, host-restart detection.

## Installing / uninstalling

The menu bar app installs the driver. For development see `install.sh` / `uninstall.sh`. Installing or removing the driver requires restarting `coreaudiod`, which interrupts all audio briefly.

## Logging

`os_log` subsystem `com.radioform.driver` (no log files):

```sh
log show --predicate 'subsystem == "com.radioform.driver"' --last 5m
```

## Troubleshooting

| Symptom | Check |
|---|---|
| No proxy devices appear | Host running? `/tmp/radioform-devices.txt` present, not group/other-writable? Log shows `Skipping uid=...` with the reason |
| Proxy exists but silent | Log shows `Waiting for host shared memory ...` with the reason (permissions, protocol mismatch from an old host, ...) |
| Dropouts | `Stats` log line: `dropped` (ring full), `lockSkips`, `drift` |
| Driver not loading | Verify install path and restart `coreaudiod` |

## Constants

| Constant | Value |
|---|---|
| Proxy format | 48000 Hz, 2 channels |
| Heartbeat timeout | 5 s |
| Re-add cooldown | 5 s |
| Monitor tick / sync | 100 ms / 1 s |
| Stats log interval | 30 s |
| Ring | 100 ms, target 50% |
| `RF_MAX_CHANNELS` | 8 |
| `RF_AUDIO_PROTOCOL_VERSION` | `0x00030000` |
