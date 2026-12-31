#!/usr/bin/env bash
# bake-merge-manifests.sh — ADR-013 R3: merge per-arch intermediate refs into
# final published multi-arch manifests on GHCR (strict/fail-closed).
#
# Usage:
#   scripts/bake-merge-manifests.sh                    # whole fleet
#   scripts/bake-merge-manifests.sh web-shell debian   # specific containers
#
# The cell plan comes from:
#   scripts/generate-bake-hcl.sh --cells [containers...]
#
# For each cell the script creates a merged manifest from the two digests that
# scripts/test-pushed-images.sh tested, one per architecture. A cell is refused
# when either list lacks it, or when <intermediate_ref>-amd64 or -arm64 no longer
# points to the tested digest. The other cells are still published, and the
# script exits non-zero.
#
# Environment outside a dry run:
#   BAKE_TESTED_AMD64, BAKE_TESTED_ARM64: JSON arrays of the cells that passed
#     their test, as given by the jobs "Test images (amd64)" and "(arm64)".
#   GITHUB_RUN_ATTEMPT above 1: nothing is published unless GITHUB_REF still
#     points to GITHUB_SHA on GITHUB_SERVER_URL/GITHUB_REPOSITORY when the script
#     starts. A later move does not stop it, as in a first attempt.
#
# GHCR-ONLY: bake intermediates live only on GHCR (REMOTE_CR) per the
# egress-containment design (ADR-013).  Cross-registry DockerHub manifest
# creation is deferred to the production cutover — the existing auto-build.yaml
# pipeline continues to publish DockerHub.
#
# GHCR publish is STRICT (fail-closed): both arch sources required; any failure
# fails the cell and the overall run.
#
# Tag routing delegates to helpers/variant-utils.sh's publisher view. Rolling
# aliases are gated on is_latest_version==true to prevent retained versions
# clobbering :latest.
#
# Dry-run: set DRY_RUN=true (or DOCKER="echo docker") to emit the
# imagetools create command lines without executing them.
#
# Requirements:
#   bash 4+, docker (with buildx imagetools), jq

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BAKE_MERGE_SCRIPT_DIR="$SCRIPT_DIR"
cd "${PROJECT_ROOT}"

# ---------------------------------------------------------------------------
# Source helpers
# ---------------------------------------------------------------------------
# shellcheck source=../helpers/logging.sh
source "${PROJECT_ROOT}/helpers/logging.sh"
# shellcheck source=../helpers/retry.sh
source "${PROJECT_ROOT}/helpers/retry.sh"
# shellcheck source=../helpers/variant-utils.sh
source "${PROJECT_ROOT}/helpers/variant-utils.sh"
# shellcheck source=../helpers/collect-lines.sh
source "${PROJECT_ROOT}/helpers/collect-lines.sh"
# Reuse the legacy matrix publisher's FULL_VERSION spelling rather than
# duplicating its precise-tag derivation.  The PG_VERSION validation below is
# intentionally bake-only; forced flat-matrix and recreate-manifests paths keep
# their existing create-manifest.sh behavior.
# shellcheck source=../helpers/create-manifest.sh
# shellcheck disable=SC1091 # PROJECT_ROOT is runtime-resolved, like adjacent helpers.
source "${PROJECT_ROOT}/helpers/create-manifest.sh"
SCRIPT_DIR="$BAKE_MERGE_SCRIPT_DIR"

# Force config-only dep resolution (no lineage dir needed for merge)
export _DEPGRAPH_LINEAGE_DIR=/nonexistent

# FIX G: logging.sh already defaults DOCKER; make it explicit so set -u is
# provably safe regardless of sourcing order.
DOCKER="${DOCKER:-docker}"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# REMOTE_CR: GHCR namespace (default matches bake variable default)
REMOTE_CR="${REMOTE_CR:-ghcr.io/oorabona}"

# BAKE_MERGE_RECEIPT_DIR: optional directory for per-cell publication receipts.
# A receipt is emitted only after its non-dry-run imagetools create succeeds.
BAKE_MERGE_RECEIPT_DIR="${BAKE_MERGE_RECEIPT_DIR:-}"

# BAKE_MERGE_PUBLISHED_TAGS_FILE: optional JSONL verdict transport for the
# subsequent Docker Hub mirror.  A record is written only after the GHCR merge
# succeeds, so the mirror cannot invent a precise tag rejected by PG_VERSION.
BAKE_MERGE_PUBLISHED_TAGS_FILE="${BAKE_MERGE_PUBLISHED_TAGS_FILE:-}"

_emit_published_tags() {
    local container="$1" tag="$2"
    shift 2
    [[ -n "$BAKE_MERGE_PUBLISHED_TAGS_FILE" ]] || return 0

    local tags_json record
    if ! tags_json=$(printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(length > 0))'); then
        printf '::error::Could not construct published-tag verdict for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    if ! record=$(jq -cn --arg container "$container" --arg tag "$tag" --argjson tags "$tags_json" \
        '{container:$container, tag:$tag, published_tags:$tags}'); then
        printf '::error::Could not encode published-tag verdict for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    if ! printf '%s\n' "$record" >> "$BAKE_MERGE_PUBLISHED_TAGS_FILE"; then
        printf '::error::Could not persist published-tag verdict for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
}

# Prints the digest that passed its test for a cell on one architecture. Fails,
# saying what to do, unless the list has exactly one well-formed entry for it.
_tested_digest() {
    local arch="$1" container="$2" tag="$3" list entries digest
    local job="Test images (${arch})"
    case "$arch" in
        amd64) list="${BAKE_TESTED_AMD64:-}" ;;
        arm64) list="${BAKE_TESTED_ARM64:-}" ;;
    esac
    if ! entries=$(jq -ces --arg container "$container" --arg tag "$tag" '
            if length == 1 and (.[0] | type == "array") then .[0] else error("not one array") end
            | map(select(type == "object" and .container == $container and .tag == $tag))
        ' <<< "$list" 2>/dev/null); then
        printf '::error::%s:%s refused: the list of tested images from the job "%s" is not usable. Run that job again.\n' \
            "$container" "$tag" "$job" >&2
        return 1
    fi
    if [[ "$entries" == "[]" ]]; then
        printf '::error::%s:%s refused: not in the list of images that passed the job "%s". Run that job again; if its log does not list the image, its build gave no valid digest: start a new run.\n' \
            "$container" "$tag" "$job" >&2
        return 1
    fi
    if ! digest=$(jq -er 'if length == 1 then .[0] else empty end
            | select(all(.version, .variant, .flavor, .digest; type == "string") and .version != "")
            | .digest | select(test("\\Asha256:[a-f0-9]{64}\\z"))' <<< "$entries"); then
        printf '::error::%s:%s refused: the job "%s" gave several entries or a malformed one for it. Start a new run.\n' \
            "$container" "$tag" "$job" >&2
        return 1
    fi
    printf '%s\n' "$digest"
}

# Prints the digest a tag names now, or fails on an unreadable or partial answer.
_read_tag_digest() {
    local answer
    answer=$(timeout -k 5 30 "$DOCKER" buildx imagetools inspect --format '{{json .Manifest}}' "$1") || return 1
    jq -er '.digest | strings | select(test("\\Asha256:[a-f0-9]{64}\\z"))' <<< "$answer"
}

# Refuses a cell whose architecture tag moved since the test: a newer build exists.
_require_tag_at_digest() {
    local cell="$1" ref="$2" expected="$3" current
    if ! current=$(retry_with_backoff 3 5 _read_tag_digest "$ref"); then
        printf '::error::%s refused: could not read the current digest of %s. Run the failed jobs again.\n' \
            "$cell" "$ref" >&2
        return 1
    fi
    if [[ "$current" != "$expected" ]]; then
        printf '::error::%s refused: a newer build replaced %s (tested %s, now %s). Start a new run.\n' \
            "$cell" "$ref" "$expected" "$current" >&2
        return 1
    fi
}

# Prints the commit a branch or a tag points to; an annotated tag gives its commit.
_read_ref_commit() {
    local refs
    refs=$(timeout -k 5 30 git ls-remote "$1" "$2" "$2^{}") || return 1
    awk -v ref="$2" '$2 == ref { commit = $1 } $2 == ref "^{}" { peeled = $1 }
        END { if (peeled != "") commit = peeled; if (commit == "") exit 1; print commit }' <<< "$refs"
}

# A re-run keeps the commit and the versions of the first attempt. It may start to
# publish only while its branch or tag still points to that commit.
_require_current_ref() {
    [[ "${GITHUB_RUN_ATTEMPT:-1}" != "1" ]] || return 0
    local ref="${GITHUB_REF:-}" commit
    if [[ -z "$ref" ]] || ! commit=$(retry_with_backoff 3 5 _read_ref_commit \
            "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}" "$ref"); then
        printf '::error::Nothing more is published: could not read the commit of %s, which this re-run needs. Start a new run.\n' \
            "${ref:-GITHUB_REF}" >&2
        return 1
    fi
    if [[ "$commit" != "${GITHUB_SHA:-}" ]]; then
        printf '::error::Nothing more is published: %s moved to %s since this run started on %s. Start a new run.\n' \
            "$ref" "$commit" "${GITHUB_SHA:-an unknown commit}" >&2
        return 1
    fi
}

_postgres_pg_version_for_ref() {
    local source_ref="$1" inspect_json
    if ! inspect_json=$("$DOCKER" buildx imagetools inspect --format '{{json .Image}}' "$source_ref" 2>&1); then
        printf '%s\n' "$inspect_json" >&2
        return 1
    fi
    jq -er '[.config.Env[]? | select(startswith("PG_VERSION=")) | ltrimstr("PG_VERSION=")]
        | if length == 1 then .[0] else error("expected exactly one PG_VERSION") end' <<< "$inspect_json"
}

_emit_merge_receipt() (
    set -uo pipefail
    local container="$1" tag="$2" receipt_dir="$BAKE_MERGE_RECEIPT_DIR"
    local receipt_file staged_receipt="" receipt_json receipt_digest sha256_output
    cleanup_staged_receipt() {
        if [[ -n "$staged_receipt" && -e "$staged_receipt" ]] && ! rm -f -- "$staged_receipt"; then
            printf '::error::Could not remove staged bake merge receipt; retained: %s\n' "$staged_receipt" >&2
            return 1
        fi
    }

    [[ -n "$receipt_dir" ]] || return 0
    if ! mkdir -p -- "$receipt_dir"; then
        printf '::error::Could not create bake merge receipt directory: %s\n' "$receipt_dir" >&2
        return 1
    fi
    if ! sha256_output=$(printf '%s\0%s' "$container" "$tag" | sha256sum); then
        printf '::error::Could not hash bake merge receipt identity for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    receipt_digest="${sha256_output%%[[:space:]]*}"
    if [[ ! "$receipt_digest" =~ ^[0-9a-fA-F]{64}$ ]]; then
        printf '::error::Invalid bake merge receipt identity hash for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    receipt_file="${receipt_dir}/bake-merge-${receipt_digest,,}.json"
    if ! receipt_json=$(jq -cn --arg container "$container" --arg tag "$tag" '{container:$container, tag:$tag}'); then
        printf '::error::Could not construct bake merge receipt for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    if ! jq -e 'type == "object" and keys == ["container", "tag"] and
        (.container | type == "string" and length > 0) and
        (.tag | type == "string" and length > 0)' <<< "$receipt_json" >/dev/null; then
        printf '::error::Invalid bake merge receipt for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    if ! staged_receipt=$(mktemp -- "${receipt_dir}/.bake-merge-receipt.XXXXXX"); then
        printf '::error::Could not stage bake merge receipt in: %s\n' "$receipt_dir" >&2
        return 1
    fi
    trap cleanup_staged_receipt EXIT
    trap 'exit 128' INT TERM
    if ! printf '%s\n' "$receipt_json" > "$staged_receipt"; then
        printf '::error::Could not write bake merge receipt for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    if ! jq -e 'type == "object" and keys == ["container", "tag"] and
        (.container | type == "string" and length > 0) and
        (.tag | type == "string" and length > 0)' -- "$staged_receipt" >/dev/null; then
        printf '::error::Staged bake merge receipt is invalid for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    if ! mv -fT -- "$staged_receipt" "$receipt_file"; then
        printf '::error::Could not publish bake merge receipt for %s:%s\n' "$container" "$tag" >&2
        return 1
    fi
    staged_receipt=""
)

# ---------------------------------------------------------------------------
# _merge_cell — merge one cell's arch refs into final GHCR manifests.
#
# GHCR-ONLY: bake intermediates live only on GHCR (REMOTE_CR) per the
# egress-containment design (ADR-013).  Cross-registry DockerHub manifest
# creation is deferred to the production cutover.
#
# GHCR: strict / fail-closed.  Requires the tested amd64 and arm64 digests.
# No single-arch fallback (ADR-013 §4).
#
# F2 / is_latest_version gate: when true, all suffixes from
# compute_cell_publisher_tag_suffixes are published (versioned + only this
# manifest publisher's rolling aliases).
# When false (retained non-latest version), ONLY the versioned suffix is
# published — rolling :latest/:latest-<variant> are suppressed to prevent
# older retained versions from clobbering the :latest pointer.
#
# Rolling aliases route by variant on Linux and flavor on Windows, matching the
# production planners. The helper receives both fields and chooses.
#
# Args: <container> <tag> <flavor> <is_default> <intermediate_ref> <is_latest_version> <variant> <os> <matrix_version> <full_version>
#   intermediate_ref has the literal "${REMOTE_CR}" token already expanded.
# ---------------------------------------------------------------------------
_merge_cell() {
    local container="$1"
    local tag="$2"
    local flavor="$3"
    local is_default="$4"
    local intermediate_ref="$5"
    local is_latest_version="${6:-true}"   # default true for backward compat
    local variant="${7:-$flavor}"
    local os="${8:-linux}"
    local matrix_version="${9:-}"
    local full_version="${10:-}"

    local ghcr_image="${REMOTE_CR}/${container}"

    local src_amd64="${intermediate_ref}-amd64"
    local src_arm64="${intermediate_ref}-arm64"

    # A dry run has no tested image: its plan shows the architecture tags.
    if [[ "${DRY_RUN:-false}" != "true" ]]; then
        local digest_amd64 digest_arm64 refused=false
        digest_amd64=$(_tested_digest amd64 "$container" "$tag") || refused=true
        digest_arm64=$(_tested_digest arm64 "$container" "$tag") || refused=true
        [[ "$refused" == "false" ]] || return 1
        _require_tag_at_digest "${container}:${tag}" "$src_amd64" "$digest_amd64" || return 1
        _require_tag_at_digest "${container}:${tag}" "$src_arm64" "$digest_arm64" || return 1
        src_amd64="${ghcr_image}@${digest_amd64}"
        src_arm64="${ghcr_image}@${digest_arm64}"
    fi

    # ------------------------------------------------------------------
    # Compute GHCR final tag refs via the manifest publisher's ownership view.
    # F2: when is_latest_version==false, keep ONLY the versioned suffix
    # (first line from compute_cell_publisher_tag_suffixes); drop rolling aliases.
    # ------------------------------------------------------------------
    local -a ghcr_refs=()
    local publisher sfx
    if ! publisher=$(cell_manifest_publisher_for_os "$os"); then
        printf '::error::Could not select a manifest publisher for %s:%s — skipping cell\n' \
            "$container" "$tag" >&2
        return 1
    fi
    local suffixes_file
    suffixes_file=$(mktemp "${TMPDIR:-/tmp}/bake-merge-cell-suffixes.XXXXXX") || return 1
    if ! collect_lines "$suffixes_file" -- compute_cell_publisher_tag_suffixes "$publisher" "$tag" "$os" "$variant" "$flavor" "$is_default"; then
        rm -f "$suffixes_file"
        printf '::error::Could not enumerate all GHCR refs for %s:%s — skipping cell\n' \
            "$container" "$tag" >&2
        return 1
    fi
    while IFS= read -r sfx; do
        [[ -n "$sfx" ]] || continue
        # F2 gate: for retained non-latest cells, publish only the versioned
        # suffix (which equals $tag, the first line from the helper).
        if [[ "$is_latest_version" != "true" && "$sfx" != "$tag" ]]; then
            continue
        fi
        ghcr_refs+=("${ghcr_image}:${sfx}")
    done < "$suffixes_file"
    rm -f "$suffixes_file"

    if [[ ${#ghcr_refs[@]} -eq 0 ]]; then
        printf '::error::No GHCR refs computed for %s:%s — skipping cell\n' \
            "$container" "$tag" >&2
        return 1
    fi

    # Precise Postgres aliases are bake-only.  The legacy matrix publisher
    # derives their spelling from FULL_VERSION; before this path publishes one,
    # both built architecture sources must attest the same PG_VERSION.
    local precise_tag=""
    if [[ "$container" == "postgres" && -n "$full_version" ]]; then
        if ! precise_tag=$(TAG="$tag" VERSION="$matrix_version" FULL_VERSION="$full_version" _compute_full_version_tag_suffix); then
            printf '::warning::Skipping precise Postgres alias for %s:%s: no valid FULL_VERSION-derived tag (matrix_version=%s full_version=%s)\n' \
                "$container" "$tag" "$matrix_version" "$full_version" >&2
        elif [[ "$full_version" =~ ^([0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
            local expected_pg_version="${BASH_REMATCH[1]}"
            if [[ "${DRY_RUN:-false}" == "true" ]]; then
                # Dry run does not contact a registry. The real path below is
                # the publication gate; retaining the ref here exposes the
                # planned alias and lets duplicate-ref preflight cover it.
                ghcr_refs+=("${ghcr_image}:${precise_tag}")
            else
                local amd64_pg_version arm64_pg_version
                if amd64_pg_version=$(_postgres_pg_version_for_ref "$src_amd64") \
                    && arm64_pg_version=$(_postgres_pg_version_for_ref "$src_arm64") \
                    && [[ "$amd64_pg_version" == "$arm64_pg_version" ]] \
                    && [[ "$amd64_pg_version" == "$expected_pg_version" ]]; then
                    ghcr_refs+=("${ghcr_image}:${precise_tag}")
                else
                    printf '::warning::Skipping precise Postgres alias %s for %s:%s: PG_VERSION amd64=%s arm64=%s expected=%s\n' \
                        "$precise_tag" "$container" "$tag" "${amd64_pg_version:-<unavailable>}" \
                        "${arm64_pg_version:-<unavailable>}" "$expected_pg_version" >&2
                    precise_tag=""
                fi
            fi
        else
            printf '::warning::Skipping precise Postgres alias for %s:%s: FULL_VERSION has no numeric prefix (%s)\n' \
                "$container" "$tag" "$full_version" >&2
            precise_tag=""
        fi
    fi

    # ------------------------------------------------------------------
    # GHCR publish — STRICT / fail-closed
    # Both arch sources required.  No single-arch fallback (ADR-013 §4).
    # All GHCR final refs pushed in one imagetools create call so all
    # rolling aliases point at the same merged index.
    # ------------------------------------------------------------------
    local -a ghcr_tag_args=()
    for ref in "${ghcr_refs[@]}"; do
        ghcr_tag_args+=("-t" "$ref")
    done

    log_step "Merging GHCR manifest for ${container}:${tag}" >&2

    # ------------------------------------------------------------------
    # DRY_RUN: emit the command visibly and return without executing.
    # The documented contract (header L27) requires the command line to
    # appear on stdout so operators can inspect it.  The real path below
    # uses $DOCKER indirection (for bats mock testing); DRY_RUN is a
    # separate, unambiguously non-mutating branch.
    # ------------------------------------------------------------------
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        printf 'DRY-RUN: docker buildx imagetools create %s %s %s\n' \
            "${ghcr_tag_args[*]}" "$src_amd64" "$src_arm64"
        printf '::notice::[dry-run] GHCR manifest for %s:%s (%d refs) NOT pushed\n' \
            "$container" "$tag" "${#ghcr_refs[@]}" >&2
        return 0
    fi

    local err_output
    if ! err_output=$(retry_with_backoff 3 10 \
        "$DOCKER" buildx imagetools create \
        "${ghcr_tag_args[@]}" \
        "$src_amd64" \
        "$src_arm64" 2>&1); then
        printf '::error::GHCR merge failed for %s:%s — %s\n' \
            "$container" "$tag" "$err_output" >&2
        return 1
    fi
    # Two readers: the lineage cache takes the receipt; the Docker Hub copy and the
    # cell's result take the published tags. Losing one must not lose the other.
    local recorded=true
    if ! _emit_merge_receipt "$container" "$tag"; then
        printf '::error::GHCR manifest published but receipt emission failed for %s:%s\n' \
            "$container" "$tag" >&2
        recorded=false
    fi
    local -a published_suffixes=()
    for ref in "${ghcr_refs[@]}"; do
        published_suffixes+=("${ref##*:}")
    done
    if ! _emit_published_tags "$container" "$tag" "${published_suffixes[@]}"; then
        printf '::error::GHCR manifest published but published-tag verdict emission failed for %s:%s\n' \
            "$container" "$tag" >&2
        recorded=false
    fi
    [[ "$recorded" == "true" ]] || return 1
    printf '::notice::GHCR manifest created for %s:%s (%d refs)\n' \
        "$container" "$tag" "${#ghcr_refs[@]}" >&2

    return 0
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
    local -a requested=("$@")

    # ------------------------------------------------------------------
    # Obtain cell plan from the generator --cells mode.
    # Generator stderr is intentionally NOT suppressed so diagnostics
    # (including depgraph errors and ::error:: notices) surface in CI logs.
    # ------------------------------------------------------------------
    local cells_json
    if [[ ${#requested[@]} -gt 0 ]]; then
        if ! cells_json=$("${SCRIPT_DIR}/generate-bake-hcl.sh" --cells "${requested[@]}"); then
            printf '::error::generate-bake-hcl.sh --cells failed (see generator error above) — aborting merge\n' >&2
            exit 1
        fi
    else
        if ! cells_json=$("${SCRIPT_DIR}/generate-bake-hcl.sh" --cells); then
            printf '::error::generate-bake-hcl.sh --cells failed (see generator error above) — aborting merge\n' >&2
            exit 1
        fi
    fi

    if ! jq -e 'type == "array"' <<< "$cells_json" >/dev/null 2>&1; then
        printf '::error::generate-bake-hcl.sh --cells returned non-array output\n' >&2
        exit 1
    fi

    local ncells
    ncells=$(jq 'length' <<< "$cells_json")
    if [[ "$ncells" -eq 0 ]]; then
        printf '::warning::No cells to merge (empty plan)\n' >&2
        exit 0
    fi

    if [[ "${DRY_RUN:-false}" != "true" ]]; then
        _require_current_ref || exit 1
    fi

    printf '::notice::Merging %d cells\n' "$ncells" >&2

    # ------------------------------------------------------------------
    # FIX F (duplicate-final-ref guard): before processing, verify that no
    # two cells would publish the same final GHCR ref.  Two cells sharing a
    # ref means one merge silently overwrites the other (silent corruption).
    # Fail-closed: abort the entire run if any collision is detected.
    # ------------------------------------------------------------------
    local -A _seen_refs=()
    local _ci
    for (( _ci=0; _ci<ncells; _ci++ )); do
        local _chk_cell
        _chk_cell=$(jq -c ".[$_ci]" <<< "$cells_json")
        local _chk_c _chk_tag _chk_flavor _chk_variant _chk_os _chk_default _chk_latest _chk_iref _chk_matrix_version _chk_full_version
        _chk_c=$(jq -r '.container'     <<< "$_chk_cell")
        _chk_tag=$(jq -r '.tag'         <<< "$_chk_cell")
        _chk_flavor=$(jq -r '.flavor // ""'  <<< "$_chk_cell")
        _chk_variant=$(jq -r '.variant // ""' <<< "$_chk_cell")
        _chk_os=$(jq -r '.os // "linux"' <<< "$_chk_cell")
        _chk_default=$(jq -r 'if .is_default then "true" else "false" end' <<< "$_chk_cell")
        _chk_latest=$(jq -r 'if has("is_latest_version") then (if .is_latest_version then "true" else "false" end) else "true" end' <<< "$_chk_cell")
        _chk_matrix_version=$(jq -r '.matrix_version // ""' <<< "$_chk_cell")
        _chk_full_version=$(jq -r '.full_version // ""' <<< "$_chk_cell")
        _chk_iref=$(jq -r '.intermediate_ref' <<< "$_chk_cell")
        _chk_iref="${_chk_iref//\$\{REMOTE_CR\}/${REMOTE_CR}}"
        local _sfx
        local _suffixes_file
        _suffixes_file=$(mktemp "${TMPDIR:-/tmp}/bake-merge-duplicate-suffixes.XXXXXX") || exit 1
        local _chk_publisher
        if ! _chk_publisher=$(cell_manifest_publisher_for_os "$_chk_os") \
            || ! collect_lines "$_suffixes_file" -- compute_cell_publisher_tag_suffixes "$_chk_publisher" "$_chk_tag" "$_chk_os" "$_chk_variant" "$_chk_flavor" "$_chk_default"; then
            rm -f "$_suffixes_file"
            printf '::error::Could not enumerate all final refs for duplicate detection — aborting\n' >&2
            exit 1
        fi
        while IFS= read -r _sfx; do
            [[ -n "$_sfx" ]] || continue
            if [[ "$_chk_latest" != "true" && "$_sfx" != "$_chk_tag" ]]; then
                continue
            fi
            local _fref="${REMOTE_CR}/${_chk_c}:${_sfx}"
            local _cell_id="${_chk_c}:${_chk_tag}(${_chk_os},${_chk_variant},${_chk_flavor})"
            if [[ -n "${_seen_refs[$_fref]+set}" ]]; then
                printf '::error::Duplicate final ref detected: %s would be published by both %s and %s — aborting\n' \
                    "$_fref" "${_seen_refs[$_fref]}" "$_cell_id" >&2
                rm -f "$_suffixes_file"
                exit 1
            fi
            _seen_refs["$_fref"]="$_cell_id"
        done < "$_suffixes_file"
        # The actual merge admits this ref only after PG_VERSION agrees across
        # both architecture images. Include the candidate in preflight so a
        # duplicate can never evade the final-ref guard by being precise.
        if [[ "$_chk_c" == "postgres" && -n "$_chk_full_version" ]]; then
            local _chk_precise_tag
            if _chk_precise_tag=$(TAG="$_chk_tag" VERSION="$_chk_matrix_version" FULL_VERSION="$_chk_full_version" _compute_full_version_tag_suffix); then
                local _precise_ref="${REMOTE_CR}/${_chk_c}:${_chk_precise_tag}"
                local _precise_cell_id="${_cell_id}[precise]"
                if [[ -n "${_seen_refs[$_precise_ref]+set}" ]]; then
                    printf '::error::Duplicate final ref detected: %s would be published by both %s and %s — aborting\n' \
                        "$_precise_ref" "${_seen_refs[$_precise_ref]}" "$_precise_cell_id" >&2
                    rm -f "$_suffixes_file"
                    exit 1
                fi
                _seen_refs["$_precise_ref"]="$_precise_cell_id"
            fi
        fi
        rm -f "$_suffixes_file"
    done

    # ------------------------------------------------------------------
    # Process each cell
    # ------------------------------------------------------------------
    local failed=0
    local i
    for (( i=0; i<ncells; i++ )); do
        local cell
        cell=$(jq -c ".[$i]" <<< "$cells_json")

        local container tag flavor variant os is_default intermediate_ref is_latest_version matrix_version full_version
        container=$(jq -r '.container'        <<< "$cell")
        tag=$(jq -r '.tag'                    <<< "$cell")
        flavor=$(jq -r '.flavor // ""'        <<< "$cell")
        # FIX F: variant is the unique per-cell name for rolling-alias routing
        variant=$(jq -r '.variant // ""'      <<< "$cell")
        os=$(jq -r '.os // "linux"'            <<< "$cell")
        is_default=$(jq -r 'if .is_default then "true" else "false" end' <<< "$cell")
        # F2: read is_latest_version; default to "true" for backward compat when field absent.
        is_latest_version=$(jq -r 'if has("is_latest_version") then (if .is_latest_version then "true" else "false" end) else "true" end' <<< "$cell")
        matrix_version=$(jq -r '.matrix_version // ""' <<< "$cell")
        full_version=$(jq -r '.full_version // ""' <<< "$cell")
        # Expand the literal ${REMOTE_CR} token using the resolved env value
        intermediate_ref=$(jq -r '.intermediate_ref' <<< "$cell")
        intermediate_ref="${intermediate_ref//\$\{REMOTE_CR\}/${REMOTE_CR}}"

        if ! _merge_cell "$container" "$tag" "$flavor" "$is_default" \
                "$intermediate_ref" "$is_latest_version" "$variant" "$os" "$matrix_version" "$full_version"; then
            printf '::error::Cell merge FAILED: %s:%s\n' "$container" "$tag" >&2
            failed=$(( failed + 1 ))
        fi
    done

    # ------------------------------------------------------------------
    # Aggregate result: any GHCR failure → non-zero exit (fail-closed)
    # ------------------------------------------------------------------
    if [[ "$failed" -gt 0 ]]; then
        printf '::error::%d cell(s) failed GHCR merge — see above for details\n' \
            "$failed" >&2
        exit 1
    fi

    printf '::notice::All %d cells merged successfully\n' "$ncells" >&2
}

# Allow sourcing for unit tests (BASH_SOURCE[0] != $0 when sourced).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
