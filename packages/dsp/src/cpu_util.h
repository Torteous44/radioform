/**
 * @file cpu_util.h
 * @brief CPU-specific utilities and optimizations
 */

#ifndef RADIOFORM_CPU_UTIL_H
#define RADIOFORM_CPU_UTIL_H

#include <cstdint>
#include <cmath>

// Include platform-specific headers at file scope
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    #include <xmmintrin.h>  // SSE
    #include <pmmintrin.h>  // SSE3 for DAZ
#endif

namespace radioform {

/**
 * @brief Raw floating-point control register state for the current thread.
 *
 * FTZ/DAZ (x86 MXCSR) and FZ (ARM FPCR/FPSCR) are per-thread state.  The
 * process functions save this state on entry, enable denormal suppression for
 * the duration of the call, and restore the caller's exact state on exit so
 * that host threads are never permanently modified.
 */
struct FpControlState {
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    uint32_t value;
#elif defined(__aarch64__) || defined(__arm64__) || defined(_M_ARM64)
    uint64_t value;
#elif defined(__arm__) || defined(_M_ARM)
    uint32_t value;
#else
    uint32_t value;
#endif
};

/**
 * @brief Read the current thread's FP control register state.
 */
inline FpControlState get_fp_control_state() {
    FpControlState state{};
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    state.value = static_cast<uint32_t>(_mm_getcsr());
#elif defined(__aarch64__) || defined(__arm64__) || defined(_M_ARM64)
    __asm__ __volatile__("mrs %0, fpcr" : "=r"(state.value));
#elif defined(__arm__) || defined(_M_ARM)
    __asm__ __volatile__("vmrs %0, fpscr" : "=r"(state.value));
#endif
    return state;
}

/**
 * @brief Restore a previously captured FP control register state.
 */
inline void set_fp_control_state(FpControlState state) {
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    _mm_setcsr(state.value);
#elif defined(__aarch64__) || defined(__arm64__) || defined(_M_ARM64)
    __asm__ __volatile__("msr fpcr, %0" :: "r"(state.value));
#elif defined(__arm__) || defined(_M_ARM)
    __asm__ __volatile__("vmsr fpscr, %0" :: "r"(state.value));
#else
    (void)state;
#endif
}

/**
 * @brief Check whether denormal suppression is enabled in an FP control state.
 */
inline bool fp_state_has_ftz(const FpControlState& state) {
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    // FTZ bit 15 and DAZ bit 6
    return (state.value & (1u << 15)) != 0 && (state.value & (1u << 6)) != 0;
#elif defined(__aarch64__) || defined(__arm64__) || defined(_M_ARM64)
    return (state.value & (1ull << 24)) != 0;
#elif defined(__arm__) || defined(_M_ARM)
    return (state.value & (1u << 24)) != 0;
#else
    return false;
#endif
}

/**
 * @brief Enable denormal (subnormal) suppression for performance
 *
 * Denormal numbers (very small floats near zero) can cause 10-100x
 * performance degradation on some CPUs. This function enables hardware
 * flush-to-zero (FTZ) and denormals-are-zero (DAZ) modes.
 *
 * @note This affects the current thread only
 * @note Call this once at audio thread initialization, or let the process
 *       functions enable/restore it automatically per call
 */
inline void enable_denormal_suppression() {
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    // x86/x86_64: Use SSE control register
    // Flush-to-zero (FTZ): underflow results become zero
    _MM_SET_FLUSH_ZERO_MODE(_MM_FLUSH_ZERO_ON);

    // Denormals-are-zero (DAZ): denormal inputs treated as zero
    _MM_SET_DENORMALS_ZERO_MODE(_MM_DENORMALS_ZERO_ON);

#elif defined(__aarch64__) || defined(__arm64__) || defined(_M_ARM64)
    // ARM64/AArch64: Use FPCR register
    // FZ bit (bit 24): Flush-to-zero mode
    uint64_t fpcr;
    __asm__ __volatile__("mrs %0, fpcr" : "=r"(fpcr));
    fpcr |= (1ull << 24);  // Enable FZ
    __asm__ __volatile__("msr fpcr, %0" :: "r"(fpcr));

#elif defined(__arm__) || defined(_M_ARM)
    // ARM32: Use FPSCR register
    uint32_t fpscr;
    __asm__ __volatile__("vmrs %0, fpscr" : "=r"(fpscr));
    fpscr |= (1u << 24);  // Enable FZ
    __asm__ __volatile__("vmsr fpscr, %0" :: "r"(fpscr));

#endif
    // If platform not recognized, do nothing (graceful degradation)
}

/**
 * @brief Disable denormal suppression (restore normal IEEE 754 behavior)
 */
inline void disable_denormal_suppression() {
#if defined(__x86_64__) || defined(_M_X64) || defined(__i386__) || defined(_M_IX86)
    _MM_SET_FLUSH_ZERO_MODE(_MM_FLUSH_ZERO_OFF);
    _MM_SET_DENORMALS_ZERO_MODE(_MM_DENORMALS_ZERO_OFF);

#elif defined(__aarch64__) || defined(__arm64__) || defined(_M_ARM64)
    uint64_t fpcr;
    __asm__ __volatile__("mrs %0, fpcr" : "=r"(fpcr));
    fpcr &= ~(1ull << 24);  // Disable FZ
    __asm__ __volatile__("msr fpcr, %0" :: "r"(fpcr));

#elif defined(__arm__) || defined(_M_ARM)
    uint32_t fpscr;
    __asm__ __volatile__("vmrs %0, fpscr" : "=r"(fpscr));
    fpscr &= ~(1u << 24);  // Disable FZ
    __asm__ __volatile__("vmsr fpscr, %0" :: "r"(fpscr));

#endif
}

/**
 * @brief RAII guard: enable denormal suppression for this scope and restore
 *        the caller's exact FP control state on destruction.
 *
 * Cheap: only reads/writes one control register on entry and exit.
 */
class ScopedDenormalSuppression {
public:
    ScopedDenormalSuppression() : saved_(get_fp_control_state()) {
        enable_denormal_suppression();
    }

    ~ScopedDenormalSuppression() {
        set_fp_control_state(saved_);
    }

    ScopedDenormalSuppression(const ScopedDenormalSuppression&) = delete;
    ScopedDenormalSuppression& operator=(const ScopedDenormalSuppression&) = delete;

private:
    FpControlState saved_;
};

/**
 * @brief Add tiny DC offset to prevent denormals in feedback loops
 *
 * This is an alternative/complement to FTZ/DAZ - injects a tiny
 * constant to prevent filter state from collapsing to denormals.
 *
 * @param value Input value
 * @return Value with tiny offset added (< -300dB, inaudible)
 */
inline float denormal_offset(float value) {
    // 1e-20f is ~-400dB, completely inaudible but prevents denormals
    static constexpr float offset = 1.0e-20f;
    return value + offset;
}

/**
 * @brief Fast approximation of exp(x) for x <= 0
 *
 * Used for per-call meter/statistics decay where exact libm accuracy is not
 * needed.  Avoids a libm exp() call in the realtime path.
 */
inline float fast_exp_negative(float x) {
    if (x <= -87.0f) return 0.0f;
    // exp(x) = 2^(x * log2(e))
    const float z = x * 1.4426950408889634f;
    int i = static_cast<int>(z);
    if (static_cast<float>(i) > z) {
        --i;
    }
    const float f = z - static_cast<float>(i);  // in [0, 1)
    // Degree-5 polynomial for 2^f on [0, 1), max relative error ~1e-6
    const float p = 1.0f + f * (0.6931471805599453f +
                    f * (0.2402265069591007f +
                    f * (0.05550410866482158f +
                    f * (0.009618129107628477f +
                    f * 0.0013333558146428443f))));
    const int exponent = i + 127;
    if (exponent <= 0) return 0.0f;
    if (exponent >= 255) return p;  // shouldn't happen for x <= 0
    union {
        uint32_t u;
        float f;
    } scale;
    scale.u = static_cast<uint32_t>(exponent) << 23;
    return p * scale.f;
}

} // namespace radioform

#endif // RADIOFORM_CPU_UTIL_H
