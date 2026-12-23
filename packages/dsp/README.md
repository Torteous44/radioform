# Radioform DSP Library

Digital signal processing core for Radioform. The library provides a C ABI (`include/radioform_dsp.h`) over a C++ implementation (`src/`) and an Objective-C++ bridge (`bridge/`) for Swift integration.

## Features

- 10-band parametric EQ (`RADIOFORM_MAX_BANDS = 10`)
- Seven filter types: peak, low shelf, high shelf, low pass, high pass, notch, band pass
- Stereo processing in interleaved and planar formats (block/band-major DSP, no per-call heap allocation)
- Preamp control and optional stereo-linked peak limiter (instant attack, ~100 ms release, zero lookahead)
- DC blocker stage to reduce offset buildup
- Lock-free, allocation-free preset/parameter handoff with smoothed coefficient transitions (~10 ms) and click-free bypass crossfade (~5 ms)
- Per-call FTZ/DAZ with caller FP-control restoration (no permanent host thread state change)
- C ABI with POD types for C / ObjC++ / Swift interop and compile-time ABI layout tests
- Legacy Objective-C++ wrapper (`RadioformDSPEngine`); bridge is not built by default (`BUILD_BRIDGE=OFF`)

## Architecture

```
Swift App
    |
    v
RadioformDSPEngine (ObjC++)   bridge/RadioformDSPEngine.{h,mm}
    |
    v
C API                         include/radioform_dsp.h
    |
    v
C++ Engine                    src/engine.cpp + filter/smoother/limiter modules
```

## Directory Structure

```
packages/dsp/
├── include/
│   ├── radioform_types.h
│   └── radioform_dsp.h
├── src/
│   ├── engine.cpp
│   ├── biquad.h / biquad.cpp
│   ├── smoothing.h / smoothing.cpp
│   ├── limiter.h / limiter.cpp
│   ├── dc_blocker.h
│   ├── cpu_util.h
│   ├── preset.cpp
│   └── version.cpp
├── bridge/
│   ├── RadioformDSPEngine.h
│   ├── RadioformDSPEngine.mm
│   ├── SwiftUsageExample.swift
│   └── README.md
├── tests/
│   ├── test_main.cpp
│   ├── test_utils.h
│   ├── test_preset.cpp
│   ├── test_smoothing.cpp
│   ├── test_biquad.cpp
│   ├── test_engine.cpp
│   └── test_frequency_response.cpp
├── tools/
│   └── wav_processor.cpp
└── CMakeLists.txt
```

## Quick Start

### Build

```bash
cd packages/dsp
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
```

### Run Tests

```bash
./build/tests/radioform_dsp_tests
# or via CTest
ctest --test-dir build --output-on-failure
```

The test suite includes a throughput benchmark that prints ns/frame for 10
active bands at 48 kHz and (in optimized, non-sanitized builds) asserts it stays
well below 2% of one CPU core.

### Process WAV Files

```bash
./build/tools/wav_processor input.wav output_bass.wav bass
./build/tools/wav_processor input.wav output_treble.wav treble
./build/tools/wav_processor input.wav output_vocal.wav vocal
```

## Swift Usage

See `bridge/SwiftUsageExample.swift` for examples.

```swift
let engine = try RadioformDSPEngine(sampleRate: 48000)

let band = RadioformBand(frequency: 100, gain: 6.0, qFactor: 0.707, filterType: .lowShelf)
let preset = RadioformPreset.preset(withName: "Bass Boost", bands: [band])
try engine.apply(preset)

engine.processInterleaved(inputBuffer, output: &outputBuffer, frameCount: 512)
engine.updateBandGain(0, gainDb: 3.0)
engine.bypass = true
```

## Technical Specifications

- Supported sample rate range: 8,000 Hz to 384,000 Hz (`radioform_dsp_create` validation)
- Sample format: 32-bit float
- Channels: stereo (left/right)
- Supported buffer layout: interleaved (`radioform_dsp_process_interleaved`)
- Supported buffer layout: planar (`radioform_dsp_process_planar`)
- EQ gain range (preset validation): -12 dB to +12 dB
- EQ frequency range (preset validation): 20 Hz to 20,000 Hz
- EQ Q range (preset validation): 0.1 to 10.0
- Limiter threshold range: -6 dB to 0 dB

## Limiter Behavior

The limiter is a stereo-linked feed-forward peak limiter (zero lookahead):

- Gain is computed from `max(|L|, |R|)` and applied identically to both channels.
- Attack is instantaneous; release is a smooth exponential with a ~100 ms time constant.
- Signals below threshold pass through at exact unity gain (bit-exact).
- A final safety soft-clip acts only above threshold and asymptotically caps
  output at `threshold * (1 + 1e-4)`, so output never exceeds threshold (+ tiny epsilon).
- Replaces the old memoryless waveshaper, which distorted program material
  starting at 80% of threshold (~-2 dBFS).

## Tests and Verification

`tests/test_main.cpp` registers 46 automated tests covering:

- Preset initialization and validation
- Parameter smoothing behavior
- Biquad behavior, frequency-dependent attenuation/boost, stereo-identical
  per-frame coefficient smoothing, and peak-bandwidth vs analog prototype
- Engine lifecycle, bit-perfect steady bypass, click-free bypass crossfade,
  limiter behavior, statistics
- Frequency response scenarios, THD check (`freq_response_thd_remains_low`
  asserts THD < 0.001), and click-free preset/band-disable transitions
- Limiter transparency (THD+N < -90 dB below threshold), overdriven THD/bound,
  stereo link
- Denormal suppression active during process and caller FP state restored
- Lock-free concurrency stress (preset/bypass/update vs processing) and
  thread-safe `get_preset`
- 10-band throughput benchmark at 48 kHz
- Compile-time ABI layout assertions in both C (`_Static_assert`) and C++
  (`static_assert`) for `radioform_band_t`, `radioform_preset_t`,
  `radioform_stats_t`

## Realtime/Threading Notes

- `radioform_dsp_process_interleaved` and `radioform_dsp_process_planar` are
  lock-free/wait-free and allocation-free. They process arbitrary frame counts
  in fixed 512-frame chunks using preallocated scratch inside the engine.
- Preset and parameter updates (`radioform_dsp_apply_preset`,
  `radioform_dsp_update_band_gain/frequency/q`, `radioform_dsp_update_preamp`)
  validate/precompute off the audio thread and publish through a lock-free
  triple buffer; the audio thread picks up the newest parameters at the start
  of each process call and ramps coefficients/preamp (~10 ms). Disabled bands
  ramp to flat before being skipped.
- `radioform_dsp_get_preset` is serialized with non-RT writers via a mutex;
  the audio thread never locks.
- Bypass is atomic; the audio thread crossfades processed/dry over ~5 ms.
  Steady-state bypass is bit-perfect passthrough.
- `radioform_dsp_reset` and `radioform_dsp_set_sample_rate` must not be called
  concurrently with process calls or parameter updates.
- Process calls enable FTZ/DAZ for the call and restore the caller's exact FP
  control register state on return.
- Use the API thread-safety contract in `include/radioform_dsp.h` as the
  authoritative reference for calling patterns.

## Build Options

```bash
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake -B build -DCMAKE_BUILD_TYPE=Debug
cmake -B build -DBUILD_TESTS=OFF
cmake -B build -DBUILD_BRIDGE=ON   # legacy ObjC++ bridge, default OFF
cmake -B build -DBUILD_TOOLS=OFF

# ThreadSanitizer / AddressSanitizer:
cmake -B build-tsan -DCMAKE_BUILD_TYPE=Release -DRADIOFORM_SANITIZE=thread
cmake --build build-tsan -j8
./build-tsan/tests/radioform_dsp_tests

cmake -B build-asan -DCMAKE_BUILD_TYPE=Release -DRADIOFORM_SANITIZE=address
cmake --build build-asan -j8
./build-asan/tests/radioform_dsp_tests
```

Release flags use explicit safe options (`-O3 -fno-math-errno`) rather than
`-ffast-math`, preserving IEEE filter numerics and NaN/Inf handling.

## Documentation

- `include/radioform_dsp.h` — public C API contract
- `include/radioform_types.h` — public types and enums
- `bridge/README.md` — Objective-C++ bridge details
- `bridge/SwiftUsageExample.swift` — Swift usage patterns
- `tests/README.md` — test suite overview

## References

- W3C Audio EQ Cookbook: https://www.w3.org/TR/audio-eq-cookbook/
- Web Audio Cookbook mirror: https://webaudio.github.io/Audio-EQ-Cookbook/audio-eq-cookbook.html
- MusicDSP RBJ notes: https://www.musicdsp.org/en/latest/Filters/197-rbj-audio-eq-cookbook.html
- EarLevel biquad notes: https://www.earlevel.com/main/2003/02/28/biquads/

## License

See the repository root `LICENSE` file.
