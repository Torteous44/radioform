#!/bin/bash
# Signature verification script for Radioform
# Validates all code signatures, hardened runtime, timestamps and entitlements.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
APP_BUNDLE="$PROJECT_ROOT/dist/Radioform.app"
ALLOW_ADHOC=false

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

error() { echo -e "${RED}ERROR: $1${NC}" >&2; }
success() { echo -e "${GREEN}OK: $1${NC}"; }
warn() { echo -e "${YELLOW}  $1${NC}"; }
info() { echo -e "${BLUE}INFO: $1${NC}"; }

section() {
    echo ""
    echo -e "${BLUE}----------------------------------------${NC}"
    echo -e "${BLUE}  $1${NC}"
    echo -e "${BLUE}----------------------------------------${NC}"
}

usage() {
    cat <<EOF
Usage: $0 [--allow-adhoc] [path/to/Radioform.app]

  --allow-adhoc   Accept ad-hoc signatures for local development checks
                  (default requires Developer ID Application). Ad-hoc
                  signatures skip hardened-runtime/timestamp assertions.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --allow-adhoc)
            ALLOW_ADHOC=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                APP_BUNDLE="$1"
                shift
            fi
            break
            ;;
        -*)
            error "Unknown option: $1"
            usage >&2
            exit 2
            ;;
        *)
            APP_BUNDLE="$1"
            ;;
    esac
    shift
done

if [ ! -d "$APP_BUNDLE" ]; then
    error "App bundle not found: $APP_BUNDLE"
    echo "Usage: $0 [--allow-adhoc] [path/to/Radioform.app]" >&2
    exit 1
fi

section "Radioform Signature Verification"
echo "Bundle: $APP_BUNDLE"

FAILED=0
GATEKEEPER_ACCEPTED=false

# Function to verify a component
verify_component() {
    local component="$1"
    local name="$2"
    local required="${3:-true}"
    local dv
    local entitlement_count

    echo ""
    info "Verifying $name..."

    if [ ! -e "$component" ]; then
        if [ "$required" = true ]; then
            error "$name is missing"
            FAILED=$((FAILED + 1))
        else
            warn "$name not found (optional)"
        fi
        return 0
    fi

    dv=$(codesign -dv --verbose=4 "$component" 2>&1 || true)

    if ! codesign --verify --strict --verbose=2 "$component" >/dev/null 2>&1; then
        error "$name signature verification FAILED"
        codesign --verify --strict --verbose=2 "$component" 2>&1 || true
        FAILED=$((FAILED + 1))
        return 0
    fi
    success "$name signature valid"

    # Display signing info
    echo "   Identity: $(printf '%s\n' "$dv" | grep '^Authority=' | head -n 1 | sed 's/^Authority=//' || true)"

    if grep -q '^Signature=adhoc' <<< "$dv"; then
        if [ "$ALLOW_ADHOC" = true ]; then
            warn "   Ad-hoc signature (allowed by --allow-adhoc)"
        else
            error "   $name is ad-hoc signed; Developer ID Application signature required"
            FAILED=$((FAILED + 1))
        fi
        # Ad-hoc signatures have no hardened runtime or secure timestamp.
        return 0
    fi

    # Require Developer ID Application authority
    if grep -q '^Authority=Developer ID Application' <<< "$dv"; then
        echo "   Authority: Developer ID Application"
    else
        error "   $name is not signed with a Developer ID Application certificate"
        FAILED=$((FAILED + 1))
    fi

    # Require hardened runtime
    if grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<< "$dv"; then
        echo "   Hardened Runtime: Enabled"
    else
        error "   Hardened Runtime: DISABLED"
        FAILED=$((FAILED + 1))
    fi

    # Require secure timestamp
    if grep -q '^Timestamp=' <<< "$dv" && ! grep -q '^Timestamp=none' <<< "$dv"; then
        echo "   Timestamp: Present"
    else
        error "   Timestamp: MISSING"
        FAILED=$((FAILED + 1))
    fi

    # Display entitlements if present
    local entitlements_out
    entitlements_out=$(codesign -d --entitlements - "$component" 2>/dev/null || true)
    if [[ "$entitlements_out" == *"<key>"* ]]; then
        entitlement_count=$(grep -c "<key>" <<< "$entitlements_out" || true)
        echo "   Entitlements: ${entitlement_count} found"
    fi
    return 0
}

# Verify each component
verify_component "$APP_BUNDLE/Contents/MacOS/RadioformHost" "RadioformHost" true
verify_component "$APP_BUNDLE/Contents/MacOS/RadioformApp" "RadioformApp" true
verify_component "$APP_BUNDLE/Contents/Resources/RadioformDriver.driver" "RadioformDriver.driver" false
if [ -d "$APP_BUNDLE/Contents/Frameworks" ]; then
    while IFS= read -r framework; do
        [ -n "$framework" ] || continue
        verify_component "$framework" "$(basename "$framework")" false
        # Verify nested XPC services / helper apps inside each framework
        while IFS= read -r nested; do
            [ -n "$nested" ] || continue
            verify_component "$nested" "$(basename "$framework")/$(basename "$nested")" false
        done < <(find "$framework" -type d \( -name "*.xpc" -o -name "*.app" \) | sort)
    done < <(find "$APP_BUNDLE/Contents/Frameworks" -maxdepth 1 -type d -name "*.framework" | sort)
else
    warn "No frameworks found in bundle"
fi
verify_component "$APP_BUNDLE" "Radioform.app (bundle)" true

section "Gatekeeper Assessment"

SPCTL_OUTPUT=$(spctl --assess --type execute --verbose=4 "$APP_BUNDLE" 2>&1) && SPCTL_STATUS=0 || SPCTL_STATUS=$?
if [ "$SPCTL_STATUS" -eq 0 ]; then
    success "Gatekeeper: ACCEPTED"
    GATEKEEPER_ACCEPTED=true
else
    printf '%s\n' "$SPCTL_OUTPUT"
    if [ "$SPCTL_STATUS" -eq 3 ]; then
        warn "Gatekeeper: REJECTED (not notarized yet - this is expected)"
        echo "   Run notarization after signing: ./tools/notarize.sh"
    else
        error "Gatekeeper: REJECTED (signature issue, exit ${SPCTL_STATUS})"
        FAILED=$((FAILED + 1))
    fi
fi

section "Code Signature Details"

echo ""
info "Full signature information:"
codesign -dvvv "$APP_BUNDLE" 2>&1 || true

section "Summary"

if [ "$FAILED" -eq 0 ]; then
    echo ""
    success "All signatures valid!"
    echo ""
    echo "Status:"
    echo "  OK: All components signed and verified"
    if [ "$ALLOW_ADHOC" = true ]; then
        echo "  OK: Ad-hoc signatures allowed (development only)"
    else
        echo "  OK: Developer ID Application authority"
        echo "  OK: Hardened runtime enabled"
        echo "  OK: Secure timestamps present"
    fi

    if [ "$GATEKEEPER_ACCEPTED" = true ]; then
        echo "  OK: Gatekeeper approved"
    else
        echo "  WARN: Awaiting notarization"
    fi

    echo ""
    echo "Next steps:"
    echo "  1. Test: open \"$APP_BUNDLE\""
    echo "  2. Notarize: ./tools/notarize.sh"
    echo "  3. Package: ./tools/create_dmg.sh"
    echo ""
    exit 0
else
    echo ""
    error "$FAILED check(s) failed verification"
    echo ""
    echo "Common issues:"
    echo "  - Run code signing: ./tools/codesign.sh"
    echo "  - Check Developer ID certificate is installed"
    echo "  - Verify entitlements files exist"
    echo ""
    exit 1
fi
