cmake_minimum_required(VERSION 3.20)
project(RadioformDriverTests LANGUAGES C CXX)

# Standalone test project for the driver's realtime building blocks
# (shared-memory ring, resampler, write path, file security). It does not
# need libASPL, so it builds without the vendor submodule.
#
#   cmake -S packages/driver/tests -B packages/driver/tests/build
#   cmake --build packages/driver/tests/build -j
#   ctest --test-dir packages/driver/tests/build --output-on-failure
#
# Sanitizers: -DRF_SANITIZE=address (ASan+UBSan) or -DRF_SANITIZE=thread.

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE RelWithDebInfo)
endif()

set(RF_SANITIZE "" CACHE STRING "Sanitizer to enable: address or thread")

add_executable(radioform_driver_tests
    test_main.cpp
    test_ring.cpp
    test_resampler.cpp
    test_write_path.cpp
    test_shm.cpp
    test_header_c.c
)
target_include_directories(radioform_driver_tests PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${CMAKE_CURRENT_SOURCE_DIR}/../src
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
)
target_compile_options(radioform_driver_tests PRIVATE -Wall -Wextra -Wpedantic -Wno-unused-parameter)
target_link_libraries(radioform_driver_tests PRIVATE "-framework CoreFoundation")

if(RF_SANITIZE STREQUAL "address")
    target_compile_options(radioform_driver_tests PRIVATE -fsanitize=address,undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined)
    target_link_options(radioform_driver_tests PRIVATE -fsanitize=address,undefined)
elseif(RF_SANITIZE STREQUAL "thread")
    target_compile_options(radioform_driver_tests PRIVATE -fsanitize=thread -fno-omit-frame-pointer)
    target_link_options(radioform_driver_tests PRIVATE -fsanitize=thread)
elseif(NOT RF_SANITIZE STREQUAL "")
    message(FATAL_ERROR "RF_SANITIZE must be empty, 'address' or 'thread'")
endif()

enable_testing()
add_test(NAME radioform_driver_tests COMMAND radioform_driver_tests)
set_tests_properties(radioform_driver_tests PROPERTIES TIMEOUT 300)
