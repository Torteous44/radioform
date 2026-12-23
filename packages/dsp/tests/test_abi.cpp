/**
 * @file test_abi.cpp
 * @brief C++ compile-time ABI layout assertions for public structs
 */

#include "radioform_types.h"
#include <cstddef>
#include <cstdint>

static_assert(sizeof(radioform_band_t) == 20, "radioform_band_t size changed");
static_assert(offsetof(radioform_band_t, frequency_hz) == 0, "band.frequency_hz offset");
static_assert(offsetof(radioform_band_t, gain_db) == 4, "band.gain_db offset");
static_assert(offsetof(radioform_band_t, q_factor) == 8, "band.q_factor offset");
static_assert(offsetof(radioform_band_t, type) == 12, "band.type offset");
static_assert(offsetof(radioform_band_t, enabled) == 16, "band.enabled offset");

static_assert(sizeof(radioform_preset_t) == 280, "radioform_preset_t size changed");
static_assert(offsetof(radioform_preset_t, bands) == 0, "preset.bands offset");
static_assert(offsetof(radioform_preset_t, num_bands) == 200, "preset.num_bands offset");
static_assert(offsetof(radioform_preset_t, preamp_db) == 204, "preset.preamp_db offset");
static_assert(offsetof(radioform_preset_t, limiter_enabled) == 208, "preset.limiter_enabled offset");
static_assert(offsetof(radioform_preset_t, limiter_threshold_db) == 212, "preset.limiter_threshold_db offset");
static_assert(offsetof(radioform_preset_t, name) == 216, "preset.name offset");

static_assert(sizeof(radioform_stats_t) == 32, "radioform_stats_t size changed");
static_assert(offsetof(radioform_stats_t, frames_processed) == 0, "stats.frames_processed offset");
static_assert(offsetof(radioform_stats_t, underrun_count) == 8, "stats.underrun_count offset");
static_assert(offsetof(radioform_stats_t, cpu_load_percent) == 12, "stats.cpu_load_percent offset");
static_assert(offsetof(radioform_stats_t, bypass_active) == 16, "stats.bypass_active offset");
static_assert(offsetof(radioform_stats_t, sample_rate) == 20, "stats.sample_rate offset");
static_assert(offsetof(radioform_stats_t, peak_left_db) == 24, "stats.peak_left_db offset");
static_assert(offsetof(radioform_stats_t, peak_right_db) == 28, "stats.peak_right_db offset");
