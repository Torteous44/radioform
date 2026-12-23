#ifndef RF_SHARED_AUDIO_H
#define RF_SHARED_AUDIO_H

/*
 * Radioform shared-memory audio transport (driver -> host).
 *
 * This is the single canonical copy of this header. The host's
 * Sources/CRadioformAudio/include/RFSharedAudio.h is a symlink to it.
 *
 * Threading model: strict single-producer / single-consumer.
 *   - The driver (producer) is the ONLY writer of write_index and the
 *     producer-owned statistics.
 *   - The host (consumer) is the ONLY writer of read_index and the
 *     consumer-owned statistics.
 *   - When the ring is full the producer drops the newest frames (and counts
 *     an overrun). It never touches read_index.
 *
 * Trust model: the mapping is shared between two processes, so neither side
 * may trust geometry fields (capacity, channels, format...) after attach.
 * rf_ring_attach() validates the header against the real mapped size and
 * snapshots the geometry into an RFRing; all ring I/O uses the snapshot, so a
 * corrupted or hostile header can never cause out-of-bounds access.
 */

#include <stdint.h>
#include <stddef.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <time.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__cplusplus) && defined(__clang__)
// _Atomic and flexible array members are C11/C99 features used here as clang
// extensions when this header is included from C++.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc11-extensions"
#pragma clang diagnostic ignored "-Wc99-extensions"
#endif

// Protocol version. Bumped to 3 for the cache-line-separated SPSC layout.
// When changing this, also change RadioformProtocolVersion in packages/driver/Info.plist
// and DriverBundle.requiredProtocolVersion in the app (an app test compares all three).
#define RF_AUDIO_PROTOCOL_VERSION 0x00030000u

// Audio format types
typedef enum {
    RF_FORMAT_FLOAT32 = 0,
    RF_FORMAT_FLOAT64 = 1,
    RF_FORMAT_INT16 = 2,
    RF_FORMAT_INT24 = 3,
    RF_FORMAT_INT32 = 4
} RFAudioFormat;

// Supported nominal sample rates.
static const uint32_t RF_SUPPORTED_SAMPLE_RATES[] = {
    44100, 48000, 88200, 96000, 176400, 192000
};
#define RF_NUM_SAMPLE_RATES 6

// Channel configuration
#define RF_MAX_CHANNELS 8  // Up to 7.1 channel layouts

// Ring buffer duration limits (sample-rate independent).
#define RF_RING_DURATION_MS_MIN 20
#define RF_RING_DURATION_MS_MAX 100
#define RF_RING_DURATION_MS_DEFAULT 100

// Header layout constants. 128 bytes = Apple Silicon cache line (also a
// multiple of the 64-byte Intel line), so producer and consumer indices never
// share a line (no cross-process false sharing).
#define RF_CACHE_LINE 128u
#define RF_HEADER_SIZE 512u

// Calculate frames for given sample rate and duration
static inline uint32_t rf_frames_for_duration(uint32_t sample_rate, uint32_t duration_ms) {
    return (uint32_t)(((uint64_t)sample_rate * (uint64_t)duration_ms) / 1000u);
}

/**
 * Shared memory protocol header plus flexible audio payload.
 * Offsets are fixed and verified by static assertions below.
 */
typedef struct {
    // ===== LINE 0 (offset 0): configuration, immutable after init =====
    uint32_t protocol_version;        // RF_AUDIO_PROTOCOL_VERSION
    uint32_t header_size;             // RF_HEADER_SIZE
    uint32_t sample_rate;             // Nominal sample rate
    uint32_t channels;                // Channel count (1-8)
    uint32_t format;                  // RFAudioFormat enum value
    uint32_t bytes_per_sample;        // Bytes per single sample
    uint32_t bytes_per_frame;         // bytes_per_sample * channels
    uint32_t ring_capacity_frames;    // Total frames in ring buffer
    uint32_t ring_duration_ms;        // Duration in milliseconds
    uint32_t driver_capabilities;     // Bit flags for driver features
    uint32_t host_capabilities;       // Bit flags for host features
    uint32_t _pad0;
    uint64_t creation_timestamp;      // Unix timestamp
    _Atomic uint64_t format_change_counter;
    uint8_t _pad_line0[RF_CACHE_LINE - 64];

    // ===== LINE 1 (offset 128): producer (driver) owned =====
    _Atomic uint64_t write_index;           // Producer write position (frames)
    _Atomic uint64_t total_frames_written;
    _Atomic uint64_t overrun_count;         // Times frames were dropped (ring full)
    _Atomic uint64_t driver_heartbeat;      // Incremented by driver write callbacks
    _Atomic uint32_t driver_connected;      // 1 if driver is connected
    uint32_t _pad1;
    uint8_t _pad_line1[RF_CACHE_LINE - 40];

    // ===== LINE 2 (offset 256): consumer (host) owned =====
    _Atomic uint64_t read_index;            // Consumer read position (frames)
    _Atomic uint64_t total_frames_read;
    _Atomic uint64_t underrun_count;
    _Atomic uint64_t format_mismatch_count;
    _Atomic uint64_t host_heartbeat;        // Incremented by host heartbeat timer
    _Atomic uint32_t host_connected;        // 1 if host is connected
    uint32_t _pad2;
    uint8_t _pad_line2[RF_CACHE_LINE - 48];

    // ===== LINE 3 (offset 384): reserved for forward-compatible growth =====
    uint8_t _reserved[RF_CACHE_LINE];

    // ===== RING BUFFER DATA (offset 512) =====
    // Interleaved audio, ring_capacity_frames * bytes_per_frame bytes.
    uint8_t audio_data[];
} RFSharedAudio;

#ifdef __cplusplus
#define RF_STATIC_ASSERT(c, m) static_assert(c, m)
#else
#define RF_STATIC_ASSERT(c, m) _Static_assert(c, m)
#endif
RF_STATIC_ASSERT(sizeof(RFSharedAudio) == RF_HEADER_SIZE, "RFSharedAudio header must be 512 bytes");
RF_STATIC_ASSERT(offsetof(RFSharedAudio, write_index) == 128, "write_index must start cache line 1");
RF_STATIC_ASSERT(offsetof(RFSharedAudio, read_index) == 256, "read_index must start cache line 2");
RF_STATIC_ASSERT(offsetof(RFSharedAudio, _reserved) == 384, "reserved must start cache line 3");
RF_STATIC_ASSERT(offsetof(RFSharedAudio, audio_data) == 512, "audio_data must start at 512");

// Capability flags
#define RF_CAP_MULTI_SAMPLE_RATE    (1u << 0)
#define RF_CAP_MULTI_FORMAT         (1u << 1)
#define RF_CAP_MULTI_CHANNEL        (1u << 2)
#define RF_CAP_SAMPLE_RATE_CONVERT  (1u << 3)
#define RF_CAP_FORMAT_CONVERT       (1u << 4)
#define RF_CAP_AUTO_RECONNECT       (1u << 5)
#define RF_CAP_HEARTBEAT_MONITOR    (1u << 6)

/** Bytes per sample for a raw format code (0 for an unknown format). Takes
 *  uint32_t so untrusted header values never become invalid enum values. */
static inline uint32_t rf_bytes_per_sample_code(uint32_t format) {
    switch (format) {
        case RF_FORMAT_FLOAT32: return 4;
        case RF_FORMAT_FLOAT64: return 8;
        case RF_FORMAT_INT16:   return 2;
        case RF_FORMAT_INT24:   return 3;
        case RF_FORMAT_INT32:   return 4;
        default:                return 0;
    }
}

/** Bytes per sample for a format (0 for an unknown format). */
static inline uint32_t rf_bytes_per_sample(RFAudioFormat format) {
    return rf_bytes_per_sample_code((uint32_t)format);
}

/** Check if sample rate is supported */
static inline bool rf_is_sample_rate_supported(uint32_t sample_rate) {
    for (int i = 0; i < RF_NUM_SAMPLE_RATES; i++) {
        if (RF_SUPPORTED_SAMPLE_RATES[i] == sample_rate) {
            return true;
        }
    }
    return false;
}

/** Total size needed for shared memory (computed in size_t; no overflow). */
static inline size_t rf_shared_audio_size(uint32_t capacity_frames,
                                          uint32_t channels,
                                          uint32_t bytes_per_sample) {
    return sizeof(RFSharedAudio) +
           (size_t)capacity_frames * (size_t)channels * (size_t)bytes_per_sample;
}

/**
 * Initialize shared memory with format specification.
 * Returns false (and leaves memory untouched) for invalid parameters.
 */
static inline bool rf_shared_audio_init(
    RFSharedAudio* mem,
    uint32_t sample_rate,
    uint32_t channels,
    RFAudioFormat format,
    uint32_t duration_ms)
{
    const uint32_t bps = rf_bytes_per_sample_code((uint32_t)format);
    if (!mem || bps == 0 || !rf_is_sample_rate_supported(sample_rate) ||
        channels == 0 || channels > RF_MAX_CHANNELS ||
        duration_ms < RF_RING_DURATION_MS_MIN || duration_ms > RF_RING_DURATION_MS_MAX) {
        return false;
    }

    memset(mem, 0, sizeof(RFSharedAudio));

    mem->protocol_version = RF_AUDIO_PROTOCOL_VERSION;
    mem->header_size = (uint32_t)sizeof(RFSharedAudio);
    mem->sample_rate = sample_rate;
    mem->channels = channels;
    mem->format = (uint32_t)format;
    mem->bytes_per_sample = bps;
    mem->bytes_per_frame = bps * channels;
    mem->ring_capacity_frames = rf_frames_for_duration(sample_rate, duration_ms);
    mem->ring_duration_ms = duration_ms;
    mem->driver_capabilities =
        RF_CAP_MULTI_SAMPLE_RATE | RF_CAP_MULTI_FORMAT | RF_CAP_MULTI_CHANNEL |
        RF_CAP_FORMAT_CONVERT | RF_CAP_AUTO_RECONNECT | RF_CAP_HEARTBEAT_MONITOR;
    mem->creation_timestamp = (uint64_t)time(NULL);

    atomic_store_explicit(&mem->format_change_counter, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->write_index, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->total_frames_written, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->overrun_count, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->driver_heartbeat, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->driver_connected, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->read_index, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->total_frames_read, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->underrun_count, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->format_mismatch_count, 0, memory_order_relaxed);
    atomic_store_explicit(&mem->host_heartbeat, 0, memory_order_relaxed);
    // Host creates the memory; publish everything above with release.
    atomic_store_explicit(&mem->host_connected, 1, memory_order_release);
    return true;
}

typedef enum {
    RF_VALIDATE_OK = 0,
    RF_VALIDATE_NULL = 1,
    RF_VALIDATE_TOO_SMALL = 2,
    RF_VALIDATE_PROTOCOL = 3,
    RF_VALIDATE_HEADER_SIZE = 4,
    RF_VALIDATE_SAMPLE_RATE = 5,
    RF_VALIDATE_CHANNELS = 6,
    RF_VALIDATE_FORMAT = 7,
    RF_VALIDATE_GEOMETRY = 8
} RFValidateResult;

/**
 * Validate a header against the number of bytes actually available
 * (file size / mapped size). Only reads header fields.
 */
static inline RFValidateResult rf_shared_audio_validate(const RFSharedAudio* mem, size_t available_size) {
    if (!mem) return RF_VALIDATE_NULL;
    if (available_size < sizeof(RFSharedAudio)) return RF_VALIDATE_TOO_SMALL;
    if (mem->protocol_version != RF_AUDIO_PROTOCOL_VERSION) return RF_VALIDATE_PROTOCOL;
    if (mem->header_size != sizeof(RFSharedAudio)) return RF_VALIDATE_HEADER_SIZE;
    if (!rf_is_sample_rate_supported(mem->sample_rate)) return RF_VALIDATE_SAMPLE_RATE;
    if (mem->channels == 0 || mem->channels > RF_MAX_CHANNELS) return RF_VALIDATE_CHANNELS;
    const uint32_t bps = rf_bytes_per_sample_code(mem->format);
    if (bps == 0 || mem->bytes_per_sample != bps) return RF_VALIDATE_FORMAT;
    if (mem->bytes_per_frame != bps * mem->channels) return RF_VALIDATE_GEOMETRY;
    const uint32_t max_frames = rf_frames_for_duration(mem->sample_rate, RF_RING_DURATION_MS_MAX);
    if (mem->ring_capacity_frames == 0 || mem->ring_capacity_frames > max_frames) return RF_VALIDATE_GEOMETRY;
    if (rf_shared_audio_size(mem->ring_capacity_frames, mem->channels, bps) > available_size) {
        return RF_VALIDATE_GEOMETRY;
    }
    return RF_VALIDATE_OK;
}

static inline const char* rf_validate_result_string(RFValidateResult r) {
    switch (r) {
        case RF_VALIDATE_OK: return "ok";
        case RF_VALIDATE_NULL: return "null";
        case RF_VALIDATE_TOO_SMALL: return "too small";
        case RF_VALIDATE_PROTOCOL: return "protocol mismatch";
        case RF_VALIDATE_HEADER_SIZE: return "header size mismatch";
        case RF_VALIDATE_SAMPLE_RATE: return "unsupported sample rate";
        case RF_VALIDATE_CHANNELS: return "invalid channel count";
        case RF_VALIDATE_FORMAT: return "invalid format";
        case RF_VALIDATE_GEOMETRY: return "invalid ring geometry";
        default: return "unknown";
    }
}

/**
 * Snapshot of validated ring geometry. All ring I/O goes through this, so
 * later modifications of the shared header cannot cause out-of-bounds access.
 */
typedef struct {
    RFSharedAudio* mem;
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t format;
    uint32_t bytes_per_sample;
    uint32_t bytes_per_frame;
    uint32_t capacity;
} RFRing;

static inline RFValidateResult rf_ring_attach(RFRing* ring, RFSharedAudio* mem, size_t mapped_size) {
    if (!ring) return RF_VALIDATE_NULL;
    memset(ring, 0, sizeof(*ring));
    const RFValidateResult r = rf_shared_audio_validate(mem, mapped_size);
    if (r != RF_VALIDATE_OK) return r;
    ring->mem = mem;
    ring->sample_rate = mem->sample_rate;
    ring->channels = mem->channels;
    ring->format = mem->format;
    ring->bytes_per_sample = mem->bytes_per_sample;
    ring->bytes_per_frame = mem->bytes_per_frame;
    ring->capacity = mem->ring_capacity_frames;
    return RF_VALIDATE_OK;
}

static inline bool rf_ring_is_attached(const RFRing* ring) {
    return ring && ring->mem && ring->capacity > 0;
}

/** Frames currently buffered (clamped to capacity). Safe from either side. */
static inline uint32_t rf_ring_used(const RFRing* ring) {
    if (!rf_ring_is_attached(ring)) return 0;
    const uint64_t w = atomic_load_explicit(&ring->mem->write_index, memory_order_acquire);
    const uint64_t r = atomic_load_explicit(&ring->mem->read_index, memory_order_acquire);
    if (w <= r) return 0;
    const uint64_t used = w - r;
    return used > ring->capacity ? ring->capacity : (uint32_t)used;
}

// ---- sample conversion helpers ----

static inline float rf_clampf(float s) {
    // NaN-safe: comparisons with NaN are false, so map NaN to 0.
    if (!(s == s)) return 0.0f;
    return s > 1.0f ? 1.0f : (s < -1.0f ? -1.0f : s);
}

static inline void rf_store_samples(uint32_t format, uint8_t* dest, const float* src, uint32_t count) {
    switch (format) {
        case RF_FORMAT_FLOAT32:
            memcpy(dest, src, (size_t)count * sizeof(float));
            break;
        case RF_FORMAT_FLOAT64: {
            for (uint32_t i = 0; i < count; i++) {
                const double v = (double)src[i];
                memcpy(dest + (size_t)i * 8u, &v, 8);
            }
            break;
        }
        case RF_FORMAT_INT16: {
            for (uint32_t i = 0; i < count; i++) {
                const int16_t v = (int16_t)(rf_clampf(src[i]) * 32767.0f);
                memcpy(dest + (size_t)i * 2u, &v, 2);
            }
            break;
        }
        case RF_FORMAT_INT32: {
            for (uint32_t i = 0; i < count; i++) {
                const int32_t v = (int32_t)((double)rf_clampf(src[i]) * 2147483647.0);
                memcpy(dest + (size_t)i * 4u, &v, 4);
            }
            break;
        }
        case RF_FORMAT_INT24: {
            for (uint32_t i = 0; i < count; i++) {
                const int32_t v = (int32_t)(rf_clampf(src[i]) * 8388607.0f);
                uint8_t* p = dest + (size_t)i * 3u;
                p[0] = (uint8_t)(v & 0xFF);
                p[1] = (uint8_t)((v >> 8) & 0xFF);
                p[2] = (uint8_t)((v >> 16) & 0xFF);
            }
            break;
        }
        default:
            break;
    }
}

static inline float rf_load_sample(uint32_t format, const uint8_t* src, uint32_t index) {
    switch (format) {
        case RF_FORMAT_FLOAT32: { float v; memcpy(&v, src + (size_t)index * 4u, 4); return v; }
        case RF_FORMAT_FLOAT64: { double v; memcpy(&v, src + (size_t)index * 8u, 8); return (float)v; }
        case RF_FORMAT_INT16: { int16_t v; memcpy(&v, src + (size_t)index * 2u, 2); return (float)v / 32768.0f; }
        case RF_FORMAT_INT32: { int32_t v; memcpy(&v, src + (size_t)index * 4u, 4); return (float)((double)v / 2147483648.0); }
        case RF_FORMAT_INT24: {
            const uint8_t* p = src + (size_t)index * 3u;
            int32_t v = (int32_t)((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16));
            if (v & 0x800000) v |= (int32_t)0xFF000000;
            return (float)v / 8388608.0f;
        }
        default: return 0.0f;
    }
}

/**
 * PRODUCER: write interleaved float32 frames (ring->channels per frame).
 * Writes at most the free space; excess (newest) frames are dropped and one
 * overrun is counted. Returns frames written. Never modifies read_index.
 */
static inline uint32_t rf_ring_write(RFRing* ring, const float* input_frames, uint32_t num_frames) {
    if (!rf_ring_is_attached(ring) || !input_frames || num_frames == 0) return 0;
    RFSharedAudio* mem = ring->mem;
    const uint32_t cap = ring->capacity;
    const uint32_t ch = ring->channels;

    const uint64_t w = atomic_load_explicit(&mem->write_index, memory_order_relaxed);
    const uint64_t r = atomic_load_explicit(&mem->read_index, memory_order_acquire);
    const uint64_t used = (w >= r) ? (w - r) : (uint64_t)cap;  // r > w only if corrupted
    const uint32_t free_frames = used >= cap ? 0u : (uint32_t)(cap - used);

    uint32_t n = num_frames;
    if (n > free_frames) {
        n = free_frames;
        atomic_fetch_add_explicit(&mem->overrun_count, 1, memory_order_relaxed);
    }
    if (n == 0) return 0;

    const uint32_t pos = (uint32_t)(w % cap);
    const uint32_t first = (cap - pos) < n ? (cap - pos) : n;
    rf_store_samples(ring->format, &mem->audio_data[(size_t)pos * ring->bytes_per_frame],
                     input_frames, first * ch);
    if (n > first) {
        rf_store_samples(ring->format, &mem->audio_data[0],
                         input_frames + (size_t)first * ch, (n - first) * ch);
    }

    atomic_store_explicit(&mem->write_index, w + n, memory_order_release);
    atomic_fetch_add_explicit(&mem->total_frames_written, n, memory_order_relaxed);
    return n;
}

/** PRODUCER: write `num_frames` of silence. Returns frames written. */
static inline uint32_t rf_ring_write_silence(RFRing* ring, uint32_t num_frames) {
    if (!rf_ring_is_attached(ring) || num_frames == 0) return 0;
    RFSharedAudio* mem = ring->mem;
    const uint32_t cap = ring->capacity;
    const uint64_t w = atomic_load_explicit(&mem->write_index, memory_order_relaxed);
    const uint64_t r = atomic_load_explicit(&mem->read_index, memory_order_acquire);
    const uint64_t used = (w >= r) ? (w - r) : (uint64_t)cap;
    const uint32_t free_frames = used >= cap ? 0u : (uint32_t)(cap - used);
    uint32_t n = num_frames < free_frames ? num_frames : free_frames;
    if (n < num_frames) atomic_fetch_add_explicit(&mem->overrun_count, 1, memory_order_relaxed);
    if (n == 0) return 0;
    const uint32_t pos = (uint32_t)(w % cap);
    const uint32_t first = (cap - pos) < n ? (cap - pos) : n;
    // All supported formats encode silence as zero bytes.
    memset(&mem->audio_data[(size_t)pos * ring->bytes_per_frame], 0, (size_t)first * ring->bytes_per_frame);
    if (n > first) memset(&mem->audio_data[0], 0, (size_t)(n - first) * ring->bytes_per_frame);
    atomic_store_explicit(&mem->write_index, w + n, memory_order_release);
    atomic_fetch_add_explicit(&mem->total_frames_written, n, memory_order_relaxed);
    return n;
}

/** CONSUMER: claim up to num_frames; returns available count and start index. */
static inline uint32_t rf_ring_consumer_begin(RFRing* ring, uint32_t num_frames, uint64_t* out_read_idx) {
    RFSharedAudio* mem = ring->mem;
    const uint64_t r = atomic_load_explicit(&mem->read_index, memory_order_relaxed);
    const uint64_t w = atomic_load_explicit(&mem->write_index, memory_order_acquire);
    uint64_t start = r;
    uint64_t avail = (w >= r) ? (w - r) : 0;
    if (avail > ring->capacity) {
        // Only possible if the header was corrupted; resynchronise to the
        // newest `capacity` frames instead of reading out of range.
        start = w - ring->capacity;
        avail = ring->capacity;
        atomic_fetch_add_explicit(&mem->format_mismatch_count, 1, memory_order_relaxed);
    }
    *out_read_idx = start;
    return avail < num_frames ? (uint32_t)avail : num_frames;
}

static inline void rf_ring_consumer_end(RFRing* ring, uint64_t start, uint32_t frames_read, uint32_t requested) {
    RFSharedAudio* mem = ring->mem;
    if (frames_read < requested) {
        atomic_fetch_add_explicit(&mem->underrun_count, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&mem->read_index, start + frames_read, memory_order_release);
    atomic_fetch_add_explicit(&mem->total_frames_read, frames_read, memory_order_relaxed);
}

/**
 * CONSUMER: read interleaved float32 frames. Frames that are not available
 * are filled with silence. Returns frames actually read from the ring.
 */
static inline uint32_t rf_ring_read(RFRing* ring, float* output_frames, uint32_t num_frames) {
    if (!output_frames || num_frames == 0) return 0;
    if (!rf_ring_is_attached(ring)) {
        return 0;
    }
    const uint32_t ch = ring->channels;
    uint64_t start;
    const uint32_t n = rf_ring_consumer_begin(ring, num_frames, &start);
    const uint32_t cap = ring->capacity;
    const uint32_t pos = (uint32_t)(start % cap);
    const uint32_t first = (cap - pos) < n ? (cap - pos) : n;
    const uint8_t* data = ring->mem->audio_data;

    if (ring->format == RF_FORMAT_FLOAT32) {
        memcpy(output_frames, data + (size_t)pos * ring->bytes_per_frame, (size_t)first * ch * sizeof(float));
        if (n > first) {
            memcpy(output_frames + (size_t)first * ch, data, (size_t)(n - first) * ch * sizeof(float));
        }
    } else {
        const uint8_t* seg = data + (size_t)pos * ring->bytes_per_frame;
        for (uint32_t i = 0; i < first * ch; i++) output_frames[i] = rf_load_sample(ring->format, seg, i);
        for (uint32_t i = 0; i < (n - first) * ch; i++) {
            output_frames[(size_t)first * ch + i] = rf_load_sample(ring->format, data, i);
        }
    }
    if (n < num_frames) {
        memset(output_frames + (size_t)n * ch, 0, (size_t)(num_frames - n) * ch * sizeof(float));
    }
    rf_ring_consumer_end(ring, start, n, num_frames);
    return n;
}

/**
 * CONSUMER: read and deinterleave directly into planar float32 buffers
 * (e.g. an AudioBufferList's non-interleaved channel buffers).
 * outputs[c] receives ring channel c; outputs beyond ring->channels are
 * zero-filled; ring channels beyond num_outputs are dropped. Unavailable
 * frames are zero-filled. Returns frames actually read from the ring.
 */
static inline uint32_t rf_ring_read_planar(RFRing* ring, float* const* outputs, uint32_t num_outputs, uint32_t num_frames) {
    if (!outputs || num_outputs == 0 || num_frames == 0) return 0;
    if (!rf_ring_is_attached(ring)) {
        for (uint32_t c = 0; c < num_outputs; c++) {
            if (outputs[c]) memset(outputs[c], 0, (size_t)num_frames * sizeof(float));
        }
        return 0;
    }
    const uint32_t ch = ring->channels;
    uint64_t start;
    const uint32_t n = rf_ring_consumer_begin(ring, num_frames, &start);
    const uint32_t cap = ring->capacity;
    const uint32_t pos = (uint32_t)(start % cap);
    const uint32_t first = (cap - pos) < n ? (cap - pos) : n;
    const uint8_t* data = ring->mem->audio_data;
    const uint32_t copy_ch = num_outputs < ch ? num_outputs : ch;

    for (uint32_t c = 0; c < num_outputs; c++) {
        float* out = outputs[c];
        if (!out) continue;
        if (c >= copy_ch) {
            memset(out, 0, (size_t)num_frames * sizeof(float));
            continue;
        }
        if (ring->format == RF_FORMAT_FLOAT32) {
            const float* seg = (const float*)(const void*)(data + (size_t)pos * ring->bytes_per_frame);
            for (uint32_t i = 0; i < first; i++) out[i] = seg[(size_t)i * ch + c];
            const float* base = (const float*)(const void*)data;
            for (uint32_t i = first; i < n; i++) out[i] = base[(size_t)(i - first) * ch + c];
        } else {
            const uint8_t* seg = data + (size_t)pos * ring->bytes_per_frame;
            for (uint32_t i = 0; i < first; i++) out[i] = rf_load_sample(ring->format, seg, i * ch + c);
            for (uint32_t i = first; i < n; i++) out[i] = rf_load_sample(ring->format, data, (i - first) * ch + c);
        }
        if (n < num_frames) memset(out + n, 0, (size_t)(num_frames - n) * sizeof(float));
    }
    rf_ring_consumer_end(ring, start, n, num_frames);
    return n;
}

/** Heartbeats */
static inline void rf_update_driver_heartbeat(RFSharedAudio* mem) {
    atomic_fetch_add_explicit(&mem->driver_heartbeat, 1, memory_order_relaxed);
    atomic_store_explicit(&mem->driver_connected, 1, memory_order_relaxed);
}

static inline void rf_update_host_heartbeat(RFSharedAudio* mem) {
    atomic_fetch_add_explicit(&mem->host_heartbeat, 1, memory_order_relaxed);
    atomic_store_explicit(&mem->host_connected, 1, memory_order_relaxed);
}

static inline uint64_t rf_load_host_heartbeat(const RFSharedAudio* mem) {
    return atomic_load_explicit(&mem->host_heartbeat, memory_order_relaxed);
}

static inline uint32_t rf_load_host_connected(const RFSharedAudio* mem) {
    return atomic_load_explicit(&mem->host_connected, memory_order_relaxed);
}

static inline void rf_set_driver_connected(RFSharedAudio* mem, uint32_t connected) {
    atomic_store_explicit(&mem->driver_connected, connected, memory_order_relaxed);
}

static inline void rf_set_host_connected(RFSharedAudio* mem, uint32_t connected) {
    atomic_store_explicit(&mem->host_connected, connected, memory_order_relaxed);
}

#if defined(__cplusplus) && defined(__clang__)
#pragma clang diagnostic pop
#endif

#ifdef __cplusplus
}
#endif

#endif // RF_SHARED_AUDIO_H
