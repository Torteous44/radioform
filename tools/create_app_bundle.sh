#!/bin/bash
# Create proper .app bundle structure for Radioform
# Supports universal binaries (arm64 + x86_64)

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
DIST_DIR="$PROJECT_ROOT/dist"
APP_NAME="Radioform.app"
APP_PATH="$DIST_DIR/$APP_NAME"

# Helper: find a Swift build product, checking universal build path first,
# then architecture-specific paths, then generic path.
find_swift_product() {
    local PACKAGE_DIR="$1"
    local PRODUCT_NAME="$2"
    local CANDIDATE

    # 1. Universal build path (lipo'd by build_release.sh)
    CANDIDATE="$PACKAGE_DIR/.build/universal/release/$PRODUCT_NAME"
    if [ -e "$CANDIDATE" ]; then
        echo "$CANDIDATE"
        return
    fi

    # 1b. Universal build path (swift build --arch arm64 --arch x86_64)
    CANDIDATE="$PACKAGE_DIR/.build/apple/Products/Release/$PRODUCT_NAME"
    if [ -e "$CANDIDATE" ]; then
        echo "$CANDIDATE"
        return
    fi

    # 2. Architecture-specific paths (e.g. arm64-apple-macosx / x86_64-apple-macosx)
    for CANDIDATE in "$PACKAGE_DIR"/.build/*-apple-macosx/release/"$PRODUCT_NAME"; do
        if [ -e "$CANDIDATE" ]; then
            echo "$CANDIDATE"
            return
        fi
    done

    # 3. Generic path
    CANDIDATE="$PACKAGE_DIR/.build/release/$PRODUCT_NAME"
    if [ -e "$CANDIDATE" ]; then
        echo "$CANDIDATE"
        return
    fi

    # Not found
    echo ""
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
    echo "  $label: $(lipo -archs "$path")"
}

echo "Creating Radioform.app bundle structure..."

# Only replace the app bundle being rebuilt; keep other dist/ artifacts (DMGs etc.)
mkdir -p "$DIST_DIR"
rm -rf "$APP_PATH"

# Create .app bundle structure
mkdir -p "$APP_PATH/Contents/MacOS"
mkdir -p "$APP_PATH/Contents/Resources"
mkdir -p "$APP_PATH/Contents/Resources/Presets"

echo "  Created bundle structure"

# Copy Info.plist
echo "  Copying Info.plist..."
cp "$PROJECT_ROOT/apps/mac/RadioformApp/Info.plist" "$APP_PATH/Contents/Info.plist"
echo "  Info.plist copied"

# Copy main executable (RadioformApp)
echo "  Copying RadioformApp executable..."
APP_EXECUTABLE=$(find_swift_product "$PROJECT_ROOT/apps/mac/RadioformApp" "RadioformApp")

if [ -z "$APP_EXECUTABLE" ]; then
    echo "  Error: RadioformApp executable not found. Build it first:" >&2
    echo "   cd apps/mac/RadioformApp && swift build -c release --triple arm64-apple-macosx" >&2
    echo "   cd apps/mac/RadioformApp && swift build -c release --triple x86_64-apple-macosx" >&2
    exit 1
fi

cp "$APP_EXECUTABLE" "$APP_PATH/Contents/MacOS/RadioformApp"
chmod +x "$APP_PATH/Contents/MacOS/RadioformApp"

# Add rpath for Frameworks directory (needed for Sparkle), idempotently.
RPATH="@executable_path/../Frameworks"
OTOOL_OUTPUT="$(otool -l "$APP_PATH/Contents/MacOS/RadioformApp")"
if [[ "$OTOOL_OUTPUT" != *"$RPATH"* ]]; then
    install_name_tool -add_rpath "$RPATH" "$APP_PATH/Contents/MacOS/RadioformApp"
fi

echo "  RadioformApp executable copied"

# Copy RadioformHost
echo "  Copying RadioformHost..."
HOST_EXECUTABLE=$(find_swift_product "$PROJECT_ROOT/packages/host" "RadioformHost")

if [ -z "$HOST_EXECUTABLE" ]; then
    echo "  Error: RadioformHost executable not found. Build it first:" >&2
    echo "   cd packages/host && swift build -c release --triple arm64-apple-macosx" >&2
    echo "   cd packages/host && swift build -c release --triple x86_64-apple-macosx" >&2
    exit 1
fi

cp "$HOST_EXECUTABLE" "$APP_PATH/Contents/MacOS/RadioformHost"
chmod +x "$APP_PATH/Contents/MacOS/RadioformHost"
echo "  RadioformHost copied"

# Copy RadioformDriver.driver
echo "  Copying RadioformDriver.driver..."
DRIVER_BUNDLE="$PROJECT_ROOT/packages/driver/build/RadioformDriver.driver"

if [ ! -d "$DRIVER_BUNDLE" ]; then
    echo "  RadioformDriver.driver not found - will need to be installed separately"
    echo "   Note: Driver installation will be handled during onboarding"
    echo "   For development, build with: cd packages/driver && ./install.sh"
else
    cp -R "$DRIVER_BUNDLE" "$APP_PATH/Contents/Resources/RadioformDriver.driver"
    echo "  RadioformDriver.driver copied"
fi

# Copy presets
echo "  Copying presets..."
PRESETS_DIR="$PROJECT_ROOT/apps/mac/RadioformApp/Sources/Resources/Presets"

if [ -d "$PRESETS_DIR" ]; then
    cp -R "$PRESETS_DIR"/* "$APP_PATH/Contents/Resources/Presets/"
    echo "  Presets copied ($(find "$PRESETS_DIR" -maxdepth 1 -type f | wc -l | tr -d ' ') files)"
else
    echo "  No presets directory found at $PRESETS_DIR"
fi

# Copy other app resources (images, fonts, etc.)
echo "  Copying app resources..."
RESOURCES_DIR="$PROJECT_ROOT/apps/mac/RadioformApp/Sources/Resources"
if [ -d "$RESOURCES_DIR" ]; then
    # Copy everything except Presets (already handled above)
    rsync -av --exclude "Presets" "$RESOURCES_DIR"/ "$APP_PATH/Contents/Resources/" >/dev/null
    echo "  Resources copied"
else
    echo "  No resources directory found at $RESOURCES_DIR"
fi

# Copy app icon (after resources so rsync cannot overwrite the generated .icns)
echo "  Copying app icon..."
ICON_SOURCE="$PROJECT_ROOT/apps/mac/RadioformApp/Sources/Resources/MyIcon.icns"
ICON_SIZES_DIR="$PROJECT_ROOT/apps/mac/RadioformApp/Sources/Resources/icons"
ICON_DEST="$APP_PATH/Contents/Resources/MyIcon.icns"
if [ -d "$ICON_SIZES_DIR" ] && command -v iconutil >/dev/null 2>&1; then
    ICONSET_TMP="$(mktemp -d)"
    TMP_ICONSET="$ICONSET_TMP/MyIcon.iconset"
    mkdir -p "$TMP_ICONSET"
    cp "$ICON_SIZES_DIR/MacOS-16.png" "$TMP_ICONSET/icon_16x16.png"
    cp "$ICON_SIZES_DIR/MacOS-32.png" "$TMP_ICONSET/icon_16x16@2x.png"
    cp "$ICON_SIZES_DIR/MacOS-32.png" "$TMP_ICONSET/icon_32x32.png"
    cp "$ICON_SIZES_DIR/MacOS-64.png" "$TMP_ICONSET/icon_32x32@2x.png"
    cp "$ICON_SIZES_DIR/MacOS-128.png" "$TMP_ICONSET/icon_128x128.png"
    cp "$ICON_SIZES_DIR/MacOS-256.png" "$TMP_ICONSET/icon_128x128@2x.png"
    cp "$ICON_SIZES_DIR/MacOS-256.png" "$TMP_ICONSET/icon_256x256.png"
    cp "$ICON_SIZES_DIR/MacOS-512.png" "$TMP_ICONSET/icon_256x256@2x.png"
    cp "$ICON_SIZES_DIR/MacOS-512.png" "$TMP_ICONSET/icon_512x512.png"
    cp "$ICON_SIZES_DIR/MacOS-1024.png" "$TMP_ICONSET/icon_512x512@2x.png"
    iconutil -c icns "$TMP_ICONSET" -o "$ICON_DEST"
    rm -rf "$ICONSET_TMP"
    echo "  App icon generated from icons/"
elif [ -f "$ICON_SOURCE" ]; then
    cp "$ICON_SOURCE" "$APP_PATH/Contents/Resources/"
    echo "  App icon copied"
else
    echo "  Warning: App icon not found at $ICON_SIZES_DIR or $ICON_SOURCE"
fi

# Copy Sparkle framework
echo "  Copying Sparkle.framework..."
mkdir -p "$APP_PATH/Contents/Frameworks"

SPARKLE_FRAMEWORK=$(find_swift_product "$PROJECT_ROOT/apps/mac/RadioformApp" "Sparkle.framework")
if [ -z "$SPARKLE_FRAMEWORK" ] || [ ! -d "$SPARKLE_FRAMEWORK" ]; then
    # Fallback: SwiftPM xcframework artifact (universal slice)
    SPARKLE_FRAMEWORK=$(find "$PROJECT_ROOT/apps/mac/RadioformApp/.build/artifacts" \
        -path "*macos-arm64_x86_64/Sparkle.framework" -type d 2>/dev/null | head -n 1 || true)
fi

if [ -z "$SPARKLE_FRAMEWORK" ] || [ ! -d "$SPARKLE_FRAMEWORK" ]; then
    echo "  Error: Sparkle.framework not found in apps/mac/RadioformApp/.build" >&2
    echo "   Build RadioformApp first (swift build resolves Sparkle via SwiftPM)." >&2
    exit 1
fi

cp -R "$SPARKLE_FRAMEWORK" "$APP_PATH/Contents/Frameworks/"
echo "  Sparkle.framework copied"

# Create PkgInfo file
echo "APPL????" > "$APP_PATH/Contents/PkgInfo"

# Verify architectures (must be universal arm64 + x86_64)
echo ""
echo "  Verifying universal architectures..."
verify_universal "$APP_PATH/Contents/MacOS/RadioformApp" "RadioformApp"
verify_universal "$APP_PATH/Contents/MacOS/RadioformHost" "RadioformHost"
if [ -f "$APP_PATH/Contents/Resources/RadioformDriver.driver/Contents/MacOS/RadioformDriver" ]; then
    verify_universal "$APP_PATH/Contents/Resources/RadioformDriver.driver/Contents/MacOS/RadioformDriver" "RadioformDriver"
fi
SPARKLE_BIN="$APP_PATH/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
if [ ! -e "$SPARKLE_BIN" ]; then
    SPARKLE_BIN="$APP_PATH/Contents/Frameworks/Sparkle.framework/Sparkle"
fi
verify_universal "$SPARKLE_BIN" "Sparkle framework"
echo ""

echo "  Radioform.app bundle created successfully!"
echo "   Location: $APP_PATH"
echo ""
echo "Bundle contents:"
echo "  - RadioformApp (main executable)"
echo "  - RadioformHost (audio engine)"
echo "  - RadioformDriver.driver (HAL driver)"
echo "  - Presets (EQ configurations)"
echo ""
echo "To test the bundle:"
echo "  open $APP_PATH"
echo ""
