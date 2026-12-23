// Tests for SincResampler.
#include "test_framework.h"

#include "SincResampler.h"

#include <cmath>
#include <random>
#include <vector>

using rf::SincResampler;

namespace {

constexpr double kFs = 48000.0;

std::vector<float> Sine(double freq, size_t frames, uint32_t channels, double amp = 0.5) {
    std::vector<float> v(frames * channels);
    for (size_t i = 0; i < frames; i++) {
        const float s = static_cast<float>(amp * std::sin(2.0 * M_PI * freq * static_cast<double>(i) / kFs));
        for (uint32_t c = 0; c < channels; c++) v[i * channels + c] = s;
    }
    return v;
}

// Runs the resampler over `in` in blocks of `block`, returns interleaved out.
std::vector<float> Run(SincResampler& rs, const std::vector<float>& in, uint32_t channels,
                       uint32_t block, double ratio) {
    std::vector<float> out;
    std::vector<float> tmp(SincResampler::MaxOutputFrames(block, ratio) * channels);
    const size_t frames = in.size() / channels;
    for (size_t pos = 0; pos < frames; pos += block) {
        const uint32_t n = static_cast<uint32_t>(std::min<size_t>(block, frames - pos));
        const uint32_t got = rs.Process(&in[pos * channels], n, tmp.data(),
                                        static_cast<uint32_t>(tmp.size() / channels), ratio);
        out.insert(out.end(), tmp.begin(), tmp.begin() + static_cast<long>(got) * channels);
    }
    return out;
}

// SNR (dB) of a resampled sine against the analytic ideal. Output frame j
// corresponds to input time j * ratio (first output aligns with input 0).
double SineSnrDb(const std::vector<float>& out, uint32_t channels, double freq, double ratio, double amp) {
    double sig = 0.0, err = 0.0;
    const size_t frames = out.size() / channels;
    for (size_t j = 2000; j + 64 < frames; j++) {  // skip startup transient
        const double t = static_cast<double>(j) * ratio;
        const double ideal = amp * std::sin(2.0 * M_PI * freq * t / kFs);
        const double e = out[j * channels] - ideal;
        sig += ideal * ideal;
        err += e * e;
    }
    return 10.0 * std::log10(sig / std::max(err, 1e-30));
}

// The previous driver's linear interpolator, as a quality baseline.
std::vector<float> LinearBaseline(const std::vector<float>& in, double ratio) {
    std::vector<float> out;
    double pos = 0.0;
    while (pos + 1 < static_cast<double>(in.size())) {
        const size_t i = static_cast<size_t>(pos);
        const double f = pos - static_cast<double>(i);
        out.push_back(static_cast<float>(in[i] + f * (in[i + 1] - in[i])));
        pos += ratio;
    }
    return out;
}

}  // namespace

RF_TEST(resampler_ratio_one_is_bit_transparent) {
    std::mt19937 rng(7);
    std::uniform_real_distribution<float> dist(-1.0f, 1.0f);
    std::vector<float> in(2 * 20000);
    for (auto& s : in) s = dist(rng);
    SincResampler rs(1024, 2);
    const auto out = Run(rs, in, 2, 333, 1.0);
    RF_CHECK(out.size() >= in.size() - 2 * SincResampler::kHalf);
    for (size_t i = 0; i < out.size(); i++) {
        RF_CHECK_MSG(out[i] == in[i], "sample %zu differs", i);
    }
}

RF_TEST(resampler_output_independent_of_block_split) {
    const auto in = Sine(997.0, 30000, 2);
    const double ratio = 1.0 + 1234e-6;
    SincResampler a(1024, 2), b(1024, 2);
    const auto out_a = Run(a, in, 2, 1024, ratio);
    std::vector<float> out_b;
    {
        std::mt19937 rng(3);
        std::vector<float> tmp(SincResampler::MaxOutputFrames(1024, ratio) * 2);
        size_t pos = 0;
        const size_t frames = in.size() / 2;
        while (pos < frames) {
            const uint32_t n = static_cast<uint32_t>(std::min<size_t>(1 + rng() % 1024, frames - pos));
            const uint32_t got = b.Process(&in[pos * 2], n, tmp.data(), static_cast<uint32_t>(tmp.size() / 2), ratio);
            out_b.insert(out_b.end(), tmp.begin(), tmp.begin() + static_cast<long>(got) * 2);
            pos += n;
        }
    }
    RF_CHECK(out_a.size() == out_b.size());
    for (size_t i = 0; i < out_a.size(); i++) RF_CHECK(out_a[i] == out_b[i]);
}

RF_TEST(resampler_frame_count_tracks_ratio) {
    const auto in = Sine(440.0, 480000, 1);  // 10 s mono
    for (double ratio : {1.0015, 0.9985, 48000.0 / 44100.0, 44100.0 / 48000.0}) {
        SincResampler rs(1024, 1, 0.5 * std::min(1.0, 1.0 / ratio));
        const auto out = Run(rs, in, 1, 512, ratio);
        const double expected = 480000.0 / ratio;
        RF_CHECK_NEAR(static_cast<double>(out.size()), expected, SincResampler::kTaps + 2);
    }
}

RF_TEST(resampler_quality_beats_linear_interpolation) {
    const double ratios[] = {1.0 + 1500e-6, 1.0 - 1500e-6, 1.0 + 37e-6};
    const double freqs[] = {1000.0, 10000.0, 16000.0, 18000.0};
    for (double ratio : ratios) {
        for (double f : freqs) {
            const double amp = 0.5;
            const auto in = Sine(f, 60000, 1, amp);
            SincResampler rs(1024, 1);
            const double snr = SineSnrDb(Run(rs, in, 1, 512, ratio), 1, f, ratio, amp);
            const double lin = SineSnrDb(LinearBaseline(in, ratio), 1, f, ratio, amp);
            RF_NOTE("ratio %.6f f=%5.0f Hz: sinc SNR %6.1f dB, old linear %6.1f dB", ratio, f, snr, lin);
            RF_CHECK_MSG(snr > (f <= 16000.0 ? 90.0 : 80.0), "sinc SNR %.1f dB at %.0f Hz", snr, f);
            RF_CHECK(snr > lin + 20.0);
        }
    }
}

RF_TEST(resampler_passband_is_flat) {
    // Amplitude of a resampled sine at the worst-case phase sweep stays within 0.05 dB.
    for (double f : {100.0, 5000.0, 15000.0, 19000.0}) {
        const auto in = Sine(f, 48000, 1, 0.5);
        SincResampler rs(1024, 1);
        const auto out = Run(rs, in, 1, 256, 1.0 + 900e-6);
        double peak = 0.0;
        for (size_t i = 4000; i < out.size(); i++) peak = std::max(peak, std::fabs(static_cast<double>(out[i])));
        const double db = 20.0 * std::log10(peak / 0.5);
        RF_NOTE("f=%5.0f Hz gain %+.4f dB", f, db);
        RF_CHECK_MSG(std::fabs(db) < 0.05, "gain %.4f dB at %.0f Hz", db, f);
    }
}

RF_TEST(resampler_does_not_overflow_with_small_output_capacity) {
    SincResampler rs(256, 2);
    std::vector<float> in(2 * 256, 0.1f), out(2 * 4);
    for (int i = 0; i < 1000; i++) {
        rs.Process(in.data(), 256, out.data(), 4, 1.0);  // deliberately undersized
    }
    std::vector<float> big(2 * SincResampler::MaxOutputFrames(256, 1.0));
    const uint32_t got = rs.Process(in.data(), 256, big.data(), static_cast<uint32_t>(big.size() / 2), 1.0);
    RF_CHECK(got > 0);
}
