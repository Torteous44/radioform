// Tests for the driver's realtime write path (DriverWritePath.h).
#include "test_framework.h"
#include "test_support.h"

#include "DriverWritePath.h"

#include <atomic>
#include <cstdlib>
#include <new>
#include <vector>

// ---- allocation counter (global operator new replacement) ----
static std::atomic<bool> g_count_allocs{false};
static std::atomic<uint64_t> g_allocs{0};

void* operator new(std::size_t size) {
    if (g_count_allocs.load(std::memory_order_relaxed)) g_allocs.fetch_add(1, std::memory_order_relaxed);
    if (void* p = std::malloc(size ? size : 1)) return p;
    throw std::bad_alloc();
}
void* operator new[](std::size_t size) { return operator new(size); }
void operator delete(void* p) noexcept { std::free(p); }
void operator delete[](void* p) noexcept { std::free(p); }
void operator delete(void* p, std::size_t) noexcept { std::free(p); }
void operator delete[](void* p, std::size_t) noexcept { std::free(p); }

using rftest::OwnedRing;

namespace {

AudioStreamBasicDescription FloatFormat(double rate, uint32_t channels) {
    AudioStreamBasicDescription f{};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * channels;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4 * channels;
    f.mChannelsPerFrame = channels;
    f.mBitsPerChannel = 32;
    return f;
}

AudioStreamBasicDescription Int16Format(double rate, uint32_t channels) {
    AudioStreamBasicDescription f = FloatFormat(rate, channels);
    f.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    f.mBytesPerFrame = 2 * channels;
    f.mBytesPerPacket = 2 * channels;
    f.mBitsPerChannel = 16;
    return f;
}

std::vector<float> Drain(RFRing& ring) {
    std::vector<float> out(ring.capacity * ring.channels);
    const uint32_t n = rf_ring_read(&ring, out.data(), ring.capacity);
    out.resize(static_cast<size_t>(n) * ring.channels);
    return out;
}

}  // namespace

RF_TEST(write_path_passthrough_is_exact_without_drift) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    rf::WritePath wp;
    wp.Reset(ring);
    rf_ring_write_silence(&ring, 2400);  // driver primes to the 50% target
    const auto fmt = FloatFormat(48000, 2);
    std::vector<float> in(2 * 512);
    std::vector<float> all_in;
    double ts = 0;
    for (int cb = 0; cb < 4; cb++) {
        for (size_t i = 0; i < in.size(); i++) in[i] = static_cast<float>(cb * 10000 + static_cast<int>(i)) * 1e-5f;
        wp.Write(&ring, fmt, in.data(), static_cast<uint32_t>(in.size() * 4), ts);
        all_in.insert(all_in.end(), in.begin(), in.end());
        ts += 512;
    }
    auto out = Drain(ring);
    out.erase(out.begin(), out.begin() + 2 * 2400);  // drop primed silence
    // Resampler holds back kHalf frames of lookahead.
    const size_t expected = all_in.size() - 2 * rf::SincResampler::kHalf;
    RF_CHECK_MSG(out.size() == expected, "got %zu want %zu", out.size(), expected);
    for (size_t i = 0; i < out.size(); i++) RF_CHECK(out[i] == all_in[i]);
    RF_CHECK(wp.stats().failed.load() == 0);
}

RF_TEST(write_path_inserts_silence_for_gaps_and_skips_overlaps) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    rf::WritePath wp;
    wp.Reset(ring);
    rf_ring_write_silence(&ring, 2400);
    const auto fmt = FloatFormat(48000, 2);
    std::vector<float> in(2 * 256, 0.5f);
    wp.Write(&ring, fmt, in.data(), static_cast<uint32_t>(in.size() * 4), 0);
    wp.Write(&ring, fmt, in.data(), static_cast<uint32_t>(in.size() * 4), 256 + 100);   // 100-frame gap
    RF_CHECK(wp.stats().gap_frames.load() == 100);
    wp.Write(&ring, fmt, in.data(), static_cast<uint32_t>(in.size() * 4), 612 - 50);    // 50-frame overlap
    RF_CHECK(wp.stats().overlap_frames.load() == 50);
    RF_CHECK(wp.stats().frames_in.load() == 256 * 3 - 50);
}

RF_TEST(write_path_handles_large_callbacks_mono_and_int16) {
    {
        OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
        RFRing ring{};
        RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
        rf::WritePath wp;
        wp.Reset(ring);
        rf_ring_write_silence(&ring, 2400);  // at target: no drift correction
        // 2000 frames > kChunkFrames: processed in chunks, nothing lost.
        std::vector<float> mono(2000, 0.25f);
        wp.Write(&ring, FloatFormat(48000, 1), mono.data(), 2000 * 4, 0);
        auto out = Drain(ring);
        out.erase(out.begin(), out.begin() + 2 * 2400);
        RF_CHECK_MSG(out.size() == 2 * (2000 - rf::SincResampler::kHalf), "got %zu", out.size());
        for (float s : out) RF_CHECK(s == 0.25f);  // mono duplicated to both channels
    }
    {
        OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
        RFRing ring{};
        RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
        rf::WritePath wp;
        wp.Reset(ring);
        rf_ring_write_silence(&ring, 2400);
        std::vector<int16_t> pcm(2 * 512, 16384);  // 0.5
        wp.Write(&ring, Int16Format(48000, 2), pcm.data(), 2 * 512 * 2, 0);
        auto out = Drain(ring);
        out.erase(out.begin(), out.begin() + 2 * 2400);
        RF_CHECK(out.size() == 2 * (512 - rf::SincResampler::kHalf));
        for (float s : out) RF_CHECK(s == 0.5f);
    }
}

RF_TEST(write_path_rejects_unsupported_formats) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    rf::WritePath wp;
    wp.Reset(ring);
    std::vector<float> in(2 * 64, 0.1f);
    auto fmt = FloatFormat(48000, 2);
    fmt.mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
    wp.Write(&ring, fmt, in.data(), 512, 0);
    fmt = FloatFormat(48000, 2);
    fmt.mChannelsPerFrame = 0;
    wp.Write(&ring, fmt, in.data(), 512, 0);
    fmt = FloatFormat(48000, 2);
    fmt.mBitsPerChannel = 12;
    wp.Write(&ring, fmt, in.data(), 512, 0);
    RFRing detached{};
    wp.Write(&detached, FloatFormat(48000, 2), in.data(), 512, 0);
    RF_CHECK(wp.stats().failed.load() == 4);
    RF_CHECK(rf_ring_used(&ring) == 0);
}

RF_TEST(write_path_does_not_allocate) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    rf::WritePath wp;
    wp.Reset(ring);
    const auto fmt = FloatFormat(48000, 2);
    std::vector<float> in(2 * 4096, 0.1f), out(2 * 4096);
    g_allocs = 0;
    g_count_allocs = true;
    double ts = 0;
    for (int i = 0; i < 2000; i++) {
        const uint32_t n = 64 + (i * 37) % 4000;
        wp.Write(&ring, fmt, in.data(), n * 8, ts + ((i % 50 == 0) ? 7 : 0));  // includes gaps
        ts += n;
        rf_ring_read(&ring, out.data(), n);
    }
    g_count_allocs = false;
    RF_CHECK_MSG(g_allocs.load() == 0, "%llu allocations on the write path", (unsigned long long)g_allocs.load());
}

// Simulates the driver (producer, virtual clock) and host (consumer, DAC
// clock running `drift_ppm` fast/slow) for 10 minutes of audio.
static void SimulateDrift(double drift_ppm, bool compensate, uint64_t* underruns, uint64_t* drops,
                          double* max_fill_error, double* max_ppm_step) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFRing ring{};
    rf_ring_attach(&ring, r.mem(), r.size());
    rf::WritePath wp;
    wp.Reset(ring);
    if (!compensate) wp.drift().max_ppm = 0.0;
    rf_ring_write_silence(&ring, 2400);
    const auto fmt = FloatFormat(48000, 2);
    std::vector<float> in(2 * 512, 0.1f), out(2 * 2048);
    double consumer_debt = 0.0;
    double ts = 0;
    *max_fill_error = 0.0;
    *max_ppm_step = 0.0;
    double last_ppm = 0.0;
    const int callbacks = 48000 * 600 / 512;
    for (int cb = 0; cb < callbacks; cb++) {
        wp.Write(&ring, fmt, in.data(), 512 * 8, ts);
        ts += 512;
        *max_ppm_step = std::max(*max_ppm_step, std::fabs(wp.drift().ppm() - last_ppm));
        last_ppm = wp.drift().ppm();
        consumer_debt += 512.0 * (1.0 + drift_ppm * 1e-6);
        while (consumer_debt >= 512.0) {
            rf_ring_read(&ring, out.data(), 512);
            consumer_debt -= 512.0;
        }
        if (cb > callbacks / 4) {  // after settling
            const double err = std::fabs(static_cast<double>(rf_ring_used(&ring)) - 2400.0) / 4800.0;
            *max_fill_error = std::max(*max_fill_error, err);
        }
    }
    *underruns = atomic_load(&r.mem()->underrun_count);
    *drops = wp.stats().frames_dropped.load();
}

RF_TEST(write_path_drift_compensation_keeps_ring_centred) {
    for (double drift : {300.0, -300.0, 1000.0, -1000.0}) {
        uint64_t under = 0, drops = 0;
        double fill_err = 0.0, ppm_step = 0.0;
        SimulateDrift(drift, true, &under, &drops, &fill_err, &ppm_step);
        RF_NOTE("drift %+5.0f ppm, compensated: underruns=%llu drops=%llu max fill error=%.1f%% max ppm step=%.1f",
                drift, (unsigned long long)under, (unsigned long long)drops, fill_err * 100.0, ppm_step);
        RF_CHECK(under == 0 && drops == 0);
        RF_CHECK(fill_err < 0.15);
        RF_CHECK(ppm_step <= 20.0 + 1e-9);
    }
    uint64_t under = 0, drops = 0;
    double fill_err = 0.0, ppm_step = 0.0;
    SimulateDrift(300.0, false, &under, &drops, &fill_err, &ppm_step);
    RF_NOTE("drift +300 ppm, uncompensated: underruns=%llu (baseline)", (unsigned long long)under);
    RF_CHECK(under > 0);  // proves the simulation exercises the controller
}

RF_TEST(write_path_converts_nominal_rate_mismatch) {
    // e.g. a 44.1 kHz stream into a 48 kHz ring: frame count scales by 48/44.1.
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    rf::WritePath wp;
    wp.Reset(ring);
    std::vector<float> in(2 * 441, 0.2f), out(2 * 4800);
    uint64_t total = 0;
    double ts = 0;
    for (int i = 0; i < 100; i++) {
        wp.Write(&ring, FloatFormat(44100, 2), in.data(), 441 * 8, ts);
        ts += 441;
        total += rf_ring_read(&ring, out.data(), 4800);
    }
    RF_CHECK_NEAR(static_cast<double>(total), 44100.0 * 48000.0 / 44100.0, 64.0);
}
