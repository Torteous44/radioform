// Streaming polyphase windowed-sinc resampler used for clock-drift
// compensation (ratio within a few thousand ppm of 1.0) and, if ever needed,
// nominal-rate conversion.
//
// Design properties (all covered by packages/driver/tests):
//  * Realtime-safe: all memory is allocated in the constructor; process()
//    never allocates, locks or makes system calls.
//  * Continuous across calls: input history is carried between blocks, so the
//    output is identical no matter how the input is split into blocks.
//  * Transparent at ratio 1.0: the integer-phase kernel is an exact delta, so
//    while no drift correction has been applied the output is bit-identical to
//    the input (delayed by kHalf - 1 frames of buffering). This is why the
//    driver can keep the resampler in the signal path permanently instead of
//    switching paths (which caused clicks).
//  * 32-tap Kaiser-windowed sinc with 256 interpolated phases: flat passband
//    and > 90 dB SNR for audio-band content (vs. the previous linear
//    interpolator, which attenuated 20 kHz by up to ~12 dB at half-sample
//    offsets and aliased).

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>

namespace rf {

class SincResampler {
public:
    static constexpr int kTaps = 32;          // must be even
    static constexpr int kHalf = kTaps / 2;
    static constexpr int kPhases = 256;
    static constexpr uint32_t kMaxChannels = 8;

    // max_input_frames: largest block passed to a single process() call.
    explicit SincResampler(uint32_t max_input_frames, uint32_t channels = 2, double cutoff = 0.5)
        : max_input_(std::max<uint32_t>(1, max_input_frames))
    {
        buffer_.assign(static_cast<size_t>(kTaps + max_input_) * kMaxChannels, 0.0f);
        table_.assign(static_cast<size_t>(kPhases + 1) * kTaps, 0.0f);
        BuildTable(cutoff);
        Reset(channels);
    }

    // Non-RT: rebuilds the kernel. cutoff is normalized to the input rate
    // (0.5 = full band). Use 0.5 * min(1, out_rate / in_rate) when converting
    // to a lower rate.
    void SetCutoff(double cutoff) { BuildTable(cutoff); }

    // RT-safe. Clears history; output restarts transparently.
    void Reset(uint32_t channels) {
        channels_ = std::clamp<uint32_t>(channels, 1, kMaxChannels);
        // kHalf - 1 frames of zero history so the first output aligns with
        // the first input frame.
        count_ = kHalf - 1;
        std::fill(buffer_.begin(), buffer_.end(), 0.0f);
        pos_ = static_cast<uint64_t>(kHalf - 1) << kFracBits;
    }

    uint32_t channels() const { return channels_; }
    uint32_t max_input_frames() const { return max_input_; }

    // Upper bound of output frames for an input block at the given ratio.
    static uint32_t MaxOutputFrames(uint32_t input_frames, double ratio) {
        const double r = std::max(ratio, 0.25);
        return static_cast<uint32_t>(std::ceil(input_frames / r)) + kTaps + 2;
    }

    // RT-safe. Consumes all input_frames (interleaved, channels() channels)
    // and writes up to output_capacity interleaved frames.
    // ratio = input frames consumed per output frame (in_rate / out_rate),
    // clamped to [0.25, 4].
    // Returns the number of output frames produced.
    uint32_t Process(const float* input, uint32_t input_frames,
                     float* output, uint32_t output_capacity, double ratio)
    {
        if (input_frames > max_input_) input_frames = max_input_;  // caller must chunk
        ratio = std::clamp(ratio, 0.25, 4.0);
        // Exact 32.32 fixed-point step: makes the output independent of how
        // the input is split into blocks (a double position would round
        // differently depending on its magnitude).
        const uint64_t step = static_cast<uint64_t>(std::llround(ratio * kFracOne));
        const uint32_t ch = channels_;

        // Bound the history buffer even if a caller under-sized output_capacity
        // on a previous call: drop the oldest frames rather than overflow.
        const uint32_t room = kTaps + max_input_;
        if (count_ + input_frames > room) {
            const uint32_t excess = count_ + input_frames - room;
            std::memmove(buffer_.data(), &buffer_[static_cast<size_t>(excess) * ch],
                         static_cast<size_t>(count_ - excess) * ch * sizeof(float));
            count_ -= excess;
            const uint64_t shift = static_cast<uint64_t>(excess) << kFracBits;
            const uint64_t min_pos = static_cast<uint64_t>(kHalf - 1) << kFracBits;
            pos_ = (pos_ > shift + min_pos) ? pos_ - shift : min_pos;
        }

        // Append input after existing history.
        if (input_frames > 0 && input) {
            std::memcpy(&buffer_[static_cast<size_t>(count_) * ch], input,
                        static_cast<size_t>(input_frames) * ch * sizeof(float));
        }
        count_ += input_frames;

        uint32_t produced = 0;
        while (produced < output_capacity) {
            const int64_t i = static_cast<int64_t>(pos_ >> kFracBits);
            if (i + kHalf >= static_cast<int64_t>(count_)) break;  // need future samples
            const uint64_t frac_fp = pos_ & (kFracOne - 1);
            const double frac = static_cast<double>(frac_fp) / static_cast<double>(kFracOne);
            float* out = output + static_cast<size_t>(produced) * ch;
            const float* base = &buffer_[static_cast<size_t>(i - (kHalf - 1)) * ch];

            if (frac_fp == 0 && full_band_) {
                // Exact delta kernel: bit-transparent passthrough.
                std::memcpy(out, &buffer_[static_cast<size_t>(i) * ch], ch * sizeof(float));
            } else {
                const double pos = frac * kPhases;
                const int p = std::min(static_cast<int>(pos), kPhases - 1);
                const float w = static_cast<float>(pos - p);
                const float* h0 = &table_[static_cast<size_t>(p) * kTaps];
                const float* h1 = h0 + kTaps;
                for (uint32_t c = 0; c < ch; c++) {
                    float acc0 = 0.0f, acc1 = 0.0f;
                    for (int k = 0; k < kTaps; k++) {
                        const float s = base[static_cast<size_t>(k) * ch + c];
                        acc0 += s * h0[k];
                        acc1 += s * h1[k];
                    }
                    out[c] = acc0 + w * (acc1 - acc0);
                }
            }
            produced++;
            pos_ += step;
        }

        // Drop history that is no longer needed (keep kHalf - 1 frames before
        // the next output position).
        const int64_t next_i = static_cast<int64_t>(pos_ >> kFracBits);
        int64_t discard = next_i - (kHalf - 1);
        if (discard > static_cast<int64_t>(count_)) discard = count_;
        if (discard > 0) {
            const size_t keep = count_ - static_cast<uint32_t>(discard);
            std::memmove(buffer_.data(), &buffer_[static_cast<size_t>(discard) * ch],
                         keep * ch * sizeof(float));
            count_ = static_cast<uint32_t>(keep);
            pos_ -= static_cast<uint64_t>(discard) << kFracBits;
        }
        return produced;
    }

private:
    static double BesselI0(double x) {
        double sum = 1.0, term = 1.0;
        for (int k = 1; k < 50; k++) {
            term *= (x / (2.0 * k)) * (x / (2.0 * k));
            sum += term;
            if (term < 1e-12 * sum) break;
        }
        return sum;
    }

    void BuildTable(double cutoff) {
        cutoff = std::clamp(cutoff, 0.05, 0.5);
        full_band_ = (cutoff == 0.5);
        constexpr double kBeta = 9.0;
        const double i0_beta = BesselI0(kBeta);
        const double scale = 2.0 * cutoff;  // unity DC gain for full band
        for (int p = 0; p <= kPhases; p++) {
            const double frac = static_cast<double>(p) / kPhases;
            double sum = 0.0;
            for (int k = 0; k < kTaps; k++) {
                const int offset = k - (kHalf - 1);       // sample index relative to floor(t)
                const double x = frac - offset;            // distance from output time
                double sinc;
                if (std::fabs(x) < 1e-12) {
                    sinc = 1.0;
                } else {
                    const double arg = M_PI * scale * x;
                    sinc = std::sin(arg) / arg;
                }
                const double wx = x / kHalf;               // window support (-1, 1]
                const double win = (std::fabs(wx) >= 1.0) ? 0.0
                    : BesselI0(kBeta * std::sqrt(1.0 - wx * wx)) / i0_beta;
                const double h = scale * sinc * win;
                table_[static_cast<size_t>(p) * kTaps + k] = static_cast<float>(h);
                sum += h;
            }
            // Normalize each phase to exact unity DC gain.
            if (sum != 0.0) {
                for (int k = 0; k < kTaps; k++) {
                    table_[static_cast<size_t>(p) * kTaps + k] =
                        static_cast<float>(table_[static_cast<size_t>(p) * kTaps + k] / sum);
                }
            }
        }
    }

    uint32_t max_input_;
    uint32_t channels_ = 2;
    uint32_t count_ = 0;   // valid frames in buffer_
    static constexpr int kFracBits = 32;
    static constexpr uint64_t kFracOne = 1ull << kFracBits;
    uint64_t pos_ = 0;     // next output position in buffer_ frames, 32.32 fixed point
    bool full_band_ = true;
    std::vector<float> buffer_;
    std::vector<float> table_;
};

}  // namespace rf
