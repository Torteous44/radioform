/**
 * @file limiter.h
 * @brief Stereo-linked peak limiter (with safety soft-clip) to prevent clipping
 */

#ifndef RADIOFORM_LIMITER_H
#define RADIOFORM_LIMITER_H

#include <cstdint>
#include <cmath>
#include <algorithm>

namespace radioform {

/**
 * @brief Stereo-linked peak limiter
 *
 * Feed-forward peak limiter with:
 * - gain computed from max(|L|, |R|) so both channels share identical gain
 * - instantaneous attack (gain follows the required threshold/peak value)
 * - smooth exponential release (~100 ms time constant)
 * - unity gain bit-exact when the signal stays below threshold
 * - a final safety soft-clip that only acts above threshold (approaches
 *   threshold + threshold*1e-4 asymptotically), so output never exceeds
 *   threshold + a tiny epsilon even through rounding or transients.
 *
 * No lookahead is used, so latency is zero.  No allocations, RT-safe.
 */
class SoftLimiter {
public:
    /**
     * @brief Initialize limiter
     *
     * @param threshold_db Threshold in dB below 0dBFS (e.g., -0.1)
     */
    void init(float threshold_db = -0.1f) {
        setThreshold(threshold_db);
        reset();
    }

    /**
     * @brief Set sample rate used for release time constant
     */
    void setSampleRate(float sample_rate) {
        if (sample_rate <= 0.0f) return;
        sample_rate_ = sample_rate;
        // Release time constant: 100 ms
        const float tau_samples = 0.100f * sample_rate_;
        release_coeff_ = std::exp(-1.0f / tau_samples);
    }

    /**
     * @brief Set limiter threshold (dBFS)
     *
     * @param threshold_db Threshold in dB (typically -6.0 to 0.0)
     */
    void setThreshold(float threshold_db) {
        float linear = std::pow(10.0f, threshold_db / 20.0f);
        setThresholdLinear(linear);
    }

    /**
     * @brief Set limiter threshold directly as a linear peak value
     *
     * Used by the realtime path to avoid a pow() call (threshold is
     * precomputed off the audio thread).
     */
    void setThresholdLinear(float threshold_linear) {
        if (!std::isfinite(threshold_linear) || threshold_linear <= 0.0f) {
            threshold_linear = 0.99f;
        }
        threshold_ = threshold_linear;
    }

    /**
     * @brief Reset limiter gain state to unity
     */
    void reset() {
        gain_ = 1.0f;
    }

    /**
     * @brief Process one sample (mono, in-place)
     */
    inline float processSample(float input) {
        float left = input;
        float right = 0.0f;
        processFrame(left, right);
        return left;
    }

    /**
     * @brief Process stereo frame (in-place, stereo-linked)
     */
    inline void processSampleStereo(float* left, float* right) {
        processFrame(*left, *right);
    }

    /**
     * @brief Process buffer (planar stereo)
     */
    void processBuffer(
        float* left, float* right,
        uint32_t num_frames
    ) {
        for (uint32_t i = 0; i < num_frames; ++i) {
            processFrame(left[i], right[i]);
        }
    }

    /**
     * @brief Current limiter gain (1.0 = no gain reduction)
     */
    float getGain() const { return gain_; }

    /**
     * @brief Linear threshold (peak)
     */
    float getThreshold() const { return threshold_; }

private:
    inline void processFrame(float& left, float& right) {
        // Protect against NaN/Inf (silence rather than propagate)
        if (!std::isfinite(left)) left = 0.0f;
        if (!std::isfinite(right)) right = 0.0f;

        const float peak = std::max(std::fabs(left), std::fabs(right));

        // Smooth exponential release toward unity when the signal is below
        // (or no longer requires) the current gain reduction.
        if (gain_ < 1.0f) {
            gain_ = 1.0f - (1.0f - gain_) * release_coeff_;
            if (1.0f - gain_ < 1e-7f) {
                gain_ = 1.0f;
            }
        }

        // Instantaneous attack: if the current sample requires less gain than
        // the current (released) gain, drop to the required gain immediately.
        if (peak > threshold_) {
            const float required = threshold_ / peak;
            if (required < gain_) {
                gain_ = required;
            }
        }

        if (gain_ < 1.0f) {
            left *= gain_;
            right *= gain_;
        }

        // Final safety soft-clip: affects only samples above threshold and
        // asymptotically caps them at threshold + tiny epsilon.  When the
        // limiter gain brings the sample to/below threshold this is a no-op.
        left = safetySoftClip(left);
        right = safetySoftClip(right);
    }

    inline float safetySoftClip(float x) const {
        const float ax = std::fabs(x);
        if (ax <= threshold_) {
            return x;
        }
        const float eps = threshold_ * 1e-4f;
        const float excess = ax - threshold_;
        const float clipped = threshold_ + eps * (excess / (excess + eps));
        return x < 0.0f ? -clipped : clipped;
    }

    float threshold_ = 0.988553f;       // ~-0.1 dB
    float sample_rate_ = 48000.0f;
    float release_coeff_ = 0.999791667f; // exp(-1 / (0.1 * 48000))
    float gain_ = 1.0f;
};

/**
 * @brief Hard clipper
 *
 * Just clamps values to [-threshold, +threshold].
 * Can cause harsh distortion but is very fast.
 */
class HardClipper {
public:
    void init(float threshold = 1.0f) {
        threshold_ = threshold;
    }

    inline float processSample(float input) {
        return std::clamp(input, -threshold_, threshold_);
    }

    void processBuffer(float* left, float* right, uint32_t num_frames) {
        for (uint32_t i = 0; i < num_frames; ++i) {
            left[i] = processSample(left[i]);
            right[i] = processSample(right[i]);
        }
    }

private:
    float threshold_ = 1.0f;
};

} // namespace radioform

#endif // RADIOFORM_LIMITER_H
