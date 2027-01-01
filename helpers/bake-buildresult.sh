#!/usr/bin/env bash
# bake-buildresult.sh — Emit #595 build-result artifacts from a bake run's
# --metadata-file output, so coverage-checkpoint can aggregate bake jobs
# alongside the existing flat-matrix build jobs without modification.
#
# Usage (library):
#   source helpers/bake-buildresult.sh
#   emit_bake_build_results <metadata_file> <arch> <out_dir> <container...>
#
# Usage (standalone):
#   helpers/bake-buildresult.sh <metadata_file> <arch> <out_dir> <container...>
#
# Arguments:
#   metadata_file  — path to bake's --metadata-file JSON (keyed by target id).
#                    MAY be absent or empty; handled fail-closed (all → failure).
#   arch           — amd64 | arm64
#   out_dir        — directory to write build-result-<c>-<tag>-<arch>.json files
#   container...   — one or more container names to emit results for
#
# Output format (per file): {"container","variant","tag","arch","result"}
#   result ∈ "success" | "failure"
#   A target is "success" IFF its target_id is a key in the metadata AND that
#   key has a valid "containerimage.digest": "sha256:" and 64 lowercase
#   hexadecimal digits. Everything else is "failure" (fail-closed).
#
# bake_publish runs the build that writes the metadata file, and
# bake_require_digests gives the verdict on the results of an architecture.
#
# ---------------------------------------------------------------------------
# Resolve paths robustly whether sourced or executed directly
# ---------------------------------------------------------------------------
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    _BBR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
else
    _BBR_SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fi

# shellcheck source=./logging.sh
source "${_BBR_SCRIPT_DIR}/logging.sh"
# shellcheck source=./retry.sh
source "${_BBR_SCRIPT_DIR}/retry.sh"

# The form of a digest that the image tests and the merge accept. The whole value
# is checked inside jq: Bash drops a final newline.
# shellcheck disable=SC2016  # jq source, not a shell expansion
_BAKE_DIGEST_JQ='def valid_digest: type == "string" and test("\\Asha256:[a-f0-9]{64}\\z");'

# ---------------------------------------------------------------------------
# bake_publish <metadata_file> <docker buildx bake arguments...>
#
# Builds and pushes the targets, in at most three attempts. An image that does
# not build does not stop the independent ones. An image can change digest, or be
# missing, from one attempt to the next: <metadata_file> keeps for each target the
# metadata of its last attempt that gave a valid digest. An attempt whose metadata
# cannot be written there fails.
# Returns the result of the last attempt.
# ---------------------------------------------------------------------------
bake_publish() {
    rm -f -- "$1"
    retry_with_backoff 3 10 _bake_publish_attempt "$@"
}

_bake_publish_attempt() {
    local kept="$1" attempt="$1.attempt" result=0 merged
    shift
    rm -f -- "$attempt" || return 1
    docker buildx bake --jobs=defer-error "$@" --metadata-file "$attempt" || result=$?
    # Buildx writes no file when an attempt stops early: nothing to keep.
    [[ -s "$attempt" ]] || return "$result"
    [[ -s "$kept" ]] || printf '{}\n' > "$kept" || return 1
    if merged=$(jq -cn --slurpfile kept "$kept" --slurpfile attempt "$attempt" "${_BAKE_DIGEST_JQ}"'
            if ($attempt | length) == 1 and ($attempt[0] | type == "object") then
                $kept[0] + ($attempt[0]
                    | with_entries(select(.value | type == "object" and (.["containerimage.digest"] | valid_digest))))
            else error("not one object") end
        ' 2>/dev/null); then
        # Written beside, then renamed: a write that fails leaves what was kept.
        if ! printf '%s\n' "$merged" > "$kept.new" || ! mv -fT -- "$kept.new" "$kept"; then
            printf '::warning::The metadata of a bake attempt cannot be written: the attempt counts as failed.\n' >&2
            return 1
        fi
    else
        printf '::warning::The metadata of a bake attempt cannot be read: its images keep the digest of an earlier attempt, if any.\n' >&2
    fi
    return "$result"
}

# ---------------------------------------------------------------------------
# bake_require_digests <results_dir> <arch>
#
# Names each image of the plan that has no valid digest, and fails if there is one.
# A result that cannot be read counts as one without digest.
# ---------------------------------------------------------------------------
bake_require_digests() {
    local file image missing=0
    for file in "$1"/build-result-*-"$2".json; do
        [[ -e "$file" ]] || continue
        image=$(jq -er '"\(.result) \(.container):\(.tag)"' "$file") || image="failure $(basename "$file")"
        [[ "$image" != "success "* ]] || continue
        printf '::error::%s (%s) was not built and pushed with a valid digest. See the log of the build step.\n' \
            "${image#* }" "$2" >&2
        missing=1
    done
    (( missing == 0 ))
}

# ---------------------------------------------------------------------------
# emit_bake_build_results
# ---------------------------------------------------------------------------
emit_bake_build_results() {
    local metadata_file="$1"
    local arch="$2"
    local out_dir="$3"
    shift 3
    local -a containers=("$@")

    # ------------------------------------------------------------------
    # Step 1: enumerate cells via generate-bake-hcl.sh --cells
    # stderr passes through to the caller (generator may emit ::error:: or
    # ::warning:: annotations that must surface in CI logs).
    #
    # When BAKE_GENERATE_ALL_RETAINED=true, pass --all-retained so the
    # result set matches the built set (mirrors the RETAINED_FLAG decision
    # in the bake build steps).
    # ------------------------------------------------------------------
    local cells_json
    local generator="${_BBR_SCRIPT_DIR}/../scripts/generate-bake-hcl.sh"
    local -a cells_args=("--cells")
    if [[ "${BAKE_GENERATE_ALL_RETAINED:-}" == "true" ]]; then
        cells_args+=("--all-retained")
    fi
    if [[ "${BAKE_GENERATE_FINAL_BUILD:-}" == "true" ]]; then
        cells_args+=("--include-final-build")
    fi
    # Match the scoped bake build set. If this helper enumerates unscoped
    # cells, scoped-out targets that are absent from metadata become false
    # failures in coverage lineage.
    [[ -n "${SCOPE_VERSIONS:-}" ]] && cells_args+=("--scope-versions" "${SCOPE_VERSIONS}")
    [[ -n "${SCOPE_FLAVORS:-}" ]] && cells_args+=("--scope-flavors" "${SCOPE_FLAVORS}")
    [[ -n "${BUILD_SCOPE:-}" ]] && cells_args+=("--scope" "${BUILD_SCOPE}")
    [[ -n "${CONTAINER_SCOPES:-}" ]] && cells_args+=("--container-scopes" "${CONTAINER_SCOPES}")
    if ! cells_json=$("$generator" "${cells_args[@]}" "${containers[@]}"); then
        printf '::error::bake-buildresult: --cells failed for %s\n' \
            "${containers[*]}" >&2
        return 1
    fi

    # ------------------------------------------------------------------
    # Step 2: load metadata — absent/empty/invalid → empty object (fail-closed)
    # ------------------------------------------------------------------
    local metadata='{}'
    if [[ -f "$metadata_file" ]] && [[ -s "$metadata_file" ]]; then
        if jq -e 'type == "object"' "$metadata_file" >/dev/null 2>&1; then
            metadata=$(jq -c '.' "$metadata_file")
        else
            printf '::warning::bake-buildresult: metadata file %q is not a JSON object; treating as empty — all cells will be marked failure\n' \
                "$metadata_file" >&2
        fi
    else
        printf '::warning::bake-buildresult: metadata file %q absent or empty — all cells will be marked failure\n' \
            "$metadata_file" >&2
    fi

    # ------------------------------------------------------------------
    # Step 3 + 4: iterate cells, determine result, write artifact files
    # ------------------------------------------------------------------
    mkdir -p "$out_dir"

    local ncells
    ncells=$(jq 'length' <<< "$cells_json")

    local n_success=0
    local n_failure=0
    local i
    for (( i=0; i<ncells; i++ )); do
        local cell
        cell=$(jq -c ".[$i]" <<< "$cells_json")

        local container tag variant target_id
        container=$(jq -r '.container'        <<< "$cell")
        tag=$(jq -r '.tag'                    <<< "$cell")
        variant=$(jq -r '.variant // ""'      <<< "$cell")
        target_id=$(jq -r '.target_id // ""'  <<< "$cell")

        # Success only with a valid digest in the metadata of this target.
        local result="failure"
        if jq -e --arg tid "$target_id" "${_BAKE_DIGEST_JQ}"'
                .[$tid] | type == "object" and (.["containerimage.digest"] | valid_digest)
            ' <<< "$metadata" >/dev/null; then
            result="success"
        fi

        # Write artifact — shape is IDENTICAL to auto-build.yaml:1054-1061
        local out_file="${out_dir}/build-result-${container}-${tag}-${arch}.json"
        jq -cn \
            --arg c  "$container" \
            --arg v  "$variant" \
            --arg t  "$tag" \
            --arg a  "$arch" \
            --arg r  "$result" \
            '{container:$c, variant:$v, tag:$t, arch:$a, result:$r}' \
            > "$out_file"

        if [[ "$result" == "success" ]]; then
            if [[ -n "${BAKE_PUSHED_CELLS_FILE:-}" ]]; then
                jq -c --arg tid "$target_id" --argjson cell "$cell" '
                    .[$tid]["containerimage.digest"] as $digest
                    | $cell
                    | {container, tag, version: (.matrix_version // ""),
                       variant: (.variant // ""), flavor: (.flavor // ""), digest: $digest}
                ' <<< "$metadata" >> "$BAKE_PUSHED_CELLS_FILE"
            fi
            (( n_success++ )) || true
        else
            (( n_failure++ )) || true
        fi
    done

    # ------------------------------------------------------------------
    # Step 5: summary notice
    # ------------------------------------------------------------------
    printf '::notice::bake-buildresult: %d success, %d failure (arch %s)\n' \
        "$n_success" "$n_failure" "$arch" >&2

    return 0
}

# ---------------------------------------------------------------------------
# bake_pushed_cells <file> — the lines of BAKE_PUSHED_CELLS_FILE as one JSON
# array on one line. A cell of both plans is there once.
# ---------------------------------------------------------------------------
bake_pushed_cells() {
    [[ -f "$1" ]] || { echo '[]'; return 0; }
    jq -cs 'unique_by([.container, .tag])' "$1"
}

# ---------------------------------------------------------------------------
# main — standalone entry point
# ---------------------------------------------------------------------------
main() {
    if [[ $# -lt 3 ]]; then
        printf 'Usage: %s <metadata_file> <arch> <out_dir> <container...>\n' \
            "$(basename "$0")" >&2
        return 1
    fi
    emit_bake_build_results "$@"
}

# Guard so bats can source this file without invoking main
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
