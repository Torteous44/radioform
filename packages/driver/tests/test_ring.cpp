// Tests for the shared-memory SPSC ring (RFSharedAudio.h).
#include "test_framework.h"
#include "test_support.h"

#include "RFSharedAudio.h"

#include <atomic>
#include <random>
#include <thread>
#include <vector>

using rftest::OwnedRing;

RF_TEST(ring_init_rejects_invalid_parameters) {
    std::vector<uint8_t> buf(rf_shared_audio_size(4800, 2, 4));
    auto* mem = reinterpret_cast<RFSharedAudio*>(buf.data());
    RF_CHECK(!rf_shared_audio_init(mem, 12345, 2, RF_FORMAT_FLOAT32, 100));
    RF_CHECK(!rf_shared_audio_init(mem, 48000, 0, RF_FORMAT_FLOAT32, 100));
    RF_CHECK(!rf_shared_audio_init(mem, 48000, 9, RF_FORMAT_FLOAT32, 100));
    RF_CHECK(!rf_shared_audio_init(mem, 48000, 2, static_cast<RFAudioFormat>(5), 100));
    RF_CHECK(!rf_shared_audio_init(mem, 48000, 2, RF_FORMAT_FLOAT32, 5));
    RF_CHECK(!rf_shared_audio_init(mem, 48000, 2, RF_FORMAT_FLOAT32, 1000));
    RF_CHECK(rf_shared_audio_init(mem, 48000, 2, RF_FORMAT_FLOAT32, 100));
    RF_CHECK(mem->ring_capacity_frames == 4800);
    RF_CHECK(mem->header_size == 512);
}

RF_TEST(ring_validate_rejects_bad_headers) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 100);
    RFSharedAudio* m = r.mem();
    const size_t size = r.size();
    RF_CHECK(rf_shared_audio_validate(m, size) == RF_VALIDATE_OK);
    RF_CHECK(rf_shared_audio_validate(nullptr, size) == RF_VALIDATE_NULL);
    RF_CHECK(rf_shared_audio_validate(m, 100) == RF_VALIDATE_TOO_SMALL);
    RF_CHECK(rf_shared_audio_validate(m, size - 1) == RF_VALIDATE_GEOMETRY);  // payload truncated

    auto expect = [&](auto mutate, RFValidateResult want) {
        OwnedRing t(48000, 2, RF_FORMAT_FLOAT32, 100);
        mutate(t.mem());
        return rf_shared_audio_validate(t.mem(), t.size()) == want;
    };
    RF_CHECK(expect([](RFSharedAudio* x) { x->protocol_version = 0x00020000; }, RF_VALIDATE_PROTOCOL));
    RF_CHECK(expect([](RFSharedAudio* x) { x->header_size = 264; }, RF_VALIDATE_HEADER_SIZE));
    RF_CHECK(expect([](RFSharedAudio* x) { x->sample_rate = 47999; }, RF_VALIDATE_SAMPLE_RATE));
    RF_CHECK(expect([](RFSharedAudio* x) { x->channels = 0; }, RF_VALIDATE_CHANNELS));
    RF_CHECK(expect([](RFSharedAudio* x) { x->channels = 64; }, RF_VALIDATE_CHANNELS));
    RF_CHECK(expect([](RFSharedAudio* x) { x->format = 9; }, RF_VALIDATE_FORMAT));
    RF_CHECK(expect([](RFSharedAudio* x) { x->bytes_per_sample = 2; }, RF_VALIDATE_FORMAT));
    RF_CHECK(expect([](RFSharedAudio* x) { x->bytes_per_frame = 4; }, RF_VALIDATE_GEOMETRY));
    RF_CHECK(expect([](RFSharedAudio* x) { x->ring_capacity_frames = 0; }, RF_VALIDATE_GEOMETRY));
    RF_CHECK(expect([](RFSharedAudio* x) { x->ring_capacity_frames = 4801; }, RF_VALIDATE_GEOMETRY));  // beyond file
    RF_CHECK(expect([](RFSharedAudio* x) { x->ring_capacity_frames = 0xFFFFFFFFu; }, RF_VALIDATE_GEOMETRY));
}

RF_TEST(ring_roundtrip_and_wraparound) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);  // 960 frames
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    std::vector<float> in(2 * 700), out(2 * 700);
    float next = 0.0f;
    float expect = 0.0f;
    for (int iter = 0; iter < 50; iter++) {  // many wraps of a 960-frame ring
        for (size_t i = 0; i < in.size(); i++) in[i] = next++;
        RF_CHECK(rf_ring_write(&ring, in.data(), 700) == 700);
        RF_CHECK(rf_ring_used(&ring) == 700);
        RF_CHECK(rf_ring_read(&ring, out.data(), 700) == 700);
        for (size_t i = 0; i < out.size(); i++) {
            RF_CHECK_MSG(out[i] == expect, "iter %d i %zu got %f want %f", iter, i, out[i], expect);
            expect++;
        }
    }
    RF_CHECK(atomic_load(&r.mem()->overrun_count) == 0);
    RF_CHECK(atomic_load(&r.mem()->underrun_count) == 0);
}

// Regression for the original SPSC violation: the producer used to advance
// read_index itself on overflow, racing with the consumer's store.
RF_TEST(ring_full_drops_newest_and_never_touches_read_index) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);  // 960 frames
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    std::vector<float> in(2 * 1000);
    for (size_t i = 0; i < in.size(); i++) in[i] = static_cast<float>(i / 2);
    const uint64_t read_before = atomic_load(&r.mem()->read_index);
    RF_CHECK(rf_ring_write(&ring, in.data(), 1000) == 960);
    RF_CHECK(atomic_load(&r.mem()->read_index) == read_before);
    RF_CHECK(atomic_load(&r.mem()->overrun_count) == 1);
    RF_CHECK(rf_ring_write(&ring, in.data(), 10) == 0);
    RF_CHECK(atomic_load(&r.mem()->read_index) == read_before);
    std::vector<float> out(2 * 960);
    RF_CHECK(rf_ring_read(&ring, out.data(), 960) == 960);
    // Oldest frames retained, newest dropped.
    RF_CHECK(out[0] == 0.0f && out[2 * 959] == 959.0f);
}

RF_TEST(ring_underrun_zero_fills_and_counts) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    std::vector<float> in(2 * 10, 0.5f), out(2 * 32, 9.0f);
    rf_ring_write(&ring, in.data(), 10);
    RF_CHECK(rf_ring_read(&ring, out.data(), 32) == 10);
    for (int i = 0; i < 20; i++) RF_CHECK(out[i] == 0.5f);
    for (int i = 20; i < 64; i++) RF_CHECK(out[i] == 0.0f);
    RF_CHECK(atomic_load(&r.mem()->underrun_count) == 1);
}

RF_TEST(ring_planar_read_deinterleaves_and_zero_fills) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    // Position near the end so the read wraps.
    std::vector<float> pad(2 * 950, 0.0f), scratch(2 * 950);
    rf_ring_write(&ring, pad.data(), 950);
    rf_ring_read(&ring, scratch.data(), 950);
    std::vector<float> in(2 * 40);
    for (int i = 0; i < 40; i++) { in[2 * i] = static_cast<float>(i); in[2 * i + 1] = -static_cast<float>(i); }
    rf_ring_write(&ring, in.data(), 40);
    std::vector<float> L(64, 7.0f), R(64, 7.0f), X(64, 7.0f);
    float* outs[3] = {L.data(), R.data(), X.data()};
    RF_CHECK(rf_ring_read_planar(&ring, outs, 3, 64) == 40);
    for (int i = 0; i < 40; i++) {
        RF_CHECK(L[i] == static_cast<float>(i));
        RF_CHECK(R[i] == -static_cast<float>(i));
    }
    for (int i = 40; i < 64; i++) RF_CHECK(L[i] == 0.0f && R[i] == 0.0f);
    for (int i = 0; i < 64; i++) RF_CHECK(X[i] == 0.0f);  // extra output channel silenced

    // Not attached: all outputs silenced, nothing read.
    RFRing detached{};
    std::fill(L.begin(), L.end(), 3.0f);
    RF_CHECK(rf_ring_read_planar(&detached, outs, 2, 64) == 0);
    for (int i = 0; i < 64; i++) RF_CHECK(L[i] == 0.0f);
}

RF_TEST(ring_integer_and_double_formats_roundtrip) {
    const RFAudioFormat formats[] = {RF_FORMAT_FLOAT64, RF_FORMAT_INT16, RF_FORMAT_INT24, RF_FORMAT_INT32};
    const double tolerances[] = {1e-7, 1.0 / 16384.0, 1.0 / 4194304.0, 1e-6};
    for (int f = 0; f < 4; f++) {
        OwnedRing r(48000, 2, formats[f], 20);
        RFRing ring{};
        RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
        std::vector<float> in(2 * 500), out(2 * 500);
        for (size_t i = 0; i < in.size(); i++) in[i] = std::sin(0.01f * static_cast<float>(i)) * 0.9f;
        in[0] = 1.5f;   // clipped to 1
        in[1] = -1.5f;  // clipped to -1
        RF_CHECK(rf_ring_write(&ring, in.data(), 500) == 500);
        RF_CHECK(rf_ring_read(&ring, out.data(), 500) == 500);
        for (size_t i = 2; i < in.size(); i++) RF_CHECK_NEAR(out[i], in[i], tolerances[f]);
        if (formats[f] != RF_FORMAT_FLOAT64) {
            RF_CHECK_NEAR(out[0], 1.0, tolerances[f] * 2);
            RF_CHECK_NEAR(out[1], -1.0, tolerances[f] * 2);
        }
    }
}

// A hostile/corrupt header after attach must not cause out-of-bounds access:
// I/O uses the attach-time snapshot. Run under -DRF_SANITIZE=address to prove.
RF_TEST(ring_io_ignores_header_tampering_after_attach) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    r.mem()->ring_capacity_frames = 0x7FFFFFFF;
    r.mem()->channels = 8;
    r.mem()->bytes_per_frame = 4096;
    r.mem()->format = RF_FORMAT_FLOAT64;
    std::vector<float> in(2 * 2000, 0.25f), out(2 * 2000);
    for (int i = 0; i < 20; i++) {
        rf_ring_write(&ring, in.data(), 2000);
        rf_ring_read(&ring, out.data(), 2000);
    }
    RF_CHECK(out[0] == 0.25f);
}

RF_TEST(ring_resyncs_after_index_corruption) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);
    RFRing ring{};
    RF_CHECK(rf_ring_attach(&ring, r.mem(), r.size()) == RF_VALIDATE_OK);
    std::vector<float> buf(2 * 100, 1.0f);
    // write - read far beyond capacity: reader clamps to capacity, stays in range.
    atomic_store(&r.mem()->write_index, 1000000);
    atomic_store(&r.mem()->read_index, 5);
    RF_CHECK(rf_ring_used(&ring) == ring.capacity);
    RF_CHECK(rf_ring_read(&ring, buf.data(), 100) == 100);
    RF_CHECK(atomic_load(&r.mem()->read_index) == 1000000 - ring.capacity + 100);
    // read > write: writer treats ring as full (no write), reader sees nothing.
    atomic_store(&r.mem()->write_index, 10);
    atomic_store(&r.mem()->read_index, 50);
    RF_CHECK(rf_ring_used(&ring) == 0);
    RF_CHECK(rf_ring_write(&ring, buf.data(), 100) == 0);
    RF_CHECK(rf_ring_read(&ring, buf.data(), 100) == 0);
}

// Concurrent producer/consumer with random block sizes. Each frame carries a
// sequence number; because the producer only advances its sequence by the
// frames actually accepted, the consumer must see a perfectly contiguous
// sequence with identical channels (no torn or duplicated frames).
RF_TEST(ring_spsc_stress_contiguous_sequence) {
    OwnedRing r(48000, 2, RF_FORMAT_FLOAT32, 20);
    RFRing prod{}, cons{};
    RF_CHECK(rf_ring_attach(&prod, r.mem(), r.size()) == RF_VALIDATE_OK);
    RF_CHECK(rf_ring_attach(&cons, r.mem(), r.size()) == RF_VALIDATE_OK);
    constexpr uint32_t kTotal = 3'000'000;
    constexpr uint32_t kMod = 1u << 22;  // exactly representable in float
    std::atomic<bool> failed{false};

    std::thread producer([&] {
        std::mt19937 rng(1);
        std::vector<float> block(2 * 1024);
        uint32_t seq = 0;
        while (seq < kTotal && !failed.load()) {
            const uint32_t n = 1 + rng() % 1024;
            for (uint32_t i = 0; i < n; i++) {
                const float v = static_cast<float>((seq + i) % kMod);
                block[2 * i] = v;
                block[2 * i + 1] = v;
            }
            seq += rf_ring_write(&prod, block.data(), n);
            if (rng() % 8 == 0) std::this_thread::yield();
        }
    });

    std::mt19937 rng(2);
    std::vector<float> L(1024), R(1024);
    float* outs[2] = {L.data(), R.data()};
    uint32_t expect = 0;
    while (expect < kTotal) {
        const uint32_t n = 1 + rng() % 1024;
        const uint32_t got = rf_ring_read_planar(&cons, outs, 2, n);
        for (uint32_t i = 0; i < got; i++) {
            const float want = static_cast<float>(expect % kMod);
            if (L[i] != want || R[i] != want) {
                failed.store(true);
                break;
            }
            expect++;
        }
        if (failed.load()) break;
        if (got == 0) std::this_thread::yield();
    }
    producer.join();
    RF_CHECK_MSG(!failed.load(), "sequence broken at frame %u", expect);
    RF_CHECK(expect >= kTotal);
    RF_CHECK(atomic_load(&r.mem()->total_frames_read) == expect);
}
