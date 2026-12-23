#!/bin/bash
# Code signing script for Radioform
# Signs all components inside-out with a Developer ID Application certificate.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
APP_BUNDLE="$PROJECT_ROOT/dist/Radioform.app"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Function to print section headers
section() {
    echo ""
    echo -e "${BLUE}----------------------------------------${NC}"
    echo -e "${BLUE}  $1${NC}"
    echo -e "${BLUE}----------------------------------------${NC}"
}

# Function to print errors
error() {
    echo -e "${RED}ERROR: $1${NC}" >&2
}

# Function to print warnings
warn() {
    echo -e "${YELLOW} WARNING: $1${NC}"
}

# Function to print success
success() {
    echo -e "${GREEN}OK: $1${NC}"
}

# Temporary keychain / search-list cleanup state
TMP_DIR=""
KEYCHAIN_PATH=""
CREATED_KEYCHAIN=false
ORIGINAL_KEYCHAINS=()
ORIGINAL_KEYCHAIN_COUNT=0

cleanup() {
    local status=$?
    if [ "$CREATED_KEYCHAIN" = true ]; then
        if [ "$ORIGINAL_KEYCHAIN_COUNT" -gt 0 ]; then
            security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}" >/dev/null 2>&1 || true
        else
            security list-keychains -d user -s login.keychain-db >/dev/null 2>&1 || true
        fi
        if [ -n "$KEYCHAIN_PATH" ]; then
            security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
        fi
    fi
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT

# Check if app bundle exists
if [ ! -d "$APP_BUNDLE" ]; then
    error "App bundle not found at $APP_BUNDLE"
    error "Run 'make bundle' first to create the app bundle"
    exit 1
fi

# Determine signing identity
SIGNING_IDENTITY=""
if [ -n "${APPLE_DEVELOPER_ID:-}" ]; then
    # Use provided Developer ID directly
    SIGNING_IDENTITY="$APPLE_DEVELOPER_ID"
    echo "Using Developer ID from environment: $SIGNING_IDENTITY"
elif [ -n "${APPLE_CERTIFICATE:-}" ]; then
    # Import certificate from base64-encoded .p12 into an isolated temp keychain
    if [ -z "${APPLE_CERTIFICATE_PASSWORD:-}" ]; then
        error "APPLE_CERTIFICATE is set but APPLE_CERTIFICATE_PASSWORD is not"
        exit 1
    fi
    section "Importing Certificate"

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/radioform-sign.XXXXXX")"
    KEYCHAIN_PATH="$TMP_DIR/signing.keychain-db"
    KEYCHAIN_PASSWORD="$(openssl rand -base64 32)"
    CERT_PATH="$TMP_DIR/certificate.p12"

    # Save the user's existing keychain search list so we can restore it on exit.
    # `security` prints each path indented and quoted; plain `read` trims the indent.
    while read -r line; do
        line="${line#\"}"
        line="${line%\"}"
        if [ -n "$line" ]; then
            ORIGINAL_KEYCHAINS+=("$line")
        fi
    done < <(security list-keychains -d user 2>/dev/null || true)
    ORIGINAL_KEYCHAIN_COUNT=${#ORIGINAL_KEYCHAINS[@]}

    security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
    CREATED_KEYCHAIN=true
    security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
    security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

    # Decode and import certificate (only trust codesign/security for this key)
    (
        umask 077
        printf '%s' "$APPLE_CERTIFICATE" | base64 --decode > "$CERT_PATH"
    )
    security import "$CERT_PATH" \
        -k "$KEYCHAIN_PATH" \
        -P "$APPLE_CERTIFICATE_PASSWORD" \
        -t cert -f pkcs12 \
        -T /usr/bin/codesign \
        -T /usr/bin/security
    rm -f "$CERT_PATH"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null

    # Add temporary keychain to search list without discarding existing ones
    if [ "$ORIGINAL_KEYCHAIN_COUNT" -gt 0 ]; then
        security list-keychains -d user -s "$KEYCHAIN_PATH" "${ORIGINAL_KEYCHAINS[@]}"
    else
        security list-keychains -d user -s "$KEYCHAIN_PATH"
    fi

    # Find the identity
    SIGNING_IDENTITY=$(security find-identity -v -p codesigning "$KEYCHAIN_PATH" | grep "Developer ID Application" | head -n 1 | awk '{print $2}' || true)

    if [ -z "$SIGNING_IDENTITY" ]; then
        error "Could not find Developer ID Application certificate in keychain"
        exit 1
    fi

    success "Certificate imported successfully"
    echo "Using identity: $SIGNING_IDENTITY"
else
    # Try to find installed Developer ID certificate
    section "Looking for Developer ID Certificate"

    SIGNING_IDENTITY=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -n 1 | awk '{print $2}' || true)

    if [ -z "$SIGNING_IDENTITY" ]; then
        error "No Developer ID certificate found and no credentials provided"
        echo ""
        echo "Please either:"
        echo "  1. Set APPLE_DEVELOPER_ID environment variable with your identity string"
        echo "     Example: export APPLE_DEVELOPER_ID=\"Developer ID Application: Your Name (TEAM_ID)\""
        echo ""
        echo "  2. Or set APPLE_CERTIFICATE and APPLE_CERTIFICATE_PASSWORD for CI/CD"
        echo "     APPLE_CERTIFICATE should be base64-encoded .p12 file"
        echo ""
        echo "  3. Or install your Developer ID certificate in Keychain Access"
        echo ""
        exit 1
    fi

    success "Found Developer ID certificate"
    echo "Using identity: $SIGNING_IDENTITY"
fi

section "Code Signing Radioform"

# Signing options
SIGN_OPTS=(
    --sign "$SIGNING_IDENTITY"
    --timestamp
    --options runtime
    --force
    --verbose
)

sign() {
    local target="$1"
    shift
    local display="${target#"$APP_BUNDLE"/}"
    echo "  Signing ${display}..."
    codesign "${SIGN_OPTS[@]}" "$@" "$target"
    success "${display} signed"
}

# Sign every Mach-O file under a directory (used for nested XPC services/apps)
sign_macho_files() {
    local root="$1"
    local macho
    while IFS= read -r macho; do
        [ -n "$macho" ] || continue
        if [[ "$(file -b "$macho")" == *Mach-O* ]]; then
            sign "$macho"
        fi
    done < <(find "$root" -type f \( -perm -111 -o -name "*.dylib" \) | sort)
}

# Step 1: Sign RadioformHost executable
echo " Signing RadioformHost..."
sign "$APP_BUNDLE/Contents/MacOS/RadioformHost" \
    --identifier com.radioform.host \
    --entitlements "$PROJECT_ROOT/packages/host/RadioformHost.entitlements"

# Step 2: Sign RadioformDriver.driver bundle (if present), inside-out
DRIVER_BUNDLE="$APP_BUNDLE/Contents/Resources/RadioformDriver.driver"
if [ -d "$DRIVER_BUNDLE" ]; then
    echo " Signing RadioformDriver.driver..."
    if [ -f "$DRIVER_BUNDLE/Contents/MacOS/RadioformDriver" ]; then
        sign "$DRIVER_BUNDLE/Contents/MacOS/RadioformDriver"
    fi
    sign "$DRIVER_BUNDLE"
else
    warn "RadioformDriver.driver not found in bundle (optional)"
fi

# Step 3: Sign embedded frameworks (e.g. Sparkle), explicitly inside-out.
# Sign nested XPC services, nested apps (Updater.app) and helper executables
# (Autoupdate) before signing each framework bundle once (no --deep).
if [ -d "$APP_BUNDLE/Contents/Frameworks" ]; then
    echo "Signing frameworks..."
    shopt -s nullglob
    FRAMEWORKS=("$APP_BUNDLE/Contents/Frameworks"/*.framework)
    shopt -u nullglob

    if [ "${#FRAMEWORKS[@]}" -eq 0 ]; then
        warn "No frameworks found in bundle"
    else
        for framework in "${FRAMEWORKS[@]}"; do
            FRAMEWORK_BASENAME="$(basename "$framework")"
            FRAMEWORK_NAME="${FRAMEWORK_BASENAME%.framework}"
            echo "   - $FRAMEWORK_BASENAME"

            # 3a. Nested XPC services (contents, then bundle)
            while IFS= read -r xpc; do
                [ -n "$xpc" ] || continue
                sign_macho_files "$xpc/Contents/MacOS"
                sign "$xpc"
            done < <(find "$framework" -type d -name "*.xpc" | sort)

            # 3b. Nested app bundles (e.g. Updater.app)
            while IFS= read -r nested_app; do
                [ -n "$nested_app" ] || continue
                sign_macho_files "$nested_app/Contents/MacOS"
                sign "$nested_app"
            done < <(find "$framework" -type d -name "*.app" | sort)

            # 3c. Standalone Mach-O helpers (e.g. Autoupdate), skipping nested
            #     .xpc/.app bundles and the framework's main binary.
            while IFS= read -r macho; do
                [ -n "$macho" ] || continue
                case "$macho" in
                    */"$FRAMEWORK_NAME")
                        # Signed as part of the framework bundle below
                        continue
                        ;;
                esac
                if [[ "$(file -b "$macho")" == *Mach-O* ]]; then
                    sign "$macho"
                fi
            done < <(find "$framework" \( -type d \( -name "*.xpc" -o -name "*.app" \) -prune \) -o -type f \( -perm -111 -o -name "*.dylib" \) -print | sort)

            # 3d. Framework bundle once (no --deep)
            sign "$framework"
        done
    fi
else
    warn "No frameworks found in bundle"
fi

# Step 4: Sign RadioformApp main executable
echo "Signing RadioformApp..."
sign "$APP_BUNDLE/Contents/MacOS/RadioformApp"

# Step 5: Sign the entire app bundle once (outer signature with entitlements)
echo "Signing Radioform.app bundle..."
sign "$APP_BUNDLE" \
    --entitlements "$PROJECT_ROOT/apps/mac/RadioformApp/RadioformApp.entitlements"

section "Verification"

echo " Verifying RadioformHost..."
codesign --verify --strict --verbose=2 "$APP_BUNDLE/Contents/MacOS/RadioformHost"

if [ -d "$DRIVER_BUNDLE" ]; then
    echo " Verifying RadioformDriver.driver..."
    codesign --verify --strict --verbose=2 "$DRIVER_BUNDLE"
fi

echo " Verifying RadioformApp..."
codesign --verify --strict --verbose=2 "$APP_BUNDLE/Contents/MacOS/RadioformApp"

echo " Verifying Radioform.app bundle..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# Check Gatekeeper acceptance
echo " Checking Gatekeeper assessment..."
if spctl --assess --type execute --verbose=4 "$APP_BUNDLE" >/dev/null 2>&1; then
    success "Gatekeeper will accept this app"
else
    warn "Gatekeeper may reject this app (this is normal before notarization)"
fi

section "Code Signing Complete!"

echo ""
echo "App bundle signed with: $SIGNING_IDENTITY"
echo "Location: $APP_BUNDLE"
echo ""
echo "Next steps:"
echo "  1. Test the signed app: open $APP_BUNDLE"
echo "  2. Notarize for distribution: ./tools/notarize.sh"
echo "  3. Create DMG: ./tools/create_dmg.sh"
echo ""
