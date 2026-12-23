#!/bin/bash
# Master build script for Radioform release builds
# Builds all components as universal binaries (arm64 + x86_64)

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

echo "Building Radioform Release (Universal Binary)"
echo "==============================================="
echo ""

# Function to print section headers
section() {
    echo ""
    echo "----------------------------------------"
    echo "  $1"
    echo "----------------------------------------"
}

verify_universal() {
    local path="$1"
    local label="$2"

    if [ ! -e "$path" ]; then
        echo "ERROR: $label missing at $path" >&2
        exit 1
    fi
    if ! lipo "$path" -verify_arch arm64 x86_64 >/dev/null 2>&1; then
        echo "ERROR: $label is not universal (need arm64 + x86_64): $(lipo -archs "$path" 2>&1 || true)" >&2
        exit 1
    fi
    echo "  OK: $label [$(lipo -archs "$path")]"
}

# Build a Swift package for both architectures and lipo into universal binary
build_swift_universal() {
    local PACKAGE_DIR="$1"
    local PRODUCT_NAME="$2"

    cd "$PACKAGE_DIR"

    echo "  Building arm64..."
    swift build -c release --triple arm64-apple-macosx

    echo "  Building x86_64..."
    swift build -c release --triple x86_64-apple-macosx

    local ARM64_BIN=".build/arm64-apple-macosx/release/$PRODUCT_NAME"
    local X86_BIN=".build/x86_64-apple-macosx/release/$PRODUCT_NAME"
    local UNIVERSAL_DIR=".build/universal/release"
    local UNIVERSAL_BIN="$UNIVERSAL_DIR/$PRODUCT_NAME"

    if [ ! -f "$ARM64_BIN" ] || [ ! -f "$X86_BIN" ]; then
        echo "ERROR: Swift build did not produce both architecture binaries for $PRODUCT_NAME" >&2
        exit 1
    fi

    mkdir -p "$UNIVERSAL_DIR"
    rm -f "$UNIVERSAL_BIN"
    lipo -create -output "$UNIVERSAL_BIN" "$ARM64_BIN" "$X86_BIN"
    verify_universal "$UNIVERSAL_BIN" "$PRODUCT_NAME"
}

# 1. Build DSP Library (universal via CMAKE_OSX_ARCHITECTURES)
section "1/5 Building DSP Library (C++ universal)"
cd "$PROJECT_ROOT/packages/dsp"
mkdir -p build
cd build
cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" ..
cmake --build . --config Release --parallel
verify_universal "$PROJECT_ROOT/packages/dsp/build/libradioform_dsp.a" "DSP library"
echo "OK: DSP library built (universal)"

# 2. Build HAL Driver (universal via CMAKE_OSX_ARCHITECTURES)
section "2/5 Building HAL Driver (C++ universal)"
cd "$PROJECT_ROOT/packages/driver"
mkdir -p build
cd build
cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" ..
cmake --build . --config Release --parallel
verify_universal "$PROJECT_ROOT/packages/driver/build/RadioformDriver.driver/Contents/MacOS/RadioformDriver" "HAL driver"
echo "OK: HAL driver built (universal)"

# 3. Build Audio Host (universal via build-twice + lipo)
section "3/5 Building Audio Host (Swift universal)"
build_swift_universal "$PROJECT_ROOT/packages/host" "RadioformHost"
echo "OK: Audio host built (universal)"

# 4. Build Menu Bar App (universal via build-twice + lipo)
section "4/5 Building Menu Bar App (Swift universal)"
build_swift_universal "$PROJECT_ROOT/apps/mac/RadioformApp" "RadioformApp"
echo "OK: Menu bar app built (universal)"

# 5. Create .app Bundle
section "5/5 Creating .app Bundle"
cd "$PROJECT_ROOT"
"$SCRIPT_DIR/create_app_bundle.sh"

# Final check of every shipped binary (including the Sparkle framework copied
# into the bundle by create_app_bundle.sh)
section "Verifying universal binaries"
verify_universal "$PROJECT_ROOT/packages/dsp/build/libradioform_dsp.a" "DSP library"
verify_universal "$PROJECT_ROOT/packages/driver/build/RadioformDriver.driver/Contents/MacOS/RadioformDriver" "HAL driver"
verify_universal "$PROJECT_ROOT/packages/host/.build/universal/release/RadioformHost" "RadioformHost"
verify_universal "$PROJECT_ROOT/apps/mac/RadioformApp/.build/universal/release/RadioformApp" "RadioformApp"
SPARKLE_BIN="$PROJECT_ROOT/dist/Radioform.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
if [ ! -e "$SPARKLE_BIN" ]; then
    SPARKLE_BIN="$PROJECT_ROOT/dist/Radioform.app/Contents/Frameworks/Sparkle.framework/Sparkle"
fi
verify_universal "$SPARKLE_BIN" "Sparkle framework"

echo ""
echo "----------------------------------------"
echo "  Build Complete! (Universal Binary)"
echo "----------------------------------------"
echo ""
echo "App bundle: $PROJECT_ROOT/dist/Radioform.app"
echo ""
echo "To test the app:"
echo "  open dist/Radioform.app"
echo ""
echo "To create a DMG:"
echo "  tools/create_dmg.sh"
echo ""
echo "Official signed/notarized releases are built by the GitHub Actions"
echo "Release workflow (.github/workflows/release.yml) on a v* tag push."
echo ""
