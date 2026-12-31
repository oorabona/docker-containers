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

# Version of the tor package in Alpine's current stable release, the one
# library/alpine:latest is built from, for one architecture.
alpine_tor_version() {
    local arch="$1" package_version

    package_version=$(curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 \
        "https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/${arch}/APKINDEX.tar.gz" \
        | tar -xzO -f - APKINDEX \
        | awk '/^P:/ { name = substr($0, 3) } /^V:/ && name == "tor" { print substr($0, 3) }')

    if [[ ! "$package_version" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)-r[0-9]+$ ]]; then
        echo "No usable tor version in Alpine's ${arch} package index: '${package_version}'" >&2
        return 1
    fi
    echo "${BASH_REMATCH[1]}"
}

amd64_version=$(alpine_tor_version x86_64)
arm64_version=$(alpine_tor_version aarch64)
# Alpine publishes each architecture on its own: a version is available once both have it.
upstream_version=$(printf '%s\n' "$amd64_version" "$arm64_version" | sort -V | head -n 1)

case "${1:-}" in
    --upstream)
        echo "$upstream_version"
        ;;
    *)
        echo "${upstream_version}${TAG_SUFFIX}"
        ;;
esac
