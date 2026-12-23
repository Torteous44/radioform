#!/bin/bash
# Uninstall Radioform driver (for testing)
# Delegates to packages/driver/uninstall.sh so install/uninstall behavior stays consistent.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
exec "$SCRIPT_DIR/../packages/driver/uninstall.sh" "$@"
