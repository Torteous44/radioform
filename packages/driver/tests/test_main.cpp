#include "test_framework.h"

#include <cstring>

extern "C" int rf_header_c_check(void);

int main(int argc, char** argv) {
    const char* filter = argc > 1 ? argv[1] : nullptr;
    int run = 0;
    int failed = 0;
    for (const auto& t : rft::Registry()) {
        if (filter && !std::strstr(t.name, filter)) continue;
        const int before = rft::FailureCount();
        std::printf("[ RUN  ] %s\n", t.name);
        std::fflush(stdout);
        t.fn();
        run++;
        if (rft::FailureCount() != before) {
            failed++;
            std::printf("[ FAIL ] %s\n", t.name);
        } else {
            std::printf("[  OK  ] %s\n", t.name);
        }
    }
    if (!filter) {
        run++;
        if (rf_header_c_check() != 0) {
            failed++;
            std::printf("[ FAIL ] header_compiles_as_c11_with_same_layout\n");
        } else {
            std::printf("[  OK  ] header_compiles_as_c11_with_same_layout\n");
        }
    }
    std::printf("\n%d tests, %d passed, %d failed\n", run, run - failed, failed);
    return failed == 0 && run > 0 ? 0 : 1;
}
