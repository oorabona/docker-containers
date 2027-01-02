#!/usr/bin/env bash
# Says whether the published index of each PostgreSQL extension, at its configured
# version, was built on both architectures from the recipe of this commit.
#   extension-recipes.sh plan    gives the extension jobs the other ones to build too
#   extension-recipes.sh verify  fails if there is one, or if an image or a recipe cannot be read
# Reads VERSIONS_MAP, CONTAINER_SCOPES, SCOPE_VERSIONS, SCOPE_EXTENSIONS, REBUILD,
# FORCE_EXTENSION_BUILDS and GITHUB_EVENT_NAME.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=/dev/null
source helpers/extension-utils.sh
# shellcheck source=/dev/null
source helpers/container-scopes.sh

config=postgres/extensions/config.yaml
majors=$(tr '|' '\n' <<< "$VERSIONS_MAP" | sed -n 's/^postgres://p')
: "${majors:?VERSIONS_MAP has no version of postgres}"
scopes=${CONTAINER_SCOPES:-}
[[ -n "$scopes" ]] || scopes=$(jq -cn --arg v "${SCOPE_VERSIONS:-}" --arg e "${SCOPE_EXTENSIONS:-}" \
    '{postgres: ({versions: $v, extensions: $e} | map_values(select(. != "")))}')
in_scope=$(container_scope_field "$scopes" postgres versions)
limit=$(container_scope_field "$scopes" postgres extensions)
force=${FORCE_EXTENSION_BUILDS:-}
[[ "$REBUILD" != "force" && "$REBUILD" != "all" ]] || force=true

# What a push changes limits the builds. What a person asks for also limits the reading.
read_only=$limit forced=""
[[ "$GITHUB_EVENT_NAME" != "push" ]] || read_only=""
[[ "$1" != "plan" || "$force" != "true" ]] || forced=${limit:-*}

stale=() stale_images=() unread=()
for major in ${majors//,/ }; do
    [[ -z "$in_scope" || ",$in_scope," == *",$major,"* ]] || continue
    extensions=$(list_extensions_by_priority "$config" "$major")
    for ext in $extensions; do
        [[ -z "$read_only" || ",$read_only," == *",$ext,"* ]] || continue
        [[ "$forced" != "*" && ",$forced," != *",$ext,"* ]] || continue
        if ! recipe=$(ext_recipe "${config%/*}/build/$ext.Dockerfile" "$(ext_config "$ext" repo "$config")"); then
            unread+=("the recipe of $ext")
            continue
        fi
        image=$(ext_image_name "$ext" "$(ext_config "$ext" version "$config")" "$major")
        rc=0; ext_has_recipe "$image" "$recipe" || rc=$?
        # An image that cannot be read holds PostgreSQL back: it is read once more.
        [[ "$rc" -lt 2 || "$1" == "plan" ]] || { sleep 5; rc=0; ext_has_recipe "$image" "$recipe" || rc=$?; }
        case "$rc" in
            0) ;;
            1) stale+=("$ext"); stale_images+=("$image") ;;
            *) unread+=("$image") ;;
        esac
    done
done

if [[ "$1" == "verify" ]]; then
    [[ ${#stale[@]} -eq 0 ]] || echo "::error::PostgreSQL is held back: not built from the recipe of this commit: ${stale_images[*]}"
    [[ ${#unread[@]} -eq 0 ]] || echo "::error::PostgreSQL is held back: cannot read ${unread[*]}"
    [[ ${#stale[@]} -eq 0 && ${#unread[@]} -eq 0 ]]
    exit
fi

[[ ${#unread[@]} -eq 0 ]] || echo "::warning::The recipe of these extensions is not checked before the builds: cannot read ${unread[*]}"
[[ ${#stale[@]} -gt 0 ]] || exit 0
echo "Not built from the recipe of this commit: ${stale_images[*]}"
echo "stale_extensions=$(printf '%s\n' "${stale[@]}" | LC_ALL=C sort -u | paste -sd, -)" >> "$GITHUB_OUTPUT"
# Without a limit, the jobs already go through every extension.
# shellcheck disable=SC2086
[[ -z "$limit" ]] || echo "container_scopes=$(jq -c --arg e "$(printf '%s\n' ${limit//,/ } "${stale[@]}" |
    LC_ALL=C sort -u | paste -sd, -)" '.postgres.extensions = $e' <<< "$scopes")" >> "$GITHUB_OUTPUT"
