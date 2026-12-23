cmake_minimum_required(VERSION 3.20)
project(RadioformDriver VERSION 2.1.1 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Build type
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

# macOS: build universal binary (arm64 + x86_64)
if(APPLE)
    if(NOT CMAKE_OSX_ARCHITECTURES)
        set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Build architectures" FORCE)
    endif()
    set(CMAKE_OSX_DEPLOYMENT_TARGET "13.0" CACHE STRING "Minimum macOS version" FORCE)
    message(STATUS "Building for macOS architectures: ${CMAKE_OSX_ARCHITECTURES}")
endif()

# Compiler flags
set(CMAKE_CXX_FLAGS_RELEASE "-O3 -DNDEBUG")
set(CMAKE_CXX_FLAGS_DEBUG "-O0 -g -fsanitize=address")

# libASPL (vendored under vendor/libASPL)
#
# Build the vendored sources as a local target instead of calling
# add_subdirectory(vendor/libASPL): the upstream CMakeLists runs
# `git describe --tags` at configure time and errors out for shallow submodule
# checkouts that have no tags. Building the checked-in sources directly works
# for pristine submodule checkouts without touching the vendored tree.
set(LIBASPL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/vendor/libASPL")
if(NOT EXISTS "${LIBASPL_DIR}/CMakeLists.txt")
    message(FATAL_ERROR "libASPL submodule is missing. Run: git submodule update --init --recursive")
endif()
file(GLOB LIBASPL_SOURCES CONFIGURE_DEPENDS "${LIBASPL_DIR}/src/*.cpp")
if(NOT LIBASPL_SOURCES)
    message(FATAL_ERROR "No libASPL sources found under ${LIBASPL_DIR}/src")
endif()
add_library(libASPL STATIC ${LIBASPL_SOURCES})
target_include_directories(libASPL PUBLIC "${LIBASPL_DIR}/include")
target_link_libraries(libASPL PUBLIC "-framework CoreFoundation")
target_compile_features(libASPL PUBLIC cxx_std_17)
set_target_properties(libASPL PROPERTIES
    OUTPUT_NAME ASPL
    POSITION_INDEPENDENT_CODE ON
)
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    target_compile_options(libASPL PRIVATE
        -Wall
        -Wextra
        -Wno-invalid-offsetof
        -Wno-unused-parameter
    )
endif()

# Radioform Driver sources
set(DRIVER_SOURCES
    src/Plugin.cpp
)

# Create the driver bundle
add_library(RadioformDriver MODULE ${DRIVER_SOURCES})

target_include_directories(RadioformDriver
    PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/include
        ${CMAKE_CURRENT_SOURCE_DIR}/vendor/libASPL/include
)

target_link_libraries(RadioformDriver
    PRIVATE
        libASPL
        "-framework CoreAudio"
        "-framework CoreFoundation"
        "-framework AudioToolbox"
)

# Bundle properties
set_target_properties(RadioformDriver PROPERTIES
    BUNDLE TRUE
    BUNDLE_EXTENSION "driver"
    MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/Info.plist
    OUTPUT_NAME "RadioformDriver"
)

# Install to /Library/Audio/Plug-Ins/HAL/
# This requires sudo - use install script instead
# install(TARGETS RadioformDriver
#     BUNDLE DESTINATION "/Library/Audio/Plug-Ins/HAL"
# )

message(STATUS "Radioform HAL Driver configured")
message(STATUS "  Build type: ${CMAKE_BUILD_TYPE}")
message(STATUS "  Proxy format: 48 kHz stereo")
message(STATUS "  Install manually to: /Library/Audio/Plug-Ins/HAL/")
