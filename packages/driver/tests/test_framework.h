// Minimal self-registering test framework for the driver tests.
#pragma once

#include <cmath>
#include <cstdio>
#include <functional>
#include <string>
#include <vector>

namespace rft {

struct TestCase {
    const char* name;
    void (*fn)();
};

inline std::vector<TestCase>& Registry() {
    static std::vector<TestCase> tests;
    return tests;
}

inline int& FailureCount() {
    static int failures = 0;
    return failures;
}

struct Registrar {
    Registrar(const char* name, void (*fn)()) { Registry().push_back({name, fn}); }
};

}  // namespace rft

#define RF_TEST(name)                                              \
    static void rf_test_##name();                                  \
    static ::rft::Registrar rf_registrar_##name(#name, rf_test_##name); \
    static void rf_test_##name()

#define RF_CHECK(cond)                                                              \
    do {                                                                            \
        if (!(cond)) {                                                              \
            std::fprintf(stderr, "    FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            ::rft::FailureCount()++;                                                \
            return;                                                                 \
        }                                                                           \
    } while (0)

#define RF_CHECK_MSG(cond, ...)                                                     \
    do {                                                                            \
        if (!(cond)) {                                                              \
            std::fprintf(stderr, "    FAIL %s:%d: %s: ", __FILE__, __LINE__, #cond);  \
            std::fprintf(stderr, __VA_ARGS__);                                      \
            std::fprintf(stderr, "\n");                                             \
            ::rft::FailureCount()++;                                                \
            return;                                                                 \
        }                                                                           \
    } while (0)

#define RF_CHECK_NEAR(a, b, eps)                                                     \
    do {                                                                            \
        const double rf_a_ = (a), rf_b_ = (b), rf_e_ = (eps);                       \
        if (!(std::fabs(rf_a_ - rf_b_) <= rf_e_)) {                                 \
            std::fprintf(stderr, "    FAIL %s:%d: %s=%g vs %s=%g (eps %g)\n",       \
                         __FILE__, __LINE__, #a, rf_a_, #b, rf_b_, rf_e_);          \
            ::rft::FailureCount()++;                                                \
            return;                                                                 \
        }                                                                           \
    } while (0)

// Prints a measured value so test output documents behaviour.
#define RF_NOTE(...) do { std::printf("    note: "); std::printf(__VA_ARGS__); std::printf("\n"); } while (0)
