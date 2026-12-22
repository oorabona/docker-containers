#!/usr/bin/env bash
# Build the machine-readable list of published images from the dashboard data.
#
# The names, descriptions and tags are those of the dashboard page; the
# platforms and exact compressed sizes are read from the registry. The list is
# complete or it is not written: only a size may be unknown (null).
#
# "version" is the repository's own version entry that the tag belongs to, as
# free text, with its suffix if it has one: "0.4.9.18-alpine", or "18" for
# postgres, whose heading on the page is "18-alpine". It is not always the bare
# upstream version.
#
# Usage: scripts/generate-images-json.sh <containers.yml> <output>
# Exit 0 with the output written, or 1 with the output untouched.

set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <containers.yml> <output>" >&2
    exit 1
fi
CONTAINERS="$1"
OUTPUT="$2"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../helpers/logging.sh
# shellcheck disable=SC1091
source "$ROOT_DIR/helpers/logging.sh"
# shellcheck source=../helpers/registry-utils.sh
# shellcheck disable=SC1091
source "$ROOT_DIR/helpers/registry-utils.sh"

refuse() {
    log_error "Image list not written: $*"
    exit 1
}

# The default tag follows docs/site/_includes/container-card.html: first variant
# of the first version, else first variant, else the current version.
# A version without variants (its build lineage is missing) keeps its own tag.
list=$(yq -o json '.' "$CONTAINERS" | jq '
    [.[] | . as $image | {
        name,
        description,
        registry: ("ghcr.io/" + .github_username + "/" + .name),
        defaultTag: (.versions[0].variants[0].tag // .variants[0].tag // .current_version),
        tags: (
            if .versions then
                [.versions[] | .tag as $version | (.base_tag // .tag) as $own
                 | if (.variants // []) == [] then {tag: $own, $version}
                   else .variants[] | {tag, $version} end]
            elif .variants then [.variants[] | {tag, version: $image.current_version}]
            else [{tag: .current_version, version: .current_version}] end)
    }]') || refuse "cannot read $CONTAINERS"

problem=$(jq -r '
    def text: type == "string" and length > 0;
    def repeated: group_by(.) | map(select(length > 1) | .[0]) | first // empty;
    if length == 0 then "no image" else
        ([.[].name] | repeated | "image \(.) appears twice"),
        (.[] | . as $image
         | (select([.name, .description, .defaultTag, .tags[][]] | all(text) | not)
            | "\($image.name) has an empty value"),
           (select(.registry | contains("//")) | "\(.name) has no registry owner"),
           ([.tags[].tag] | repeated | "\($image.name):\(.) appears twice"),
           (select([.tags[].tag] | index($image.defaultTag) == null)
            | "default tag \(.defaultTag) is not a tag of \(.name)"))
    end' <<<"$list") || refuse "cannot check the images of $CONTAINERS"
[[ -z "$problem" ]] || refuse "$problem"

# Settle the cache directory here: ghcr_get_platforms runs in a subshell.
_ghcr_ensure_cachedir

tags=$(jq -r '.[] | (.registry | ltrimstr("ghcr.io/")) as $repository
    | .tags[] | [$repository, .tag] | @tsv' <<<"$list")
platforms=""
while IFS=$'\t' read -r repository tag; do
    found=$(ghcr_get_platforms "$repository" "$tag") \
        || refuse "the registry gave no valid answer for $repository:$tag"
    platforms+="$found"$'\n'
done <<<"$tags"

temporary=$(mktemp "$OUTPUT.XXXXXX")
trap 'rm -f "$temporary"' EXIT
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
# One line of platforms was read per tag, in the order of the list.
jq -s --argjson images "$list" --arg date "$now" '
    . as $platforms
    | {format: 1, $date, images: $images}
    | reduce ([paths(objects and has("tag"))] | to_entries[]) as $entry
        (.; setpath($entry.value + ["platforms"]; $platforms[$entry.key]))' \
    <<<"$platforms" > "$temporary"
chmod 644 "$temporary"
mv -fT "$temporary" "$OUTPUT"
# The list is in place: a message that cannot be printed is not a failure. The
# subshell keeps a closed pipe from ending the script.
(log_success "$(wc -l <<<"$tags") tags in $OUTPUT") || true
