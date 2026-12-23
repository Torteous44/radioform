#!/bin/bash
# Print the version the bundled driver must carry in a given release.
# Usage: ./tools/driver_version.sh <release-tag>
#
# The driver only gets a new version when its code changed, so app-only
# releases do not make users re-authorize a driver install. Version bumps are
# not committed back to the repository, so the answer is derived from history:
# it is the first release that contains the last commit touching driver code.
# The app compares this version with the installed driver to decide whether an
# update is needed, so a stale value would leave users on an old driver.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
cd "$(dirname "$SCRIPT_DIR")"

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <release-tag>" >&2
    exit 2
fi
TAG="$1"

if ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    echo "ERROR: tag '$TAG' does not exist" >&2
    exit 1
fi

DRIVER_PATHS=(
    packages/driver/src
    packages/driver/include
    packages/driver/CMakeLists.txt
    packages/driver/vendor/libASPL
)

LAST_CHANGE="$(git log -1 --format=%H "refs/tags/$TAG" -- "${DRIVER_PATHS[@]}")"
if [ -z "$LAST_CHANGE" ]; then
    echo "ERROR: no commit touching driver code is reachable from '$TAG' (shallow clone?)" >&2
    exit 1
fi

FIRST_RELEASE="$(git tag --contains "$LAST_CHANGE" --merged "refs/tags/$TAG" \
    --sort=version:refname --list 'v*' | sed -n 1p)"
if [ -z "$FIRST_RELEASE" ]; then
    echo "ERROR: no v* tag contains driver commit $LAST_CHANGE" >&2
    exit 1
fi

printf '%s\n' "${FIRST_RELEASE#v}"
