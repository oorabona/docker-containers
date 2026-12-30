#!/usr/bin/env bash
# mirror-dockerhub.sh — Best-effort GHCR→DockerHub mirror for bake-managed containers.
#
# Usage (library):
#   source helpers/mirror-dockerhub.sh
#   mirror_to_dockerhub <container...>
#
# Usage (standalone):
#   helpers/mirror-dockerhub.sh web-shell github-runner wordpress
#
# For each bake-managed container the function mirrors its canonical GHCR final tags
# to docker.io/oorabona/<container>:<tag> using `docker buildx imagetools create`.
#
# Tag set: identical to what bake-merge-manifests.sh publishes — versioned + the
# manifest publisher's rolling aliases, gated on is_latest_version.
#
# A tag is skipped when both registries answer 200 with the same valid digest for
# it: the copy would change nothing, and GHCR counts its manifest reads as
# downloads. In every other case the copy is attempted.
#
# BEST-EFFORT (default): a failure on any individual tag emits ::warning:: and continues.
# The function returns 0 even when individual mirrors fail — it never gates the build.
#
# STRICT MODE (MIRROR_STRICT=true): fail-closed on total/structural failure.
# Returns non-zero when credentials are absent, the generator fails, no cells are
# produced, or every attempted mirror call fails (0/<n> succeeded).  Tags already
# identical on Docker Hub are not attempted; when all are, the run succeeds.  Partial success
# (_succeeded > 0) still returns 0 — transient single-tag flakes must not red the
# nightly cron.  Emits ::notice:: with counts on success, ::error:: on total failure.
#
# SKIP: when DOCKERHUB_USERNAME is unset the function emits ::notice:: and returns 0
# (or ::error:: + returns 1 in strict mode).
#
# DRY_RUN / DOCKER indirection:
#   - When DRY_RUN=true the explicit dry-run branch at the mirror call site prints
#     the imagetools command to stderr and skips execution entirely.
#   - On the real (non-dry-run) path, "$DOCKER" (quoted, injection-safe) invokes
#     the docker binary.  DOCKER="${DOCKER:-docker}" so callers can override it;
#     bats tests set DOCKER to a logging mock script (no DRY_RUN involved).
#
# Requirements: bash 4+, docker (buildx imagetools), curl 7.84+, jq
# shellcheck source=./logging.sh
# shellcheck source=./variant-utils.sh

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve script dir whether sourced or executed directly
# ---------------------------------------------------------------------------
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    _MDH_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
else
    _MDH_SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fi

# shellcheck disable=SC1091
source "${_MDH_SCRIPT_DIR}/logging.sh"
# shellcheck disable=SC1091
source "${_MDH_SCRIPT_DIR}/variant-utils.sh"
# shellcheck disable=SC1091
source "${_MDH_SCRIPT_DIR}/collect-lines.sh"

# DOCKER is already set by logging.sh (honours DRY_RUN); provide a fallback
# only when the caller sourced this file before logging.sh.
DOCKER="${DOCKER:-docker}"

# _mdh_any_bake_final <container...>
# Returns 0 if any named container is a bake final-build container — it has an
# extensions/config.yaml AND declares build.bake_final_build:true. Such a
# container's final image is bake-built (its extensions are consumed as registry
# pulls), so the generator excludes it from the graph unless --include-final-build
# is passed. Self-deriving here means every caller of mirror_to_dockerhub (the
# inline bake-merge mirror AND the nightly dockerhub-reconcile workflow) includes
# those containers' tags in the mirror set without having to set an env var.
_mdh_any_bake_final() {
    local _root="${_MDH_SCRIPT_DIR}/.."
    local _c
    for _c in "$@"; do
        if [[ -f "${_root}/${_c}/extensions/config.yaml" ]] \
           && [[ "$(yq -r '.build.bake_final_build // false' "${_root}/${_c}/variants.yaml" 2>/dev/null)" == "true" ]]; then
            return 0
        fi
    done
    return 1
}

# _mdh_tag_digest <token-url> <manifest-url>
# Print the digest a public tag names, or fail on anything but a 200 with a
# digest. HEAD, because GHCR counts a GET of a manifest as a download and
# Docker Hub counts it against the pull limit.
_mdh_tag_digest() {
    local token answer
    # -q: a user's curlrc must not turn the HEAD into another request.
    local -a curl_opts=(-q -fsS --connect-timeout 5 --max-time 10)
    token=$(curl "${curl_opts[@]}" "$1" 2>/dev/null | jq -er '.token' 2>/dev/null) || return 1
    answer=$(curl "${curl_opts[@]}" --head -o /dev/null -w '%{http_code} %header{docker-content-digest}' \
        -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
        "$2" 2>/dev/null) || return 1
    [[ "$answer" =~ ^200\ (sha256:[0-9a-f]{64})$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

# _mdh_already_mirrored <ghcr namespace> <container> <tag>
# Returns 0 only when both registries answer with the same digest for the tag.
# Any doubt (unreadable tag, private package, other registry) means "copy it".
_mdh_already_mirrored() {
    local source_repo="${1#ghcr.io/}/$2" target_repo="${DOCKERHUB_USERNAME}/$2" tag="$3"
    local source_digest target_digest
    [[ "$1" == ghcr.io/* ]] || return 1
    source_digest=$(_mdh_tag_digest \
        "https://ghcr.io/token?service=ghcr.io&scope=repository:${source_repo}:pull" \
        "https://ghcr.io/v2/${source_repo}/manifests/${tag}") || return 1
    target_digest=$(_mdh_tag_digest \
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${target_repo}:pull" \
        "https://registry-1.docker.io/v2/${target_repo}/manifests/${tag}") || return 1
    [[ "$source_digest" == "$target_digest" ]]
}

# ---------------------------------------------------------------------------
# mirror_to_dockerhub <container...>
#
# Mirrors canonical GHCR tags to docker.io/oorabona/<container>:<tag>
# for each named container.  The GHCR namespace is taken from REMOTE_CR
# (default: ghcr.io/oorabona, matching bake-merge-manifests.sh).
#
# Arguments:
#   container...  — one or more container names (e.g. web-shell github-runner)
#
# Environment variables honoured:
#   DOCKERHUB_USERNAME          — DockerHub account name (skips entirely when unset/empty)
#   REMOTE_CR                   — GHCR namespace (default: ghcr.io/oorabona)
#   BAKE_GENERATE_ALL_RETAINED  — when "true", pass --all-retained to the generator so the
#                                 mirrored tag set matches what bake-merge published (same
#                                 contract as helpers/bake-buildresult.sh)
#   BAKE_GENERATE_FINAL_BUILD   — when "true", pass --include-final-build to the generator
#                                 so flag-gated final-image cells are mirrored.
#   BAKE_MERGE_PUBLISHED_TAGS_FILE — optional JSONL verdict from bake merge. When
#                                 set, mirror exactly the GHCR tag suffixes that
#                                 merge published for each cell.
#   DRY_RUN                     — when "true", print commands without executing
#   DOCKER                      — docker binary / mock (set by logging.sh)
#   MIRROR_STRICT               — when "true", enables fail-closed return semantics:
#                                 returns non-zero on structural error (unset username,
#                                 generator failure, no cells produced) OR when
#                                 _attempted > 0 && _succeeded == 0 (total failure).
#                                 Partial success (_succeeded > 0) still returns 0 —
#                                 transient single-tag flakes must not red the nightly job.
#                                 Emits a ::notice:: summary on success and ::error:: on
#                                 total failure to stderr.  Default mode (MIRROR_STRICT
#                                 unset/false) is unchanged: always returns 0 (best-effort).
#
# Return value:
#   Default mode (MIRROR_STRICT != "true"):
#     0 always (best-effort; individual failures do not propagate)
#   Strict mode (MIRROR_STRICT == "true"):
#     0 — at least one tag mirrored successfully (full or partial success),
#         or every tag already identical on Docker Hub, or a dry run that
#         enumerated at least one tag without a structural error
#     1 — structural error (credentials absent, generator failed, no cells) or
#         total failure (_attempted > 0 && _succeeded == 0)
# ---------------------------------------------------------------------------
mirror_to_dockerhub() {
    local -a containers=("$@")
    local _strict="${MIRROR_STRICT:-false}"

    # Skip entirely when DockerHub credentials are absent.
    if [[ -z "${DOCKERHUB_USERNAME:-}" ]]; then
        printf '::notice::mirror-dockerhub: DOCKERHUB_USERNAME unset — skipping DockerHub mirror\n' >&2
        if [[ "$_strict" == "true" ]]; then
            printf '::error::mirror-dockerhub: DOCKERHUB_USERNAME unset — reconciliation cannot proceed\n' >&2
            return 1
        fi
        return 0
    fi

    local remote_cr="${REMOTE_CR:-ghcr.io/oorabona}"

    # Enumerate cells via the bake generator (same as bake-merge-manifests.sh).
    # Honor BAKE_GENERATE_ALL_RETAINED so the mirrored tag set matches what
    # bake-merge published (retained tags must not be absent on DockerHub).
    local _gen_retained_flag=()
    if [[ "${BAKE_GENERATE_ALL_RETAINED:-false}" == "true" ]]; then
        _gen_retained_flag=("--all-retained")
    fi
    local _gen_final_flag=()
    if [[ "${BAKE_GENERATE_FINAL_BUILD:-false}" == "true" ]] || _mdh_any_bake_final "${containers[@]}"; then
        _gen_final_flag=("--include-final-build")
    fi

    local cells_json
    # _MDH_GENERATOR_OVERRIDE allows bats tests to inject a mock generator without
    # patching the filesystem.  Not used in production (env var not set by callers).
    local generator="${_MDH_GENERATOR_OVERRIDE:-${_MDH_SCRIPT_DIR}/../scripts/generate-bake-hcl.sh}"
    if ! cells_json=$("$generator" --cells "${_gen_retained_flag[@]}" "${_gen_final_flag[@]}" "${containers[@]}"); then
        printf '::warning::mirror-dockerhub: generate-bake-hcl.sh --cells failed — skipping DockerHub mirror\n' >&2
        if [[ "$_strict" == "true" ]]; then
            printf '::error::mirror-dockerhub: generator failed — reconciliation cannot proceed\n' >&2
            return 1
        fi
        return 0
    fi

    if ! jq -e 'type == "array"' <<< "$cells_json" >/dev/null 2>&1; then
        printf '::warning::mirror-dockerhub: --cells returned non-array — skipping DockerHub mirror\n' >&2
        if [[ "$_strict" == "true" ]]; then
            printf '::error::mirror-dockerhub: generator returned non-array — reconciliation cannot proceed\n' >&2
            return 1
        fi
        return 0
    fi

    local ncells
    ncells=$(jq 'length' <<< "$cells_json")

    if [[ "$ncells" -eq 0 ]]; then
        printf '::notice::mirror-dockerhub: no cells to mirror\n' >&2
        if [[ "$_strict" == "true" ]]; then
            printf '::error::mirror-dockerhub: generator produced no cells — reconciliation cannot proceed\n' >&2
            return 1
        fi
        return 0
    fi

    # Counters for strict-mode observability: track across all cells/tags.
    local _planned=0
    local _attempted=0
    local _succeeded=0
    local _unchanged=0

    local i
    for (( i=0; i<ncells; i++ )); do
        local cell
        cell=$(jq -c ".[$i]" <<< "$cells_json")

        local container tag variant flavor os is_default is_latest_version
        container=$(jq -r '.container'        <<< "$cell")
        tag=$(jq -r '.tag'                    <<< "$cell")
        variant=$(jq -r '.variant // ""'      <<< "$cell")
        flavor=$(jq -r '.flavor // ""'        <<< "$cell")
        os=$(jq -r '.os // "linux"'           <<< "$cell")
        is_default=$(jq -r 'if .is_default then "true" else "false" end' <<< "$cell")
        # Gate rolling aliases on is_latest_version (same logic as _merge_cell)
        is_latest_version=$(jq -r 'if has("is_latest_version") then (if .is_latest_version then "true" else "false" end) else "true" end' <<< "$cell")
        # Enumerate tags from the cell's manifest publisher ownership view.
        # When bake merge supplied a verdict, it is authoritative: notably it
        # excludes a precise Postgres alias whose PG_VERSION validation failed.
        local publisher sfx
        local suffixes_file
        suffixes_file=$(mktemp "${TMPDIR:-/tmp}/mirror-dockerhub-suffixes.XXXXXX") || return 1
        local use_merge_verdict=false
        # Merge has no registry inspection in dry-run, so it deliberately
        # emits no verdict; retain the existing dry-run planner in that case.
        if [[ -n "${BAKE_MERGE_PUBLISHED_TAGS_FILE:-}" && ( -f "$BAKE_MERGE_PUBLISHED_TAGS_FILE" || "${DRY_RUN:-false}" != "true" ) ]]; then
            use_merge_verdict=true
            if ! jq -ser --arg container "$container" --arg tag "$tag" '
                [ .[] | select(
                    (.container // null) == $container and (.tag // null) == $tag and
                    (.published_tags | type == "array") and
                    all(.published_tags[]; type == "string" and length > 0)
                  ) ]
                | unique
                | if length == 1 then .[0].published_tags[]
                  else error("missing or ambiguous bake merge published-tag verdict")
                  end
            ' "$BAKE_MERGE_PUBLISHED_TAGS_FILE" > "$suffixes_file"; then
                rm -f "$suffixes_file"
                printf '::warning::mirror-dockerhub: no usable bake merge verdict for %s:%s; mirroring none for this cell\n' \
                    "$container" "$tag" >&2
                if [[ "$_strict" == "true" ]]; then
                    return 1
                fi
                continue
            fi
        else
            if ! publisher=$(cell_manifest_publisher_for_os "$os"); then
                rm -f "$suffixes_file"
                printf '::warning::mirror-dockerhub: could not select a manifest publisher for %s:%s; mirroring none for this cell\n' \
                    "$container" "$tag" >&2
                if [[ "$_strict" == "true" ]]; then
                    return 1
                fi
                continue
            fi
            if ! collect_lines "$suffixes_file" -- compute_cell_publisher_tag_suffixes "$publisher" "$tag" "$os" "$variant" "$flavor" "$is_default"; then
                rm -f "$suffixes_file"
                printf '::warning::mirror-dockerhub: could not enumerate all tags for %s:%s; mirroring none for this cell\n' \
                    "$container" "$tag" >&2
                if [[ "$_strict" == "true" ]]; then
                    return 1
                fi
                continue
            fi
        fi
        while IFS= read -r sfx; do
            [[ -n "$sfx" ]] || continue
            # F2 gate: retained non-latest → versioned tag only
            if [[ "$use_merge_verdict" != "true" && "$is_latest_version" != "true" && "$sfx" != "$tag" ]]; then
                continue
            fi

            local dh_dst="docker.io/${DOCKERHUB_USERNAME}/${container}:${sfx}"
            local ghcr_src="${remote_cr}/${container}:${sfx}"

            # Dry-run: explicit branch prints the command and skips execution.
            # Real path: "$DOCKER" (quoted) runs the actual binary or bats mock.
            # Counted in both branches: this measures what the enumeration
            # produced, which is a different question from what was attempted.
            # A dry run plans every tag and attempts none, so testing _attempted
            # for "the enumeration produced nothing" fails every strict dry run —
            # and `dockerhub-reconcile.yaml` combines the two.
            (( _planned++ )) || true
            if [[ "${DRY_RUN:-false}" == "true" ]]; then
                printf 'DRY-RUN: docker buildx imagetools create -t %s %s\n' \
                    "$dh_dst" "$ghcr_src" >&2
            elif _mdh_already_mirrored "$remote_cr" "$container" "$sfx"; then
                (( _unchanged++ )) || true
            else
                (( _attempted++ )) || true
                if "$DOCKER" buildx imagetools create -t "$dh_dst" "$ghcr_src" 2>&1; then
                    (( _succeeded++ )) || true
                else
                    printf '::warning::mirror-dockerhub: imagetools create failed for %s (best-effort, continuing)\n' \
                        "$dh_dst" >&2
                fi
            fi
        done < "$suffixes_file"
        rm -f "$suffixes_file"
    done

    # Strict-mode: emit summary and return non-zero on total failure.
    if [[ "$_strict" == "true" ]]; then
        # Cells were requested and not one tag was even attempted: the suffix
        # enumeration produced nothing for every cell. That is a producer
        # regression, and reporting `0/0 tags mirrored` as a successful strict
        # reconciliation is the fail-open this whole change exists to remove.
        if [[ "$ncells" -gt 0 && "$_planned" -eq 0 ]]; then
            printf '::error::mirror-dockerhub: %d cells requested and no tag was planned — enumeration produced nothing, reconciliation not performed\n' \
                "$ncells" >&2
            return 1
        fi
        # A dry run copies nothing, so strict mode has nothing to assert about.
        # Saying `0/0 tags mirrored` here reads as a successful reconciliation in
        # the workflow's history, which is false: `dockerhub-reconcile.yaml`
        # hardcodes MIRROR_STRICT and takes dry-run from its dispatch input, so
        # this combination is one click away and its summary must name itself.
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            printf '::notice::mirror-dockerhub: %d tags planned across %d cells — dry run, nothing was mirrored and no reconciliation was performed\n' \
                "$_planned" "$ncells" >&2
            return 0
        fi
        if [[ "$_attempted" -gt 0 && "$_succeeded" -eq 0 ]]; then
            printf '::error::mirror-dockerhub: 0/%d tags mirrored, %d already identical — reconciliation failed\n' \
                "$_attempted" "$_unchanged" >&2
            return 1
        fi
        printf '::notice::mirror-dockerhub: %d/%d tags mirrored, %d already identical\n' \
            "$_succeeded" "$_attempted" "$_unchanged" >&2
    fi

    return 0
}

# ---------------------------------------------------------------------------
# main — standalone entry point
# ---------------------------------------------------------------------------
main() {
    if [[ $# -lt 1 ]]; then
        printf 'Usage: %s <container...>\n' "$(basename "$0")" >&2
        return 1
    fi
    mirror_to_dockerhub "$@"
}

# Guard: only invoke main when executed directly (not sourced by bats or callers)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
