/**
 * @file test_benchmark.cpp
 * @brief Throughput benchmark for 10 active bands at 48 kHz
 */

#include "test_utils.h"
#include "radioform_dsp.h"
#include <chrono>
#include <vector>
#include <cmath>
#include <cstdio>

using namespace dsp_test;

TEST(benchmark_10_band_performance) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);
    preset.num_bands = RADIOFORM_MAX_BANDS;
    const float freqs[RADIOFORM_MAX_BANDS] = {
        32.0f, 64.0f, 125.0f, 250.0f, 500.0f,
        1000.0f, 2000.0f, 4000.0f, 8000.0f, 16000.0f
    };
    for (uint32_t i = 0; i < RADIOFORM_MAX_BANDS; ++i) {
        preset.bands[i].enabled = true;
        preset.bands[i].frequency_hz = freqs[i];
        preset.bands[i].gain_db = 3.0f;
        preset.bands[i].q_factor = 1.0f;
        preset.bands[i].type = RADIOFORM_FILTER_PEAK;
    }
    preset.limiter_enabled = false;
    ASSERT_EQ(radioform_dsp_apply_preset(engine, &preset), RADIOFORM_OK);
    radioform_dsp_set_bypass(engine, false);

    const uint32_t block = 512;
    std::vector<float> in_l(block), in_r(block);
    std::vector<float> out_l(block), out_r(block);
    std::vector<float> interleaved_in(block * 2), interleaved_out(block * 2);
    for (uint32_t i = 0; i < block; ++i) {
        const float s = 0.25f * std::sin(2.0f * 3.14159265f * 440.0f * i / 48000.0f);
        in_l[i] = s;
        in_r[i] = s;
        interleaved_in[i * 2] = s;
        interleaved_in[i * 2 + 1] = s;
    }

#ifdef RADIOFORM_SANITIZED
    const int warmup_blocks = 2;
    const int measure_blocks = 10;
#else
    const int warmup_blocks = 100;
    const int measure_blocks = 2000;
#endif

    for (int i = 0; i < warmup_blocks; ++i) {
        radioform_dsp_process_planar(
            engine, in_l.data(), in_r.data(), out_l.data(), out_r.data(), block);
    }

    auto t0 = std::chrono::steady_clock::now();
    for (int i = 0; i < measure_blocks; ++i) {
        radioform_dsp_process_planar(
            engine, in_l.data(), in_r.data(), out_l.data(), out_r.data(), block);
    }
    auto t1 = std::chrono::steady_clock::now();

    const double frames = static_cast<double>(measure_blocks) * block;
    const double planar_seconds = std::chrono::duration<double>(t1 - t0).count();
    const double planar_ns = planar_seconds * 1e9 / frames;
    const double planar_core_pct = planar_ns * 48000.0 / 1e7;

    for (int i = 0; i < warmup_blocks; ++i) {
        radioform_dsp_process_interleaved(
            engine, interleaved_in.data(), interleaved_out.data(), block);
    }

    auto t2 = std::chrono::steady_clock::now();
    for (int i = 0; i < measure_blocks; ++i) {
        radioform_dsp_process_interleaved(
            engine, interleaved_in.data(), interleaved_out.data(), block);
    }
    auto t3 = std::chrono::steady_clock::now();
    const double interleaved_seconds = std::chrono::duration<double>(t3 - t2).count();
    const double interleaved_ns = interleaved_seconds * 1e9 / frames;
    const double interleaved_core_pct = interleaved_ns * 48000.0 / 1e7;

    std::printf("\n[benchmark] 10 active bands @ 48 kHz:\n");
    std::printf("[benchmark]   planar:      %.2f ns/frame (%.3f%% of one core)\n",
                planar_ns, planar_core_pct);
    std::printf("[benchmark]   interleaved: %.2f ns/frame (%.3f%% of one core)\n",
                interleaved_ns, interleaved_core_pct);

#if !defined(RADIOFORM_SANITIZED) && defined(__OPTIMIZE__)
    // Realtime budget is 1 second of CPU per second of audio (48000 frames).
    // Assert well under 2% of one core: < 416.7 ns/frame.
    ASSERT(planar_ns < 416.0);
    ASSERT(interleaved_ns < 416.0);
#endif

    radioform_dsp_destroy(engine);
    PASS();
}
