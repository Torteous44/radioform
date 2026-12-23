#!/bin/bash
# Verify component version files are consistent across the repository.
# Also reports the top CHANGELOG.md entry (informational).

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

APP_PLIST="$PROJECT_ROOT/apps/mac/RadioformApp/Info.plist"
DRIVER_PLIST="$PROJECT_ROOT/packages/driver/Info.plist"
DRIVER_VERSION_FILE="$PROJECT_ROOT/packages/driver/VERSION"
DRIVER_CMAKE="$PROJECT_ROOT/packages/driver/CMakeLists.txt"
CHANGELOG="$PROJECT_ROOT/CHANGELOG.md"

plist_value() {
    local file="$1"
    local key="$2"
    awk -v key="$key" '
        index($0, "<key>" key "</key>") {
            getline
            if (match($0, /<string>[^<]*<\/string>/)) {
                print substr($0, RSTART + 8, RLENGTH - 17)
                exit
            }
        }
    ' "$file"
}

FAILED=0

for file in "$APP_PLIST" "$DRIVER_PLIST" "$DRIVER_VERSION_FILE" "$DRIVER_CMAKE"; do
    if [ ! -f "$file" ]; then
        echo "ERROR: Missing version file: ${file#"$PROJECT_ROOT"/}" >&2
        exit 1
    fi
done

APP_VERSION=$(plist_value "$APP_PLIST" CFBundleShortVersionString)
APP_BUILD=$(plist_value "$APP_PLIST" CFBundleVersion)
DRIVER_VERSION=$(plist_value "$DRIVER_PLIST" CFBundleShortVersionString)
DRIVER_BUILD=$(plist_value "$DRIVER_PLIST" CFBundleVersion)
DRIVER_VERSION_TXT=$(tr -d '[:space:]' < "$DRIVER_VERSION_FILE")
DRIVER_CMAKE_VERSION=$(sed -n 's/^project(RadioformDriver VERSION \([^ ]*\).*/\1/p' "$DRIVER_CMAKE" | head -n 1)

for pair in \
    "apps/mac/RadioformApp/Info.plist CFBundleShortVersionString:$APP_VERSION" \
    "apps/mac/RadioformApp/Info.plist CFBundleVersion:$APP_BUILD" \
    "packages/driver/Info.plist CFBundleShortVersionString:$DRIVER_VERSION" \
    "packages/driver/Info.plist CFBundleVersion:$DRIVER_BUILD" \
    "packages/driver/VERSION:$DRIVER_VERSION_TXT" \
    "packages/driver/CMakeLists.txt:$DRIVER_CMAKE_VERSION"; do
    label="${pair%%:*}"
    value="${pair#*:}"
    if [ -z "$value" ]; then
        echo "ERROR: Could not read version from $label" >&2
        FAILED=$((FAILED + 1))
    else
        echo "INFO: $label = $value"
    fi
done

VERSION_REGEX='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$'
BUILD_REGEX='^[0-9]+(\.[0-9]+){0,2}$'

if [ -n "$APP_VERSION" ] && [[ ! "$APP_VERSION" =~ $VERSION_REGEX ]]; then
    echo "ERROR: apps/mac/RadioformApp/Info.plist CFBundleShortVersionString '$APP_VERSION' is not semver" >&2
    FAILED=$((FAILED + 1))
fi
if [ -n "$DRIVER_VERSION" ] && [[ ! "$DRIVER_VERSION" =~ $VERSION_REGEX ]]; then
    echo "ERROR: packages/driver/Info.plist CFBundleShortVersionString '$DRIVER_VERSION' is not semver" >&2
    FAILED=$((FAILED + 1))
fi

# The driver's own version files must agree (CMake project() takes the numeric core only)
if [ "$DRIVER_VERSION_TXT" != "$DRIVER_VERSION" ]; then
    echo "ERROR: Version mismatch: packages/driver/VERSION is '$DRIVER_VERSION_TXT', expected '$DRIVER_VERSION' (from packages/driver/Info.plist)" >&2
    FAILED=$((FAILED + 1))
fi
if [ "$DRIVER_CMAKE_VERSION" != "${DRIVER_VERSION%%-*}" ]; then
    echo "ERROR: Version mismatch: packages/driver/CMakeLists.txt is '$DRIVER_CMAKE_VERSION', expected '${DRIVER_VERSION%%-*}' (numeric core of packages/driver/Info.plist)" >&2
    FAILED=$((FAILED + 1))
fi

# The driver keeps its version across app-only releases, so it may be older than
# the app, but it can never be newer.
core_is_newer() {
    local -a a b
    local i
    IFS=. read -r -a a <<< "${1%%-*}"
    IFS=. read -r -a b <<< "${2%%-*}"
    for i in 0 1 2; do
        if [ "$((10#${a[i]}))" -gt "$((10#${b[i]}))" ]; then return 0; fi
        if [ "$((10#${a[i]}))" -lt "$((10#${b[i]}))" ]; then return 1; fi
    done
    return 1
}
if [[ "$APP_VERSION" =~ $VERSION_REGEX ]] && [[ "$DRIVER_VERSION" =~ $VERSION_REGEX ]]; then
    if core_is_newer "$DRIVER_VERSION" "$APP_VERSION"; then
        echo "ERROR: Driver version '$DRIVER_VERSION' is newer than app version '$APP_VERSION'" >&2
        FAILED=$((FAILED + 1))
    elif [ "$DRIVER_VERSION" != "$APP_VERSION" ]; then
        echo "INFO: Driver ($DRIVER_VERSION) is older than the app ($APP_VERSION); expected when driver code is unchanged"
    fi
fi

# CFBundleVersion must be numeric (1-3 dot-separated integers)
for pair in \
    "apps/mac/RadioformApp/Info.plist:$APP_BUILD" \
    "packages/driver/Info.plist:$DRIVER_BUILD"; do
    label="${pair%%:*}"
    build="${pair#*:}"
    if [[ ! "$build" =~ $BUILD_REGEX ]]; then
        echo "ERROR: $label CFBundleVersion '$build' is not numeric (1-3 dot-separated integers)" >&2
        FAILED=$((FAILED + 1))
    fi
done

# Report CHANGELOG top entry (informational; releases may update it separately)
CHANGELOG_TOP=""
if [ -f "$CHANGELOG" ]; then
    CHANGELOG_TOP=$(grep -m 1 -E '^## \[' "$CHANGELOG" | sed -E 's/^## \[([^]]+)\].*/\1/' || true)
fi
echo "INFO: CHANGELOG.md top entry: ${CHANGELOG_TOP:-<none>}"
if [ -n "$APP_VERSION" ] && [ -n "$CHANGELOG_TOP" ] && [ "$CHANGELOG_TOP" != "$APP_VERSION" ]; then
    echo "WARN: Component versions are '$APP_VERSION' but CHANGELOG.md top entry is '$CHANGELOG_TOP'"
fi

if [ "$FAILED" -gt 0 ]; then
    echo "ERROR: $FAILED version consistency check(s) failed" >&2
    exit 1
fi
echo "OK: Component versions are consistent (app $APP_VERSION, driver $DRIVER_VERSION)"
