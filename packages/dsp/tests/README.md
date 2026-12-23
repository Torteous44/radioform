# packages/dsp/tests/

Test suite for DSP library correctness, concurrency safety and performance.

## Test Coverage

46 tests across:
- Preset validation
- Biquad filter accuracy, per-frame stereo coefficient smoothing, and peak
  bandwidth vs analog prototype
- Parameter smoothing
- Engine integration and limiter behavior (transparency, bounded/overdriven
  THD, stereo link)
- Frequency response, THD measurement, click-free preset changes and
  band-disable ramps, click-free bypass crossfade
- Denormal suppression during process and FP-control state restoration
- Lock-free preset/parameter handoff concurrency stress and `get_preset`
  thread safety
- 10-band throughput benchmark at 48 kHz (asserts < 2% of one core in
  optimized, non-sanitized builds)
- Compile-time public ABI layout assertions in C and C++ (`test_abi.c`,
  `test_abi.cpp`)

## Framework

Custom lightweight test framework (test_utils.h) with signal generation and
analysis utilities. `run_all_tests` is `inline` so all test translation units
share one result counter.

## Running Tests

```bash
cd packages/dsp
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8
./build/tests/radioform_dsp_tests
ctest --test-dir build --output-on-failure
```

### Sanitizers

Configure with `-DRADIOFORM_SANITIZE=thread` or `-DRADIOFORM_SANITIZE=address`.
ThreadSanitizer build/run example:

```bash
cmake -B build-tsan -DCMAKE_BUILD_TYPE=Release -DRADIOFORM_SANITIZE=thread
cmake --build build-tsan -j8
./build-tsan/tests/radioform_dsp_tests
```

Sanitized builds define `RADIOFORM_SANITIZED`, which skips the benchmark's
timing assertion (the benchmark still runs and prints numbers).

## Test Files

- `test_abi.c` / `test_abi.cpp` - Compile-time ABI layout asserts
- `test_preset.cpp` - Preset validation
- `test_biquad.cpp` - Filter coefficient correctness and smoothing
- `test_smoothing.cpp` - Parameter smoothing and zipper noise
- `test_engine.cpp` - Engine integration, bypass crossfade, statistics
- `test_frequency_response.cpp` - Frequency response accuracy and click-free transitions
- `test_limiter.cpp` - Stereo-linked peak limiter behavior
- `test_thread_safety.cpp` - Denormal suppression, concurrency stress, preset thread safety
- `test_benchmark.cpp` - 10-band throughput benchmark
