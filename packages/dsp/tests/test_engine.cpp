/**
 * @file test_engine.cpp
 * @brief Tests for full DSP engine
 */

#include "test_utils.h"
#include "radioform_dsp.h"
#include <algorithm>

using namespace dsp_test;

TEST(engine_create_destroy) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_dsp_destroy(engine);

    PASS();
}

TEST(engine_invalid_sample_rate) {
    // Too low
    auto* engine1 = radioform_dsp_create(1000);
    ASSERT(engine1 == nullptr);

    // Too high
    auto* engine2 = radioform_dsp_create(500000);
    ASSERT(engine2 == nullptr);

    PASS();
}

TEST(engine_bypass_is_bit_perfect) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    // Enable bypass
    radioform_dsp_set_bypass(engine, true);
    ASSERT_EQ(radioform_dsp_get_bypass(engine), true);

    // Generate test signal
    auto input_left = generate_sine(1000, 1000.0f, 48000.0f);
    auto input_right = input_left;
    std::vector<float> output_left(input_left.size());
    std::vector<float> output_right(input_right.size());

    // Process in bypass mode (planar)
    radioform_dsp_process_planar(
        engine,
        input_left.data(), input_right.data(),
        output_left.data(), output_right.data(),
        input_left.size()
    );

    // Output should be identical to input (bit-perfect)
    ASSERT(signals_identical(input_left, output_left));
    ASSERT(signals_identical(input_right, output_right));

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_bypass_interleaved_is_bit_perfect) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_dsp_set_bypass(engine, true);

    // Generate interleaved test signal
    std::vector<float> input(2000); // 1000 frames stereo
    for (size_t i = 0; i < 1000; i++) {
        float sample = std::sin(2.0f * M_PI * 1000.0f * i / 48000.0f);
        input[i * 2] = sample;     // Left
        input[i * 2 + 1] = sample; // Right
    }

    std::vector<float> output(input.size());

    // Process
    radioform_dsp_process_interleaved(
        engine,
        input.data(),
        output.data(),
        1000 // num_frames
    );

    // Output should be identical
    ASSERT(signals_identical(input, output));

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_apply_flat_preset) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);

    auto result = radioform_dsp_apply_preset(engine, &preset);
    ASSERT_EQ(result, RADIOFORM_OK);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_process_with_flat_preset) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    // Apply flat preset
    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);
    radioform_dsp_apply_preset(engine, &preset);

    // Disable bypass
    radioform_dsp_set_bypass(engine, false);

    // Generate test signal
    auto input_left = generate_sine(4800, 1000.0f, 48000.0f);
    auto input_right = input_left;
    std::vector<float> output_left(input_left.size());
    std::vector<float> output_right(input_right.size());

    // Process
    radioform_dsp_process_planar(
        engine,
        input_left.data(), input_right.data(),
        output_left.data(), output_right.data(),
        input_left.size()
    );

    // With flat preset, output should be very similar to input
    // (might not be bit-perfect due to smoothing, but should be close)
    float input_rms = measure_rms(input_left);
    float output_rms = measure_rms(output_left);

    ASSERT_NEAR(output_rms, input_rms, 0.1f);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_peak_filter_boosts_signal) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    // Create preset with +6dB peak at 1kHz
    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);

    preset.num_bands = 1;
    preset.bands[0].enabled = true;
    preset.bands[0].frequency_hz = 1000.0f;
    preset.bands[0].gain_db = 6.0f;
    preset.bands[0].q_factor = 2.0f;
    preset.bands[0].type = RADIOFORM_FILTER_PEAK;

    radioform_dsp_apply_preset(engine, &preset);
    radioform_dsp_set_bypass(engine, false);

    // Generate 1kHz test signal
    auto input_left = generate_sine(4800, 1000.0f, 48000.0f);
    auto input_right = input_left;
    std::vector<float> output_left(input_left.size());
    std::vector<float> output_right(input_right.size());

    // Process
    radioform_dsp_process_planar(
        engine,
        input_left.data(), input_right.data(),
        output_left.data(), output_right.data(),
        input_left.size()
    );

    float input_rms = measure_rms(input_left);
    float output_rms = measure_rms(output_left);

    // Output should be louder (boosted)
    ASSERT(output_rms > input_rms * 1.5f); // At least +3.5dB

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_limiter_prevents_clipping) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    // Create preset with significant boost
    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);

    preset.preamp_db = 12.0f; // +12dB preamp (will clip without limiter)
    preset.limiter_enabled = true;
    preset.limiter_threshold_db = -0.1f;

    radioform_dsp_apply_preset(engine, &preset);
    radioform_dsp_set_bypass(engine, false);

    // Generate loud test signal
    auto input_left = generate_sine(4800, 1000.0f, 48000.0f);
    auto input_right = input_left;
    std::vector<float> output_left(input_left.size());
    std::vector<float> output_right(input_right.size());

    // Process
    radioform_dsp_process_planar(
        engine,
        input_left.data(), input_right.data(),
        output_left.data(), output_right.data(),
        input_left.size()
    );

    // Peak should not exceed threshold
    float peak = measure_peak(output_left);
    ASSERT(peak <= 1.0f); // Should not clip

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_update_band_gain_realtime) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    // Create preset with one band
    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);

    preset.num_bands = 1;
    preset.bands[0].enabled = true;
    preset.bands[0].frequency_hz = 1000.0f;
    preset.bands[0].gain_db = 0.0f; // Start at 0dB
    preset.bands[0].q_factor = 1.0f;
    preset.bands[0].type = RADIOFORM_FILTER_PEAK;

    radioform_dsp_apply_preset(engine, &preset);
    radioform_dsp_set_bypass(engine, false);

    // Update gain in realtime
    radioform_dsp_update_band_gain(engine, 0, 6.0f); // Change to +6dB

    // Generate test signal
    auto input_left = generate_sine(4800, 1000.0f, 48000.0f);
    auto input_right = input_left;
    std::vector<float> output_left(input_left.size());
    std::vector<float> output_right(input_right.size());

    // Process
    radioform_dsp_process_planar(
        engine,
        input_left.data(), input_right.data(),
        output_left.data(), output_right.data(),
        input_left.size()
    );

    // Check output is boosted
    float input_rms = measure_rms(input_left);
    float output_rms = measure_rms(output_left);

    ASSERT(output_rms > input_rms * 1.3f);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_statistics_tracking) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_stats_t stats;
    radioform_dsp_get_stats(engine, &stats);

    // Initial stats
    ASSERT_EQ(stats.frames_processed, 0);
    ASSERT_EQ(stats.sample_rate, 48000);
    ASSERT_EQ(stats.bypass_active, false);

    // Process some audio
    auto input_left = generate_sine(1000, 1000.0f, 48000.0f);
    auto input_right = input_left;
    std::vector<float> output_left(input_left.size());
    std::vector<float> output_right(input_right.size());

    radioform_dsp_process_planar(
        engine,
        input_left.data(), input_right.data(),
        output_left.data(), output_right.data(),
        input_left.size()
    );

    // Check stats updated
    radioform_dsp_get_stats(engine, &stats);
    ASSERT_EQ(stats.frames_processed, 1000);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_reset_clears_state) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    // Apply preset with filter
    radioform_preset_t preset;
    radioform_dsp_preset_init_flat(&preset);
    preset.num_bands = 1;
    preset.bands[0].enabled = true;
    preset.bands[0].frequency_hz = 1000.0f;
    preset.bands[0].gain_db = 6.0f;
    preset.bands[0].q_factor = 2.0f;
    preset.bands[0].type = RADIOFORM_FILTER_PEAK;

    radioform_dsp_apply_preset(engine, &preset);
    radioform_dsp_set_bypass(engine, false);

    // Process some audio to build up filter state
    auto signal_left = generate_sine(1000, 1000.0f, 48000.0f);
    auto signal_right = signal_left;
    std::vector<float> output_left(signal_left.size());
    std::vector<float> output_right(signal_right.size());

    radioform_dsp_process_planar(
        engine,
        signal_left.data(), signal_right.data(),
        output_left.data(), output_right.data(),
        signal_left.size()
    );

    // Reset
    radioform_dsp_reset(engine);

    // Stats should be cleared
    radioform_stats_t stats;
    radioform_dsp_get_stats(engine, &stats);
    ASSERT_EQ(stats.frames_processed, 0);

    radioform_dsp_destroy(engine);
    PASS();
}

TEST(engine_bypass_toggle_is_clickfree) {
    auto* engine = radioform_dsp_create(48000);
    ASSERT(engine != nullptr);

    radioform_preset_t boost;
    radioform_dsp_preset_init_flat(&boost);
    boost.num_bands = 1;
    boost.bands[0].enabled = true;
    boost.bands[0].frequency_hz = 1000.0f;
    boost.bands[0].gain_db = 12.0f;
    boost.bands[0].q_factor = 1.0f;
    boost.bands[0].type = RADIOFORM_FILTER_PEAK;
    ASSERT_EQ(radioform_dsp_apply_preset(engine, &boost), RADIOFORM_OK);
    radioform_dsp_set_bypass(engine, false);

    const float amplitude = 0.25f;
    // Settle boost ramp
    {
        auto settle = generate_sine(4800, 1000.0f, 48000.0f);
        for (float& v : settle) v *= amplitude;
        std::vector<float> tmp_l(settle.size()), tmp_r(settle.size());
        radioform_dsp_process_planar(
            engine, settle.data(), settle.data(), tmp_l.data(), tmp_r.data(), settle.size());
    }

    auto input_l = generate_sine(9600, 1000.0f, 48000.0f);
    for (float& v : input_l) v *= amplitude;
    auto input_r = input_l;
    std::vector<float> out_l(input_l.size(), 0.0f);
    std::vector<float> out_r(input_r.size(), 0.0f);

    const uint32_t chunk = 256;
    for (uint32_t off = 0; off < input_l.size(); off += chunk) {
        if (off == 2048) {
            radioform_dsp_set_bypass(engine, true);
        } else if (off == 6144) {
            radioform_dsp_set_bypass(engine, false);
        }
        const uint32_t n = std::min<uint32_t>(chunk, input_l.size() - off);
        radioform_dsp_process_planar(
            engine,
            input_l.data() + off, input_r.data() + off,
            out_l.data() + off, out_r.data() + off,
            n
        );
    }

    float max_delta = 0.0f;
    bool finite = true;
    for (size_t i = 0; i < out_l.size(); ++i) {
        if (!std::isfinite(out_l[i]) || !std::isfinite(out_r[i])) finite = false;
        if (i > 0) {
            max_delta = std::max(max_delta, std::fabs(out_l[i] - out_l[i - 1]));
        }
    }
    ASSERT(finite);
    // Max slope of the boosted 1 kHz sine (~0.996 amplitude) is ~0.13; a jump
    // between wet and dry would be much larger (instant bypass click).
    ASSERT(max_delta < 0.35f);

    // After the 5 ms crossfade down, steady bypass is bit-perfect passthrough.
    // Toggle happens at frame 2048, ramp is 240 frames, next call starts 2304.
    for (size_t i = 2304; i < 6144; ++i) {
        ASSERT(out_l[i] == input_l[i]);
        ASSERT(out_r[i] == input_r[i]);
    }

    // After toggling bypass off, wet path returns (boosted output)
    const size_t tail_start = out_l.size() - 1024;
    auto tail_out = std::vector<float>(out_l.begin() + tail_start, out_l.end());
    auto tail_in = std::vector<float>(input_l.begin() + tail_start, input_l.end());
    ASSERT(measure_rms(tail_out) > measure_rms(tail_in) * 2.0f);

    radioform_dsp_destroy(engine);
    PASS();
}
