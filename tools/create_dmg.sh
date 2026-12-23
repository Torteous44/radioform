#!/bin/bash
# Create DMG with custom background for Radioform

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
APP_BUNDLE="$PROJECT_ROOT/dist/Radioform.app"
DMG_NAME="Radioform.dmg"
DMG_PATH="$PROJECT_ROOT/dist/${DMG_NAME}"
BACKGROUND_IMG="$SCRIPT_DIR/dmg/dmg-background.png"

# Colors
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[0;33m'
NC='\033[0m'

echo -e "${BLUE}----------------------------------------${NC}"
echo -e "${BLUE}  Creating Radioform DMG${NC}"
echo -e "${BLUE}----------------------------------------${NC}"

# Check if app bundle exists
if [ ! -d "$APP_BUNDLE" ]; then
    echo "ERROR: Radioform.app not found at $APP_BUNDLE"
    echo "Run 'make bundle' first"
    exit 1
fi

# Stage the .app and /Applications symlink in a temp folder (documented
# create-dmg usage; leaves dist/ and the original bundle untouched).
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/radioform-dmg.XXXXXX")"
cleanup() {
    rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

cp -R "$APP_BUNDLE" "$STAGE_DIR/Radioform.app"
ln -s /Applications "$STAGE_DIR/Applications"

# Remove any existing DMG
rm -f "$DMG_PATH"

# Check if create-dmg is installed
if ! command -v create-dmg &> /dev/null; then
    echo -e "${YELLOW}  create-dmg not found. Install with: brew install create-dmg${NC}"
    echo "Falling back to basic DMG creation..."

    # Fallback to basic hdiutil method (stage already contains app + Applications link)
    hdiutil create -volname "Radioform" -srcfolder "$STAGE_DIR" -ov -format UDZO -fs HFS+ "$DMG_PATH"
    echo -e "${GREEN}OK: DMG created (basic layout)${NC}"
    exit 0
fi

# Check if background image exists
CREATE_DMG_ARGS=(
    --volname "Radioform"
    --window-pos 200 120
    --window-size 660 450
    --icon-size 100
    --icon "Radioform.app" 210 220
    --icon "Applications" 455 220
    --hide-extension "Radioform.app"
    --no-internet-enable
)

if [ ! -f "$BACKGROUND_IMG" ]; then
    echo -e "${YELLOW}  Background image not found at $BACKGROUND_IMG${NC}"
    echo "Creating DMG without custom background..."
else
    echo "INFO: Using custom background: $BACKGROUND_IMG"
    CREATE_DMG_ARGS+=(--background "$BACKGROUND_IMG")
fi

# Create DMG with create-dmg
echo " Creating DMG with custom layout..."
create-dmg \
    "${CREATE_DMG_ARGS[@]}" \
    "$DMG_PATH" \
    "$STAGE_DIR"

if [ ! -f "$DMG_PATH" ]; then
    echo "ERROR: create-dmg did not produce $DMG_PATH" >&2
    exit 1
fi

echo ""
echo -e "${GREEN}OK: DMG created successfully!${NC}"
echo ""
echo "Location: $DMG_PATH"
echo "Size: $(du -h "$DMG_PATH" | cut -f1)"
echo ""
echo "Next steps:"
echo "  - Sign: codesign --force --timestamp --sign \"Developer ID Application: ...\" \"$DMG_PATH\""
echo "  - Notarize: ./tools/notarize.sh \"$DMG_PATH\""
echo "  - Test: open \"$DMG_PATH\""
echo ""
