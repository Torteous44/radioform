/**
 * @file test_biquad.cpp
 * @brief Tests for biquad filter implementation
 */

#include "test_utils.h"
#include "biquad.h"
#include <complex>
#include <algorithm>

using namespace radioform;
using namespace dsp_test;

namespace {
// Magnitude response of biquad coefficients at frequency f (double precision)
double biquadMag(const BiquadCoeffs& c, double f, double fs) {
    const double w = 2.0 * M_PI * f / fs;
    const std::complex<double> z = std::polar(1.0, -w);
    const std::complex<double> num = static_cast<double>(c.b0)
        + static_cast<double>(c.b1) * z + static_cast<double>(c.b2) * z * z;
    const std::complex<double> den = 1.0
        + static_cast<double>(c.a1) * z + static_cast<double>(c.a2) * z * z;
    return std::abs(num / den);
}

// -3 dB-from-peak bandwidth of both peaks for a symmetric peaking filter
double peakBandwidth3dB(const BiquadCoeffs& c, double f0, double fs) {
    const double peak = biquadMag(c, f0, fs);
    const double target = peak / std::sqrt(2.0);
    auto find_cross = [&](double a, double b) -> double {
        double fa = biquadMag(c, a, fs) - target;
        for (int i = 0; i < 100; ++i) {
            double m = 0.5 * (a + b);
            double fm = biquadMag(c, m, fs) - target;
            if (fa * fm <= 0.0) {
                b = m;
            } else {
                a = m;
                fa = fm;
            }
        }
        return 0.5 * (a + b);
    };
    const double low = find_cross(std::max(1.0, f0 / 1000.0), f0);
    const double high = find_cross(f0, fs * 0.5 * 0.999999);
    return high - low;
}

// Analog peaking prototype magnitude for Q and peak gain A^2 (A = 10^(dB/40))
double analogPeakMag(double f, double f0, double Q, double gain_db) {
    const double A = std::pow(10.0, gain_db / 40.0);
    const double w = f / f0;
    const std::complex<double> s(0.0, w);
    const std::complex<double> num = s * s + s * (A / Q) + 1.0;
    const std::complex<double> den = s * s + s * (1.0 / (A * Q)) + 1.0;
    return std::abs(num / den);
}

double analogPeakBandwidth3dB(double f0, double Q, double gain_db) {
    const double peak = analogPeakMag(f0, f0, Q, gain_db);
    const double target = peak / std::sqrt(2.0);
    auto find_cross = [&](double a, double b) -> double {
        double fa = analogPeakMag(a, f0, Q, gain_db) - target;
        for (int i = 0; i < 100; ++i) {
            double m = 0.5 * (a + b);
            double fm = analogPeakMag(m, f0, Q, gain_db) - target;
            if (fa * fm <= 0.0) {
                b = m;
            } else {
                a = m;
                fa = fm;
            }
        }
        return 0.5 * (a + b);
    };
    const double low = find_cross(f0 / 1000.0, f0);
    const double high = find_cross(f0, 1000.0 * f0);
    return high - low;
}

// Legacy coefficients with the non-standard w0/sin(w0) warp factor (for comparison)
BiquadCoeffs legacyWarpedPeakCoeffs(double freq, double fs, double Q, double gain_db) {
    const double w0 = 2.0 * M_PI * freq / fs;
    const double cos_w0 = std::cos(w0);
    const double sin_w0 = std::sin(w0);
    const double warp_factor = (w0 < 0.01) ? 1.0 : w0 / sin_w0;
    const double alpha = sin_w0 / (2.0 * Q * warp_factor);
    const double A = std::pow(10.0, gain_db / 40.0);
    const double a0 = 1.0 + alpha / A;
    BiquadCoeffs c;
    c.b0 = static_cast<float>((1.0 + alpha * A) / a0);
    c.b1 = static_cast<float>((-2.0 * cos_w0) / a0);
    c.b2 = static_cast<float>((1.0 - alpha * A) / a0);
    c.a1 = static_cast<float>((-2.0 * cos_w0) / a0);
    c.a2 = static_cast<float>((1.0 - alpha / A) / a0);
    return c;
}
} // namespace

TEST(biquad_passthrough_when_flat) {
    Biquad bq;
    bq.init();
    bq.setCoeffsFlat();

    // Generate test signal
    auto input = generate_sine(1000, 1000.0f, 48000.0f);
    std::vector<float> output_left(input.size());
    std::vector<float> output_right(input.size());

    // Process
    bq.processBuffer(
        input.data(), input.data(),
        output_left.data(), output_right.data(),
        input.size()
    );

    // Output should equal input (bit-perfect passthrough)
    ASSERT(signals_identical(input, output_left));
    ASSERT(signals_identical(input, output_right));

    PASS();
}

TEST(biquad_impulse_response_peak_filter) {
    Biquad bq;
    bq.init();

    // Create peak filter at 1kHz, +6dB, Q=1.0
    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 6.0f;
    band.q_factor = 1.0f;
    band.type = RADIOFORM_FILTER_PEAK;
    band.enabled = true;

    bq.setCoeffs(band, 48000.0f);

    // Generate impulse
    auto impulse = generate_impulse(256);
    std::vector<float> output_left(impulse.size());
    std::vector<float> output_right(impulse.size());

    // Process
    bq.processBuffer(
        impulse.data(), impulse.data(),
        output_left.data(), output_right.data(),
        impulse.size()
    );

    // Impulse response should not be silent
    ASSERT(!is_silent(output_left));

    // Impulse response should decay to near zero
    ASSERT_NEAR(output_left[output_left.size() - 1], 0.0f, 0.001f);

    PASS();
}

TEST(biquad_low_pass_attenuates_high_freq) {
    Biquad bq;
    bq.init();

    // Create low-pass filter at 1kHz
    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 0.0f;
    band.q_factor = 0.707f; // Butterworth
    band.type = RADIOFORM_FILTER_LOW_PASS;
    band.enabled = true;

    bq.setCoeffs(band, 48000.0f);

    // Test with low frequency (500 Hz - should pass)
    auto low_freq = generate_sine(4800, 500.0f, 48000.0f);
    std::vector<float> low_output_l(low_freq.size());
    std::vector<float> low_output_r(low_freq.size());

    bq.processBuffer(
        low_freq.data(), low_freq.data(),
        low_output_l.data(), low_output_r.data(),
        low_freq.size()
    );

    float low_rms = measure_rms(low_output_l);

    // Reset filter for high frequency test
    bq.reset();
    bq.setCoeffs(band, 48000.0f);

    // Test with high frequency (5000 Hz - should be attenuated)
    auto high_freq = generate_sine(4800, 5000.0f, 48000.0f);
    std::vector<float> high_output_l(high_freq.size());
    std::vector<float> high_output_r(high_freq.size());

    bq.processBuffer(
        high_freq.data(), high_freq.data(),
        high_output_l.data(), high_output_r.data(),
        high_freq.size()
    );

    float high_rms = measure_rms(high_output_l);

    // High frequency should be significantly attenuated
    ASSERT(high_rms < low_rms * 0.5f); // At least -6dB attenuation

    PASS();
}

TEST(biquad_high_pass_attenuates_low_freq) {
    Biquad bq;
    bq.init();

    // Create high-pass filter at 1kHz
    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 0.0f;
    band.q_factor = 0.707f;
    band.type = RADIOFORM_FILTER_HIGH_PASS;
    band.enabled = true;

    bq.setCoeffs(band, 48000.0f);

    // Test with low frequency (500 Hz - should be attenuated)
    auto low_freq = generate_sine(4800, 500.0f, 48000.0f);
    std::vector<float> low_output_l(low_freq.size());
    std::vector<float> low_output_r(low_freq.size());

    bq.processBuffer(
        low_freq.data(), low_freq.data(),
        low_output_l.data(), low_output_r.data(),
        low_freq.size()
    );

    float low_rms = measure_rms(low_output_l);

    // Reset filter
    bq.reset();
    bq.setCoeffs(band, 48000.0f);

    // Test with high frequency (5000 Hz - should pass)
    auto high_freq = generate_sine(4800, 5000.0f, 48000.0f);
    std::vector<float> high_output_l(high_freq.size());
    std::vector<float> high_output_r(high_freq.size());

    bq.processBuffer(
        high_freq.data(), high_freq.data(),
        high_output_l.data(), high_output_r.data(),
        high_freq.size()
    );

    float high_rms = measure_rms(high_output_l);

    // Low frequency should be significantly attenuated
    ASSERT(low_rms < high_rms * 0.5f);

    PASS();
}

TEST(biquad_peak_filter_boosts_at_center_freq) {
    Biquad bq;
    bq.init();

    // Create peak filter at 1kHz, +6dB
    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 6.0f;
    band.q_factor = 2.0f; // Narrow peak
    band.type = RADIOFORM_FILTER_PEAK;
    band.enabled = true;

    bq.setCoeffs(band, 48000.0f);

    // Test at center frequency (1000 Hz)
    auto center_freq = generate_sine(4800, 1000.0f, 48000.0f);
    std::vector<float> center_output_l(center_freq.size());
    std::vector<float> center_output_r(center_freq.size());

    bq.processBuffer(
        center_freq.data(), center_freq.data(),
        center_output_l.data(), center_output_r.data(),
        center_freq.size()
    );

    float center_rms = measure_rms(center_output_l);

    // Reset filter
    bq.reset();
    bq.setCoeffs(band, 48000.0f);

    // Test off center (500 Hz - should have less boost)
    auto off_center = generate_sine(4800, 500.0f, 48000.0f);
    std::vector<float> off_output_l(off_center.size());
    std::vector<float> off_output_r(off_center.size());

    bq.processBuffer(
        off_center.data(), off_center.data(),
        off_output_l.data(), off_output_r.data(),
        off_center.size()
    );

    float off_rms = measure_rms(off_output_l);

    // Center frequency should be boosted more
    ASSERT(center_rms > off_rms * 1.3f); // At least +2.3dB more

    PASS();
}

TEST(biquad_reset_clears_state) {
    Biquad bq;
    bq.init();

    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 6.0f;
    band.q_factor = 1.0f;
    band.type = RADIOFORM_FILTER_PEAK;
    band.enabled = true;

    bq.setCoeffs(band, 48000.0f);

    // Process some audio to build up state
    auto signal = generate_sine(1000, 1000.0f, 48000.0f);
    std::vector<float> output_l(signal.size());
    std::vector<float> output_r(signal.size());

    bq.processBuffer(
        signal.data(), signal.data(),
        output_l.data(), output_r.data(),
        signal.size()
    );

    // Reset
    bq.reset();

    // Process impulse - if reset worked, output should be predictable
    auto impulse = generate_impulse(256);
    std::vector<float> impulse_out_l(impulse.size());
    std::vector<float> impulse_out_r(impulse.size());

    bq.processBuffer(
        impulse.data(), impulse.data(),
        impulse_out_l.data(), impulse_out_r.data(),
        impulse.size()
    );

    // After reset, impulse response should be clean
    ASSERT(!is_silent(impulse_out_l));

    PASS();
}

TEST(biquad_stereo_smoothing_identical_channels) {
    Biquad bq;
    bq.init();

    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 12.0f;
    band.q_factor = 1.0f;
    band.type = RADIOFORM_FILTER_PEAK;
    band.enabled = true;

    bq.setCoeffsSmooth(band, 48000.0f, 256);
    ASSERT_EQ(bq.transitionRemaining(), 256);

    // Identical L/R input through an active coefficient transition must
    // produce bit-identical L/R output (same coefficients per frame).
    auto input = generate_sine(512, 1000.0f, 48000.0f);
    std::vector<float> out_l(input.size());
    std::vector<float> out_r(input.size());
    bq.processBuffer(
        input.data(), input.data(),
        out_l.data(), out_r.data(),
        input.size()
    );
    ASSERT(signals_identical(out_l, out_r));
    ASSERT_EQ(bq.transitionRemaining(), 0);

    PASS();
}

TEST(biquad_smoothing_transition_length) {
    Biquad bq;
    bq.init();

    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 6.0f;
    band.q_factor = 1.0f;
    band.type = RADIOFORM_FILTER_PEAK;
    band.enabled = true;

    const int transition = 256;
    bq.setCoeffsSmooth(band, 48000.0f, transition);
    ASSERT_EQ(bq.transitionRemaining(), transition);

    // Transition advances once per stereo frame (processBuffer path)
    std::vector<float> in(300, 0.0f);
    in[0] = 1.0f;
    std::vector<float> out_l(in.size()), out_r(in.size());

    bq.processBuffer(in.data(), in.data(), out_l.data(), out_r.data(), 200);
    ASSERT_EQ(bq.transitionRemaining(), transition - 200);

    bq.processBuffer(in.data() + 200, in.data() + 200,
                     out_l.data() + 200, out_r.data() + 200, 55);
    ASSERT_EQ(bq.transitionRemaining(), 1);

    bq.processBuffer(in.data() + 255, in.data() + 255,
                     out_l.data() + 255, out_r.data() + 255, 1);
    ASSERT_EQ(bq.transitionRemaining(), 0);

    BiquadCoeffs target = Biquad::calculateCoeffs(band, 48000.0f);
    BiquadCoeffs end = bq.getCoeffs();
    ASSERT_NEAR(end.b0, target.b0, 1e-6);
    ASSERT_NEAR(end.b1, target.b1, 1e-6);
    ASSERT_NEAR(end.b2, target.b2, 1e-6);
    ASSERT_NEAR(end.a1, target.a1, 1e-6);
    ASSERT_NEAR(end.a2, target.a2, 1e-6);

    // processSample path must also advance once per stereo frame, not per channel
    Biquad bq2;
    bq2.init();
    bq2.setCoeffsSmooth(band, 48000.0f, 64);
    ASSERT_EQ(bq2.transitionRemaining(), 64);
    for (int i = 0; i < 63; ++i) {
        float l = 0.1f, r = 0.0f;
        bq2.processSample(0.1f, 0.1f, &l, &r);
        ASSERT(l == r);
    }
    ASSERT_EQ(bq2.transitionRemaining(), 1);
    {
        float l = 0.0f, r = 0.0f;
        bq2.processSample(0.1f, 0.1f, &l, &r);
        ASSERT(l == r);
    }
    ASSERT_EQ(bq2.transitionRemaining(), 0);

    PASS();
}

TEST(biquad_peak_bandwidth_matches_analog_prototype) {
    // Peak filter, Q=1, +12 dB at 48 kHz.  Standard RBJ (no warp factor) must
    // be at least as close to the analog prototype bandwidth as the old
    // non-standard warp factor at 1 kHz, 8 kHz and 16 kHz.
    const double fs = 48000.0;
    const double freqs[] = {1000.0, 8000.0, 16000.0};
    for (double f0 : freqs) {
        radioform_band_t band;
        band.frequency_hz = static_cast<float>(f0);
        band.gain_db = 12.0f;
        band.q_factor = 1.0f;
        band.type = RADIOFORM_FILTER_PEAK;
        band.enabled = true;

        const BiquadCoeffs current = Biquad::calculateCoeffs(band, static_cast<float>(fs));
        const double bw_current = peakBandwidth3dB(current, f0, fs);
        const double bw_legacy = peakBandwidth3dB(
            legacyWarpedPeakCoeffs(f0, fs, 1.0, 12.0), f0, fs);
        const double bw_analog = analogPeakBandwidth3dB(f0, 1.0, 12.0);

        ASSERT(bw_current > 0.0);
        ASSERT(bw_legacy > 0.0);
        ASSERT(std::abs(bw_current - bw_analog) < std::abs(bw_legacy - bw_analog));
    }

    // 1 kHz standard RBJ -3 dB bandwidth should be ~534 Hz (analog ~536 Hz)
    radioform_band_t band;
    band.frequency_hz = 1000.0f;
    band.gain_db = 12.0f;
    band.q_factor = 1.0f;
    band.type = RADIOFORM_FILTER_PEAK;
    band.enabled = true;
    Biquad bq;
    bq.init();
    bq.setCoeffs(band, 48000.0f);
    const double bw1k = peakBandwidth3dB(bq.getCoeffs(), 1000.0, 48000.0);
    ASSERT_NEAR(bw1k, 534.4, 5.0);

    PASS();
}
