#!/bin/bash
# Radioform HAL Driver Installation Script

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
DRIVER_PATH="${1:-$SCRIPT_DIR/build/RadioformDriver.driver}"
INSTALL_DIR="/Library/Audio/Plug-Ins/HAL"
INSTALL_PATH="$INSTALL_DIR/RadioformDriver.driver"

echo "Radioform HAL Driver Installer"
echo "=============================="

# Check if driver was built
if [ ! -d "$DRIVER_PATH" ] || [ ! -f "$DRIVER_PATH/Contents/MacOS/RadioformDriver" ]; then
    echo "Error: Driver not found at $DRIVER_PATH" >&2
    echo "Please build the driver first:" >&2
    echo "  cmake -S \"$SCRIPT_DIR\" -B \"$SCRIPT_DIR/build\" -DCMAKE_BUILD_TYPE=Release" >&2
    echo "  cmake --build \"$SCRIPT_DIR/build\"" >&2
    exit 1
fi

sudo mkdir -p "$INSTALL_DIR"
STAGE_DIR="$(sudo mktemp -d "$INSTALL_DIR/.radioform-stage.XXXXXX")"
cleanup() {
    local status=$?
    if [ -n "${STAGE_DIR:-}" ]; then
        sudo rm -rf "$STAGE_DIR" >/dev/null 2>&1 || true
    fi
    exit "$status"
}
trap cleanup EXIT

# Stage a complete copy next to the target, fix ownership/permissions, then swap
echo "Staging driver..."
sudo ditto "$DRIVER_PATH" "$STAGE_DIR/RadioformDriver.driver"
sudo chown -R root:wheel "$STAGE_DIR/RadioformDriver.driver"
sudo chmod -R u=rwX,go=rX "$STAGE_DIR/RadioformDriver.driver"

if [ -d "$INSTALL_PATH" ]; then
    echo "Replacing existing driver at $INSTALL_PATH..."
    sudo mv "$INSTALL_PATH" "$STAGE_DIR/RadioformDriver.driver.previous"
fi

if ! sudo mv "$STAGE_DIR/RadioformDriver.driver" "$INSTALL_PATH"; then
    echo "Error: Failed to install driver; rolling back previous version" >&2
    # The staging directory is only readable by root, so check it with sudo.
    if sudo test -d "$STAGE_DIR/RadioformDriver.driver.previous"; then
        sudo mv "$STAGE_DIR/RadioformDriver.driver.previous" "$INSTALL_PATH" || true
    fi
    exit 1
fi

echo "Restarting coreaudiod..."
sudo killall coreaudiod >/dev/null 2>&1 || true

echo ""
echo "Driver installed successfully at $INSTALL_PATH"
echo "coreaudiod was restarted (audio playback may have been interrupted briefly)."
