/**
 * @file test_limiter.cpp
 * @brief Tests for stereo-linked peak limiter
 */

#include "test_utils.h"
#include "limiter.h"
#include <vector>
#include <cmath>
#include <algorithm>

using namespace radioform;
using namespace dsp_test;

namespace {

double dft_mag_double(const std::vector<float>& y, size_t start, size_t count,
                      double freq, double fs) {
    double re = 0.0;
    double im = 0.0;
    for (size_t n = 0; n < count; ++n) {
        const double a = 2.0 * M_PI * freq * static_cast<double>(n) / fs;
        const double v = static_cast<double>(y[start + n]);
        re += v * std::cos(a);
        im += v * std::sin(a);
    }
    re = 2.0 * re / static_cast<double>(count);
    im = 2.0 * im / static_cast<double>(count);
    return std::sqrt(re * re + im * im);
}

// THD in dB (10 harmonics) over a slice that spans an integer number of cycles
double thd_db(const std::vector<float>& y, size_t start, size_t count,
              double f = 1000.0, double fs = 48000.0) {
    const double f0 = dft_mag_double(y, start, count, f, fs);
    double harm2 = 0.0;
    for (int h = 2; h <= 11; ++h) {
        const double m = dft_mag_double(y, start, count, f * h, fs);
        harm2 += m * m;
    }
    const double harm = std::sqrt(harm2);
    return f0 > 0.0 ? 20.0 * std::log10(harm / f0) : -999.0;
}

// THD+N in dB (residual of least-squares fundamental fit / fundamental)
double thdn_db(const std::vector<float>& y, size_t start, size_t count,
               double f = 1000.0, double fs = 48000.0) {
    double re = 0.0, im = 0.0;
    for (size_t n = 0; n < count; ++n) {
        const double a = 2.0 * M_PI * f * static_cast<double>(n) / fs;
        const double v = static_cast<double>(y[start + n]);
        re += v * std::cos(a);
        im += v * std::sin(a);
    }
    re = 2.0 * re / static_cast<double>(count);
    im = 2.0 * im / static_cast<double>(count);
    const double A = std::sqrt(re * re + im * im);
    double res2 = 0.0;
    for (size_t n = 0; n < count; ++n) {
        const double a = 2.0 * M_PI * f * static_cast<double>(n) / fs;
        const double v = static_cast<double>(y[start + n]) -
                         (re * std::cos(a) + im * std::sin(a));
        res2 += v * v;
    }
    const double res = std::sqrt(res2 / static_cast<double>(count));
    const double fund_rms = A / std::sqrt(2.0);
    return res > 0.0 ? 20.0 * std::log10(res / fund_rms) : -999.0;
}

} // namespace

TEST(limiter_below_threshold_is_transparent) {
    SoftLimiter limiter;
    limiter.setSampleRate(48000.0f);
    limiter.init(-0.1f); // threshold ~0.9886

    // -1 dBFS 1 kHz sine: peak 0.891 < threshold -0.1 dBFS
    const double amp = std::pow(10.0, -1.0 / 20.0);
    const size_t N = 48000;
    std::vector<float> input(N), left(N), right(N);
    for (size_t i = 0; i < N; ++i) {
        input[i] = static_cast<float>(amp * std::sin(2.0 * M_PI * 1000.0 * i / 48000.0));
        left[i] = input[i];
        right[i] = input[i];
    }

    limiter.processBuffer(left.data(), right.data(), static_cast<uint32_t>(N));

    // Unity gain bit-exact when below threshold
    ASSERT(signals_identical(input, left));
    ASSERT(signals_identical(input, right));

    const double thdn = thdn_db(left, 0, N);
    // THD+N better than -90 dB (old waveshaper measured ~ -36.5 dB)
    ASSERT(thdn < -90.0);

    PASS();
}

TEST(limiter_overdriven_sine_bounded_and_low_thd) {
    SoftLimiter limiter;
    limiter.setSampleRate(48000.0f);
    limiter.init(-0.1f);
    const float threshold = limiter.getThreshold();

    // +6 dB over threshold
    const double amp = static_cast<double>(threshold) * std::pow(10.0, 6.0 / 20.0);
    const size_t N = 48000;
    std::vector<float> left(N), right(N);
    for (size_t i = 0; i < N; ++i) {
        const float s = static_cast<float>(amp * std::sin(2.0 * M_PI * 1000.0 * i / 48000.0));
        left[i] = s;
        right[i] = s;
    }

    limiter.processBuffer(left.data(), right.data(), static_cast<uint32_t>(N));

    // Never exceeds threshold (+ tiny safety epsilon)
    for (size_t i = 0; i < N; ++i) {
        ASSERT(std::isfinite(left[i]));
        ASSERT(std::fabs(left[i]) <= threshold * 1.0002f + 1e-6f);
        ASSERT(std::fabs(right[i]) <= threshold * 1.0002f + 1e-6f);
        ASSERT_NEAR(left[i], right[i], 1e-6f);
    }

    // Skip initial transient (4800 frames = 100 ms) and measure 900 cycles
    const double thd = thd_db(left, 4800, 43200);
    // Old memoryless waveshaper measured ~ -13 dB; new should be far better
    ASSERT(thd < -40.0);

    PASS();
}

TEST(limiter_stereo_link_applies_equal_gain) {
    SoftLimiter limiter;
    limiter.setSampleRate(48000.0f);
    limiter.init(-0.1f);
    limiter.setThresholdLinear(0.5f);
    limiter.reset();

    // Right channel determines peak; left must receive identical gain
    float l = 0.4f;
    float r = 0.6f;
    limiter.processSampleStereo(&l, &r);
    ASSERT(l <= 0.5f * 1.0002f + 1e-6f);
    ASSERT(r <= 0.5f * 1.0002f + 1e-6f);
    ASSERT_NEAR(l / 0.4f, r / 0.6f, 1e-6f);
    ASSERT_NEAR(r, 0.5f, 1e-3f);

    // Left channel determines peak; right must receive identical gain
    limiter.reset();
    l = 0.8f;
    r = 0.2f;
    limiter.processSampleStereo(&l, &r);
    ASSERT(l <= 0.5f * 1.0002f + 1e-6f);
    ASSERT(r <= 0.5f * 1.0002f + 1e-6f);
    ASSERT_NEAR(l / 0.8f, r / 0.2f, 1e-6f);
    ASSERT_NEAR(l, 0.5f, 1e-3f);

    PASS();
}
