#!/bin/bash
# Update component versions
# Usage:
#   ./tools/update_versions.sh [version] [--build-number N] [--app-only|--driver-only]
#   If version not provided, uses the newest version tag merged into HEAD (v1.0.5 -> 1.0.5)
#   Without flags, updates app and driver components.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

usage() {
    cat <<EOF
Usage: $0 [version] [--build-number N] [--app-only|--driver-only]

  version            MAJOR.MINOR.PATCH[-prerelease]; defaults to the newest
                     merged v* tag (e.g. v2.1.4 -> 2.1.4)
  --build-number N   Numeric CFBundleVersion (1-3 dot-separated integers);
                     defaults to the numeric core of the version
  --app-only         Update apps/mac/RadioformApp/Info.plist only
  --driver-only      Update packages/driver/{Info.plist,VERSION,CMakeLists.txt} only
EOF
}

# Parse arguments
VERSION=""
BUILD_NUMBER=""
UPDATE_APP=true
UPDATE_DRIVER=true

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --app-only)
            UPDATE_DRIVER=false
            ;;
        --driver-only)
            UPDATE_APP=false
            ;;
        --build-number)
            shift
            if [ "$#" -eq 0 ]; then
                echo "ERROR: --build-number requires a value" >&2
                usage >&2
                exit 2
            fi
            BUILD_NUMBER="$1"
            ;;
        --*)
            echo "ERROR: Unknown option '$1'" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [ -n "$VERSION" ]; then
                echo "ERROR: Unexpected argument '$1' (version already set to '$VERSION')" >&2
                usage >&2
                exit 2
            fi
            VERSION="$1"
            ;;
    esac
    shift
done

# Determine version if not provided: newest version tag merged into HEAD
if [ -z "$VERSION" ]; then
    GIT_TAG=$(git -C "$PROJECT_ROOT" tag --merged HEAD --sort=-version:refname --list 'v*' | head -n 1 || true)
    if [ -z "$GIT_TAG" ]; then
        echo "ERROR: No v* version tags found merged into HEAD; pass a version explicitly" >&2
        exit 1
    fi
    VERSION="${GIT_TAG#v}"
fi

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]]; then
    echo "ERROR: Invalid version '$VERSION' (expected MAJOR.MINOR.PATCH[-prerelease])" >&2
    exit 1
fi

# CMake/CFBundleVersion require numeric versions
CMAKE_VERSION="${VERSION%%-*}"
NUMERIC_BUILD="${BUILD_NUMBER:-$CMAKE_VERSION}"
if [[ ! "$NUMERIC_BUILD" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "ERROR: Invalid build number '$NUMERIC_BUILD' (expected 1-3 dot-separated integers)" >&2
    exit 1
fi

echo "INFO: Updating component versions to: $VERSION (build $NUMERIC_BUILD)"
echo ""

set_plist_string() {
    local plist="$1"
    local key="$2"
    local value="$3"
    if /usr/libexec/PlistBuddy -c "Print :$key" "$plist" >/dev/null 2>&1; then
        /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist"
    else
        /usr/libexec/PlistBuddy -c "Add :$key string $value" "$plist"
    fi
}

escape_sed() {
    printf '%s' "$1" | sed -e 's/[\/&]/\\&/g'
}

# Update RadioformApp Info.plist
if [ "$UPDATE_APP" = true ]; then
    APP_PLIST="$PROJECT_ROOT/apps/mac/RadioformApp/Info.plist"
    if [ -f "$APP_PLIST" ]; then
        set_plist_string "$APP_PLIST" "CFBundleShortVersionString" "$VERSION"
        set_plist_string "$APP_PLIST" "CFBundleVersion" "$NUMERIC_BUILD"
        echo "OK: Updated apps/mac/RadioformApp/Info.plist"
    else
        echo "WARN: $APP_PLIST not found" >&2
    fi
fi

# Update RadioformDriver Info.plist, VERSION file and CMakeLists.txt
if [ "$UPDATE_DRIVER" = true ]; then
    DRIVER_PLIST="$PROJECT_ROOT/packages/driver/Info.plist"
    if [ -f "$DRIVER_PLIST" ]; then
        set_plist_string "$DRIVER_PLIST" "CFBundleShortVersionString" "$VERSION"
        set_plist_string "$DRIVER_PLIST" "CFBundleVersion" "$NUMERIC_BUILD"
        echo "OK: Updated packages/driver/Info.plist"
    else
        echo "WARN: $DRIVER_PLIST not found" >&2
    fi

    DRIVER_VERSION_FILE="$PROJECT_ROOT/packages/driver/VERSION"
    if [ -f "$DRIVER_VERSION_FILE" ]; then
        printf '%s\n' "$VERSION" > "$DRIVER_VERSION_FILE"
        echo "OK: Updated packages/driver/VERSION"
    else
        echo "WARN: $DRIVER_VERSION_FILE not found" >&2
    fi

    DRIVER_CMAKE="$PROJECT_ROOT/packages/driver/CMakeLists.txt"
    if [ -f "$DRIVER_CMAKE" ]; then
        ESCAPED_CMAKE_VERSION="$(escape_sed "$CMAKE_VERSION")"
        if [[ "$(uname -s)" == "Darwin" ]]; then
            sed -i '' \
                "s/^project(RadioformDriver VERSION [0-9][0-9.]*/project(RadioformDriver VERSION ${ESCAPED_CMAKE_VERSION}/" \
                "$DRIVER_CMAKE"
        else
            sed -i \
                "s/^project(RadioformDriver VERSION [0-9][0-9.]*/project(RadioformDriver VERSION ${ESCAPED_CMAKE_VERSION}/" \
                "$DRIVER_CMAKE"
        fi
        if ! grep -q "^project(RadioformDriver VERSION ${CMAKE_VERSION} " "$DRIVER_CMAKE"; then
            echo "ERROR: Failed to update project() version in $DRIVER_CMAKE" >&2
            exit 1
        fi
        echo "OK: Updated packages/driver/CMakeLists.txt"
    else
        echo "WARN: $DRIVER_CMAKE not found" >&2
    fi
fi

echo ""
echo "OK: Version update complete"
echo ""
echo "Updated components:"
if [ "$UPDATE_APP" = true ]; then
    echo "  - App: $VERSION (build $NUMERIC_BUILD) (apps/mac/RadioformApp/Info.plist)"
fi
if [ "$UPDATE_DRIVER" = true ]; then
    echo "  - Driver: $VERSION (build $NUMERIC_BUILD) (packages/driver/Info.plist, VERSION, CMakeLists.txt)"
fi
