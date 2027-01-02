#!/usr/bin/env bash
# bake-managed.sh — What goes to bake, the build path of the Linux images (ADR-013).
#
# Usage (library):
#   source helpers/bake-managed.sh
#   bake_managed_containers                       # echoes the space-separated names
#   partition_builds <builds_json> [force_matrix] # prints {"bake":[...],"matrix":[...]}
#   bake_plan_outputs <bake_builds>               # inputs of the bake plan of a run
#
# Usage (standalone):
#   helpers/bake-managed.sh partition <builds_json_or_@file> [force_matrix]
#
# Requirements: bash 4+, jq, yq

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve script dir robustly whether sourced or executed directly
# ---------------------------------------------------------------------------
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    _BM_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
else
    _BM_SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fi

# shellcheck source=./logging.sh
# shellcheck disable=SC1091
source "${_BM_SCRIPT_DIR}/logging.sh"

# ---------------------------------------------------------------------------
# bake_managed_containers
#
# Echoes the names of the containers of the repository, separated by spaces: the
# directories that hold a Dockerfile, as `./make list` gives them.
# BAKE_MANAGED_CONTAINERS (space-separated), when not empty, replaces them.
# ---------------------------------------------------------------------------
bake_managed_containers() {
    local names="${BAKE_MANAGED_CONTAINERS:-}"
    [[ -n "$names" ]] || names=$(list_containers "${_BM_SCRIPT_DIR}/..") || return 1
    echo "${names//$'\n'/ }"
}

# ---------------------------------------------------------------------------
# _has_extension_pipeline <container>
#
# Returns 0 (true) if the container owns an extension sub-pipeline via
# <container>/extensions/config.yaml; returns 1 otherwise.
# ---------------------------------------------------------------------------
_has_extension_pipeline() {
    local container="$1"
    local repo_root
    repo_root="${PROJECT_ROOT:-$(dirname "${_BM_SCRIPT_DIR}")}"

    [[ -f "${repo_root}/${container}/extensions/config.yaml" ]]
}

# ---------------------------------------------------------------------------
# bake_final_build_enabled <container>
#
# Returns 0 (true) if the container declares build.bake_final_build: true in
# variants.yaml; returns 1 (false) otherwise.  Tolerates a missing file, a
# missing field, or a non-true value — all default to false.
# ---------------------------------------------------------------------------
bake_final_build_enabled() {
    local container="$1"
    local repo_root
    repo_root="${PROJECT_ROOT:-$(dirname "${_BM_SCRIPT_DIR}")}"
    local variants_file="${repo_root}/${container}/variants.yaml"

    if [[ ! -f "$variants_file" ]]; then
        return 1
    fi

    local val
    val=$(yq -r '.build.bake_final_build // false' "$variants_file" 2>/dev/null) || return 1
    [[ "$val" == "true" ]]
}

# ---------------------------------------------------------------------------
# extension_containers_in <builds_json> [any|final]
#
# Prints a compact JSON array of sorted-unique container names from builds_json
# that have extensions/config.yaml.  In "final" mode, containers must also opt
# into build.bake_final_build:true.
# ---------------------------------------------------------------------------
extension_containers_in() {
    local builds_json="$1"
    local mode="${2:-any}"

    if [[ "$mode" != "any" && "$mode" != "final" ]]; then
        echo "::error::extension_containers_in: mode must be any or final" >&2
        return 1
    fi

    if [[ -z "$builds_json" ]]; then
        echo "::error::extension_containers_in: empty input" >&2
        return 1
    fi

    if ! echo "$builds_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
        echo "::error::extension_containers_in: input is not a JSON array" >&2
        return 1
    fi

    local -a containers=()
    local container
    while IFS= read -r container; do
        [[ -n "$container" ]] || continue
        _has_extension_pipeline "$container" || continue
        if [[ "$mode" == "final" ]]; then
            bake_final_build_enabled "$container" || continue
        fi
        containers+=("$container")
    done < <(echo "$builds_json" | jq -r '[.[] | .container // empty] | unique | .[]')

    if [[ ${#containers[@]} -eq 0 ]]; then
        echo '[]'
    else
        printf '%s\n' "${containers[@]}" | jq -R . | jq -s -c 'sort | unique'
    fi
}

# ---------------------------------------------------------------------------
# partition_builds <builds_json> [<force_matrix>]
#
# Given the `builds` JSON array, prints a compact JSON object:
#   {"bake": [...Linux cells...], "matrix": [...the other cells...]}
#
# A cell whose .os is "linux", empty or absent is a Linux cell. Neither its container
# nor its version counts. When <force_matrix> is "true", every cell goes to .matrix.
#
# Cell order within each partition is preserved.
#
# Fail-closed: malformed input (not a JSON array) writes ::error:: to stderr
# and returns 1.  Empty input [] returns {"bake":[],"matrix":[]}.
# ---------------------------------------------------------------------------
partition_builds() {
    local builds_json="$1"
    local force_matrix="${2:-false}"

    # Validate: must be a non-empty string
    if [[ -z "$builds_json" ]]; then
        echo "::error::partition_builds: empty input" >&2
        return 1
    fi

    # Validate: must be a JSON array
    if ! echo "$builds_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
        echo "::error::partition_builds: input is not a JSON array" >&2
        return 1
    fi

    jq -c --arg force_matrix "$force_matrix" '
        def to_bake: $force_matrix != "true" and ((.os // "") | . == "" or . == "linux");
        {bake: map(select(to_bake)), matrix: map(select(to_bake | not))}' <<< "$builds_json"
}

# ---------------------------------------------------------------------------
# bake_plan_outputs <bake_builds_json>
#
# Prints, as name=value lines for $GITHUB_OUTPUT, what makes the generator plan the
# cells routed to bake, once it has --all-retained:
#   containers        their containers, separated by spaces
#   container_scopes  the versions and the flavors of these cells for each container
#
# A container with a cell without flavor has no filter on flavors: that filter cannot
# name such a cell. The map does not hold the variants: a run limited by `scope` gives
# it to the generator too.
# ---------------------------------------------------------------------------
bake_plan_outputs() {
    jq -r '
        def csv($field): map(.[$field]) | unique | join(",");
        group_by(.container) | map({key: .[0].container, value: (
            {versions: csv("version")}
            + if all(.[]; (.flavor // "") != "") then {flavors: csv("flavor")} else {} end)})
        | "containers=\(map(.key) | join(" "))",
          "container_scopes=\(from_entries | tojson)"' <<< "$1"
}

# ---------------------------------------------------------------------------
# main — CLI entry point (only when executed directly, not sourced)
# ---------------------------------------------------------------------------
main() {
    local cmd="${1:-}"
    case "$cmd" in
        partition)
            if [[ $# -lt 2 ]]; then
                printf 'Usage: %s partition <builds_json_or_@file> [force_matrix]\n' \
                    "$(basename "$0")" >&2
                return 1
            fi
            local input="$2"
            local force_matrix_arg="${3:-false}"
            # Support @file syntax: @path reads from file
            if [[ "$input" == @* ]]; then
                local filepath="${input#@}"
                input="$(cat "$filepath")"
            fi
            partition_builds "$input" "$force_matrix_arg"
            ;;
        *)
            printf 'Usage: %s partition <builds_json_or_@file> [force_matrix]\n' \
                "$(basename "$0")" >&2
            return 1
            ;;
    esac
}

# Guard: only invoke main when executed directly (not sourced by bats or callers)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
