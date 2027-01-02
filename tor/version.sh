#!/usr/bin/env bash
# Get the Tor version Alpine currently packages.
#
# The image installs Alpine's tor package, so an upstream release becomes
# available here when Alpine ships it, not when the Tor Project tags it.
#
#   version.sh --upstream         -> Tor version, e.g. 0.4.9.18
#   version.sh --tag-suffix       -> image tag suffix, e.g. -alpine
#   version.sh --registry-pattern -> regex for published default tags

set -euo pipefail

TAG_SUFFIX="-alpine"

case "${1:-}" in
    --registry-pattern)
        echo "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+${TAG_SUFFIX}$"
        exit 0
        ;;
    --tag-suffix)
        echo "$TAG_SUFFIX"
        exit 0
        ;;
esac

# Version of the tor package in Alpine's current stable release, for one
# architecture. The base image can stay on the previous release for a short
# time after a new one; the build then checks the version it really installs.
#
# No --retry: curl would write the new attempt after the bytes of the broken one
# in the same pipe. -q ignores a user's .curlrc, which could turn retries back
# on. Both downloads together take 24 s at most, below the 30 s that
# validate-version-scripts.sh gives this script outside CI.
alpine_tor_version() {
    local arch="$1" package_version

    package_version=$(curl -q -fsSL --proto '=https' --connect-timeout 5 --max-time 12 \
        "https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/${arch}/APKINDEX.tar.gz" \
        | tar -xzO -f - APKINDEX \
        | awk '/^P:/ { name = substr($0, 3) } /^V:/ && name == "tor" { print substr($0, 3) }') || {
        echo "Could not read Alpine's ${arch} package index" >&2
        return 1
    }

    if [[ ! "$package_version" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)-r[0-9]+$ ]]; then
        echo "No usable tor version in Alpine's ${arch} package index" >&2
        return 1
    fi
    echo "${BASH_REMATCH[1]}"
}

amd64_version=$(alpine_tor_version x86_64)
arm64_version=$(alpine_tor_version aarch64)
# Alpine publishes each architecture on its own. While they differ, no version
# can be built for both.
if [[ "$amd64_version" != "$arm64_version" ]]; then
    echo "Alpine has tor ${amd64_version} for x86_64 and ${arm64_version} for aarch64" >&2
    exit 1
fi
upstream_version="$amd64_version"

case "${1:-}" in
    --upstream)
        echo "$upstream_version"
        ;;
    *)
        echo "${upstream_version}${TAG_SUFFIX}"
        ;;
esac
