#!/bin/bash
# Radioform HAL Driver Uninstallation Script

set -euo pipefail

INSTALL_DIR="/Library/Audio/Plug-Ins/HAL"
INSTALL_PATH="$INSTALL_DIR/RadioformDriver.driver"

echo "Radioform HAL Driver Uninstaller"
echo "================================"

if [ -d "$INSTALL_PATH" ]; then
    # Uninstall driver
    echo "Removing driver from $INSTALL_PATH..."
    sudo rm -rf "$INSTALL_PATH"

    echo "Restarting coreaudiod..."
    sudo killall coreaudiod >/dev/null 2>&1 || true

    echo ""
    echo "Driver uninstalled successfully!"
    echo "coreaudiod was restarted (audio playback may have been interrupted briefly)."
else
    echo "Driver not found at $INSTALL_PATH"
    echo "Nothing to uninstall."
fi

# Clean up per-user runtime state (control file, shared-memory mappings, logs)
find /private/tmp -maxdepth 1 -user "$(id -u)" \
    \( -name 'radioform-devices.txt' -o -name 'radioform-*' \) \
    -exec rm -f {} + 2>/dev/null || true
