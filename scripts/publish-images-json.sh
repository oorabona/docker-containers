#!/usr/bin/env bash
# Put the image list in the site sources, or the one already online when a new
# one cannot be built. The file then keeps its own, older date.
#
# With neither, no file is written and the site is published without the list.
#
# Usage: scripts/publish-images-json.sh <containers.yml> <output>
# Always exits 0: the list never stops the dashboard from being published.

set -uo pipefail

CONTAINERS="${1:-}"
OUTPUT="${2:-}"
ONLINE_URL="https://oorabona.github.io/docker-containers/images.json"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Bounded so that a slow registry leaves time for the rest of the job.
if timeout -k 10 600 "$SCRIPT_DIR/generate-images-json.sh" "$CONTAINERS" "$OUTPUT"; then
    exit 0
fi

# Retried, because the site drops the list when this read fails too.
online=$(curl -fsSL --connect-timeout 5 --max-time 30 --retry 3 "$ONLINE_URL") || online=""
if ! jq -e '.format == 1 and (.images | length > 0)' <<<"$online" >/dev/null 2>&1; then
    echo "::warning::images.json could not be rebuilt and no valid list was read online; the site is published without it"
    exit 0
fi

# Renamed into place, so that a failed write never leaves half a list.
trap 'rm -f "${temporary:-}"' EXIT
if temporary=$(mktemp "$OUTPUT.XXXXXX") && printf '%s\n' "$online" > "$temporary" \
    && chmod 644 "$temporary" && mv -fT "$temporary" "$OUTPUT"; then
    echo "::warning::images.json could not be rebuilt; keeping the published list of $(jq -c .date "$OUTPUT")"
else
    echo "::warning::images.json could not be rebuilt and the published list could not be written to $OUTPUT"
fi
exit 0
