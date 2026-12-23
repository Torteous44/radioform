/**
 * @file test_thread_safety.cpp
 * @brief Tests for denormal suppression, lock-free handoff and concurrency
 */

#include "test_utils.h"
#include "radioform_dsp.h"
#include "cpu_util.h"

#include <thread>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>
#include <algorithm>

using namespace dsp_test;

namespace {

inline uint32_t next_rand(uint32_t& seed) {
    seed = seed * 1664525u + 1013904223u;
    return seed;
}

radioform_preset_t make_random_preset(uint32_t& seed) {
    radioform_preset_t p;
    radioform_dsp_preset_init_flat(&p);

    const uint32_t num_bands = 1 + (next_rand(seed) % RADIOFORM_MAX_BANDS);
    p.num_bands = num_bands;
    for (uint32_t i = 0; i < num_bands; ++i) {
        p.bands[i].frequency_hz = 20.0f + static_cast<float>(next_rand(seed) % 19980u);
        p.bands[i].gain_db = -12.0f + static_cast<float>(next_rand(seed) % 25u);
        p.bands[i].q_factor = 0.1f + static_cast<float>(next_rand(seed) % 980u) / 100.0f;
        p.bands[i].type = static_cast<radioform_filter_type_t>(next_rand(seed) % 7u);
        p.bands[i].enabled = (next_rand(seed) & 1u) != 0;
    }
    p.preamp_db = -12.0f + static_cast<float>(next_rand(seed) % 25u);
    p.limiter_enabled = true;
    p.limiter_threshold_db = -6.0f + static_cast<float>(next_rand(seed) % 59u) / 10.0f;
    const int n = std::snprintf(p.name, sizeof(p.name), "Stress%u", seed);
    (void)n;
    return p;
}

} // namespace

TEST(denormal_suppression_active_in_process_and_restored) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_preset_t flat;
    radioform_dsp_preset_init_flat(&flat);
    ASSERT_EQ(radioform_dsp_apply_preset(engine, &flat), RADIOFORM_OK);
    radioform_dsp_set_bypass(engine, false);

    struct Result {
        bool before_ftz = true;
        bool zero_during = false;
        bool restored_off = false;
        bool ftz_enabled_before = false;
        bool zero_enabled = false;
        bool restored_on = false;
    } result;

    std::thread worker([&]() {
        // Ensure a known starting state on this fresh thread
        radioform::disable_denormal_suppression();
        const radioform::FpControlState before = radioform::get_fp_control_state();
        result.before_ftz = radioform::fp_state_has_ftz(before);

        const float tiny = 1.0e-40f; // subnormal
        float in_l[16], in_r[16], out_l[16], out_r[16];
        for (int i = 0; i < 16; ++i) {
            in_l[i] = tiny;
            in_r[i] = tiny;
        }

        // Process must enable FTZ/DAZ for its duration: subnormal values are
        // flushed to zero, and caller's FP state is restored afterwards.
        radioform_dsp_process_planar(engine, in_l, in_r, out_l, out_r, 16);
        bool all_zero = true;
        for (int i = 0; i < 16; ++i) {
            if (out_l[i] != 0.0f || out_r[i] != 0.0f) all_zero = false;
        }
        const radioform::FpControlState after = radioform::get_fp_control_state();
        result.zero_during = all_zero;
        result.restored_off = (after.value == before.value);

        // If caller already had denormal suppression enabled, it must remain
        // enabled after the call (restore exact prior state, not force off).
        radioform::enable_denormal_suppression();
        const radioform::FpControlState enabled_before = radioform::get_fp_control_state();
        result.ftz_enabled_before = radioform::fp_state_has_ftz(enabled_before);

        radioform_dsp_process_planar(engine, in_l, in_r, out_l, out_r, 16);
        all_zero = true;
        for (int i = 0; i < 16; ++i) {
            if (out_l[i] != 0.0f || out_r[i] != 0.0f) all_zero = false;
        }
        const radioform::FpControlState enabled_after = radioform::get_fp_control_state();
        result.zero_enabled = all_zero;
        result.restored_on = (enabled_after.value == enabled_before.value);

        radioform::disable_denormal_suppression();
    });
    worker.join();

    ASSERT(!result.before_ftz);
    ASSERT(result.zero_during);
    ASSERT(result.restored_off);
    ASSERT(result.ftz_enabled_before);
    ASSERT(result.zero_enabled);
    ASSERT(result.restored_on);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_concurrent_preset_bypass_stress) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_preset_t init_preset;
    radioform_dsp_preset_init_flat(&init_preset);
    init_preset.num_bands = RADIOFORM_MAX_BANDS;
    for (uint32_t i = 0; i < RADIOFORM_MAX_BANDS; ++i) {
        init_preset.bands[i].enabled = true;
        init_preset.bands[i].frequency_hz = 100.0f + static_cast<float>(i) * 1000.0f;
        init_preset.bands[i].gain_db = 0.0f;
        init_preset.bands[i].q_factor = 1.0f;
        init_preset.bands[i].type = RADIOFORM_FILTER_PEAK;
    }
    init_preset.limiter_enabled = true;
    init_preset.limiter_threshold_db = -0.1f;
    ASSERT_EQ(radioform_dsp_apply_preset(engine, &init_preset), RADIOFORM_OK);
    radioform_dsp_set_bypass(engine, false);

    std::atomic<bool> stop{false};
    std::atomic<uint64_t> iterations{0};
    std::atomic<int> errors{0};

    std::thread ui_thread([&]() {
        uint32_t seed = 0xC0FFEEu;
        while (!stop.load(std::memory_order_relaxed)) {
            uint64_t n = iterations.load(std::memory_order_relaxed);
            uint32_t s = seed;

            radioform_preset_t p = make_random_preset(s);
            if (radioform_dsp_apply_preset(engine, &p) != RADIOFORM_OK) {
                errors.fetch_add(1, std::memory_order_relaxed);
            }

            // Interleave realtime update APIs through the same handoff path
            if ((n % 5u) == 0u) {
                radioform_dsp_update_band_gain(
                    engine, 0, -12.0f + static_cast<float>(next_rand(s) % 25u));
                radioform_dsp_update_preamp(
                    engine, -12.0f + static_cast<float>(next_rand(s) % 25u));
                radioform_dsp_update_band_frequency(
                    engine, 0, 20.0f + static_cast<float>(next_rand(s) % 19800u));
                radioform_dsp_update_band_q(
                    engine, 0, 0.1f + static_cast<float>(next_rand(s) % 980u) / 100.0f);
            }
            if ((n % 7u) == 0u) {
                radioform_dsp_set_bypass(engine, (n & 1u) != 0u);
            }
            if ((n % 11u) == 0u) {
                radioform_preset_t got;
                if (radioform_dsp_get_preset(engine, &got) != RADIOFORM_OK ||
                    radioform_dsp_preset_validate(&got) != RADIOFORM_OK) {
                    errors.fetch_add(1, std::memory_order_relaxed);
                }
            }

            seed = s;
            iterations.fetch_add(1, std::memory_order_relaxed);
        }
    });

    const uint32_t block = 128;
    std::vector<float> in_l(block), in_r(block);
    double phase = 0.0;
    const double w = 2.0 * M_PI * 1000.0 / 48000.0;

    uint64_t frames = 0;
    float max_abs = 0.0f;
    bool all_finite = true;

    // >= 2 s worth of frames at 48 kHz, overlapped with UI thread activity
    while (frames < 2ull * 48000ull || iterations.load(std::memory_order_relaxed) < 100) {
        for (uint32_t i = 0; i < block; ++i) {
            const float s = static_cast<float>(0.1 * std::sin(phase));
            in_l[i] = s;
            in_r[i] = s;
            phase += w;
        }

        radioform_dsp_process_planar(
            engine, in_l.data(), in_r.data(), in_l.data(), in_r.data(), block);

        for (uint32_t i = 0; i < block; ++i) {
            if (!std::isfinite(in_l[i]) || !std::isfinite(in_r[i])) {
                all_finite = false;
            }
            max_abs = std::max(max_abs, std::fabs(in_l[i]));
            max_abs = std::max(max_abs, std::fabs(in_r[i]));
        }
        if (!all_finite) break;
        frames += block;
    }

    stop.store(true, std::memory_order_relaxed);
    ui_thread.join();

    ASSERT_EQ(errors.load(), 0);
    ASSERT(frames >= 2ull * 48000ull);
    ASSERT(all_finite);
    // Limiter is enabled in every stress preset, so output stays bounded
    ASSERT(max_abs < 2.0f);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_get_preset_thread_safe) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_preset_t initial;
    radioform_dsp_preset_init_flat(&initial);
    ASSERT_EQ(radioform_dsp_apply_preset(engine, &initial), RADIOFORM_OK);

    std::atomic<bool> done{false};
    std::atomic<int> errors{0};

    std::thread writer([&]() {
        uint32_t seed = 0x12345678u;
        for (int i = 0; i < 2000; ++i) {
            radioform_preset_t p = make_random_preset(seed);
            if (radioform_dsp_apply_preset(engine, &p) != RADIOFORM_OK) {
                errors.fetch_add(1, std::memory_order_relaxed);
            }
        }
        done.store(true, std::memory_order_release);
    });

    int reads = 0;
    while (!done.load(std::memory_order_acquire) || reads < 100) {
        radioform_preset_t got;
        if (radioform_dsp_get_preset(engine, &got) != RADIOFORM_OK) {
            errors.fetch_add(1, std::memory_order_relaxed);
            break;
        }
        if (radioform_dsp_preset_validate(&got) != RADIOFORM_OK) {
            errors.fetch_add(1, std::memory_order_relaxed);
            break;
        }
        ++reads;
    }
    writer.join();

    ASSERT_EQ(errors.load(), 0);
    ASSERT(reads >= 100);

    radioform_dsp_destroy(engine);
    PASS();
}
