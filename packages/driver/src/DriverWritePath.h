// Realtime write path of the Radioform driver: converts the HAL's mixed output
// into the ring format, compensates timestamp gaps/overlaps, keeps the ring
// centred with a slew-limited drift controller, resamples with SincResampler
// and writes into the shared ring.
//
// Kept free of libASPL so it can be simulated end-to-end in unit tests
// (packages/driver/tests). Everything here is RT-safe: buffers are allocated
// in the constructor, Write() never allocates, locks or logs.

#pragma once

#include "../include/RFSharedAudio.h"
#include "SincResampler.h"

#include <CoreAudio/CoreAudioTypes.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace rf {

// Keeps the ring buffer near a target fill level by nudging the resampling
// ratio by at most +/- max_ppm. Hysteresis avoids constant hunting; slew
// limiting avoids audible pitch steps.
class DriftController {
public:
    double target_fraction = 0.5;      // keep the ring ~50% full
    double engage_fraction = 0.08;     // start correcting beyond +/-8% of capacity
    double release_fraction = 0.02;    // stop correcting within +/-2%
    double max_ppm = 1500.0;           // +/-0.15% max ratio change
    double slew_ppm = 20.0;            // max ppm change per update (callback)
    double fill_smoothing = 0.1;       // EMA coefficient for the fill measurement

    void Reset() {
        smoothed_fill_ = -1.0;
        ppm_ = 0.0;
        correcting_ = false;
    }

    // Returns the current correction in ppm. Positive = ring too full =
    // consume input faster (fewer output frames).
    double Update(uint32_t used_frames, uint32_t capacity) {
        if (capacity == 0) return ppm_;
        if (smoothed_fill_ < 0.0) {
            smoothed_fill_ = used_frames;
        } else {
            smoothed_fill_ += fill_smoothing * (static_cast<double>(used_frames) - smoothed_fill_);
        }
        const double target = capacity * target_fraction;
        const double error = smoothed_fill_ - target;
        const double abs_error = std::fabs(error);
        if (!correcting_ && abs_error > capacity * engage_fraction) correcting_ = true;
        if (correcting_ && abs_error < capacity * release_fraction) correcting_ = false;

        double desired = 0.0;
        if (correcting_) {
            desired = std::clamp((error / std::max(target, 1.0)) * max_ppm * 4.0, -max_ppm, max_ppm);
        }
        ppm_ += std::clamp(desired - ppm_, -slew_ppm, slew_ppm);
        return ppm_;
    }

    double ppm() const { return ppm_; }
    bool correcting() const { return correcting_; }

private:
    double smoothed_fill_ = -1.0;
    double ppm_ = 0.0;
    bool correcting_ = false;
};

struct WritePathStats {
    std::atomic<uint64_t> callbacks{0};
    std::atomic<uint64_t> failed{0};          // unsupported format / not attached
    std::atomic<uint64_t> frames_in{0};
    std::atomic<uint64_t> frames_out{0};
    std::atomic<uint64_t> frames_dropped{0};  // ring full
    std::atomic<uint64_t> gap_frames{0};      // silence inserted for timestamp gaps
    std::atomic<uint64_t> overlap_frames{0};  // frames skipped for timestamp overlaps
    std::atomic<uint64_t> format_changes{0};
    std::atomic<int64_t> drift_ppm_x1000{0};
    std::atomic<uint32_t> last_sample_rate{0};
    std::atomic<uint32_t> last_channels{0};
};

class WritePath {
public:
    static constexpr uint32_t kChunkFrames = 1024;

    WritePath()
        : resampler_(kChunkFrames, 2)
    {
        const size_t max_ch = RF_MAX_CHANNELS;
        scratch_in_.assign(static_cast<size_t>(kChunkFrames) * max_ch, 0.0f);
        scratch_out_.assign(static_cast<size_t>(SincResampler::MaxOutputFrames(kChunkFrames, 0.25)) * max_ch, 0.0f);
    }

    // Call (not concurrently with Write) after attaching a new ring.
    void Reset(const RFRing& ring) {
        resampler_.Reset(ring.channels);
        drift_.Reset();
        has_last_timestamp_ = false;
        last_timestamp_end_ = 0.0;
        last_rate_ = 0.0;
        last_channels_ = 0;
    }

    const DriftController& drift() const { return drift_; }
    DriftController& drift() { return drift_; }
    const WritePathStats& stats() const { return stats_; }

    // RT-safe. `fmt` is the stream's physical format; `bytes` holds
    // bytes_count bytes of interleaved PCM; `timestamp` is the HAL sample time
    // of the first frame.
    void Write(RFRing* ring, const AudioStreamBasicDescription& fmt,
               const void* bytes, uint32_t bytes_count, double timestamp)
    {
        stats_.callbacks.fetch_add(1, std::memory_order_relaxed);
        if (!rf_ring_is_attached(ring) || !bytes) { Fail(); return; }

        const uint32_t in_ch = fmt.mChannelsPerFrame;
        if (fmt.mFormatID != kAudioFormatLinearPCM || in_ch == 0 || in_ch > RF_MAX_CHANNELS ||
            fmt.mBytesPerFrame == 0 || (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
            !SupportedSampleFormat(fmt)) {
            Fail();
            return;
        }
        const uint32_t frame_count = bytes_count / fmt.mBytesPerFrame;
        if (frame_count == 0) { Fail(); return; }

        if (fmt.mSampleRate != last_rate_ || in_ch != last_channels_) {
            if (last_channels_ != 0) stats_.format_changes.fetch_add(1, std::memory_order_relaxed);
            last_rate_ = fmt.mSampleRate;
            last_channels_ = in_ch;
            stats_.last_sample_rate.store(static_cast<uint32_t>(fmt.mSampleRate), std::memory_order_relaxed);
            stats_.last_channels.store(in_ch, std::memory_order_relaxed);
        }
        if (resampler_.channels() != ring->channels) resampler_.Reset(ring->channels);

        // Timestamp continuity: insert silence for gaps, skip overlaps.
        uint32_t skip = 0;
        uint32_t silence = 0;
        if (has_last_timestamp_) {
            const double delta = timestamp - last_timestamp_end_;
            if (delta > 0.5) {
                silence = static_cast<uint32_t>(std::min<double>(delta, ring->capacity / 2.0));
            } else if (delta < -0.5) {
                skip = static_cast<uint32_t>(std::min<double>(-delta, frame_count));
            }
        }
        has_last_timestamp_ = true;
        last_timestamp_end_ = timestamp + frame_count;

        const double nominal = (fmt.mSampleRate > 0.0 && ring->sample_rate > 0)
            ? fmt.mSampleRate / static_cast<double>(ring->sample_rate) : 1.0;
        const double ppm = drift_.Update(rf_ring_used(ring), ring->capacity);
        stats_.drift_ppm_x1000.store(static_cast<int64_t>(ppm * 1000.0), std::memory_order_relaxed);
        const double ratio = nominal * (1.0 + ppm * 1e-6);

        // Silence goes through the resampler too, so the stream stays continuous.
        stats_.gap_frames.fetch_add(silence, std::memory_order_relaxed);
        while (silence > 0) {
            const uint32_t n = std::min(silence, kChunkFrames);
            std::fill_n(scratch_in_.begin(), static_cast<size_t>(n) * ring->channels, 0.0f);
            Emit(ring, n, ratio);
            silence -= n;
        }

        stats_.overlap_frames.fetch_add(skip, std::memory_order_relaxed);
        const uint8_t* src = static_cast<const uint8_t*>(bytes) + static_cast<size_t>(skip) * fmt.mBytesPerFrame;
        uint32_t remaining = frame_count - skip;
        stats_.frames_in.fetch_add(remaining, std::memory_order_relaxed);
        while (remaining > 0) {
            const uint32_t n = std::min(remaining, kChunkFrames);
            Convert(fmt, src, n, ring->channels);
            Emit(ring, n, ratio);
            src += static_cast<size_t>(n) * fmt.mBytesPerFrame;
            remaining -= n;
        }
    }

private:
    void Fail() { stats_.failed.fetch_add(1, std::memory_order_relaxed); }

    static bool SupportedSampleFormat(const AudioStreamBasicDescription& fmt) {
        const uint32_t bits = fmt.mBitsPerChannel;
        const uint32_t bytes_per_sample = fmt.mBytesPerFrame / fmt.mChannelsPerFrame;
        if (fmt.mFormatFlags & kAudioFormatFlagIsFloat) {
            return (bits == 32 && bytes_per_sample == 4) || (bits == 64 && bytes_per_sample == 8);
        }
        if (fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger) {
            return (bits == 16 && bytes_per_sample == 2) || (bits == 24 && bytes_per_sample == 3) ||
                   (bits == 32 && bytes_per_sample == 4);
        }
        return false;
    }

    static float ReadSample(const AudioStreamBasicDescription& fmt, const uint8_t* p) {
        const uint32_t bits = fmt.mBitsPerChannel;
        if (fmt.mFormatFlags & kAudioFormatFlagIsFloat) {
            if (bits == 32) { float v; std::memcpy(&v, p, 4); return v; }
            double v; std::memcpy(&v, p, 8); return static_cast<float>(v);
        }
        if (bits == 16) { int16_t v; std::memcpy(&v, p, 2); return v / 32768.0f; }
        if (bits == 24) {
            int32_t v = static_cast<int32_t>(static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
                                             (static_cast<uint32_t>(p[2]) << 16));
            if (v & 0x800000) v |= static_cast<int32_t>(0xFF000000);
            return v / 8388608.0f;
        }
        int32_t v; std::memcpy(&v, p, 4); return static_cast<float>(v / 2147483648.0);
    }

    // Converts n input frames into scratch_in_ with out_ch interleaved
    // channels. Mono input is duplicated; extra input channels are dropped;
    // missing channels are zero.
    void Convert(const AudioStreamBasicDescription& fmt, const uint8_t* src, uint32_t n, uint32_t out_ch) {
        const uint32_t in_ch = fmt.mChannelsPerFrame;
        const uint32_t bps = fmt.mBytesPerFrame / in_ch;
        float* dst = scratch_in_.data();
        const bool fast = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) && fmt.mBitsPerChannel == 32 && in_ch == out_ch;
        if (fast) {
            std::memcpy(dst, src, static_cast<size_t>(n) * out_ch * sizeof(float));
            return;
        }
        for (uint32_t i = 0; i < n; i++) {
            const uint8_t* frame = src + static_cast<size_t>(i) * fmt.mBytesPerFrame;
            for (uint32_t c = 0; c < out_ch; c++) {
                float v = 0.0f;
                if (c < in_ch) v = ReadSample(fmt, frame + static_cast<size_t>(c) * bps);
                else if (in_ch == 1) v = ReadSample(fmt, frame);
                dst[static_cast<size_t>(i) * out_ch + c] = v;
            }
        }
    }

    void Emit(RFRing* ring, uint32_t n, double ratio) {
        const uint32_t cap = static_cast<uint32_t>(scratch_out_.size() / ring->channels);
        const uint32_t produced = resampler_.Process(scratch_in_.data(), n, scratch_out_.data(), cap, ratio);
        if (produced == 0) return;
        const uint32_t written = rf_ring_write(ring, scratch_out_.data(), produced);
        stats_.frames_out.fetch_add(written, std::memory_order_relaxed);
        if (written < produced) {
            stats_.frames_dropped.fetch_add(produced - written, std::memory_order_relaxed);
        }
    }

    SincResampler resampler_;
    DriftController drift_;
    std::vector<float> scratch_in_;
    std::vector<float> scratch_out_;
    bool has_last_timestamp_ = false;
    double last_timestamp_end_ = 0.0;
    double last_rate_ = 0.0;
    uint32_t last_channels_ = 0;
    WritePathStats stats_;
};

}  // namespace rf
