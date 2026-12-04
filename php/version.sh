#!/bin/bash
# Single-purpose: Get latest upstream PHP version
# Also defines registry pattern for published versions

# For make script: registry pattern for published versions
if [ "$1" = "--registry-pattern" ]; then
    echo "^[0-9]+\.[0-9]+\.[0-9]+-fpm-alpine$"
    exit 0
fi

if [ "$1" = "--tag-suffix" ]; then
    echo "-fpm-alpine"
    exit 0
fi

script_dir="$(dirname "$0")"
pattern="^[0-9]+\.[0-9]+\.[0-9]+-fpm-alpine$"

# APCu releases before 5.1.29 do not build against PHP 8.6 (php_verror()
# signature change, krakjoe/apcu#634), so while config.yaml pins one of them
# upstream discovery stays on the 8.5 line. The dependency monitor tracks
# APCU_VERSION; its bump to 5.1.29 lifts this cap and the next run offers 8.6.
apcu_version="$(yq -r '.build_args.APCU_VERSION // ""' "$script_dir/config.yaml")" || exit 1
if [[ -z "$apcu_version" ]]; then
    echo "php/version.sh: build_args.APCU_VERSION missing from config.yaml" >&2
    exit 1
fi
if [[ "$(printf '%s\n' "$apcu_version" 5.1.29 | sort -V | head -n 1)" != "5.1.29" ]]; then
    pattern="^8\.5\.[0-9]+-fpm-alpine$"
fi

# Get latest upstream version from official PHP registry using direct helper symlink
"$script_dir/../helpers/latest-docker-tag" library/php "$pattern"
