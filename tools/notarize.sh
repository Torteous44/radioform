#!/bin/bash
# Radioform Notarization Script
# Submits a signed .app bundle or .dmg to Apple for notarization and staples it.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_ROOT"

usage() {
    cat <<EOF
Usage: $0 [path/to/Radioform.app|path/to/Radioform.dmg]

Environment:
  APPLE_ID           Apple ID email
  APPLE_ID_PASSWORD  App-specific password (not your Apple ID password)
  APPLE_TEAM_ID      Apple Developer Team ID

Credentials are stored in a temporary keychain profile and removed on exit.
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 1 ]; then
    usage >&2
    exit 2
fi

TARGET="${1:-dist/Radioform.app}"
case "$TARGET" in
    /*) ;;
    *) TARGET="$PROJECT_ROOT/$TARGET" ;;
esac

echo ""
echo " Notarizing $TARGET..."
echo ""
echo "----------------------------------------"
echo "  Checking Prerequisites"
echo "----------------------------------------"

if [ ! -d "$TARGET" ] && [ ! -f "$TARGET" ]; then
    echo "ERROR: $TARGET not found" >&2
    echo "   Run 'make bundle' and 'make sign' first" >&2
    exit 1
fi

case "$TARGET" in
    *.app)
        if [ ! -d "$TARGET" ]; then
            echo "ERROR: $TARGET is not an app bundle directory" >&2
            exit 1
        fi
        ;;
    *.dmg)
        if [ ! -f "$TARGET" ]; then
            echo "ERROR: $TARGET is not a DMG file" >&2
            exit 1
        fi
        ;;
    *)
        echo "ERROR: Expected a .app bundle or .dmg file, got: $TARGET" >&2
        exit 1
        ;;
esac

if [ -z "${APPLE_ID:-}" ]; then
    echo "ERROR: APPLE_ID environment variable not set" >&2
    echo "  export APPLE_ID=\"your.email@example.com\"" >&2
    exit 1
fi

if [ -z "${APPLE_ID_PASSWORD:-}" ]; then
    echo "ERROR: APPLE_ID_PASSWORD environment variable not set" >&2
    echo "  This must be an app-specific password, NOT your Apple ID password." >&2
    echo "  Create one at: https://appleid.apple.com/ -> Security -> App-Specific Passwords" >&2
    exit 1
fi

if [ -z "${APPLE_TEAM_ID:-}" ]; then
    echo "ERROR: APPLE_TEAM_ID environment variable not set" >&2
    echo "  Find your Team ID at: https://developer.apple.com/account/ -> Membership" >&2
    exit 1
fi

echo "OK: Target found: $TARGET"
echo "OK: Apple ID: $APPLE_ID"
echo "OK: Team ID: $APPLE_TEAM_ID"
echo "OK: App-specific password: ****"

# Store notary credentials in an isolated temporary keychain profile so the
# password is not passed on every notarytool command line.
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/radioform-notary.XXXXXX")"
KEYCHAIN_PATH="$TMP_DIR/notary.keychain-db"
KEYCHAIN_PASSWORD="$(openssl rand -base64 32)"
PROFILE="radioform-notary-$$"
SUBMIT_PATH=""

cleanup() {
    local status=$?
    security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
    rm -rf "$TMP_DIR"
    exit "$status"
}
trap cleanup EXIT

security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null
security set-keychain-settings -lut 3600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null

echo ""
echo "----------------------------------------"
echo "  Storing Notary Credentials"
echo "----------------------------------------"
xcrun notarytool store-credentials \
    --apple-id "$APPLE_ID" \
    --password "$APPLE_ID_PASSWORD" \
    --team-id "$APPLE_TEAM_ID" \
    --keychain "$KEYCHAIN_PATH" \
    "$PROFILE" >/dev/null

case "$TARGET" in
    *.app)
        echo ""
        echo "----------------------------------------"
        echo "  Creating ZIP Archive"
        echo "----------------------------------------"
        SUBMIT_PATH="$TMP_DIR/Radioform.zip"
        ditto -c -k --keepParent "$TARGET" "$SUBMIT_PATH"
        echo "OK: Created temporary ZIP"
        ;;
    *.dmg)
        SUBMIT_PATH="$TARGET"
        ;;
esac

echo ""
echo "----------------------------------------"
echo "  Submitting to Apple Notary Service"
echo "----------------------------------------"
echo ""
echo "This may take a few minutes..."
echo ""

# Only stdout is JSON; let diagnostics on stderr go straight to the log.
set +e
SUBMIT_OUTPUT=$(xcrun notarytool submit \
    --keychain-profile "$PROFILE" \
    --keychain "$KEYCHAIN_PATH" \
    --wait \
    --output-format json \
    "$SUBMIT_PATH")
SUBMIT_RC=$?
set -e
printf '%s\n' "$SUBMIT_OUTPUT"

STATUS=$(printf '%s' "$SUBMIT_OUTPUT" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("status", ""))
except Exception:
    print("")
' 2>/dev/null || true)
SUBMISSION_ID=$(printf '%s' "$SUBMIT_OUTPUT" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("id", ""))
except Exception:
    print("")
' 2>/dev/null || true)

echo "Submission ID: ${SUBMISSION_ID:-unknown}"
echo "Status: ${STATUS:-unknown}"

if [ "$SUBMIT_RC" -ne 0 ] || [ "$STATUS" != "Accepted" ]; then
    echo "ERROR: Notarization failed!" >&2
    if [ -n "$SUBMISSION_ID" ]; then
        echo "Notarization log:" >&2
        xcrun notarytool log \
            --keychain-profile "$PROFILE" \
            --keychain "$KEYCHAIN_PATH" \
            "$SUBMISSION_ID" || true
    fi
    exit 1
fi

echo ""
echo "----------------------------------------"
echo "  Stapling Notarization Ticket"
echo "----------------------------------------"
xcrun stapler staple "$TARGET"
xcrun stapler validate "$TARGET"
echo "OK: Notarization ticket stapled"

echo ""
echo "----------------------------------------"
echo "  Verifying Notarization"
echo "----------------------------------------"
case "$TARGET" in
    *.app)
        spctl --assess --type execute --verbose=4 "$TARGET"
        ;;
    *.dmg)
        spctl --assess --type open --context context:primary-signature --verbose=4 "$TARGET"
        ;;
esac

echo ""
echo "----------------------------------------"
echo "     Notarization Complete!"
echo "----------------------------------------"
echo ""
echo "Notarized: $TARGET"
echo ""
