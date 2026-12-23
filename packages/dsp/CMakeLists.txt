cmake_minimum_required(VERSION 3.20)
project(radioform_dsp VERSION 1.0.0 LANGUAGES C CXX)

# C++ standard
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# C standard
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

# Build type
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

# Sanitizer option: "" (off), "thread", or "address"
set(RADIOFORM_SANITIZE "" CACHE STRING "Build with sanitizer: empty, thread, or address")
set_property(CACHE RADIOFORM_SANITIZE PROPERTY STRINGS "" thread address)

# Compiler flags
# Release uses explicit safe flags instead of -ffast-math:
# -ffast-math enables reassociation/reciprocal/contract transformations that can
# change filter numerics and break NaN/Inf handling.  -O3 -fno-math-errno keeps
# IEEE semantics for the DSP math.
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    add_compile_options(
        -Wall
        -Wextra
        -Wpedantic
        -Wno-unused-parameter
        $<$<CONFIG:Release>:-O3>
        $<$<CONFIG:Release>:-fno-math-errno>
        $<$<CONFIG:Debug>:-g>
        $<$<CONFIG:Debug>:-O0>
    )

    if(RADIOFORM_SANITIZE)
        string(TOLOWER "${RADIOFORM_SANITIZE}" _rf_sanitize_lower)
        if(_rf_sanitize_lower STREQUAL "thread" OR _rf_sanitize_lower STREQUAL "tsan")
            set(_rf_san_flags -fsanitize=thread -fno-omit-frame-pointer -g)
        elseif(_rf_sanitize_lower STREQUAL "address" OR _rf_sanitize_lower STREQUAL "asan")
            set(_rf_san_flags -fsanitize=address -fno-omit-frame-pointer -g)
        else()
            message(FATAL_ERROR "Unknown RADIOFORM_SANITIZE='${RADIOFORM_SANITIZE}' (use empty, thread, or address)")
        endif()
        add_compile_options(${_rf_san_flags})
        add_link_options(${_rf_san_flags})
        add_compile_definitions(RADIOFORM_SANITIZED=1)
    endif()
endif()

# macOS specific: build universal binary (arm64 + x86_64)
if(APPLE)
    if(NOT CMAKE_OSX_ARCHITECTURES)
        set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Build architectures" FORCE)
    endif()
    set(CMAKE_OSX_DEPLOYMENT_TARGET "13.0" CACHE STRING "Minimum macOS version" FORCE)
    message(STATUS "Building for macOS architectures: ${CMAKE_OSX_ARCHITECTURES}")

    # Per-architecture optimization flags using Apple Clang's -Xarch_ prefix
    add_compile_options(-Xarch_arm64 -mcpu=apple-m1)
    add_compile_options(-Xarch_x86_64 -msse4.2)
endif()

# ============================================================================
# Radioform DSP Library
# ============================================================================

# Public headers
set(PUBLIC_HEADERS
    include/radioform_types.h
    include/radioform_dsp.h
)

# Source files
set(SOURCES
    src/engine.cpp
    src/biquad.cpp
    src/smoothing.cpp
    src/preset.cpp
    src/limiter.cpp
    src/version.cpp
)

# Create static library
add_library(radioform_dsp STATIC
    ${SOURCES}
    ${PUBLIC_HEADERS}
)

# Include directories
target_include_directories(radioform_dsp
    PUBLIC
        $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
        $<INSTALL_INTERFACE:include>
    PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/src
)

# Compiler definitions
target_compile_definitions(radioform_dsp PRIVATE
    RADIOFORM_DSP_VERSION="${PROJECT_VERSION}"
)

# Platform-specific settings
if(APPLE)
    # Link Accelerate framework for optimized math
    target_link_libraries(radioform_dsp PRIVATE "-framework Accelerate")
endif()

# ============================================================================
# Testing
# ============================================================================

option(BUILD_TESTS "Build unit tests" ON)

if(BUILD_TESTS)
    enable_testing()
    add_subdirectory(tests)
endif()

# ============================================================================
# Objective-C++ Bridge (macOS/iOS)
# ============================================================================

option(BUILD_BRIDGE "Build Objective-C++ bridge for Swift (unused legacy bridge)" OFF)

if(BUILD_BRIDGE AND APPLE)
    add_subdirectory(bridge)
endif()

# ============================================================================
# Tools
# ============================================================================

option(BUILD_TOOLS "Build command-line tools" ON)

if(BUILD_TOOLS)
    add_subdirectory(tools)
endif()

# ============================================================================
# Installation (optional)
# ============================================================================

install(TARGETS radioform_dsp
    LIBRARY DESTINATION lib
    ARCHIVE DESTINATION lib
)

install(FILES ${PUBLIC_HEADERS}
    DESTINATION include/radioform
)

# ============================================================================
# Summary
# ============================================================================

message(STATUS "")
message(STATUS "Radioform DSP Configuration:")
message(STATUS "  Version: ${PROJECT_VERSION}")
message(STATUS "  Build type: ${CMAKE_BUILD_TYPE}")
message(STATUS "  C++ standard: ${CMAKE_CXX_STANDARD}")
message(STATUS "  Build tests: ${BUILD_TESTS}")
message(STATUS "  Sanitizer: ${RADIOFORM_SANITIZE}")
if(APPLE)
    message(STATUS "  macOS architectures: ${CMAKE_OSX_ARCHITECTURES}")
    message(STATUS "  macOS deployment target: ${CMAKE_OSX_DEPLOYMENT_TARGET}")
    message(STATUS "  Build ObjC++ bridge: ${BUILD_BRIDGE}")
endif()
message(STATUS "  Self-contained: RBJ biquad implementation (no external DSP libs)")
message(STATUS "")
