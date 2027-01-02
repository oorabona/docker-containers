#!/usr/bin/env bash
# Download the GitHub Actions runner agent into the build context, for the
# Dockerfile to read it there instead of downloading it inside BuildKit.
#
# Usage: prepare-build-context.sh <version> [amd64|arm64] [linux|windows]
#
# Writes runner-<version>.tar.gz for Linux, so that several versions can be built
# from one context, and runner.zip for Windows, beside this script. An archive
# already there under that name is removed first, and the new one takes its place
# once its download has succeeded.
#
# Environment:
#   GITHUB_TOKEN           when set, and gh is installed, gh downloads instead of curl
#   RUNNER_FETCH_ATTEMPTS  attempts (5)
#   RUNNER_FETCH_DELAY     seconds before the second one, doubled each time (5)
#   RUNNER_FETCH_TIMEOUT   seconds given to each attempt (180)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../helpers/logging.sh"
source "$SCRIPT_DIR/../helpers/retry.sh"

VERSION="${1:?Usage: prepare-build-context.sh <version> [amd64|arm64] [linux|windows]}"

# The version goes into a URL, a gh pattern and a file name.
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    log_error "Not a runner version: $VERSION"
    exit 1
}
case "${2:-amd64}" in
    amd64) ARCH=x64 ;;
    arm64) ARCH=arm64 ;;
    *) log_error "Unknown architecture for runner $VERSION: $2"; exit 1 ;;
esac
case "${3:-linux}" in
    linux)   FILE="actions-runner-linux-${ARCH}-${VERSION}.tar.gz"; TARGET="$SCRIPT_DIR/runner-${VERSION}.tar.gz" ;;
    windows) FILE="actions-runner-win-${ARCH}-${VERSION}.zip"; TARGET="$SCRIPT_DIR/runner.zip" ;;
    *) log_error "Unknown platform for runner $VERSION: $3"; exit 1 ;;
esac

rm -f -- "$TARGET"
# Beside the target, so that the last step is a rename.
DOWNLOAD_DIR=$(mktemp -d "$SCRIPT_DIR/runner.XXXXXX")
trap 'rm -rf -- "$DOWNLOAD_DIR"' EXIT

# Prefer gh CLI (authenticated, avoids CDN 404 issues) over curl
if command -v gh &>/dev/null && [[ -n "${GITHUB_TOKEN:-}" ]]; then
    fetch=(gh release download "v${VERSION}" --repo actions/runner --pattern "$FILE" --dir "$DOWNLOAD_DIR" --clobber)
else
    fetch=(curl -fsSL "https://github.com/actions/runner/releases/download/v${VERSION}/${FILE}" -o "$DOWNLOAD_DIR/$FILE")
fi

# An attempt starts without what the one before it left, and fails when it gives no
# file or an empty one.
fetch_once() {
    rm -f -- "$DOWNLOAD_DIR/$FILE" || return 1
    timeout -k 5 "${RUNNER_FETCH_TIMEOUT:-180}" "${fetch[@]}" && [[ -s "$DOWNLOAD_DIR/$FILE" ]]
}

log_info "Downloading runner agent: $FILE"
if ! retry_with_backoff "${RUNNER_FETCH_ATTEMPTS:-5}" "${RUNNER_FETCH_DELAY:-5}" fetch_once; then
    log_error "Runner agent $VERSION was not downloaded: $FILE"
    exit 1
fi
mv -- "$DOWNLOAD_DIR/$FILE" "$TARGET"
log_info "Runner agent ready: $TARGET"
