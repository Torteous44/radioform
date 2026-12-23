#ifndef RF_HOST_SUPPORT_H
#define RF_HOST_SUPPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>

#include "RFSharedAudio.h"

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
// Realtime-safe render target publication / reclamation
// ============================================================================
//
// Swift lacks C atomics on macOS 13, so the render-thread handshake lives here.
// The host main thread publishes a target (or NULL) together with a monotonically
// increasing generation. The render thread calls rf_render_state_begin() at the
// start of every callback, which loads the current generation and target and
// acknowledges the generation it observed. Retired mappings may only be
// unmapped once the observed generation is strictly newer than the retired
// target's generation (or the audio unit is stopped).

typedef struct RFRenderTarget {
    RFRing ring;                // validated ring snapshot
    uint64_t generation;        // generation at which this target was published
    RFSharedAudio* raw_memory;  // mmap base address
    size_t raw_size;            // mmap size in bytes
} RFRenderTarget;

typedef struct RFRenderState {
    _Atomic(uintptr_t) target;              // RFRenderTarget* or 0
    _Atomic(uint64_t) published_generation; // generation of the latest publication
    _Atomic(uint64_t) observed_generation;  // generation acknowledged by render thread
    _Atomic(uint64_t) rendered_callbacks;   // number of render callbacks begun
} RFRenderState;

static inline void rf_render_state_init(RFRenderState* state) {
    atomic_store_explicit(&state->target, 0, memory_order_relaxed);
    atomic_store_explicit(&state->published_generation, 0, memory_order_relaxed);
    atomic_store_explicit(&state->observed_generation, 0, memory_order_relaxed);
    atomic_store_explicit(&state->rendered_callbacks, 0, memory_order_relaxed);
}

static inline void rf_render_state_publish(RFRenderState* state,
                                           RFRenderTarget* target,
                                           uint64_t generation) {
    // Publish target first, then generation (release). Readers load generation
    // first (acquire), then target; a newer generation always implies the
    // matching target is visible. An older generation with a newer target is
    // harmless (conservative acknowledgement).
    atomic_store_explicit(&state->target, (uintptr_t)target, memory_order_release);
    atomic_store_explicit(&state->published_generation, generation, memory_order_release);
}

// Render-thread entry point: acknowledges the generation observed at the start
// of this callback and returns the target to read (may be NULL -> silence).
static inline RFRenderTarget* rf_render_state_begin(RFRenderState* state) {
    const uint64_t gen = atomic_load_explicit(&state->published_generation, memory_order_acquire);
    const uintptr_t target = atomic_load_explicit(&state->target, memory_order_acquire);
    atomic_store_explicit(&state->observed_generation, gen, memory_order_release);
    atomic_fetch_add_explicit(&state->rendered_callbacks, 1, memory_order_relaxed);
    return (RFRenderTarget*)target;
}

static inline uint64_t rf_render_state_observed_generation(RFRenderState* state) {
    return atomic_load_explicit(&state->observed_generation, memory_order_acquire);
}

static inline uint64_t rf_render_state_published_generation(RFRenderState* state) {
    return atomic_load_explicit(&state->published_generation, memory_order_acquire);
}

static inline uint64_t rf_render_state_rendered_callbacks(RFRenderState* state) {
    return atomic_load_explicit(&state->rendered_callbacks, memory_order_relaxed);
}

// True once the render thread has acknowledged a publication newer than `generation`.
static inline bool rf_render_state_observed_newer_than(RFRenderState* state, uint64_t generation) {
    return atomic_load_explicit(&state->observed_generation, memory_order_acquire) > generation;
}

static inline bool rf_ring_attach_checked(RFRing* ring, RFSharedAudio* mem, size_t mapped_size) {
    return rf_ring_attach(ring, mem, mapped_size) == RF_VALIDATE_OK;
}

static inline uint32_t rf_render_target_read_planar(RFRenderTarget* target,
                                                    float* left,
                                                    float* right,
                                                    uint32_t num_frames) {
    float* outputs[2] = {left, right};
    return rf_ring_read_planar(&target->ring, outputs, 2, num_frames);
}

static inline uint32_t rf_render_target_read_interleaved(RFRenderTarget* target,
                                                         float* output,
                                                         uint32_t num_frames) {
    return rf_ring_read(&target->ring, output, num_frames);
}

// ============================================================================
// Secure shared-memory file creation (0600 + ACL for _coreaudiod)
// ============================================================================

// Creates `path` with mode 0600 using O_CREAT|O_EXCL|O_NOFOLLOW|O_RDWR.
// If `path` already exists as a regular file owned by the current user it is
// unlinked first; symlinks, directories, or foreign-owned files are refused.
// Adds a macOS ACL entry granting `_coreaudiod` read+write data. If the ACL
// cannot be applied the file is removed and creation fails.
// Returns an open file descriptor (caller closes) or -1 with a message in err_buf.
int rf_create_secure_shm_file(const char* path, char* err_buf, size_t err_buf_size);

// Returns 1 if `path` has an ACL EXTENDED_ALLOW entry for `username` containing
// READ_DATA and WRITE_DATA, 0 if not, -1 on error.
int rf_file_has_rw_acl_for_user(const char* path, const char* username);

// ============================================================================
// Darwin notification center wrapper (blocks are not exposed to Swift)
// ============================================================================

typedef void (*rf_notify_callback_t)(void* context);

// Registers `callback` for Darwin notifications named `name`, delivered on
// `queue` (an opaque dispatch_queue_t bridged from Swift). Returns 0 on success.
int rf_notify_register_dispatch(const char* name,
                                int* out_token,
                                void* queue,
                                rf_notify_callback_t callback,
                                void* context);

void rf_notify_cancel(int token);

// ============================================================================
// Allocation counter for realtime-safety tests
// ============================================================================

void rf_malloc_counter_start(void);
void rf_malloc_counter_stop(void);
uint64_t rf_malloc_counter_value(void);

#ifdef __cplusplus
}
#endif

#endif // RF_HOST_SUPPORT_H
