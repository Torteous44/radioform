/**
 * @file biquad.h
 * @brief Self-contained biquad filter using RBJ cookbook formulas
 */

#ifndef RADIOFORM_BIQUAD_H
#define RADIOFORM_BIQUAD_H

#include "radioform_types.h"
#include <cmath>
#include <cstring>

namespace radioform {

static constexpr float PI = 3.14159265358979323846f;

/**
 * @brief Biquad filter coefficients
 */
struct BiquadCoeffs {
    float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f;  // Numerator coefficients
    float a1 = 0.0f, a2 = 0.0f;             // Denominator coefficients (a0 normalized to 1.0)
};

/**
 * @brief Biquad filter state (per channel)
 */
struct BiquadState {
    float z1 = 0.0f;  // Delay line state 1
    float z2 = 0.0f;  // Delay line state 2
};

/**
 * @brief Single biquad filter section
 */
class Biquad {
public:
    /**
     * @brief Initialize filter
     */
    void init() {
        reset();
        setCoeffsFlat();
    }

    /**
     * @brief Reset filter state (clear delay line)
     *
     * If a coefficient transition is in progress it is completed to the
     * current target so the filter does not get stuck at intermediate
     * coefficients.
     */
    void reset() {
        if (transition_remaining_ > 0) {
            coeffs_ = target_coeffs_;
            transition_remaining_ = 0;
        }
        state_left_ = {};
        state_right_ = {};
    }

    /**
     * @brief Set coefficients to flat response (passthrough, instant)
     */
    void setCoeffsFlat() {
        coeffs_ = flatCoeffs();
        target_coeffs_ = coeffs_;
        coeffs_delta_ = {};
        transition_remaining_ = 0;
    }

    /**
     * @brief Set coefficients from band configuration (instant, no smoothing)
     */
    void setCoeffs(const radioform_band_t& band, float sample_rate) {
        BiquadCoeffs c = calculateCoeffs(band, sample_rate);
        if (isFinite(c)) {
            coeffs_ = c;
            target_coeffs_ = c;
        } else {
            coeffs_ = flatCoeffs();
            target_coeffs_ = coeffs_;
        }
        coeffs_delta_ = {};
        transition_remaining_ = 0;
    }

    /**
     * @brief Set coefficients with linear interpolation to prevent zipper noise
     *
     * Linearly interpolates from current coefficients to target over
     * transition_samples. Zero overhead once transition completes.
     *
     * @param band Band configuration
     * @param sample_rate Sample rate in Hz
     * @param transition_samples Number of frames to interpolate over (~10ms)
     */
    void setCoeffsSmooth(const radioform_band_t& band, float sample_rate, int transition_samples) {
        BiquadCoeffs c = calculateCoeffs(band, sample_rate);
        if (!isFinite(c)) {
            setCoeffsFlatSmooth(transition_samples);
            return;
        }
        setCoeffsTarget(c, transition_samples);
    }

    /**
     * @brief Smoothly transition to precomputed coefficients
     *
     * Coefficients are interpolated once per stereo frame (both channels use
     * identical coefficients throughout the transition).
     */
    void setCoeffsTarget(const BiquadCoeffs& c, int transition_samples) {
        if (!isFinite(c)) {
            setCoeffsFlatSmooth(transition_samples);
            return;
        }
        target_coeffs_ = c;
        if (transition_samples <= 0) {
            coeffs_ = target_coeffs_;
            transition_remaining_ = 0;
            return;
        }
        const float inv_n = 1.0f / static_cast<float>(transition_samples);
        coeffs_delta_.b0 = (target_coeffs_.b0 - coeffs_.b0) * inv_n;
        coeffs_delta_.b1 = (target_coeffs_.b1 - coeffs_.b1) * inv_n;
        coeffs_delta_.b2 = (target_coeffs_.b2 - coeffs_.b2) * inv_n;
        coeffs_delta_.a1 = (target_coeffs_.a1 - coeffs_.a1) * inv_n;
        coeffs_delta_.a2 = (target_coeffs_.a2 - coeffs_.a2) * inv_n;
        if (coeffs_delta_.b0 == 0.0f && coeffs_delta_.b1 == 0.0f &&
            coeffs_delta_.b2 == 0.0f && coeffs_delta_.a1 == 0.0f &&
            coeffs_delta_.a2 == 0.0f) {
            coeffs_ = target_coeffs_;
            transition_remaining_ = 0;
            return;
        }
        transition_remaining_ = transition_samples;
    }

    /**
     * @brief Smoothly transition to flat (passthrough) coefficients
     *
     * Used when a band is disabled so it ramps out instead of hard-switching.
     */
    void setCoeffsFlatSmooth(int transition_samples) {
        setCoeffsTarget(flatCoeffs(), transition_samples);
    }

    /**
     * @brief Process one stereo frame (advances coefficient transition once)
     */
    inline void processSample(float in_l, float in_r, float* out_l, float* out_r) {
        if (transition_remaining_ > 0) {
            advanceTransition();
        }
        float yl, yr;
        processFrameNoAdvance(in_l, in_r, yl, yr);
        *out_l = yl;
        *out_r = yr;
    }

    /**
     * @brief Process buffer (planar stereo)
     *
     * Coefficient transitions advance once per stereo frame so both channels
     * always use identical coefficients.  Once the transition is done the
     * inner loop uses coefficients/state in registers with no per-sample
     * branch on transition state.
     */
    void processBuffer(
        const float* in_l, const float* in_r,
        float* out_l, float* out_r,
        uint32_t num_frames
    ) {
        uint32_t i = 0;

        // Transition region: interpolate once per stereo frame.
        while (i < num_frames && transition_remaining_ > 0) {
            advanceTransition();
            const float xl = in_l[i];
            const float xr = in_r[i];
            float yl, yr;
            processFrameNoAdvance(xl, xr, yl, yr);
            out_l[i] = yl;
            out_r[i] = yr;
            ++i;
        }

        if (i >= num_frames) {
            return;
        }

        // Steady-state region: tight loop with coefficients and state in locals.
        const float b0 = coeffs_.b0;
        const float b1 = coeffs_.b1;
        const float b2 = coeffs_.b2;
        const float a1 = coeffs_.a1;
        const float a2 = coeffs_.a2;
        BiquadState sl = state_left_;
        BiquadState sr = state_right_;
        float z1l = sl.z1, z2l = sl.z2;
        float z1r = sr.z1, z2r = sr.z2;

        for (; i < num_frames; ++i) {
            const float xl = in_l[i];
            const float xr = in_r[i];

            float yl = b0 * xl + z1l;
            z1l = b1 * xl - a1 * yl + z2l;
            z2l = b2 * xl - a2 * yl;
            if (!std::isfinite(yl)) {
                z1l = 0.0f;
                z2l = 0.0f;
                yl = xl;
            }

            float yr = b0 * xr + z1r;
            z1r = b1 * xr - a1 * yr + z2r;
            z2r = b2 * xr - a2 * yr;
            if (!std::isfinite(yr)) {
                z1r = 0.0f;
                z2r = 0.0f;
                yr = xr;
            }

            out_l[i] = yl;
            out_r[i] = yr;
        }

        sl.z1 = z1l;
        sl.z2 = z2l;
        sr.z1 = z1r;
        sr.z2 = z2r;
        state_left_ = sl;
        state_right_ = sr;
    }

    /**
     * @brief Check if all coefficients are finite (not NaN or Inf)
     */
    static bool isFinite(const BiquadCoeffs& c) {
        return std::isfinite(c.b0) && std::isfinite(c.b1) && std::isfinite(c.b2)
            && std::isfinite(c.a1) && std::isfinite(c.a2);
    }

    /**
     * @brief Current coefficients (for tests/diagnostics)
     */
    const BiquadCoeffs& getCoeffs() const { return coeffs_; }

    /**
     * @brief Frames remaining in the current coefficient transition
     */
    int transitionRemaining() const { return transition_remaining_; }

    /**
     * @brief Flat (passthrough) coefficients
     */
    static BiquadCoeffs flatCoeffs() {
        BiquadCoeffs c;
        c.b0 = 1.0f;
        c.b1 = 0.0f;
        c.b2 = 0.0f;
        c.a1 = 0.0f;
        c.a2 = 0.0f;
        return c;
    }

    /**
     * @brief Calculate biquad coefficients from band parameters
     *
     * Based on Robert Bristow-Johnson cookbook formulas.
     *
     * Note on peak/bandwidth prewarping: earlier versions divided alpha by a
     * w0/sin(w0) "warp factor".  Measurements of the -3 dB-from-peak bandwidth
     * at 48 kHz, Q=1, +12 dB against the analog prototype (which for Q=1,
     * +12 dB is ~536 Hz at 1 kHz, ~4.29 kHz at 8 kHz and ~8.58 kHz at 16 kHz)
     * show standard RBJ alpha = sin(w0)/(2Q) is closer at every frequency:
     *   1 kHz : standard 534 Hz vs warp 533 Hz (analog 536 Hz)
     *   8 kHz : standard 3485 Hz vs warp 2898 Hz (analog 4289 Hz)
     *   16 kHz: standard 3485 Hz vs warp 1462 Hz (analog 8579 Hz)
     * The non-standard warp factor is therefore removed.
     * https://www.w3.org/TR/audio-eq-cookbook/
     */
    static BiquadCoeffs calculateCoeffs(const radioform_band_t& band, float sample_rate) {
        BiquadCoeffs c;

        const float freq = band.frequency_hz;
        const float gain_db = band.gain_db;
        const float Q = band.q_factor;

        const float w0 = 2.0f * PI * freq / sample_rate;
        const float cos_w0 = std::cos(w0);
        const float sin_w0 = std::sin(w0);

        // Standard RBJ alpha (see note above on bandwidth measurements).
        const float alpha = sin_w0 / (2.0f * Q);

        const float A = std::pow(10.0f, gain_db / 40.0f); // Sqrt of gain

        switch (band.type) {
            case RADIOFORM_FILTER_PEAK: {
                // Parametric peaking EQ
                const float a0 = 1.0f + alpha / A;
                c.b0 = (1.0f + alpha * A) / a0;
                c.b1 = (-2.0f * cos_w0) / a0;
                c.b2 = (1.0f - alpha * A) / a0;
                c.a1 = (-2.0f * cos_w0) / a0;
                c.a2 = (1.0f - alpha / A) / a0;
                break;
            }

            case RADIOFORM_FILTER_LOW_SHELF: {
                // Low shelf.
                const float beta = std::sqrt(A) / Q;
                const float a0 = (A + 1.0f) + (A - 1.0f) * cos_w0 + beta * sin_w0;

                c.b0 = (A * ((A + 1.0f) - (A - 1.0f) * cos_w0 + beta * sin_w0)) / a0;
                c.b1 = (2.0f * A * ((A - 1.0f) - (A + 1.0f) * cos_w0)) / a0;
                c.b2 = (A * ((A + 1.0f) - (A - 1.0f) * cos_w0 - beta * sin_w0)) / a0;
                c.a1 = (-2.0f * ((A - 1.0f) + (A + 1.0f) * cos_w0)) / a0;
                c.a2 = ((A + 1.0f) + (A - 1.0f) * cos_w0 - beta * sin_w0) / a0;
                break;
            }

            case RADIOFORM_FILTER_HIGH_SHELF: {
                // High shelf.
                const float beta = std::sqrt(A) / Q;
                const float a0 = (A + 1.0f) - (A - 1.0f) * cos_w0 + beta * sin_w0;

                c.b0 = (A * ((A + 1.0f) + (A - 1.0f) * cos_w0 + beta * sin_w0)) / a0;
                c.b1 = (-2.0f * A * ((A - 1.0f) + (A + 1.0f) * cos_w0)) / a0;
                c.b2 = (A * ((A + 1.0f) + (A - 1.0f) * cos_w0 - beta * sin_w0)) / a0;
                c.a1 = (2.0f * ((A - 1.0f) - (A + 1.0f) * cos_w0)) / a0;
                c.a2 = ((A + 1.0f) - (A - 1.0f) * cos_w0 - beta * sin_w0) / a0;
                break;
            }

            case RADIOFORM_FILTER_LOW_PASS: {
                // Low-pass filter
                const float a0 = 1.0f + alpha;
                c.b0 = ((1.0f - cos_w0) / 2.0f) / a0;
                c.b1 = (1.0f - cos_w0) / a0;
                c.b2 = ((1.0f - cos_w0) / 2.0f) / a0;
                c.a1 = (-2.0f * cos_w0) / a0;
                c.a2 = (1.0f - alpha) / a0;
                break;
            }

            case RADIOFORM_FILTER_HIGH_PASS: {
                // High-pass filter
                const float a0 = 1.0f + alpha;
                c.b0 = ((1.0f + cos_w0) / 2.0f) / a0;
                c.b1 = (-(1.0f + cos_w0)) / a0;
                c.b2 = ((1.0f + cos_w0) / 2.0f) / a0;
                c.a1 = (-2.0f * cos_w0) / a0;
                c.a2 = (1.0f - alpha) / a0;
                break;
            }

            case RADIOFORM_FILTER_NOTCH: {
                // Notch filter
                const float a0 = 1.0f + alpha;
                c.b0 = 1.0f / a0;
                c.b1 = (-2.0f * cos_w0) / a0;
                c.b2 = 1.0f / a0;
                c.a1 = (-2.0f * cos_w0) / a0;
                c.a2 = (1.0f - alpha) / a0;
                break;
            }

            case RADIOFORM_FILTER_BAND_PASS: {
                // Band-pass filter
                const float a0 = 1.0f + alpha;
                c.b0 = alpha / a0;
                c.b1 = 0.0f;
                c.b2 = -alpha / a0;
                c.a1 = (-2.0f * cos_w0) / a0;
                c.a2 = (1.0f - alpha) / a0;
                break;
            }

            default:
                // Fallback to flat response
                c = flatCoeffs();
                break;
        }

        return c;
    }

private:
    /**
     * @brief Advance coefficient interpolation by one stereo frame
     */
    inline void advanceTransition() {
        coeffs_.b0 += coeffs_delta_.b0;
        coeffs_.b1 += coeffs_delta_.b1;
        coeffs_.b2 += coeffs_delta_.b2;
        coeffs_.a1 += coeffs_delta_.a1;
        coeffs_.a2 += coeffs_delta_.a2;
        if (--transition_remaining_ <= 0) {
            // Snap to target to prevent float drift
            coeffs_ = target_coeffs_;
            transition_remaining_ = 0;
        }
    }

    /**
     * @brief Process one stereo frame using current coefficients (no advance)
     */
    inline void processFrameNoAdvance(float in_l, float in_r, float& out_l, float& out_r) {
        const float b0 = coeffs_.b0;
        const float b1 = coeffs_.b1;
        const float b2 = coeffs_.b2;
        const float a1 = coeffs_.a1;
        const float a2 = coeffs_.a2;

        float yl = b0 * in_l + state_left_.z1;
        state_left_.z1 = b1 * in_l - a1 * yl + state_left_.z2;
        state_left_.z2 = b2 * in_l - a2 * yl;
        if (!std::isfinite(yl)) {
            state_left_.z1 = 0.0f;
            state_left_.z2 = 0.0f;
            yl = in_l;
        }

        float yr = b0 * in_r + state_right_.z1;
        state_right_.z1 = b1 * in_r - a1 * yr + state_right_.z2;
        state_right_.z2 = b2 * in_r - a2 * yr;
        if (!std::isfinite(yr)) {
            state_right_.z1 = 0.0f;
            state_right_.z2 = 0.0f;
            yr = in_r;
        }

        out_l = yl;
        out_r = yr;
    }

    BiquadCoeffs coeffs_;
    BiquadCoeffs target_coeffs_;
    BiquadCoeffs coeffs_delta_;
    int transition_remaining_ = 0;
    BiquadState state_left_;
    BiquadState state_right_;
};

} // namespace radioform

#endif // RADIOFORM_BIQUAD_H
