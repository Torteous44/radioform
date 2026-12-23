/**
 * @file engine.cpp
 * @brief Main DSP engine implementation
 *
 * Implements the public C API defined in radioform_dsp.h.
 * The engine is self-contained and does not require external DSP libraries.
 *
 * Realtime/threading design:
 * - Parameter updates from non-RT threads (apply_preset / update_band_* /
 *   update_preamp) validate and precompute everything off the audio thread,
 *   then publish a PendingParams block through a lock-free triple buffer
 *   (atomic index exchange).  The audio thread reclaims the newest block at
 *   the start of each process call with a wait-free atomic load/exchange; it
 *   never locks and never allocates.
 * - The last-applied preset is kept separately under a non-RT writer mutex
 *   so get_preset is serialized among non-RT callers and never races with
 *   the audio thread.
 */

#include "radioform_dsp.h"
#include "biquad.h"
#include "smoothing.h"
#include "limiter.h"
#include "dc_blocker.h"
#include "cpu_util.h"

#include <cstring>
#include <cmath>
#include <atomic>
#include <array>
#include <mutex>
#include <chrono>
#include <algorithm>
#include <cstdint>

#if defined(__APPLE__)
#include <mach/mach_time.h>
#endif

using namespace radioform;

namespace {

// Process calls are internally chunked to this fixed maximum size so the
// engine needs no per-call allocation for scratch buffers, even for
// arbitrarily large host buffer sizes (e.g. 8192+ frames).
constexpr uint32_t kChunkFrames = 512;

// Triple-buffer handoff encoding: index in low 2 bits, "new data" flag in bit 2.
constexpr uint32_t kHandoffNewFlag = 4u;
constexpr uint32_t kHandoffIndexMask = 3u;

/**
 * @brief Precomputed parameters published from the UI/non-RT thread to RT thread
 */
struct PendingParams {
    BiquadCoeffs band_coeffs[RADIOFORM_MAX_BANDS];
    bool band_enabled[RADIOFORM_MAX_BANDS];
    uint32_t num_bands;
    float preamp_gain;
    bool limiter_enabled;
    float limiter_threshold_linear;
};

/**
 * @brief Compute all pending RT parameters from a validated preset off-RT
 */
static void fill_pending_params(
    const radioform_preset_t& preset,
    uint32_t sample_rate,
    PendingParams& p
) {
    p.num_bands = preset.num_bands;
    const float fs = static_cast<float>(sample_rate);
    for (uint32_t i = 0; i < RADIOFORM_MAX_BANDS; ++i) {
        if (i < preset.num_bands && preset.bands[i].enabled) {
            p.band_enabled[i] = true;
            BiquadCoeffs c = Biquad::calculateCoeffs(preset.bands[i], fs);
            if (!Biquad::isFinite(c)) {
                c = Biquad::flatCoeffs();
            }
            p.band_coeffs[i] = c;
        } else {
            p.band_enabled[i] = false;
            p.band_coeffs[i] = Biquad::flatCoeffs();
        }
    }
    float preamp = db_to_gain(preset.preamp_db);
    p.preamp_gain = std::isfinite(preamp) ? preamp : 1.0f;

    p.limiter_enabled = preset.limiter_enabled;
    float th = std::pow(10.0f, preset.limiter_threshold_db / 20.0f);
    if (!std::isfinite(th) || th <= 0.0f) {
        th = 0.988553f;
    }
    p.limiter_threshold_linear = th;
}

static inline uint64_t rf_now_ticks() {
#if defined(__APPLE__)
    return static_cast<uint64_t>(mach_absolute_time());
#else
    return static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count());
#endif
}

} // namespace

// ============================================================================
// Engine Internal Structure
// ============================================================================

struct radioform_dsp_engine {
    // Sample rate (atomic so stats/set_sample_rate don't race)
    std::atomic<uint32_t> sample_rate;

    // EQ bands (each biquad handles stereo). RT-thread owned.
    std::array<Biquad, RADIOFORM_MAX_BANDS> bands;
    bool rt_band_enabled[RADIOFORM_MAX_BANDS];    // target enabled state
    bool rt_band_processing[RADIOFORM_MAX_BANDS]; // currently processing/ramping

    // Parameter smoothing (RT-thread owned)
    ParameterSmoother preamp_smoother;

    // Coefficient interpolation duration in frames (~10ms)
    int coeff_transition_samples;

    // Limiter (RT-thread owned after init)
    SoftLimiter limiter;
    bool rt_limiter_enabled;

    // DC Blocker (prevents DC offset buildup)
    StereoDCBlocker dc_blocker;

    // Bypass (atomic for lock-free realtime control) + RT crossfade state
    std::atomic<bool> bypass;
    bool bypass_target_active_;   // last observed bypass request
    float bypass_wet_;            // current wet (processed) gain 0..1
    float bypass_target_wet_;     // target wet gain 0..1
    int bypass_ramp_remaining_;
    float bypass_ramp_step_;
    int bypass_ramp_samples_;
    bool started_;                // first process call snaps state without ramp

    // Preallocated scratch (no per-call heap allocation)
    alignas(64) float scratch_l_[kChunkFrames];
    alignas(64) float scratch_r_[kChunkFrames];
    alignas(64) float dry_l_[kChunkFrames];
    alignas(64) float dry_r_[kChunkFrames];

    // Last applied preset: only touched by non-RT writers/readers under mutex
    std::mutex writer_mutex_;
    radioform_preset_t applied_preset_;

    // Lock-free triple-buffer handoff from writer (non-RT) to reader (RT).
    // Writer owns writer_slot_; reader owns rt_reader_slot_; shared_index_
    // holds the third slot plus a "new data" flag.  Exchange of slot ownership
    // is wait-free on the RT side.
    PendingParams slots_[3];
    uint32_t writer_slot_;
    uint32_t rt_reader_slot_;
    alignas(64) std::atomic<uint32_t> shared_index_;

    // Statistics
    std::atomic<uint64_t> frames_processed;
    std::atomic<uint32_t> underrun_count;
    std::atomic<float> cpu_load_percent;
    std::atomic<float> peak_left;
    std::atomic<float> peak_right;

    // Precomputed meter/stat constants
    float inv_peak_decay_samples_;
    float inv_cpu_smooth_samples_;
#if defined(__APPLE__)
    double ticks_to_ns_;
#endif

    // Constructor
    radioform_dsp_engine(uint32_t sr)
        : sample_rate(sr)
        , coeff_transition_samples(static_cast<int>(sr * 0.01f))
        , rt_limiter_enabled(false)
        , bypass(false)
        , bypass_target_active_(false)
        , bypass_wet_(1.0f)
        , bypass_target_wet_(1.0f)
        , bypass_ramp_remaining_(0)
        , bypass_ramp_step_(0.0f)
        , bypass_ramp_samples_(std::max(1, static_cast<int>(sr * 0.005f)))
        , started_(false)
        , writer_slot_(0)
        , rt_reader_slot_(1)
        , shared_index_(2u)
        , frames_processed(0)
        , underrun_count(0)
        , cpu_load_percent(0.0f)
        , peak_left(0.0f)
        , peak_right(0.0f)
        , inv_peak_decay_samples_(1000.0f / (300.0f * static_cast<float>(sr)))
        , inv_cpu_smooth_samples_(1000.0f / (500.0f * static_cast<float>(sr)))
#if defined(__APPLE__)
        , ticks_to_ns_(1.0)
#endif
    {
        // Initialize with flat preset
        radioform_dsp_preset_init_flat(&applied_preset_);

        // Initialize all biquads and RT band flags
        for (uint32_t i = 0; i < RADIOFORM_MAX_BANDS; ++i) {
            bands[i].init();
            rt_band_enabled[i] = false;
            rt_band_processing[i] = false;
        }

        // Smoothers
        preamp_smoother.init(static_cast<float>(sr), 10.0f); // 10ms ramp
        preamp_smoother.setValue(1.0f); // 0dB = gain of 1.0

        // Limiter
        limiter.setSampleRate(static_cast<float>(sr));
        limiter.init(applied_preset_.limiter_threshold_db);
        rt_limiter_enabled = applied_preset_.limiter_enabled;

        // DC blocker (5Hz high-pass)
        dc_blocker.init(static_cast<float>(sr), 5.0f);

        // Timing conversion
#if defined(__APPLE__)
        mach_timebase_info_data_t tb{};
        if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.denom != 0) {
            ticks_to_ns_ = static_cast<double>(tb.numer) / static_cast<double>(tb.denom);
        }
#endif

        // Initialize all handoff slots from the flat preset so all three
        // slots contain well-formed data.
        PendingParams init{};
        fill_pending_params(applied_preset_, sr, init);
        for (auto& slot : slots_) {
            slot = init;
        }
    }

    void update_rate_constants(uint32_t sr) {
        const float fs = static_cast<float>(sr);
        inv_peak_decay_samples_ = 1000.0f / (300.0f * fs);
        inv_cpu_smooth_samples_ = 1000.0f / (500.0f * fs);
        bypass_ramp_samples_ = std::max(1, static_cast<int>(fs * 0.005f));
    }

    uint32_t current_sample_rate() const {
        return sample_rate.load(std::memory_order_relaxed);
    }

    double elapsed_seconds(uint64_t start, uint64_t end) const {
#if defined(__APPLE__)
        return static_cast<double>(end - start) * ticks_to_ns_ * 1e-9;
#else
        return static_cast<double>(end - start) * 1e-9;
#endif
    }

    // ------------------------------------------------------------------
    // Non-RT writer side (caller must hold writer_mutex_)
    // ------------------------------------------------------------------

    void publish_slot_locked(const PendingParams& p) {
        slots_[writer_slot_] = p;
        // Publish newest slot; reclaim whatever was in shared as next write slot
        uint32_t old = shared_index_.exchange(
            writer_slot_ | kHandoffNewFlag,
            std::memory_order_acq_rel
        );
        writer_slot_ = old & kHandoffIndexMask;
    }

    // ------------------------------------------------------------------
    // RT side (must only be called from the audio processing thread)
    // ------------------------------------------------------------------

    void apply_pending_rt(const PendingParams& p) {
        for (uint32_t i = 0; i < RADIOFORM_MAX_BANDS; ++i) {
            const bool enabled = (i < p.num_bands) && p.band_enabled[i];
            rt_band_enabled[i] = enabled;
            if (enabled) {
                rt_band_processing[i] = true;
                bands[i].setCoeffsTarget(p.band_coeffs[i], coeff_transition_samples);
            } else if (rt_band_processing[i]) {
                // Ramp disabled band to flat, then stop processing once settled.
                bands[i].setCoeffsFlatSmooth(coeff_transition_samples);
                if (bands[i].transitionRemaining() == 0) {
                    bands[i].reset();
                    rt_band_processing[i] = false;
                }
            }
        }

        preamp_smoother.setTarget(p.preamp_gain);
        rt_limiter_enabled = p.limiter_enabled;
        limiter.setThresholdLinear(p.limiter_threshold_linear);
    }

    void pickup_pending_rt() {
        uint32_t s = shared_index_.load(std::memory_order_acquire);
        if ((s & kHandoffNewFlag) == 0) {
            return;
        }
        uint32_t old = shared_index_.exchange(
            rt_reader_slot_,
            std::memory_order_acq_rel
        );
        rt_reader_slot_ = old & kHandoffIndexMask;
        apply_pending_rt(slots_[rt_reader_slot_]);
    }

    // Returns true when the whole call should be a bit-perfect bypass passthrough
    bool begin_call() {
        pickup_pending_rt();

        const bool want_bypass = bypass.load(std::memory_order_acquire);
        if (!started_) {
            started_ = true;
            bypass_wet_ = want_bypass ? 0.0f : 1.0f;
            bypass_target_wet_ = bypass_wet_;
            bypass_ramp_remaining_ = 0;
            bypass_ramp_step_ = 0.0f;
            bypass_target_active_ = want_bypass;
        } else if (want_bypass != bypass_target_active_) {
            bypass_target_active_ = want_bypass;
            const float target = want_bypass ? 0.0f : 1.0f;
            bypass_target_wet_ = target;
            if (bypass_wet_ == target) {
                bypass_ramp_remaining_ = 0;
                bypass_ramp_step_ = 0.0f;
            } else {
                const int n = std::max(1, bypass_ramp_samples_);
                bypass_ramp_remaining_ = n;
                bypass_ramp_step_ = (target - bypass_wet_) / static_cast<float>(n);
            }
        }

        return bypass_wet_ == 0.0f &&
               bypass_target_wet_ == 0.0f &&
               bypass_ramp_remaining_ == 0;
    }

    void process_chunk(
        const float* in_l, const float* in_r,
        float* out_l, float* out_r,
        uint32_t num_frames,
        uint32_t /*sr*/,
        float& buffer_peak_l,
        float& buffer_peak_r
    ) {
        const bool dry_only = (bypass_wet_ == 0.0f &&
                               bypass_target_wet_ == 0.0f &&
                               bypass_ramp_remaining_ == 0);
        if (dry_only) {
            if (in_l != out_l) std::memcpy(out_l, in_l, num_frames * sizeof(float));
            if (in_r != out_r) std::memcpy(out_r, in_r, num_frames * sizeof(float));
            for (uint32_t i = 0; i < num_frames; ++i) {
                buffer_peak_l = std::max(buffer_peak_l, std::fabs(out_l[i]));
                buffer_peak_r = std::max(buffer_peak_r, std::fabs(out_r[i]));
            }
            return;
        }

        const bool crossfade = (bypass_wet_ != 1.0f) ||
                               (bypass_ramp_remaining_ > 0) ||
                               (bypass_target_wet_ != 1.0f);
        if (crossfade) {
            // Preserve dry input before the wet chain overwrites it in-place.
            std::memcpy(dry_l_, in_l, num_frames * sizeof(float));
            std::memcpy(dry_r_, in_r, num_frames * sizeof(float));
        }

        if (in_l != out_l) std::memcpy(out_l, in_l, num_frames * sizeof(float));
        if (in_r != out_r) std::memcpy(out_r, in_r, num_frames * sizeof(float));

        // Preamp (block-wise; skip work when stable at unity)
        if (preamp_smoother.isStable()) {
            const float gain = preamp_smoother.getCurrent();
            if (gain != 1.0f) {
                for (uint32_t i = 0; i < num_frames; ++i) {
                    out_l[i] *= gain;
                    out_r[i] *= gain;
                }
            }
        } else {
            for (uint32_t i = 0; i < num_frames; ++i) {
                const float gain = preamp_smoother.next();
                out_l[i] *= gain;
                out_r[i] *= gain;
            }
        }

        // EQ bands, band-major over the block; settled-disabled bands skipped.
        for (uint32_t band = 0; band < RADIOFORM_MAX_BANDS; ++band) {
            if (!rt_band_processing[band]) continue;
            bands[band].processBuffer(out_l, out_r, out_l, out_r, num_frames);
            if (!rt_band_enabled[band] && bands[band].transitionRemaining() == 0) {
                bands[band].reset();
                rt_band_processing[band] = false;
            }
        }

        // DC blocker (prevents offset buildup from cascaded filters)
        dc_blocker.processBuffer(out_l, out_r, out_l, out_r, num_frames);

        // Limiter (if enabled)
        if (rt_limiter_enabled) {
            limiter.processBuffer(out_l, out_r, num_frames);
        }

        // Bypass crossfade between dry and wet if toggling
        if (crossfade) {
            for (uint32_t i = 0; i < num_frames; ++i) {
                if (bypass_ramp_remaining_ > 0) {
                    bypass_wet_ += bypass_ramp_step_;
                    if (--bypass_ramp_remaining_ == 0) {
                        bypass_wet_ = bypass_target_wet_;
                        bypass_ramp_step_ = 0.0f;
                    }
                }
                const float dry_gain = 1.0f - bypass_wet_;
                out_l[i] = dry_l_[i] * dry_gain + out_l[i] * bypass_wet_;
                out_r[i] = dry_r_[i] * dry_gain + out_r[i] * bypass_wet_;
            }
        }

        // Peak detection
        for (uint32_t i = 0; i < num_frames; ++i) {
            buffer_peak_l = std::max(buffer_peak_l, std::fabs(out_l[i]));
            buffer_peak_r = std::max(buffer_peak_r, std::fabs(out_r[i]));
        }
    }

    void finish_call(
        uint32_t sr,
        uint64_t start_ticks,
        uint32_t num_frames,
        float buffer_peak_l,
        float buffer_peak_r,
        bool bypass_steady
    ) {
        const float peak_decay = fast_exp_negative(
            static_cast<float>(num_frames) * inv_peak_decay_samples_);

        const float current_peak_left = peak_left.load(std::memory_order_relaxed);
        const float current_peak_right = peak_right.load(std::memory_order_relaxed);

        float new_peak_left;
        float new_peak_right;
        if (bypass_steady) {
            new_peak_left = current_peak_left * peak_decay;
            new_peak_right = current_peak_right * peak_decay;
        } else {
            new_peak_left = std::max(buffer_peak_l, current_peak_left * peak_decay);
            new_peak_right = std::max(buffer_peak_r, current_peak_right * peak_decay);
        }
        peak_left.store(new_peak_left, std::memory_order_relaxed);
        peak_right.store(new_peak_right, std::memory_order_relaxed);

        // CPU load stats
        const uint64_t end_ticks = rf_now_ticks();
        const double elapsed = elapsed_seconds(start_ticks, end_ticks);
        const double available_time =
            static_cast<double>(num_frames) / static_cast<double>(sr);
        const float instant_load = available_time > 0.0
            ? static_cast<float>((elapsed / available_time) * 100.0)
            : 0.0f;

        const float cpu_alpha = 1.0f - fast_exp_negative(
            static_cast<float>(num_frames) * inv_cpu_smooth_samples_);
        const float current_load = cpu_load_percent.load(std::memory_order_relaxed);
        const float smoothed_load = current_load + cpu_alpha * (instant_load - current_load);
        cpu_load_percent.store(smoothed_load, std::memory_order_relaxed);

        frames_processed.fetch_add(num_frames, std::memory_order_relaxed);
    }
};

// ============================================================================
// Engine Lifecycle
// ============================================================================

radioform_dsp_engine_t* radioform_dsp_create(uint32_t sample_rate) {
    if (sample_rate < 8000 || sample_rate > 384000) {
        return nullptr; // Invalid sample rate
    }

    try {
        return new radioform_dsp_engine(sample_rate);
    } catch (...) {
        return nullptr;
    }
}

void radioform_dsp_destroy(radioform_dsp_engine_t* engine) {
    if (engine) {
        delete engine;
    }
}

void radioform_dsp_reset(radioform_dsp_engine_t* engine) {
    if (!engine) return;

    // Reset all filter state
    for (auto& bq : engine->bands) {
        bq.reset();
    }

    // Reset DC blocker and limiter gain state
    engine->dc_blocker.reset();
    engine->limiter.reset();

    // The next process call should re-snap bypass state without a stale ramp
    engine->started_ = false;
    engine->bypass_ramp_remaining_ = 0;
    engine->bypass_ramp_step_ = 0.0f;

    // Reset statistics
    engine->frames_processed.store(0, std::memory_order_relaxed);
    engine->underrun_count.store(0, std::memory_order_relaxed);
}

radioform_error_t radioform_dsp_set_sample_rate(
    radioform_dsp_engine_t* engine,
    uint32_t sample_rate
) {
    if (!engine) return RADIOFORM_ERROR_NULL_POINTER;
    if (sample_rate < 8000 || sample_rate > 384000) {
        return RADIOFORM_ERROR_INVALID_PARAM;
    }

    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    engine->sample_rate.store(sample_rate, std::memory_order_relaxed);
    const float fs = static_cast<float>(sample_rate);

    // Reinitialize smoothers with new sample rate
    engine->preamp_smoother.init(fs, 10.0f);
    engine->preamp_smoother.setValue(1.0f);

    // Recalculate coefficient transition duration (~10ms)
    engine->coeff_transition_samples = std::max(1, static_cast<int>(fs * 0.01f));

    // Reinitialize DC blocker with new sample rate
    engine->dc_blocker.init(fs, 5.0f);
    engine->limiter.setSampleRate(fs);
    engine->update_rate_constants(sample_rate);

    // Recompute and publish parameters at the new rate
    PendingParams p{};
    fill_pending_params(engine->applied_preset_, sample_rate, p);
    engine->publish_slot_locked(p);
    return RADIOFORM_OK;
}

// ============================================================================
// Audio Processing (REALTIME-SAFE)
// ============================================================================

void radioform_dsp_process_interleaved(
    radioform_dsp_engine_t* engine,
    const float* input,
    float* output,
    uint32_t num_frames
) {
    if (!engine || !input || !output || num_frames == 0) return;

    ScopedDenormalSuppression fp_scope;
    const uint64_t start_ticks = rf_now_ticks();
    const uint32_t sr = engine->current_sample_rate();
    const bool bypass_steady = engine->begin_call();

    if (bypass_steady) {
        if (input != output) {
            std::memcpy(output, input, num_frames * 2 * sizeof(float));
        }
        engine->finish_call(sr, start_ticks, num_frames, 0.0f, 0.0f, true);
        return;
    }

    float peak_l = 0.0f;
    float peak_r = 0.0f;

    for (uint32_t off = 0; off < num_frames; off += kChunkFrames) {
        const uint32_t n = std::min(kChunkFrames, num_frames - off);

        // Deinterleave into preallocated scratch
        for (uint32_t i = 0; i < n; ++i) {
            engine->scratch_l_[i] = input[(off + i) * 2];
            engine->scratch_r_[i] = input[(off + i) * 2 + 1];
        }

        // Run the shared planar pipeline in-place on the scratch chunk
        engine->process_chunk(
            engine->scratch_l_, engine->scratch_r_,
            engine->scratch_l_, engine->scratch_r_,
            n, sr, peak_l, peak_r
        );

        // Interleave back to output
        for (uint32_t i = 0; i < n; ++i) {
            output[(off + i) * 2] = engine->scratch_l_[i];
            output[(off + i) * 2 + 1] = engine->scratch_r_[i];
        }
    }

    engine->finish_call(sr, start_ticks, num_frames, peak_l, peak_r, false);
}

void radioform_dsp_process_planar(
    radioform_dsp_engine_t* engine,
    const float* input_left,
    const float* input_right,
    float* output_left,
    float* output_right,
    uint32_t num_frames
) {
    if (!engine || !input_left || !input_right || !output_left || !output_right || num_frames == 0) {
        return;
    }

    ScopedDenormalSuppression fp_scope;
    const uint64_t start_ticks = rf_now_ticks();
    const uint32_t sr = engine->current_sample_rate();
    const bool bypass_steady = engine->begin_call();

    if (bypass_steady) {
        if (input_left != output_left) {
            std::memcpy(output_left, input_left, num_frames * sizeof(float));
        }
        if (input_right != output_right) {
            std::memcpy(output_right, input_right, num_frames * sizeof(float));
        }
        engine->finish_call(sr, start_ticks, num_frames, 0.0f, 0.0f, true);
        return;
    }

    float peak_l = 0.0f;
    float peak_r = 0.0f;

    for (uint32_t off = 0; off < num_frames; off += kChunkFrames) {
        const uint32_t n = std::min(kChunkFrames, num_frames - off);
        engine->process_chunk(
            input_left + off, input_right + off,
            output_left + off, output_right + off,
            n, sr, peak_l, peak_r
        );
    }

    engine->finish_call(sr, start_ticks, num_frames, peak_l, peak_r, false);
}

// ============================================================================
// Preset Management (NOT realtime-safe, but safe to call concurrently with process)
// ============================================================================

radioform_error_t radioform_dsp_apply_preset(
    radioform_dsp_engine_t* engine,
    const radioform_preset_t* preset
) {
    if (!engine || !preset) {
        return RADIOFORM_ERROR_NULL_POINTER;
    }

    // Validate preset
    radioform_error_t err = radioform_dsp_preset_validate(preset);
    if (err != RADIOFORM_OK) {
        return err;
    }

    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    std::memcpy(&engine->applied_preset_, preset, sizeof(radioform_preset_t));

    PendingParams p{};
    fill_pending_params(engine->applied_preset_, engine->current_sample_rate(), p);
    engine->publish_slot_locked(p);
    return RADIOFORM_OK;
}

radioform_error_t radioform_dsp_get_preset(
    radioform_dsp_engine_t* engine,
    radioform_preset_t* preset
) {
    if (!engine || !preset) {
        return RADIOFORM_ERROR_NULL_POINTER;
    }

    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    std::memcpy(preset, &engine->applied_preset_, sizeof(radioform_preset_t));
    return RADIOFORM_OK;
}

// ============================================================================
// Realtime Parameter Updates (Lock-free, safe from any non-RT thread)
// ============================================================================

void radioform_dsp_set_bypass(radioform_dsp_engine_t* engine, bool bypass) {
    if (engine) {
        engine->bypass.store(bypass, std::memory_order_release);
    }
}

bool radioform_dsp_get_bypass(const radioform_dsp_engine_t* engine) {
    return engine ? engine->bypass.load(std::memory_order_acquire) : true;
}

void radioform_dsp_update_band_gain(
    radioform_dsp_engine_t* engine,
    uint32_t band_index,
    float gain_db
) {
    if (!engine) return;
    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    if (band_index >= engine->applied_preset_.num_bands) return;
    if (!std::isfinite(gain_db)) return;

    gain_db = std::max(-12.0f, std::min(12.0f, gain_db));
    engine->applied_preset_.bands[band_index].gain_db = gain_db;

    PendingParams p{};
    fill_pending_params(engine->applied_preset_, engine->current_sample_rate(), p);
    engine->publish_slot_locked(p);
}

void radioform_dsp_update_preamp(
    radioform_dsp_engine_t* engine,
    float gain_db
) {
    if (!engine) return;
    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    if (!std::isfinite(gain_db)) return;

    gain_db = std::max(-12.0f, std::min(12.0f, gain_db));
    engine->applied_preset_.preamp_db = gain_db;

    PendingParams p{};
    fill_pending_params(engine->applied_preset_, engine->current_sample_rate(), p);
    engine->publish_slot_locked(p);
}

void radioform_dsp_update_band_frequency(
    radioform_dsp_engine_t* engine,
    uint32_t band_index,
    float frequency_hz
) {
    if (!engine) return;
    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    if (band_index >= engine->applied_preset_.num_bands) return;
    if (!std::isfinite(frequency_hz)) return;

    frequency_hz = std::max(20.0f, std::min(20000.0f, frequency_hz));
    engine->applied_preset_.bands[band_index].frequency_hz = frequency_hz;

    PendingParams p{};
    fill_pending_params(engine->applied_preset_, engine->current_sample_rate(), p);
    engine->publish_slot_locked(p);
}

void radioform_dsp_update_band_q(
    radioform_dsp_engine_t* engine,
    uint32_t band_index,
    float q_factor
) {
    if (!engine) return;
    std::lock_guard<std::mutex> lock(engine->writer_mutex_);
    if (band_index >= engine->applied_preset_.num_bands) return;
    if (!std::isfinite(q_factor)) return;

    q_factor = std::max(0.1f, std::min(10.0f, q_factor));
    engine->applied_preset_.bands[band_index].q_factor = q_factor;

    PendingParams p{};
    fill_pending_params(engine->applied_preset_, engine->current_sample_rate(), p);
    engine->publish_slot_locked(p);
}

// ============================================================================
// Diagnostics
// ============================================================================

void radioform_dsp_get_stats(
    const radioform_dsp_engine_t* engine,
    radioform_stats_t* stats
) {
    if (!engine || !stats) return;

    stats->frames_processed = engine->frames_processed.load(std::memory_order_relaxed);
    stats->underrun_count = engine->underrun_count.load(std::memory_order_relaxed);
    stats->cpu_load_percent = engine->cpu_load_percent.load(std::memory_order_relaxed);
    stats->bypass_active = engine->bypass.load(std::memory_order_acquire);
    stats->sample_rate = engine->sample_rate.load(std::memory_order_relaxed);

    // Convert peak levels from linear to dB (dBFS)
    float peak_left_linear = engine->peak_left.load(std::memory_order_relaxed);
    float peak_right_linear = engine->peak_right.load(std::memory_order_relaxed);

    // Convert to dB (with floor at -120 dB to avoid log(0))
    constexpr float min_db = -120.0f;
    stats->peak_left_db = peak_left_linear > 0.0f
        ? std::max(20.0f * std::log10(peak_left_linear), min_db)
        : min_db;
    stats->peak_right_db = peak_right_linear > 0.0f
        ? std::max(20.0f * std::log10(peak_right_linear), min_db)
        : min_db;
}

// ============================================================================
// Performance Optimizations
// ============================================================================

void radioform_dsp_enable_denormal_suppression(void) {
    enable_denormal_suppression();
}
