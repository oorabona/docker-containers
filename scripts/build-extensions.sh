#!/usr/bin/env bash
# Build and push extension images for containers with compiled extensions
# Images are pushed to registry (ghcr.io) for use with COPY --from=
#
# Usage:
#   ./scripts/build-extensions.sh <container> [options]
#
# Examples:
#   ./scripts/build-extensions.sh postgres                       # Build & push all missing
#   ./scripts/build-extensions.sh postgres --major-version 17    # Build for specific version
#   ./scripts/build-extensions.sh postgres --extension pgvector  # Build specific extension
#   ./scripts/build-extensions.sh postgres --force               # Rebuild even if exists
#   ./scripts/build-extensions.sh postgres --list                # List status of all extensions
#   ./scripts/build-extensions.sh postgres --local-only          # Build locally without pushing

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=../helpers/extension-utils.sh
source "$ROOT_DIR/helpers/extension-utils.sh"
# shellcheck source=../helpers/version-set-resolver.sh
source "$ROOT_DIR/helpers/version-set-resolver.sh"
# shellcheck source=../helpers/hash-utils.sh
source "$ROOT_DIR/helpers/hash-utils.sh"
# shellcheck source=../helpers/retry.sh
source "$ROOT_DIR/helpers/retry.sh"

# Registry override: default to ghcr.io/oorabona (public GHCR postgres mirror).
# CI probes GHCR per major_version and passes REMOTE_CR=ghcr.io/<owner> on hit
# (same owner-scoped path), or leaves REMOTE_CR unset on miss (defaults here).
# Fork/local runs resolve to the public ghcr.io/oorabona/library/postgres mirror
# directly; if that exact tag is absent the build fails closed (no docker.io fallback).
# Must NOT appear in config.yaml build_args (schema guard R7 rejects it).
REMOTE_CR="${REMOTE_CR:-ghcr.io/oorabona}"

# _arch_suffix_tag <base_ref> <suffix>
# Appends -${suffix} to <base_ref> when <suffix> is non-empty; returns <base_ref> unchanged
# when <suffix> is empty. Used uniformly by per-version and bundle tagging so the CI
# per-arch leg and the local/unsuffixed leg use exactly the same logic.
#
# Examples:
#   _arch_suffix_tag "ghcr.io/owner/ext-ts:pg18-bundle"  "amd64"  => "ghcr.io/owner/ext-ts:pg18-bundle-amd64"
#   _arch_suffix_tag "ghcr.io/owner/ext-ts:pg18-bundle"  ""        => "ghcr.io/owner/ext-ts:pg18-bundle"
_arch_suffix_tag() {
    local base="$1" suffix="${2:-}"
    if [[ -n "$suffix" ]]; then
        printf '%s-%s' "$base" "$suffix"
    else
        printf '%s' "$base"
    fi
}

# _scoped_tag <base_ref>
# Appends ${PR_TAG_SUFFIX} to <base_ref> when PR_TAG_SUFFIX is non-empty;
# returns <base_ref> unchanged when PR_TAG_SUFFIX is empty (push/dispatch path).
#
# supply-chain policy (operator-confirmed option 2): image tags and registry
# build-cache export refs are PR-scoped. On a same-repo pull_request, the
# build-extensions leg publishes per-arch images and the stage-B merge publishes
# multi-arch manifests and the bundle — all carrying the -pr<N> suffix.
# A PR imports both the canonical cache and its own scoped cache, but exports
# only to its scoped ref (see the supply-chain comment in build_ext_image). This
# prevents this implementation from writing master's canonical cache during a
# PR run, while letting it reuse master's work. The PR author controls the
# scripts running in this job, so the suffix is not a security boundary; it is
# a rollback/audit convenience. Master never imports a PR-scoped cache ref.
# Forks are excluded at the job if: clause so only trusted same-repo PRs write
# to the GHCR namespace.
#
# Examples (PR_TAG_SUFFIX=-pr42):
#   _scoped_tag "ghcr.io/owner/ext-ts:pg18-2.27.1"  => "ghcr.io/owner/ext-ts:pg18-2.27.1-pr42"
#   _scoped_tag "ghcr.io/owner/ext-ts:pg18-bundle"   => "ghcr.io/owner/ext-ts:pg18-bundle-pr42"
# Examples (PR_TAG_SUFFIX empty — push/dispatch):
#   _scoped_tag "ghcr.io/owner/ext-ts:pg18-bundle"   => "ghcr.io/owner/ext-ts:pg18-bundle"
_scoped_tag() {
    local base="$1"
    if [[ -n "${PR_TAG_SUFFIX:-}" ]]; then
        printf '%s%s' "$base" "$PR_TAG_SUFFIX"
    else
        printf '%s' "$base"
    fi
}


# Override build_ext_image from extension-utils.sh for the CI buildx per-arch
# path: explicit --platform builds, asymmetric cache refs, separate build-phase/push
# handling, and rc=2 for push failures. It also injects REMOTE_CR into extension
# builder stages. Do not delete this override merely by upstreaming REMOTE_CR;
# extension-utils.sh would need the whole buildx/cache/push path first.
build_ext_image() {
    local ext_name="$1"
    local ext_version="$2"
    local ext_repo="$3"
    local pg_major="$4"
    local dockerfile="$5"
    local context_dir="$6"
    local _no_cache_args=()
    [[ "${NO_CACHE:-false}" == "true" ]] && _no_cache_args=(--no-cache)

    local local_tag
    local_tag=$(ext_local_image_name "$ext_name" "$pg_major")

    local recipe
    if ! recipe=$(ext_recipe "$dockerfile" "$ext_repo"); then
        log_error "$ext_name: cannot read $dockerfile or the repository that the configuration declares"
        return 2
    fi

    log_info "Building $ext_name $ext_version for PostgreSQL $pg_major (REMOTE_CR=${REMOTE_CR})"

    if [[ -n "${BUILD_PLATFORM:-}" ]]; then
        # CI per-arch leg: build for the specific platform using buildx.
        # A successful local build is pushed separately, so a push failure is
        # rc=2.  A buildx --load failure is rc=1, but is an ambiguous build-phase
        # result: it can be a rejected recipe, a FROM pull, an apk fetch, a git
        # clone, or compilation.  Rotation attributes rc=1 only when both
        # independent architecture legs agree.
        #
        # BA-1: pushing extension images from same-repo PRs is a deliberate
        # accepted trade-off. PR-scoped images let the PR's own smoke consume and
        # validate them; recompiling at merge is the accepted cost of keeping master
        # independent of PR-scoped cache entries. A single-maintainer repo with
        # serialized auto-update PRs makes this safe: the trust boundary is the PR
        # author, and the push is scoped to extension sub-images only (not the
        # final consumer postgres image).  This diverges from the main-image
        # PR-skip policy intentionally.
        local _ver_image
        _ver_image=$(ext_image_name "$ext_name" "$ext_version" "$pg_major") || return 1
        local _ver_tag
        # Per-arch tag carries both the arch suffix and the PR scope suffix (if any).
        # Format: <registry>/<owner>/ext-<name>:pg<major>-<ver>-<arch>${PR_TAG_SUFFIX}
        _ver_tag=$(_scoped_tag "$(_arch_suffix_tag "$_ver_image" "${ARCH_SUFFIX:-}")")

        # cache ref must ALWAYS use a writable GHCR path, independent of
        # REMOTE_CR (which is the base-image source mirror, not the cache store).
        # REMOTE_CR defaults to ghcr.io/oorabona (public GHCR postgres mirror);
        # deriving the cache ref from REMOTE_CR would produce the wrong namespace
        # when REMOTE_CR is unset or set to a different registry by the caller.
        # Fix: derive owner from REPO_OWNER (env, set by CI) or get_repo_owner()
        # and construct the cache ref as ghcr.io/<owner>/ext-<name><package-suffix>-buildcache:...
        #
        # supply-chain policy (operator-confirmed): PR cache exports append
        # PR_TAG_SUFFIX, so this implementation does not write master's
        # canonical cache during a PR run. The PR author controls the scripts
        # running in this job, so the suffix is not a security boundary; it is
        # a rollback/audit convenience. A same-repo PR imports both the
        # canonical pg<N>-<arch> cache and its pg<N>-<arch>-pr<N> cache, but
        # exports only to the latter. On push/dispatch PR_TAG_SUFFIX is empty,
        # so both read refs resolve to the same canonical ref and only one
        # importer is emitted. Master never imports a PR-scoped cache ref.
        local _cache_owner
        _cache_owner="${REPO_OWNER:-$(get_repo_owner)}"
        local _cache_repository
        _cache_repository=$(ext_buildcache_repository "$ext_name" "ghcr.io" "${_cache_owner}") || return 1
        local _cache_ref
        _cache_ref="${_cache_repository}:pg${pg_major}-${ARCH_SUFFIX:-local}${PR_TAG_SUFFIX:-}"

        # Compute do_push for this build leg: true unless NO_PUSH or LOCAL_ONLY.
        local _do_push_ext=true
        [[ "${NO_PUSH:-false}" == "true" ]] && _do_push_ext=false
        [[ "${LOCAL_ONLY:-false}" == "true" ]] && _do_push_ext=false

        # Step 1: build — always use --load (loads image into the local docker
        # store of the native runner).  rc=1 is an ambiguous build-phase failure.
        # Cache imports are intentionally asymmetric: a PR reads the canonical
        # cache plus its own scoped cache, while its export remains PR-scoped.
        # A missing importer is non-fatal to buildx, so extensions with no
        # canonical cache still build normally. --cache-to writes when we have
        # GHCR write access (_do_push_ext=true);
        # omitting --cache-to on LOCAL_ONLY/NO_PUSH paths avoids attempting writes
        # to a registry we cannot authenticate to in that context. --no-cache
        # disables layer-result reuse and omits external registry cache imports and exports.
        # The cache export must not be able to fail the build: a cache-to write
        # error (registry/auth/network) would otherwise surface as a non-zero
        # buildx exit with the same ambiguous rc=1 as a rejected recipe, pull,
        # fetch, clone, or compilation. ignore-error=true makes the export
        # best-effort; the later push still reports its own rc=2 failure.
        local _cache_flags=()
        if [[ "${NO_CACHE:-false}" != "true" ]]; then
            local _canonical_cache_ref
            _canonical_cache_ref="${_cache_repository}:pg${pg_major}-${ARCH_SUFFIX:-local}"
            _cache_flags=("--cache-from" "type=registry,ref=${_canonical_cache_ref}")
            if [[ "$_cache_ref" != "$_canonical_cache_ref" ]]; then
                _cache_flags+=("--cache-from" "type=registry,ref=${_cache_ref}")
            fi
            if [[ "$_do_push_ext" == "true" ]]; then
                _cache_flags+=("--cache-to" "type=registry,ref=${_cache_ref},mode=max,ignore-error=true")
            fi
        fi

        if ! $DOCKER buildx build \
            --platform "${BUILD_PLATFORM}" \
            -f "$dockerfile" \
            -t "$_ver_tag" \
            --load \
            "${_no_cache_args[@]}" \
            "${_cache_flags[@]}" \
            --build-arg REMOTE_CR="${REMOTE_CR}" \
            --build-arg MAJOR_VERSION="$pg_major" \
            --build-arg EXT_VERSION="$ext_version" \
            --build-arg EXT_REPO="$ext_repo" \
            --label "${EXT_RECIPE_LABEL}=${recipe}" \
            "$context_dir"; then
            log_error "Docker buildx build failed for $ext_name $ext_version (pg${pg_major})"
            return 1  # ambiguous build-phase failure
        fi

        if [[ "$_do_push_ext" == "false" ]]; then
            log_success "Built (local only): $_ver_tag (platform: ${BUILD_PLATFORM})"
            return 0
        fi

        # Step 2: push a successful local build. rc=2 is an infra/auth/network
        # failure; it does not make rc=1 a compiler diagnosis.
        if ! $DOCKER push "$_ver_tag"; then
            log_error "Docker push failed for $ext_name $ext_version (pg${pg_major}) — infra/auth/network error"
            return 2  # push failure (infra — FATAL for all versions, not just ceiling)
        fi

        log_success "Built+pushed: $_ver_tag (platform: ${BUILD_PLATFORM})"
        return 0
    fi

    # Local / host-platform build (ARCH_SUFFIX empty): original plain docker build.
    if ! $DOCKER build \
        -f "$dockerfile" \
        -t "$local_tag" \
        "${_no_cache_args[@]}" \
        --build-arg REMOTE_CR="${REMOTE_CR}" \
        --build-arg MAJOR_VERSION="$pg_major" \
        --build-arg EXT_VERSION="$ext_version" \
        --build-arg EXT_REPO="$ext_repo" \
        --label "${EXT_RECIPE_LABEL}=${recipe}" \
        "$context_dir"; then
        log_error "Docker build failed for $ext_name $ext_version (pg${pg_major})"
        return 1
    fi

    log_success "Built: $local_tag"
}

# Defaults
CONTAINER=""
MAJOR_VERSION=""
EXTENSION=""
FORCE=false
LIST_ONLY=false
LOCAL_ONLY=false
PULL_ONLY=false
DRY_RUN=false
FINALIZE_MULTIARCH=false
NO_CACHE="${DOCKER_NO_CACHE:-false}"

# ROTATION_STATUS_FILE is an optional producer-owned status channel used by the
# scheduled extension rotation.  An unset variable keeps every other caller on
# its historical boolean-only exit-code contract.  A set empty path is refused:
# it is almost certainly a caller that meant to request attribution but would
# otherwise silently lose it.
_rotation_status_file_is_valid() {
    if [[ -z "${ROTATION_STATUS_FILE+x}" ]]; then
        return 0
    fi
    if [[ -z "$ROTATION_STATUS_FILE" ]]; then
        log_error "ROTATION_STATUS_FILE must be unset or name a status file"
        return 1
    fi
    local status_dir
    status_dir=$(dirname -- "$ROTATION_STATUS_FILE") || return 1
    if [[ ! -d "$status_dir" ]]; then
        log_error "ROTATION_STATUS_FILE parent does not exist: $status_dir"
        return 1
    fi
    if [[ -L "$ROTATION_STATUS_FILE" || ( -e "$ROTATION_STATUS_FILE" && ! -f "$ROTATION_STATUS_FILE" ) ]]; then
        log_error "ROTATION_STATUS_FILE must name a regular file: $ROTATION_STATUS_FILE"
        return 1
    fi
    return 0
}

# Write one complete state with an atomic rename.  The caller creates the
# initial infra file before invoking a producer, so an unexpected death before
# this function runs remains infra rather than becoming an invented verdict.
_write_rotation_status() {
    local state="$1"

    if [[ -z "${ROTATION_STATUS_FILE+x}" ]]; then
        return 0
    fi
    _rotation_status_file_is_valid || return 1

    local status_dir status_base status_tmp
    status_dir=$(dirname -- "$ROTATION_STATUS_FILE") || return 1
    status_base=$(basename -- "$ROTATION_STATUS_FILE") || return 1
    if [[ ! -d "$status_dir" ]]; then
        log_error "ROTATION_STATUS_FILE parent does not exist: $status_dir"
        return 1
    fi
    if [[ -L "$ROTATION_STATUS_FILE" || ( -e "$ROTATION_STATUS_FILE" && ! -f "$ROTATION_STATUS_FILE" ) ]]; then
        log_error "ROTATION_STATUS_FILE must name a regular file: $ROTATION_STATUS_FILE"
        return 1
    fi
    status_tmp=$(mktemp "$status_dir/.${status_base}.tmp.XXXXXX") || {
        log_error "Could not create temporary rotation status file in $status_dir"
        return 1
    }
    printf '%s\n' "$state" > "$status_tmp" || {
        rm -f -- "$status_tmp" || true
        return 1
    }
    mv -f -T -- "$status_tmp" "$ROTATION_STATUS_FILE" || {
        rm -f -- "$status_tmp" || true
        return 1
    }
    if [[ ! -f "$ROTATION_STATUS_FILE" ]]; then
        log_error "ROTATION_STATUS_FILE was not written as a regular file: $ROTATION_STATUS_FILE"
        return 1
    fi
}

# Write a complete lineage artifact without replacing the destination inode.
# The producer writes only to a temporary file, so a producer failure leaves an
# existing destination byte-identical.  The temporary does not reserve space
# for the final copy: a successful producer does not prove there is room to
# publish it.  The final copy writes through the destination (and a destination
# symlink), which preserves its inode and metadata.  Its redirection can
# truncate the destination before a copy failure, leaving it empty or partial,
# just as the direct redirections this helper replaced could.  This helper does
# not protect that final-write case; #1427 owns any change to that publication
# strategy.
# This helper is deliberately explicit about every command status: its callers
# commonly run on the left of `||`, where errexit is disabled for the function
# body.
#
# Usage: _write_lineage_artifact <destination> <producer-command> [args...]
# The producer command writes the artifact body to stdout.
_write_lineage_artifact() {
    if [[ "$#" -lt 2 ]]; then
        log_error "Usage: _write_lineage_artifact <destination> <producer-command> [args...]"
        return 1
    fi

    local destination="$1"
    shift
    local destination_dir
    local destination_base="${destination##*/}"
    local tmp_file write_status cleanup_status

    destination_dir=$(dirname -- "$destination")

    if ! mkdir -p "$destination_dir"; then
        log_error "Could not create lineage artifact directory: $destination_dir"
        return 1
    fi

    if ! tmp_file=$(mktemp "${destination_dir}/.${destination_base}.tmp.XXXXXX"); then
        log_error "Could not create temporary lineage artifact: $destination"
        return 1
    fi

    if "$@" > "$tmp_file"; then
        :
    else
        write_status=$?
        if rm -f "$tmp_file"; then
            log_error "Lineage artifact write failed: $destination (rc=$write_status)"
        else
            cleanup_status=$?
            log_error "Lineage artifact write failed: $destination (rc=$write_status); temporary file retained: $tmp_file (cleanup rc=$cleanup_status)"
        fi
        return "$write_status"
    fi

    if cat "$tmp_file" > "$destination"; then
        if rm -f "$tmp_file"; then
            :
        else
            cleanup_status=$?
            log_error "Lineage artifact temporary cleanup failed: $destination; temporary file retained: $tmp_file (cleanup rc=$cleanup_status)"
            return "$cleanup_status"
        fi
        return 0
    else
        write_status=$?
    fi

    if rm -f "$tmp_file"; then
        log_error "Lineage artifact copy failed: $destination (rc=$write_status)"
    else
        cleanup_status=$?
        log_error "Lineage artifact copy failed: $destination (rc=$write_status); temporary file retained: $tmp_file (cleanup rc=$cleanup_status)"
    fi
    return "$write_status"
}

_rotation_build_exit() {
    local _exit_status="$1"
    local _cleanup_status=0
    local _cleanup_paths=()

    [[ -n "${_RESOLVER_CACHE_DIR:-}" ]] && _cleanup_paths+=("$_RESOLVER_CACHE_DIR")
    [[ -n "${_BUILT_THIS_RUN_DIR:-}" ]] && _cleanup_paths+=("$_BUILT_THIS_RUN_DIR")
    if [[ ${#_cleanup_paths[@]} -gt 0 ]]; then
        rm -rf "${_cleanup_paths[@]}" || _cleanup_status=$?
    fi
    if [[ "$_cleanup_status" -ne 0 ]]; then
        # A failed cleanup invalidates the producer evidence, even after a
        # completed build. Preserve a pre-existing non-zero process status so
        # a genuine build failure remains a failure at the caller.
        [[ "$_exit_status" -eq 0 ]] && _exit_status=$_cleanup_status
        _ROTATION_BUILD_STATUS=infra
    fi
    _write_rotation_status "$_ROTATION_BUILD_STATUS" || {
        local _write_status=$?
        [[ "$_exit_status" -eq 0 ]] && _exit_status=$_write_status
    }
    exit "$_exit_status"
}

# This is intentionally a build-phase result, not a compiler diagnosis:
# buildx can fail while pulling, fetching, cloning, or compiling.  The only
# positive evidence available here is that this build phase exhausted retries.
_ROTATION_BUILD_STATUS=infra
_ROTATION_BUILD_HAS_INFRA=false
_ROTATION_BUILD_PENDING=infra
_record_rotation_build_status() {
    local state="$1"
    case "$state" in
        build-failed)
            # A later unclassified/infra failure removes attribution.  Positive
            # evidence must survive only when nothing contradicts its scope.
            if [[ "$_ROTATION_BUILD_HAS_INFRA" != true ]]; then
                _ROTATION_BUILD_PENDING=build-failed
            fi
            ;;
        infra)
            _ROTATION_BUILD_STATUS=infra
            _ROTATION_BUILD_PENDING=infra
            _ROTATION_BUILD_HAS_INFRA=true
            ;;
        *)
            log_error "Unknown rotation build status: $state"
            _ROTATION_BUILD_STATUS=infra
            _ROTATION_BUILD_PENDING=infra
            return 1
            ;;
    esac
}

usage() {
    local exit_code="${1:-0}"
    cat <<EOF
Usage: $(basename "$0") <container> [options]

Build and push extension images for containers with compiled extensions.
Images are pushed to registry for use with COPY --from= in Dockerfiles.

Arguments:
  container              Container name (e.g., postgres)

Options:
  --major-version VERSION   Major version (e.g., 17, 16)
                         Default: auto-detect from version.sh
  --extension NAME       Build only specific extension
  --force                Rebuild even if image already exists
  --list                 List extension status without building
  --local-only           Build locally without pushing to registry
  --no-cache             Disable layer-result reuse and external registry cache imports and exports
  --pull-only            Pull images from registry (no build, no push)
  --dry-run              Show what would be done without executing
  --finalize-multiarch   Merge per-arch suffixed images into multi-arch manifests
                         and write the versionset artifact (stage B post-build step)
  -h, --help             Show this help

Environment:
  EXTENSION_REGISTRY     Registry URL (default: ghcr.io)
  EXTENSION_PACKAGE_SUFFIX
                         Optional safe package suffix (e.g. -staging); sends
                         extension images and build cache to ext-<name>-staging

Examples:
  $(basename "$0") postgres                        # Build & push all missing
  $(basename "$0") postgres --major-version 17     # Build for version 17
  $(basename "$0") postgres --extension pgvector   # Build only pgvector
  $(basename "$0") postgres --list                 # Show status
  $(basename "$0") postgres --local-only           # Build without push
EOF
    exit "$exit_code"
}

# Parse arguments
parse_args() {
    # Command-line grammars are ASCII bytes, regardless of the caller locale.
    local LC_ALL=C

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage 0
                ;;
            --major-version)
                if [[ $# -lt 2 || "$2" == -* ]]; then
                    log_error "Option --major-version requires a value"
                    usage 2
                fi
                if [[ ! "$2" =~ ^[0-9]+$ ]]; then
                    log_error "Option --major-version must match ^[0-9]+$"
                    usage 2
                fi
                MAJOR_VERSION="$2"
                shift 2
                ;;
            --extension)
                if [[ $# -lt 2 || "$2" == -* ]]; then
                    log_error "Option --extension requires a value"
                    usage 2
                fi
                if [[ ! "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
                    log_error "Option --extension must match ^[A-Za-z0-9_][A-Za-z0-9_-]*$"
                    usage 2
                fi
                EXTENSION="$2"
                shift 2
                ;;
            --force)
                FORCE=true
                shift
                ;;
            --list)
                LIST_ONLY=true
                shift
                ;;
            --local-only)
                LOCAL_ONLY=true
                shift
                ;;
            --no-cache)
                NO_CACHE=true
                shift
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --pull-only)
                PULL_ONLY=true
                shift
                ;;
            --finalize-multiarch)
                FINALIZE_MULTIARCH=true
                shift
                ;;
            -*)
                log_error "Unknown option: $1"
                usage 2
                ;;
            *)
                if [[ -z "$CONTAINER" ]]; then
                    CONTAINER="$1"
                else
                    log_error "Unexpected argument: $1"
                    usage 2
                fi
                shift
                ;;
        esac
    done

    if [[ -z "$CONTAINER" ]]; then
        log_error "Container name required"
        usage 2
    fi
}

log_dry_run_cache_mode() {
    [[ "$DRY_RUN" == "true" ]] || return 0

    if [[ "${NO_CACHE:-false}" == "true" ]]; then
        log_info "[DRY-RUN] Cache mode: disabled"
    else
        log_info "[DRY-RUN] Cache mode: enabled"
    fi
}

# Detect major version from version.sh
detect_major_version() {
    local container_dir="$ROOT_DIR/$CONTAINER"
    local version_script="$container_dir/version.sh"

    if [[ -n "$MAJOR_VERSION" ]]; then
        echo "$MAJOR_VERSION"
        return
    fi

    if [[ -x "$version_script" ]]; then
        local full_version
        full_version=$("$version_script" 2>/dev/null | head -1)
        # Extract major version (first number before dot or dash)
        grep -oE '^[0-9]+' <<< "$full_version" | head -1
    else
        log_error "Cannot detect version. Use --major-version or ensure version.sh exists."
        exit 1
    fi
}

# List extension status
# For extensions backed by a version-set resolver, each resolved version is
# reported individually so that partial registry presence is visible.
list_extension_status() {
    local config_file="$1"
    local major_ver="$2"

    echo ""
    echo "Extension Status for $CONTAINER v$major_ver"
    echo "=========================================="
    echo ""

    printf "%-15s %-10s %-12s %s\n" "Extension" "Version" "Status" "Image"
    printf "%-15s %-10s %-12s %s\n" "---------" "-------" "------" "-----"

    local ext_list
    if ! ext_list=$(list_extensions_by_priority "$config_file" "$major_ver"); then
        log_error "extension enumeration for status listing failed — aborting (fail-closed)"
        return 1
    fi

    local ext
    while IFS= read -r ext; do
        [[ -z "$ext" ]] && continue
        local ceiling version_set_json
        ceiling=$(ext_config "$ext" "version" "$config_file")

        # Resolve the full version set (cached). On resolver failure degrade
        # to the single ceiling so --list is never blocked by upstream outage.
        if ! _resolve_cached "$ext" "$major_ver" "$config_file"; then
            log_warning "$ext: version-set resolver failed — showing ceiling only (LOCAL_ONLY)"
            version_set_json="[\"${ceiling}\"]"
        else
            version_set_json="$_RESOLVED_VERSION_SET_JSON"
        fi

        local ver
        while IFS= read -r ver; do
            local image
            image=$(ext_image_name "$ext" "$ver" "$major_ver") || return 1

            local status
            if image_exists_in_registry "$image" 2>/dev/null; then
                status="${GREEN}✓ exists${NC}"
            else
                status="${YELLOW}✗ missing${NC}"
            fi

            printf "%-15s %-10s " "$ext" "$ver"
            echo -e "$status"
            printf "%-39s %s\n" "" "$image"
        done < <(echo "$version_set_json" | jq -r '.[]')
    done <<< "$ext_list"

    echo ""
}

# Build a single extension
# Args: ext_name config_file major_ver container_dir [ext_version]
# ext_version defaults to ext_config lookup when omitted (backward compat).
build_extension() {
    local ext_name="$1"
    local config_file="$2"
    local major_ver="$3"
    local container_dir="$4"
    local ext_version="${5:-}"

    if [[ -z "$ext_version" ]]; then
        ext_version=$(ext_config "$ext_name" "version" "$config_file")
    fi
    local repo
    repo=$(ext_config "$ext_name" "repo" "$config_file")

    local dockerfile="$container_dir/extensions/build/${ext_name}.Dockerfile"
    local context_dir="$container_dir/extensions"

    # Check if Dockerfile exists
    if [[ ! -f "$dockerfile" ]]; then
        log_error "Dockerfile not found: $dockerfile"
        return 1
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] Would build $ext_name $ext_version for $CONTAINER v$major_ver (REMOTE_CR=${REMOTE_CR})"
        log_info "[DRY-RUN]   --build-arg REMOTE_CR=${REMOTE_CR} --build-arg MAJOR_VERSION=$major_ver"
        return 0
    fi

    # Retry loop for transient failures (network blips on FROM pull, apk add, git clone).
    # EXT_BUILD_RETRIES defaults to 3; set to a lower value in tests.
    # Any non-rc=1 attempt makes the exhausted sequence infrastructure: the final
    # rc alone cannot erase an earlier transport failure, and an unknown rc is not
    # positive evidence of a candidate defect. Only all-rc=1 failures remain an
    # ambiguous build-phase result. Retries reduce but do not eliminate that
    # ambiguity, so rotation requires agreement from both architecture legs.
    local _max_attempts="${EXT_BUILD_RETRIES:-3}"
    local _attempt=0
    local _build_rc=0
    local _saw_infra=false
    while [[ "$_attempt" -lt "$_max_attempts" ]]; do
        _attempt=$(( _attempt + 1 ))
        _build_rc=0
        build_ext_image "$ext_name" "$ext_version" "$repo" "$major_ver" "$dockerfile" "$context_dir" \
            || _build_rc=$?
        if [[ "$_build_rc" -eq 0 ]]; then
            return 0
        fi
        if [[ "$_build_rc" -ne 1 ]]; then
            _saw_infra=true
        fi
        if [[ "$_attempt" -lt "$_max_attempts" ]]; then
            local _backoff=$(( _attempt * 3 ))
            log_warning "build_ext_image attempt $_attempt/$_max_attempts failed (rc=$_build_rc) for $ext_name $ext_version — retrying in ${_backoff}s"
            sleep "$_backoff"
        fi
    done
    if [[ "$_attempt" -eq 0 ]]; then
        log_error "build_ext_image made no attempts for $ext_name $ext_version — treating it as infrastructure"
        return 2
    fi
    if [[ "$_saw_infra" == true ]]; then
        log_error "build_ext_image failed after $_max_attempts attempt(s) for $ext_name $ext_version — at least one attempt was infrastructure or unclassified"
        return 2
    fi
    log_error "build_ext_image failed after $_max_attempts attempt(s) (rc=$_build_rc) for $ext_name $ext_version — ambiguous build-phase failure"
    return 1
}

# Tag extension with registry name (always needed for COPY --from= to work)
# Args: ext_name config_file major_ver [ext_version]
tag_extension() {
    local ext_name="$1"
    local config_file="$2"
    local major_ver="$3"
    local ext_version="${4:-}"

    if [[ -z "$ext_version" ]]; then
        ext_version=$(ext_config "$ext_name" "version" "$config_file")
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        local image
        image=$(ext_image_name "$ext_name" "$ext_version" "$major_ver") || return 1
        log_info "[DRY-RUN] Would tag $image"
        return 0
    fi

    tag_ext_image "$ext_name" "$ext_version" "$major_ver"
}

# Push extension to registry
# Args: ext_name config_file major_ver [ext_version]
push_extension() {
    local ext_name="$1"
    local config_file="$2"
    local major_ver="$3"
    local ext_version="${4:-}"

    if [[ -z "$ext_version" ]]; then
        ext_version=$(ext_config "$ext_name" "version" "$config_file")
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        local image
        image=$(ext_image_name "$ext_name" "$ext_version" "$major_ver") || return 1
        log_info "[DRY-RUN] Would push $image"
        return 0
    fi

    push_ext_image "$ext_name" "$ext_version" "$major_ver"
}

# Pull extension from registry
# Args: ext_name config_file major_ver [ext_version]
# ext_version defaults to ext_config lookup when omitted (backward compat).
pull_extension() {
    local ext_name="$1"
    local config_file="$2"
    local major_ver="$3"
    local ext_version="${4:-}"

    if [[ -z "$ext_version" ]]; then
        ext_version=$(ext_config "$ext_name" "version" "$config_file")
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        local image
        image=$(ext_image_name "$ext_name" "$ext_version" "$major_ver") || return 1
        log_info "[DRY-RUN] Would pull $image"
        return 0
    fi

    pull_ext_image "$ext_name" "$ext_version" "$major_ver"
}

# Main


# --- Helpers extracted from main() for readability ---

# Validate prerequisites. Exits on failure.
validate_prerequisites() {
    local container_dir="$ROOT_DIR/$CONTAINER"
    if [[ ! -d "$container_dir" ]]; then
        log_error "Container directory not found: $container_dir"
        exit 1
    fi
    if [[ ! -f "$container_dir/extensions/config.yaml" ]]; then
        log_error "Extension config not found: $container_dir/extensions/config.yaml"
        exit 1
    fi
    if ! command -v yq &>/dev/null; then
        log_error "yq is required for YAML parsing; see README.md#requirements to install it and put yq on PATH."
        exit 1
    fi
    if ! command -v jq &>/dev/null; then
        log_error "jq is required for JSON parsing; see README.md#requirements to install it and put jq on PATH."
        exit 1
    fi
    if ! command -v sha256sum &>/dev/null; then
        log_error "sha256sum is required for resolver cache hashing; see README.md#requirements, including macOS PATH setup."
        exit 1
    fi
}

# Pull-only mode: pull extensions from registry, build missing ones locally.
# For version-set extensions, every resolved version is pulled/built individually.
# Exits 0 on success, 1 on failure.
handle_pull_only_mode() {
    local config_file="$1" major_ver="$2" container_dir="$3"

    log_info "Pull-only mode: pulling from registry, then building missing locally"

    local extensions_to_pull=()
    local extensions_to_build=()
    local ext ext_ver

    if [[ -n "$EXTENSION" ]]; then
        extensions_to_pull=("$EXTENSION")
    else
        local ext_list
        if ! ext_list=$(list_extensions_by_priority "$config_file" "$major_ver"); then
            log_error "extension enumeration for pull-only mode failed — aborting (fail-closed)"
            return 1
        fi

        while IFS= read -r ext; do
            [[ -z "$ext" ]] && continue
            local dockerfile="$container_dir/extensions/build/${ext}.Dockerfile"
            if [[ ! -f "$dockerfile" ]]; then
                log_warning "$ext: no Dockerfile (skipped)"
                continue
            fi
            extensions_to_pull+=("$ext")
        done <<< "$ext_list"
    fi

    for ext in "${extensions_to_pull[@]}"; do
        local ceiling version_set_json
        ceiling=$(ext_config "$ext" "version" "$config_file")

        # Resolve the full version set. On failure, degrade to ceiling on either
        # the local recovery path (LOCAL_ONLY=true) or the pull-only recovery path
        # (PULL_ONLY=true), where a transient resolver outage must not block a
        # local image fetch. Keep fail-closed for the true publish path (neither
        # flag set).
        if ! _resolve_cached "$ext" "$major_ver" "$config_file"; then
            if [[ "$LOCAL_ONLY" == "true" || "$PULL_ONLY" == "true" ]]; then
                log_warning "$ext: version-set resolver failed — degrading to ceiling $ceiling (recovery path)"
                version_set_json="[\"${ceiling}\"]"
            else
                log_error "$ext: version-set resolver failed — aborting pull-only (fail-closed)"
                exit 1
            fi
        else
            version_set_json="$_RESOLVED_VERSION_SET_JSON"
        fi

        local ver
        while IFS= read -r ver; do
            local image
            image=$(ext_image_name "$ext" "$ver" "$major_ver") || return 1

            if docker image inspect "$image" &>/dev/null && [[ "$FORCE" != "true" ]]; then
                log_success "$ext $ver already exists locally"
                continue
            fi

            if pull_extension "$ext" "$config_file" "$major_ver" "$ver" 2>/dev/null; then
                log_success "$ext $ver pulled from registry"
            else
                log_warning "$ext $ver not in registry, will build locally"
                extensions_to_build+=("${ext}@${ver}")
            fi
        done < <(echo "$version_set_json" | jq -r '.[]')
    done

    if [[ ${#extensions_to_build[@]} -eq 0 ]]; then
        log_success "All extensions pulled successfully"
        return 0
    fi

    # Deduplicate to extension names; build_tag_push_extensions will skip any
    # version already present locally (via _image_needs_build with LOCAL_ONLY=true).
    local -A _seen_exts=()
    local unique_exts_to_build=()
    for ext_ver in "${extensions_to_build[@]}"; do
        local ext="${ext_ver%%@*}"
        if [[ -z "${_seen_exts[$ext]:-}" ]]; then
            _seen_exts[$ext]=1
            unique_exts_to_build+=("$ext")
        fi
    done

    log_info "Extensions to build locally: ${unique_exts_to_build[*]}"
    # Build with LOCAL_ONLY semantics (do_push=false) so only locally absent
    # versions are built — pulled versions already in docker are skipped.
    LOCAL_ONLY=true build_tag_push_extensions "$config_file" "$major_ver" "$container_dir" "false" "${unique_exts_to_build[@]}"
}

# Compute the confirmed_available set for (ext, major_ver) from version_set_json
# and write the versionset artifact (without version_digests — multi-arch index
# digests are not available on the per-arch build path; finalize_multiarch_manifests
# writes the canonical artifact with version_digests after merging both arches).
#
# Contract:
#   confirmed = { v in resolved : 3state(v)=PRESENT } UNION { v in built-this-run }
#   fail-closed: 3state ERROR, empty confirmed, or ceiling absent → fatal
#
# Args: ext config_file major_ver version_set_json ceiling do_push
#   do_push: "true" = push to registry; "false" = local-only / CI smoke.
# Returns: 0 on success; 1 on any failure.
# Does nothing (returns 0) under DRY_RUN — callers handle DRY_RUN logging.
# When set_size <= 1: deletes any stale versionset artifact and returns 0
#   (single-version; consumer uses single-version path).
_bundle_and_write_artifact() {
    local ext="$1" config_file="$2" major_ver="$3" version_set_json="$4" ceiling="$5" do_push="$6"

    [[ "$DRY_RUN" == "true" ]] && return 0

    local set_size
    set_size=$(echo "$version_set_json" | jq 'length')
    if [[ "$set_size" -le 1 ]]; then
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    # CI no-push guard: when do_push=false AND this is not a LOCAL_ONLY or PULL_ONLY
    # recovery path, we are in a fork PR / CI smoke context where the package registry
    # is read-only.  Delete any stale artifact so the downstream consumer self-heals.
    # LOCAL_ONLY and PULL_ONLY callers pass do_push=false but still need an artifact
    # for local consumption — they are NOT affected by this guard.
    if [[ "$do_push" != "true" ]] && \
       [[ "${LOCAL_ONLY:-false}" != "true" ]] && \
       [[ "${PULL_ONLY:-false}" != "true" ]]; then
        log_info "$ext: skipping artifact (CI no-push context — do_push=false)"
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    # AV-2 double-write guard: record that this (ext, major_ver) artifact was written
    # on the BUILD PATH so _emit_final_versionset_pass can skip it (preventing a
    # second write in the same run).
    # Sentinel file: ${_BUILT_THIS_RUN_DIR}/bundle-<ext>-<major_ver>
    local _bundle_sentinel="${_BUILT_THIS_RUN_DIR}/bundle-${ext}-${major_ver}"
    printf '1' > "$_bundle_sentinel"

    # ARCH_SUFFIX defer: on a CI per-arch leg the multi-arch index digests are not
    # yet available.  The manifest-merge step (finalize_multiarch_manifests) writes
    # the canonical artifact with version_digests after merging both arches.
    # Defer here — delete any stale artifact so the consumer does not use old data.
    if [[ -n "${ARCH_SUFFIX:-}" ]]; then
        log_info "$ext pg${major_ver}: ARCH_SUFFIX=${ARCH_SUFFIX} — deferring versionset artifact to manifest-merge step"
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    # Load built-this-run set so a version pushed this run is counted PRESENT
    # regardless of propagation lag.
    local _built_this_run_file="${_BUILT_THIS_RUN_DIR:-/dev/null}/${ext}-${major_ver}"
    local -A _btr_set=()
    if [[ -f "$_built_this_run_file" ]]; then
        while IFS= read -r _btr_ver; do
            [[ -n "$_btr_ver" ]] && _btr_set["$_btr_ver"]=1
        done < "$_built_this_run_file"
    fi

    # Single 3-state pass: compute confirmed_available from resolved set.
    # BI-2: canonical-first, PR-aware availability probe.
    # _confirmed_refs maps each confirmed version to the EXACT ref that was
    # confirmed available (canonical or PR-scoped).  The digest-capture step
    # MUST use this ref, not an independently-reconstructed canonical ref,
    # so that on a PR where only -prNN tags exist the digest is captured from
    # the ref that is actually present.
    local _confirmed_available=()
    local -A _confirmed_refs=()
    local _excluded_entries=()
    local _probe_error=false
    local _cv
    while IFS= read -r _cv; do
        local _cv_image
        _cv_image=$(ext_image_name "$ext" "$_cv" "$major_ver") || return 1

        if [[ -n "${_btr_set[$_cv]:-}" ]]; then
            _confirmed_available+=("$_cv")
            # Built this run: image was pushed as the scoped ref (PR-scoped on PR,
            # canonical on push/dispatch).  The multi-arch tag has no arch suffix.
            _confirmed_refs["$_cv"]=$(_scoped_tag "$_cv_image")
        else
            local _probe_rc=0
            _image_present_3state "$_cv_image" || _probe_rc=$?
            case "$_probe_rc" in
                0)
                    _confirmed_available+=("$_cv")
                    _confirmed_refs["$_cv"]="$_cv_image"
                    ;;
                1)
                    # Canonical absent: on a PR, also check the PR-scoped ref.
                    if [[ -n "${PR_TAG_SUFFIX:-}" ]]; then
                        local _cv_pr_image
                        _cv_pr_image=$(_scoped_tag "$_cv_image")
                        local _pr_probe_rc=0
                        _image_present_3state "$_cv_pr_image" || _pr_probe_rc=$?
                        case "$_pr_probe_rc" in
                            0)
                                _confirmed_available+=("$_cv")
                                _confirmed_refs["$_cv"]="$_cv_pr_image"
                                ;;
                            1)
                                _excluded_entries+=("{\"version\":\"${_cv}\",\"reason\":\"not available\"}")
                                ;;
                            *)
                                log_error "$ext: PR-scoped registry probe for $_cv (pg${major_ver}) returned ERROR — cannot determine availability; fail-closed"
                                _probe_error=true
                                ;;
                        esac
                    else
                        _excluded_entries+=("{\"version\":\"${_cv}\",\"reason\":\"not available\"}")
                    fi
                    ;;
                *)
                    log_error "$ext: registry probe for $_cv (pg${major_ver}) returned ERROR — cannot determine availability; fail-closed"
                    _probe_error=true
                    ;;
            esac
        fi
    done < <(echo "$version_set_json" | jq -r '.[]')

    # Fail-closed: transient probe error → delete stale artifact, return non-zero.
    if [[ "$_probe_error" == "true" ]]; then
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 1
    fi

    # Gate: confirmed must be non-empty and must contain the ceiling.
    local _ceiling_in_confirmed=false
    local _ca
    for _ca in "${_confirmed_available[@]+"${_confirmed_available[@]}"}"; do
        if [[ "$_ca" == "$ceiling" ]]; then
            _ceiling_in_confirmed=true
            break
        fi
    done

    if [[ ${#_confirmed_available[@]} -eq 0 ]] || [[ "$_ceiling_in_confirmed" == "false" ]]; then
        log_info "$ext: confirmed_available is empty or ceiling ($ceiling) absent — deleting stale artifact"
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    # only one version confirmed available — consumer uses single-version path.
    if [[ ${#_confirmed_available[@]} -le 1 ]]; then
        log_info "$ext: only ${#_confirmed_available[@]} version(s) confirmed available — deleting stale artifact (consumer uses single-version path)"
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    # Invariant: version_digests is present IFF do_push=true (non-ARCH_SUFFIX path).
    # A pushed artifact MUST carry version_digests so the consumer can emit digest-
    # pinned COPY --from= refs.  Omitting version_digests is correct ONLY when the
    # artifact was not pushed (LOCAL_ONLY / PULL_ONLY / do_push=false).
    # The consumer's tag-fallback for a no-version_digests artifact relies on this
    # invariant: it is safe ONLY for local/no-push artifacts; a pushed artifact that
    # lacks version_digests would cause the consumer to emit mutable-tag refs,
    # silently regressing the digest-pinned ref guarantee.
    local _version_digests_json="null"
    if [[ "$do_push" == "true" ]]; then
        # Capture the pushed digest for each confirmed-available version.
        # Use _confirmed_refs["ver"] — the exact ref that was confirmed available
        # during the probe loop — rather than reconstructing the canonical ref.
        # This ensures digest capture succeeds on PRs where only the PR-scoped
        # ref exists and the canonical tag is absent.
        # Fail-closed: if any digest is missing or malformed, abort — a partial
        # version_digests map would leave some versions tag-pinned, which violates
        # the invariant.
        local _vd_entries=()
        local _vd_ver
        for _vd_ver in "${_confirmed_available[@]+"${_confirmed_available[@]}"}"; do
            local _vd_confirmed_ref
            _vd_confirmed_ref="${_confirmed_refs[$_vd_ver]:-}"
            if [[ -z "$_vd_confirmed_ref" ]]; then
                log_error "$ext: no confirmed ref stored for $_vd_ver ($major_ver) — internal error; fail-closed"
                _delete_stale_versionset_artifact "$ext" "$major_ver"
                return 1
            fi
            local _vd_digest
            _vd_digest=$(_capture_index_digest "$_vd_confirmed_ref") || true
            if ! is_valid_oci_digest "${_vd_digest:-}"; then
                log_error "$ext: digest capture failed for $_vd_ver ($major_ver) ref=$_vd_confirmed_ref — cannot write pushed artifact without valid digest; fail-closed"
                _delete_stale_versionset_artifact "$ext" "$major_ver"
                return 1
            fi
            _vd_entries+=("$(printf '%s' "$_vd_ver" | jq -Rr @json):$(printf '%s' "$_vd_digest" | jq -Rr @json)")
        done
        # Build the version_digests JSON object from collected entries.
        _version_digests_json="{$(IFS=,; printf '%s' "${_vd_entries[*]+"${_vd_entries[*]}"}") }"
        # Validate that jq can parse the constructed object.
        if ! echo "$_version_digests_json" | jq -e 'type == "object"' > /dev/null 2>&1; then
            log_error "$ext: constructed version_digests JSON is invalid — fail-closed"
            _delete_stale_versionset_artifact "$ext" "$major_ver"
            return 1
        fi
    fi

    local _vs_lineage_file="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-versionset.json"

    local _available_json _excluded_json _resolved_json
    _available_json=$(printf '%s\n' "${_confirmed_available[@]+"${_confirmed_available[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')
    _excluded_json="[$(IFS=,; echo "${_excluded_entries[*]+"${_excluded_entries[*]}"}")]"
    _resolved_json=$(echo "$version_set_json" | jq '.')
    if [[ "$_version_digests_json" == "null" ]]; then
        # No-push path: omit version_digests (local/no-push artifact).
        if ! _write_lineage_artifact "$_vs_lineage_file" jq -nc \
            --arg ext "$ext" \
            --arg pg_major "$major_ver" \
            --arg ceiling "$ceiling" \
            --argjson resolved "$_resolved_json" \
            --argjson available "$_available_json" \
            --argjson excluded "$_excluded_json" \
            '{ext:$ext, pg_major:$pg_major, ceiling:$ceiling, resolved:$resolved, available:$available, excluded:$excluded}'; then
            return 1
        fi
        log_info "Version-set lineage (build path, no-push — no version_digests): $_vs_lineage_file"
    else
        # Pushed path: include version_digests so consumer emits digest-pinned refs.
        local _version_digests_repository
        _version_digests_repository=$(ext_image_repository "$ext") || return 1
        if ! _write_lineage_artifact "$_vs_lineage_file" jq -nc \
            --arg ext "$ext" \
            --arg pg_major "$major_ver" \
            --arg ceiling "$ceiling" \
            --argjson resolved "$_resolved_json" \
            --argjson available "$_available_json" \
            --argjson excluded "$_excluded_json" \
            --argjson version_digests "$_version_digests_json" \
            --arg version_digests_repository "$_version_digests_repository" \
            '{ext:$ext, pg_major:$pg_major, ceiling:$ceiling, resolved:$resolved, available:$available, excluded:$excluded, version_digests:$version_digests, version_digests_repository:$version_digests_repository}'; then
            return 1
        fi
        log_info "Version-set lineage (build path, pushed — with version_digests): $_vs_lineage_file"
    fi
    return 0
}

# _capture_index_digest <image_ref>
# Captures the content digest of a pushed multi-arch index manifest using the
# raw-manifest hashing pattern (the same proven approach used by the
# build-container action).
# Returns the sha256:... digest string on stdout on success; returns non-zero
# when the raw manifest cannot be retrieved.
# Separated so tests can override it independently.
#
# The --format '{{.Manifest.Digest}}' template field is intentionally NOT used:
# it is empty for some image types and version-dependent in CI, making it
# unreliable as the primary capture method.
_capture_index_digest() {
    local _ref="$1"
    local _raw_manifest
    if ! _raw_manifest=$($DOCKER buildx imagetools inspect "$_ref" --raw 2>/dev/null); then
        return 1
    fi
    if [[ -n "$_raw_manifest" ]]; then
        printf 'sha256:%s' "$(printf '%s' "$_raw_manifest" | sha256sum | awk '{print $1}')"
    else
        return 1
    fi
}

# _multiarch_index_json_has_required_platforms <index_json>
# Returns success only when index JSON covers exact linux/amd64 and linux/arm64
# platforms. A document jq cannot process is always rejected; callers that
# receive text must use _multiarch_index_text_has_required_platforms instead.
_multiarch_index_json_has_required_platforms() {
    local _index_output="$1"
    printf '%s' "$_index_output" | jq -e '
        type == "object" and
        ((.manifests | type) == "array") and
        any(.manifests[]?; (.platform? | type) == "object" and
            .platform.os == "linux" and .platform.architecture == "amd64") and
        any(.manifests[]?; (.platform? | type) == "object" and
            .platform.os == "linux" and .platform.architecture == "arm64")
    ' >/dev/null 2>&1
}

# _multiarch_index_text_has_required_platforms <imagetools_inspect_output>
# Returns success only when human-readable `imagetools inspect` output has
# complete, anchored Platform: fields. arm64/v8 is the buildx text form for
# the arm64 variant and is accepted alongside bare arm64.
_multiarch_index_text_has_required_platforms() {
    local _index_output="$1"
    grep -Eq '^[[:space:]]*Platform:[[:space:]]+linux/amd64[[:space:]]*$' <<< "$_index_output" &&
        grep -Eq '^[[:space:]]*Platform:[[:space:]]+linux/arm64(/v8)?[[:space:]]*$' <<< "$_index_output"
}

# _dry_run_output_is_single_json_index <dry_run_output>
# Refuses anything other than exactly one JSON image index.  This is distinct
# from the shared platform predicate above: it prevents diagnostic text or a
# non-index JSON document from being mistaken for a preflighted manifest.
_dry_run_output_is_single_json_index() {
    local _dry_run_output="$1"
    printf '%s' "$_dry_run_output" | jq -es '
        if length == 1 then
            .[0] |
            (type == "object" and
             (.mediaType == "application/vnd.oci.image.index.v1+json" or
              .mediaType == "application/vnd.docker.distribution.manifest.list.v2+json") and
             ((.manifests | type) == "array") and
             ((.manifests | length) > 0) and
             all(.manifests[];
                 type == "object" and
                 (.digest | type) == "string" and
                 (.digest | test("^sha256:[0-9a-f]{64}$"))))
        else
            false
        end
    ' >/dev/null 2>&1
}

# _reuse_ref_is_multiarch <image_ref>
# Inspects an existing manifest and checks whether it covers both linux/amd64
# and linux/arm64.
#
# Returns:
#   0 — ref is a multi-arch index covering amd64 + arm64 (safe to reuse)
#   1 — ref exists but is NOT multi-arch (single-arch / partial — must re-create)
#   2 — imagetools inspect failed (transient/infra) — caller should fail closed
#
# Does NOT decide control flow; the caller maps rc to reuse / re-create / fail.
_reuse_ref_is_multiarch() {
    local _ref="$1"
    local _out _rc=0
    _out=$($DOCKER buildx imagetools inspect "$_ref" 2>&1) || _rc=$?
    if [[ "$_rc" -ne 0 ]]; then
        return 2
    fi
    if _multiarch_index_text_has_required_platforms "$_out"; then
        return 0
    fi
    return 1
}

# Build, tag, and optionally push a list of extensions. Returns 1 if any fail.
# Args: config_file major_ver container_dir push ext1 [ext2 ...]
build_tag_push_extensions() {
    local config_file="$1" major_ver="$2" container_dir="$3" do_push="$4"
    shift 4

    local failed=() run_force="$FORCE" FORCE
    for ext in "$@"; do
        FORCE="$run_force"
        ! _is_stale "$ext" || FORCE=true
        echo ""
        log_info "Processing: $ext"

        # Resolve ceiling (single configured version) and the full version set.
        # A non-zero return from _resolve_cached means the resolver script failed
        # (network/API/binary error) — NOT a no-resolver extension (which returns
        # exit 0 with a single-element array). On the publish/CI path, fail-closed:
        # mark the extension failed so the run exits non-zero. On the local
        # recovery path (LOCAL_ONLY=true), degrade to the ceiling version so a
        # transient upstream outage never blocks a manual rebuild.
        local ceiling version_set_json
        ceiling=$(ext_config "$ext" "version" "$config_file")
        if ! _resolve_cached "$ext" "$major_ver" "$config_file"; then
            if [[ "$LOCAL_ONLY" == "true" ]]; then
                log_warning "$ext: version-set resolver failed — degrading to ceiling $ceiling (LOCAL_ONLY)"
                version_set_json="[\"$ceiling\"]"
            else
                log_error "$ext: version-set resolver failed — skipping build"
                _record_rotation_build_status infra
                failed+=("$ext")
                continue
            fi
        else
            version_set_json="$_RESOLVED_VERSION_SET_JSON"
        fi

        local set_size
        set_size=$(echo "$version_set_json" | jq 'length')

        # Semver/ceiling injection guard: applies ONLY to resolver-backed extensions
        # (those with version_set.resolver in config.yaml). Their version sets come
        # from an external resolver whose output is untrusted — a malformed or
        # injected entry must never reach a docker tag or build-arg.
        #
        # Non-resolver single-version extensions have their version pinned directly
        # in config.yaml (operator-controlled, same trust level as the Dockerfile).
        # The injection concern does not apply to them, and their legitimate formats
        # (e.g. "1.14") must not be rejected.
        #
        # The primary validation happens in _resolve_cached (chokepoint) before the
        # result is cached. This gate is retained as defense-in-depth for the
        # LOCAL_ONLY degrade path (where _resolve_cached failed and version_set_json
        # was replaced with the operator-controlled ceiling) and any path that might
        # bypass the cache. validate_semver_set_json is the shared validator used by
        # both _resolve_cached and this gate — single implementation, no duplication.
        local _resolver_path
        _resolver_path=$(yq -r ".extensions.${ext}.version_set.resolver // \"\"" "$config_file" 2>/dev/null || true)

        if [[ -n "$_resolver_path" ]]; then
            if ! validate_semver_set_json "$version_set_json" "$ceiling"; then
                if [[ "$LOCAL_ONLY" == "true" ]]; then
                    log_warning "$ext: semver/ceiling validation failed — degrading to ceiling $ceiling (LOCAL_ONLY)"
                    version_set_json="[\"$ceiling\"]"
                    set_size=1
                else
                    log_error "$ext: semver/ceiling validation failed — skipping build (fail-closed)"
                    _record_rotation_build_status infra
                    failed+=("$ext")
                    continue
                fi
            fi
        fi

        # Remove stale per-version duration lineage files from any previous run
        # so only this run's files survive for sum_flavor_extension_durations.
        # _cleanup_stale_duration_files is a no-op under DRY_RUN.
        _cleanup_stale_duration_files "$ext" "$major_ver"

        # Inner loop over each version oldest→newest.
        local version
        while IFS= read -r version; do
            local ver_image
            ver_image=$(ext_image_name "$ext" "$version" "$major_ver") || return 1

            # Skip already-available versions.
            # BF fix: on a PR (PR_TAG_SUFFIX non-empty), check the canonical arch tag
            # first (unchanged version — read-only reuse) before the PR-scoped tag.
            # On push (PR_TAG_SUFFIX empty): unchanged behavior via _image_needs_build.
            # LOCAL_ONLY path: unchanged behavior via _image_needs_build.
            local _check_image
            _check_image=$(_scoped_tag "$(_arch_suffix_tag "$ver_image" "${ARCH_SUFFIX:-}")")

            if [[ "$LOCAL_ONLY" == "true" ]]; then
                if ! _image_needs_build "$_check_image"; then
                    log_success "$ext $version already exists locally"
                    continue
                fi
            elif [[ -n "${PR_TAG_SUFFIX:-}" ]]; then
                # PR context: check canonical arch tag first (unchanged version reuse).
                local _canonical_arch_ref
                _canonical_arch_ref=$(_arch_suffix_tag "$ver_image" "${ARCH_SUFFIX:-}")
                if [[ "$FORCE" != "true" ]] && image_exists_in_registry "$_canonical_arch_ref" 2>/dev/null; then
                    log_success "$ext $version already exists in registry (canonical)"
                    continue
                fi
                # Canonical absent: check PR-scoped tag (built this PR).
                if [[ "$FORCE" != "true" ]] && image_exists_in_registry "$_check_image" 2>/dev/null; then
                    log_success "$ext $version already exists in registry (pr-scoped)"
                    continue
                fi
            else
                # Push/dispatch (PR_TAG_SUFFIX empty): canonical probe only.
                if ! _image_needs_build "$_check_image"; then
                    log_success "$ext $version already exists in registry"
                    continue
                fi
            fi

            if [[ "$DRY_RUN" == "true" ]]; then
                log_info "[DRY-RUN] Would build $ext $version for $CONTAINER v$major_ver"
                continue
            fi

            # Capture a fresh start time for this version so each lineage file
            # records only that version's own build time (#558).
            local _ver_start=$SECONDS

            # Attempt build for this version.
            # build_extension returns:
            #   0  — success (build + push, or local build)
            #   1  — build phase failure after retries (cause is ambiguous)
            #   2  — infrastructure or unclassified failure (including a push
            #        failure on the BUILD_PLATFORM path)
            local _build_rc=0
            build_extension "$ext" "$config_file" "$major_ver" "$container_dir" "$version" || _build_rc=$?

            if [[ "$_build_rc" -eq 2 ]]; then
                # Infrastructure or unclassified failure is FATAL for ALL versions —
                # ceiling AND non-ceiling. It must never be silently excluded
                # from the version set.
                log_error "$ext $version build could not complete due to an infrastructure or unclassified failure — fatal regardless of ceiling"
                _record_rotation_build_status infra
                failed+=("$ext@$version")
                continue
            fi

            if [[ "$_build_rc" -ne 0 ]]; then
                # An all-rc=1 build-phase failure is fatal for the ceiling and
                # tolerated for non-ceiling versions. It is not a compiler
                # diagnosis: exhausted retries are the only attribution.
                if [[ "$version" == "$ceiling" ]]; then
                    log_error "$ext $version (ceiling) build failed"
                    _record_rotation_build_status build-failed
                    failed+=("$ext@$version")
                else
                    log_warning "$ext $version build failed (non-ceiling, skipping)"
                fi
                continue
            fi

            # When BUILD_PLATFORM is set, build_ext_image (the override at the top of
            # this file) already performed buildx build --load + docker push for the
            # arch-suffixed tag.  The separate tag+push steps are for the local/plain
            # path only.
            if [[ -z "${BUILD_PLATFORM:-}" ]]; then
                # Tag failure is always fatal — it is a registry/infra error, not musl.
                if ! tag_extension "$ext" "$config_file" "$major_ver" "$version"; then
                    log_error "$ext $version tag failed (infra error)"
                    _record_rotation_build_status infra
                    failed+=("$ext@$version")
                    continue
                fi

                # Push failure is always fatal.
                if [[ "$do_push" == "true" ]]; then
                    if ! push_extension "$ext" "$config_file" "$major_ver" "$version"; then
                        log_error "$ext $version push failed"
                        _record_rotation_build_status infra
                        failed+=("$ext@$version")
                        continue
                    fi
                fi
            fi

            log_success "$ext $version completed successfully"

            # Record this version as built-this-run so _emit_versionset_artifact
            # can union it with the registry probe (guards against GHCR lag).
            if [[ "$DRY_RUN" != "true" ]]; then
                printf '%s\n' "$version" >> "${_BUILT_THIS_RUN_DIR}/${ext}-${major_ver}"
            fi

            # Write per-version lineage file with this version's own duration.
            # Dry runs must not mutate .build-lineage.
            #
            # When ARCH_SUFFIX is non-empty (CI per-arch leg), write the
            # lineage file as arch-suffixed: ext-<ext>-pg<major>-<ver>-<arch>.json.
            # Both arch artifact directories are downloaded into the SAME .build-lineage/
            # during the finalize step; un-suffixed files from both legs would collide
            # (one arch overwrites the other). The AX-3 consolidation loop in
            # finalize_multiarch_manifests reads -amd64.json + -arm64.json, takes
            # MAX of duration_seconds, and writes the canonical un-suffixed file.
            # When ARCH_SUFFIX is empty (local/single-arch), keep the un-suffixed name.
            if [[ "$DRY_RUN" != "true" ]]; then
                local _ver_duration=$(( SECONDS - _ver_start ))
                local _ver_image
                _ver_image=$(ext_image_name "$ext" "$version" "$major_ver") || return 1
                local _ver_safe="${version//[^a-zA-Z0-9.-]/_}"
                local _ver_lineage_suffix=""
                [[ -n "${ARCH_SUFFIX:-}" ]] && _ver_lineage_suffix="-${ARCH_SUFFIX}"
                local _ver_lineage_file="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-${_ver_safe}${_ver_lineage_suffix}.json"
                if ! _write_lineage_artifact "$_ver_lineage_file" jq -nc \
                    --arg ext "$ext" \
                    --arg version "$version" \
                    --arg pg_major "$major_ver" \
                    --arg image "$_ver_image" \
                    --argjson duration "$_ver_duration" \
                    --arg built_at "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
                    '{ext:$ext, version:$version, pg_major:$pg_major, image:$image, duration_seconds:$duration, built_at:$built_at}'; then
                    log_error "$ext $version: extension lineage artifact could not be written"
                    _record_rotation_build_status infra
                    failed+=("$ext@${version}:lineage")
                    continue
                fi
                log_info "Extension lineage: $_ver_lineage_file (${_ver_duration}s)"
            fi
        done < <(echo "$version_set_json" | jq -r '.[]')

        # Artifact write (atomic): for resolver-backed multi-version extensions,
        # _bundle_and_write_artifact computes confirmed_available ONCE (3-state probe
        # + built-this-run union) and writes the versionset artifact from that set.
        # When do_push=true (non-ARCH_SUFFIX path): version_digests is captured and
        # written here so the consumer can emit digest-pinned COPY --from= refs.
        # When ARCH_SUFFIX is set (CI per-arch leg): artifact is deferred to
        # finalize_multiarch_manifests which captures multi-arch index digests.
        #
        # Under DRY_RUN: skip (no mutation).
        # Fatal failure guard (AK-1): if ANY version for this ext failed in this run,
        # skip artifact — ceiling may be absent, confirmed set is incomplete.
        if [[ -n "$_resolver_path" ]] && [[ "$set_size" -gt 1 ]]; then
            [[ "$DRY_RUN" == "true" ]] && continue

            # AK-1: skip if any fatal failure for this extension.
            local _ext_fatal=false
            local _fe
            for _fe in "${failed[@]+"${failed[@]}"}"; do
                if [[ "$_fe" == "${ext}@"* ]]; then
                    _ext_fatal=true
                    break
                fi
            done

            if [[ "$_ext_fatal" == "true" ]]; then
                log_warning "$ext pg${major_ver}: skipping artifact — fatal failure in this run"
                _delete_stale_versionset_artifact "$ext" "$major_ver"
            else
                local _ba_rc=0
                _bundle_and_write_artifact "$ext" "$config_file" "$major_ver" "$version_set_json" "$ceiling" "$do_push" || _ba_rc=$?
                if [[ "$_ba_rc" -ne 0 ]]; then
                    _record_rotation_build_status infra
                    failed+=("$ext@artifact")
                    continue
                fi
            fi
        fi

    done

    echo ""
    if [[ ${#failed[@]} -gt 0 ]]; then
        log_error "Failed extensions: ${failed[*]}"
        # Commit a build-failed verdict only after the complete build loop has
        # ended in its known failure path.  A shell error before this point
        # leaves the trap's default infra in place.
        if [[ "$_ROTATION_BUILD_PENDING" == build-failed ]]; then
            _ROTATION_BUILD_STATUS=build-failed
        fi
        return 1
    else
        if [[ "$do_push" == "true" ]]; then
            log_success "All extensions built and pushed successfully"
        else
            log_success "All extensions built locally"
        fi
    fi
    return 0
}

# File-backed memoisation for resolve_version_set.
#
# For direct execution, validate the status target before allocating either
# directory, then install the EXIT trap immediately before the first allocation.
# We reject the alternative of validating after allocation: an invalid target
# must be refused before the build spends any temporary resources. Sourcing
# keeps the caller's EXIT trap untouched.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    _rotation_status_file_is_valid || exit 1
    # shellcheck disable=SC2064,SC2154
    trap '_rotation_build_exit "$?"' EXIT
fi
_RESOLVER_CACHE_DIR="$(mktemp -d)"
export _RESOLVER_CACHE_DIR

_RESOLVED_VERSION_SET_JSON=""

# Per-run tracking of successfully built+pushed versions to guard against
# GHCR/Docker Hub propagation lag: a version whose push succeeded this run
# is counted available regardless of what the post-push registry probe sees.
# File layout: ${_BUILT_THIS_RUN_DIR}/<ext>-<major>  (one version per line)
# Only versions that completed build + tag + push (do_push=true) or
# build + tag (LOCAL_ONLY=true) without error are recorded.
_BUILT_THIS_RUN_DIR="$(mktemp -d)"
export _BUILT_THIS_RUN_DIR

_resolve_cached() {
    # Resolve a version set for (config identity, extension, major).
    # stdout is unspecified; on success the validated result is available only
    # through _RESOLVED_VERSION_SET_JSON.
    #
    # A successful resolution is memoized for one main() invocation when its
    # local _RESOLVED_VERSION_SETS map is dynamically visible. Failures are not
    # memoized: later stages deliberately retry them as transient-outage recovery.
    # Without that map (for example, a sourced direct caller), this degrades to
    # the file cache rather than failing.
    # The SHA-256 covers the complete config content, so every configuration
    # input that can affect resolve_version_set is part of the identity.
    _RESOLVED_VERSION_SET_JSON=""

    local ext="$1" major="$2" effective_config_file="${3:-${_EXT_CONFIG}}"
    local config_identity cache_key cache_file
    local result cache_hit=false
    local _resolver_path_cached="" _ceiling_cached=""
    local memoization_available=false
    local memoization_declaration=""

    # The map is local to main(). declare -p avoids subscript expansion against
    # an unset array under set -u when this script was sourced from a function.
    if memoization_declaration=$(declare -p _RESOLVED_VERSION_SETS 2> /dev/null) \
        && [[ "$memoization_declaration" == "declare -A "* ]]; then
        memoization_available=true
    fi

    config_identity=$(sha256_file "$effective_config_file") || return 1
    cache_key="${config_identity}:${ext}:${major}"
    cache_file="${_RESOLVER_CACHE_DIR}/${ext}-${major}-${config_identity}.json"

    if [[ "$memoization_available" == "true" ]]; then
        if [[ -n "${_RESOLVED_VERSION_SETS["$cache_key"]+x}" ]]; then
            _RESOLVED_VERSION_SET_JSON="${_RESOLVED_VERSION_SETS["$cache_key"]}"
            return 0
        fi
    fi

    # Resolver-backed extensions require a strict semver/ceiling validation.
    # Read that configuration once so cache and resolver results use the same gate.
    if [[ -n "${effective_config_file:-}" ]]; then
        _resolver_path_cached=$(yq -r ".extensions.${ext}.version_set.resolver // \"\"" "${effective_config_file}" 2>/dev/null || true)
        if [[ -n "$_resolver_path_cached" ]]; then
            _ceiling_cached=$(yq -r ".extensions.${ext}.version" "${effective_config_file}" 2>/dev/null || true)
        fi
    fi

    if [[ -f "$cache_file" ]]; then
        if result=$(cat "$cache_file"); then
            cache_hit=true
        else
            log_warning "resolver cache for $ext (PG $major) at $cache_file: read failed; resolving normally"
            if ! rm -f "$cache_file"; then
                log_warning "resolver cache for $ext (PG $major) at $cache_file: removal after read failure failed"
            fi
        fi
    fi

    # A value, regardless of whether it came from the cache or resolver, leaves
    # this function only after these shared validations pass.
    while true; do
        if [[ "$cache_hit" != "true" ]]; then
            result=$(resolve_version_set "$ext" "$major" "${effective_config_file}") || return 1
        fi

        # Validate: must be a non-empty JSON array where every element is a string.
        if ! echo "$result" | jq -e 'type == "array" and length > 0 and (all(.[]; type == "string"))' > /dev/null 2>&1; then
            if [[ "$cache_hit" == "true" ]]; then
                log_warning "resolver cache for $ext (PG $major) at $cache_file: invalid version-set shape; resolving normally"
                if ! rm -f "$cache_file"; then
                    log_warning "resolver cache for $ext (PG $major) at $cache_file: removal after validation failure failed"
                fi
                cache_hit=false
                continue
            fi
            log_error "resolver for $ext returned invalid version set (not a non-empty string array): $(_sanitize_for_log "$result")"
            return 1
        fi

        # For resolver-backed extensions, reject whole-string semver and ceiling
        # bypasses before either returning or caching the set.
        if [[ -n "$_resolver_path_cached" ]] && ! validate_semver_set_json "$result" "$_ceiling_cached"; then
            if [[ "$cache_hit" == "true" ]]; then
                log_warning "resolver cache for $ext (PG $major) at $cache_file: semver/ceiling validation failed; resolving normally"
                if ! rm -f "$cache_file"; then
                    log_warning "resolver cache for $ext (PG $major) at $cache_file: removal after validation failure failed"
                fi
                cache_hit=false
                continue
            fi
            log_error "resolver for $ext returned set that fails whole-string semver/ceiling validation (injection guard): $(_sanitize_for_log "$result")"
            return 1
        fi

        break
    done

    if [[ "$cache_hit" == "true" ]]; then
        if [[ "$memoization_available" == "true" ]]; then
            _RESOLVED_VERSION_SETS["$cache_key"]="$result"
        fi
        _RESOLVED_VERSION_SET_JSON="$result"
        return 0
    fi

    if [[ "$memoization_available" == "true" ]]; then
        _RESOLVED_VERSION_SETS["$cache_key"]="$result"
    fi
    _RESOLVED_VERSION_SET_JSON="$result"

    # Write atomically so a concurrent subshell never reads a partial file.
    # The validated result remains usable even when cache persistence fails.
    local tmp_file
    if ! tmp_file="$(mktemp "${_RESOLVER_CACHE_DIR}/${ext}-${major}.XXXXXX")"; then
        log_warning "resolver cache for $ext (PG $major) at $cache_file: mktemp failed; using validated result without caching"
    elif ! printf '%s' "$result" > "$tmp_file"; then
        log_warning "resolver cache for $ext (PG $major) at $cache_file: printf failed; using validated result without caching"
        if ! rm -f "$tmp_file"; then
            log_warning "resolver cache for $ext (PG $major) at $cache_file: temporary removal after printf failure failed"
        fi
    elif ! mv -fT "$tmp_file" "$cache_file"; then
        log_warning "resolver cache for $ext (PG $major) at $cache_file: mv failed; using validated result without caching"
        if ! rm -f "$tmp_file"; then
            log_warning "resolver cache for $ext (PG $major) at $cache_file: temporary removal after mv failure failed"
        fi
    fi

    return 0
}

# Whether STALE_EXTENSIONS, a comma-separated list, names an extension: its published
# image was not built from the recipe of this commit, so it is built and merged as with
# --force.
_is_stale() {
    [[ ",${STALE_EXTENSIONS:-}," == *",$1,"* ]]
}

# _image_needs_build <image>
# Returns 0 (build) or 1 (skip) for a single image tag based on LOCAL_ONLY,
# FORCE, docker inspect, and registry presence.
# NOTE: does NOT log the skip reason — callers that need logging do so themselves.
_image_needs_build() {
    local image="$1"

    if [[ "$LOCAL_ONLY" == "true" ]]; then
        if [[ "$FORCE" != "true" ]] && docker image inspect "$image" &>/dev/null; then
            return 1
        fi
        return 0
    fi

    if [[ "$FORCE" == "true" ]]; then
        return 0
    fi

    if image_exists_in_registry "$image" 2>/dev/null; then
        return 1
    fi

    return 0
}

# _image_present <image>
# Pure presence check — answers "does this image exist where the consumer will
# read it", FORCE-INDEPENDENT.
#
# Decision table (checked in order):
#   LOCAL_ONLY=true  OR  PULL_ONLY=true  → docker image inspect  (local store)
#   else (push/CI path)                  → image_exists_in_registry
#
# Used exclusively by _emit_versionset_artifact so that FORCE=true rebuilds and
# pull-only local-build fallbacks are reflected correctly in the artifact's
# available/excluded split.  The build-decision path (_image_needs_build) is
# left unchanged because FORCE must still bypass the skip-existing check there.
_image_present() {
    local image="$1"

    if [[ "$LOCAL_ONLY" == "true" || "$PULL_ONLY" == "true" ]]; then
        docker image inspect "$image" &>/dev/null
        return $?
    fi

    image_exists_in_registry "$image" 2>/dev/null
    return $?
}

# _image_present_3state <image>
# 3-state presence probe for versionset availability computation ONLY.
# Returns:
#   0  PRESENT          — image confirmed in registry / local store
#   1  ABSENT           — definitively absent (explicit not-found signal from registry:
#                         "manifest unknown", "not found", "name unknown", "404", etc.;
#                         or local inspect returned 1 in LOCAL_ONLY/PULL_ONLY mode)
#   2  ERROR            — probe failed ambiguously (toomanyrequests, denied, unauthorized,
#                         no such host, network unreachable, EOF, context deadline, empty
#                         stderr, etc.) — caller must treat as unknown (fail-closed)
#
# Decision table (same routing as _image_present):
#   LOCAL_ONLY=true  OR  PULL_ONLY=true  → docker image inspect  (2-state: 0/1 only)
#   else (push/CI path)                  → image_exists_in_registry fast-path (PRESENT if rc=0),
#                                          then docker manifest inspect with stderr capture:
#                                            explicit not-found signal → ABSENT (rc=1)
#                                            everything else non-zero → ERROR (rc=2, fail-closed)
#
# POLARITY: fail-closed (default ERROR).
# ABSENT requires a POSITIVE explicit not-found signal; everything else → ERROR.
# This prevents transient/ambiguous failures from silently dropping retained versions.
#
# The image_exists_in_registry fast-path is intentional:
#   1. Existing tests mock image_exists_in_registry as the PRESENT oracle; this preserves that contract.
#   2. Happy path (PRESENT) avoids a second probe.
#   3. Only on non-present results does the stderr-capturing probe run to classify the failure.
#
# NOT a replacement for _image_present for any other callers.
# image_exists_in_registry's boolean contract is unchanged.
_image_present_3state() {
    local image="$1"

    # Local-store path: docker image inspect is 2-state (present / not present).
    # A missing local image is always definitive-absent, not an error.
    if [[ "$LOCAL_ONLY" == "true" || "$PULL_ONLY" == "true" ]]; then
        if docker image inspect "$image" &>/dev/null; then
            return 0  # PRESENT
        fi
        return 1      # ABSENT (definitively — local store is authoritative)
    fi

    # Registry fast-path: if image_exists_in_registry confirms present, return PRESENT.
    # This preserves the established mock surface for existing tests (which mock
    # image_exists_in_registry as the presence oracle).
    if image_exists_in_registry "$image" 2>/dev/null; then
        return 0  # PRESENT
    fi

    # image_exists_in_registry returned non-zero (not confirmed present).
    # Run a stderr-capturing probe to distinguish ABSENT from transient ERROR.
    # rc=0 → PRESENT (image_exists_in_registry was a false negative, e.g. auth differences).
    # rc≠0 with an EXPLICIT not-found signal in stderr → ABSENT (rc=1).
    # rc≠0 with NO explicit not-found signal (including empty stderr, 429, denied,
    #   unauthorized, no such host, network errors, EOF, timeout, daemon errors) → ERROR (rc=2).
    #
    # POLARITY: fail-closed (default ERROR).
    # ABSENT requires a POSITIVE not-found signal; everything else is ERROR.
    # This prevents transient/ambiguous failures from silently dropping retained versions.
    local _probe_stderr
    local _probe_rc=0

    _probe_stderr=$(docker manifest inspect "$image" 2>&1 >/dev/null) || _probe_rc=$?
    if [[ "$_probe_rc" -eq 0 ]]; then
        return 0  # PRESENT
    fi

    # Explicit not-found allow-list: only REGISTRY-MANIFEST-SPECIFIC signals confirm
    # definitive absence. These are the exact strings docker/skopeo emit for a
    # genuinely-missing tag as returned by the registry manifest API.
    # Bare "not found", "no such image" (Docker local-store), and bare "404" are
    # intentionally excluded: they also appear in infra errors like
    # "docker: command not found" or "docker-credential-desktop: executable file
    # not found in PATH", which would mis-classify an infra failure as ABSENT and
    # silently drop retained versions from the artifact.
    if grep -qiE \
        'manifest unknown|name unknown|repository name not known|no such manifest' <<< "$_probe_stderr"; then
        # docker returned a definitive not-found — check skopeo for a second opinion
        # only when available, to confirm and not flip to ERROR on a skopeo transient.
        if command -v skopeo &>/dev/null; then
            local _skopeo_stderr
            local _skopeo_rc=0
            _skopeo_stderr=$(skopeo inspect "docker://${image}" 2>&1 >/dev/null) || _skopeo_rc=$?
            if [[ "$_skopeo_rc" -eq 0 ]]; then
                return 0  # PRESENT (skopeo confirms presence despite docker not-found)
            fi
            # skopeo also returned non-zero; if skopeo's error is transient (not a
            # definitive not-found), escalate to ERROR to avoid discarding the version.
            if ! grep -qiE \
                'manifest unknown|name unknown|repository name not known|no such manifest|MANIFEST_UNKNOWN' <<< "$_skopeo_stderr"; then
                return 2  # ERROR (docker said not-found but skopeo is ambiguous)
            fi
        fi
        return 1  # ABSENT (definitive not-found confirmed)
    fi

    # No explicit not-found signal → ambiguous/transient error (fail-closed).
    # Covers: toomanyrequests, denied, unauthorized, no such host, network unreachable,
    # EOF, context deadline exceeded, empty stderr, daemon errors, command not found,
    # missing cred helpers, and anything else non-specific to the registry manifest API.
    return 2  # ERROR
}

# Decide whether a given extension needs (re)building.
# Honors LOCAL_ONLY (image inspect), FORCE, and registry presence.
# Logs the skip reason itself so callers can stay terse.
# Returns 0 to build, 1 to skip.
# For extensions with a multi-version set, returns 0 if ANY version needs build.
#
# Prefilter key: version + scope (PR suffix or empty for push/dispatch), NOT
# build-input content.  An image built from another Dockerfile, source repository or
# toolchain is reused, unless FORCE=true or STALE_EXTENSIONS names the extension: both
# build its whole retained version window.  On master, scripts/extension-recipes.sh
# gives STALE_EXTENSIONS, from the Dockerfile and the repository only, and from the image
# of the configured version only.
_should_build_extension() {
    local ext="$1" config_file="$2" major_ver="$3" container_dir="$4"
    local FORCE="$FORCE"
    ! _is_stale "$ext" || FORCE=true
    local dockerfile="$container_dir/extensions/build/${ext}.Dockerfile"

    if [[ ! -f "$dockerfile" ]]; then
        log_warning "$ext: no Dockerfile (skipped)"
        return 1
    fi

    local version image
    version=$(ext_config "$ext" "version" "$config_file")
    image=$(ext_image_name "$ext" "$version" "$major_ver") || return 2

    # Resolve the full version set (cached). A non-zero return from _resolve_cached
    # means the resolver script failed — NOT a no-resolver extension (which returns
    # exit 0). On the publish/CI path, propagate as a hard error (rc=2). On the
    # local recovery path (LOCAL_ONLY=true), degrade to the single ceiling version
    # so a transient upstream outage never blocks a manual rebuild.
    local version_set_json
    if ! _resolve_cached "$ext" "$major_ver" "$config_file"; then
        if [[ "$LOCAL_ONLY" == "true" ]]; then
            log_warning "$ext: version-set resolver failed — degrading to ceiling $version (LOCAL_ONLY)"
            version_set_json="[\"$version\"]"
        else
            log_error "$ext: version-set resolver failed in pre-filter check"
            return 2
        fi
    else
        version_set_json="$_RESOLVED_VERSION_SET_JSON"
    fi

    # Single-version path: preserve exact existing log strings for the 8-case tests.
    local set_size
    set_size=$(echo "$version_set_json" | jq 'length')

    if [[ "$set_size" -eq 1 ]]; then
        # When ARCH_SUFFIX is set (CI per-arch leg), probe the arch-suffixed ref.
        local _check_image_single
        _check_image_single=$(_scoped_tag "$(_arch_suffix_tag "$image" "${ARCH_SUFFIX:-}")")

        if [[ "$LOCAL_ONLY" == "true" ]]; then
            if [[ "$FORCE" != "true" ]] && docker image inspect "$_check_image_single" &>/dev/null; then
                log_success "$ext $version already exists locally"
                return 1
            fi
            return 0
        fi

        if [[ "$FORCE" == "true" ]]; then
            return 0
        fi

        if [[ -n "${PR_TAG_SUFFIX:-}" ]]; then
            # BF fix: PR context — check canonical arch tag first (unchanged version reuse).
            local _canonical_single
            _canonical_single=$(_arch_suffix_tag "$image" "${ARCH_SUFFIX:-}")
            if image_exists_in_registry "$_canonical_single" 2>/dev/null; then
                log_success "$ext $version already exists in registry"
                return 1
            fi
            # Canonical absent: check PR-scoped.
            if image_exists_in_registry "$_check_image_single" 2>/dev/null; then
                log_success "$ext $version already exists in registry"
                return 1
            fi
            return 0
        fi

        # Push/dispatch (PR_TAG_SUFFIX empty): canonical probe only.
        if image_exists_in_registry "$_check_image_single" 2>/dev/null; then
            log_success "$ext $version already exists in registry"
            return 1
        fi

        return 0
    fi

    # Multi-version path: return 0 if any version in the set needs building.
    # fix: FORCE=true means every resolved version needs (re)build, same as
    # the single-version branch above. Skip the per-version presence checks entirely.
    if [[ "$FORCE" == "true" ]]; then
        return 0
    fi

    # BF fix: on a PR (PR_TAG_SUFFIX non-empty), a version is "needs build" only when
    # NEITHER its canonical arch tag (unchanged, read-only) NOR its PR-scoped arch tag
    # (built this PR) exists in the registry. This prevents rebuilding all retained
    # versions on a fresh PR where only the new/changed version is missing.
    # On push (PR_TAG_SUFFIX empty): canonical probe only (unchanged behavior).
    local ver
    while IFS= read -r ver; do
        local ver_image_mv
        ver_image_mv=$(ext_image_name "$ext" "$ver" "$major_ver") || return 2
        local _check_ver_image_mv
        _check_ver_image_mv=$(_scoped_tag "$(_arch_suffix_tag "$ver_image_mv" "${ARCH_SUFFIX:-}")")

        if [[ -n "${PR_TAG_SUFFIX:-}" ]]; then
            # PR context: canonical-first check.
            local _canonical_mv
            _canonical_mv=$(_arch_suffix_tag "$ver_image_mv" "${ARCH_SUFFIX:-}")
            if ! image_exists_in_registry "$_canonical_mv" 2>/dev/null && \
               ! image_exists_in_registry "$_check_ver_image_mv" 2>/dev/null; then
                # Neither canonical nor PR-scoped present → needs build.
                return 0
            fi
        else
            # Push/dispatch: canonical probe only.
            if _image_needs_build "$_check_ver_image_mv"; then
                return 0
            fi
        fi
    done < <(echo "$version_set_json" | jq -r '.[]')

    log_success "$ext all versions already available (skipping)"
    return 1
}


# Remove stale per-version DURATION lineage files for a given (ext, pg_major).
# Must be called BEFORE build_tag_push_extensions writes new duration files so
# that only files from the current run survive.
#
# Scoped to ext-<ext>-pg<major>-<X.Y.Z>.json (semver-named per-version files).
# The versionset artifact (ext-<ext>-pg<major>-versionset.json) is NEVER deleted.
# Under DRY_RUN=true this function is a no-op.
#
# Args: ext major_ver
_cleanup_stale_duration_files() {
    local ext="$1" major_ver="$2"

    [[ "$DRY_RUN" == "true" ]] && return 0

    local _fp_lineage_dir="${ROOT_DIR}/.build-lineage"
    [[ -d "$_fp_lineage_dir" ]] || return 0

    local _fp_f
    for _fp_f in "${_fp_lineage_dir}/ext-${ext}-pg${major_ver}-"*.json; do
        [[ -f "$_fp_f" ]] || continue
        [[ "$_fp_f" == *"-versionset.json" ]] && continue
        rm -f "$_fp_f"
    done
}

# Emit (or refresh) versionset artifacts for resolver-backed extensions.
# This is the single source of truth for versionset artifacts — it runs before
# EVERY success exit in main() covering the all-up-to-date path, the normal
# build path, and the pull-only path.
#
# Scoping rule (DEFECT MM fix):
# - When $EXTENSION is set (scoped run) → emit ONLY for that extension (if it is
#   resolver-backed).  Do NOT resolve or touch any other extension.  A resolver
#   failure for the scoped extension stays fail-closed (you are building it);
#   an UNTARGETED extension is never resolved, so it cannot abort the run.
#   The consumer (generate_dockerfile) self-heals absent artifacts for untargeted
#   extensions by resolving + probing on demand.
# - When $EXTENSION is unset (full run) → iterate all resolver-backed extensions
#   from config (previous behavior).
#
# Only extensions with a resolver-backed multi-version set (set_size > 1) and an
# existing Dockerfile are emitted.
#
# Always (re)writes the artifact using a pure presence-based check (_image_present)
# so that FORCE=true rebuilds and pull-only local-build fallbacks are reflected
# correctly.  The file-existence guard is intentionally absent.
#
# Args: config_file major_ver container_dir [_ignored_single_ext] [do_push]
#   Arg 4 (_ignored_single_ext): accepted for backward compatibility but unused —
#     scoping is driven exclusively by the global $EXTENSION variable.
#   Arg 5 (do_push): "true" = write artifact; "false" + not LOCAL_ONLY/PULL_ONLY →
#     CI PR smoke: skip artifact entirely (registry read-only, no artifact write).
#     do_push="false" + LOCAL_ONLY or PULL_ONLY → write artifact (local recovery).
#     Defaults to re-deriving from LOCAL_ONLY/PULL_ONLY when arg 5 is absent
#     (backward compatibility with callers that do not pass do_push).
# Does nothing under DRY_RUN.
_emit_final_versionset_pass() {
    local config_file="$1" major_ver="$2" container_dir="$3"
    # $4 accepted for backward compatibility but unused.

    [[ "$DRY_RUN" == "true" ]] && return 0

    # Determine the extension list to iterate.
    # Scoped run: only the targeted extension; full run: all extensions from config.
    local ext_list
    if [[ -n "${EXTENSION:-}" ]]; then
        ext_list="$EXTENSION"
    else
        if ! ext_list=$(list_extensions_by_priority "$config_file" "$major_ver"); then
            log_error "extension enumeration for final versionset pass failed — aborting (fail-closed)"
            return 1
        fi
    fi

    local ext
    local _final_pass_failed=false
    while IFS= read -r ext; do
        [[ -z "$ext" ]] && continue
        # Skip extensions with no Dockerfile (already skipped by build logic)
        local dockerfile="$container_dir/extensions/build/${ext}.Dockerfile"
        [[ ! -f "$dockerfile" ]] && continue

        local ceiling version_set_json
        ceiling=$(ext_config "$ext" "version" "$config_file")

        # Use the cache — resolver was already called during the build/filter phase.
        # If not in cache yet (e.g. pull-only path or scoped run), resolve now.
        if ! _resolve_cached "$ext" "$major_ver" "$config_file"; then
            # Resolver failure in the final pass: distinguish publish vs recovery.
            # - Publish path (NOT LOCAL_ONLY and NOT PULL_ONLY): fail-closed —
            #   a required retention artifact cannot be produced; the run must
            #   exit non-zero so CI does not report success with a missing artifact.
            # - Recovery paths (LOCAL_ONLY=true or PULL_ONLY=true): degrade —
            #   a transient resolver outage must not block the ceiling build, but
            #   NO version-set artifact is emitted. The downstream timeseries/full
            #   postgres build requires skopeo or a CI-produced artifact (documented
            #   in postgres/README.md). Any stale artifact is deleted so it cannot
            #   be silently consumed with out-of-date retention data.
            if [[ "${LOCAL_ONLY:-false}" == "true" || "${PULL_ONLY:-false}" == "true" ]]; then
                log_warning "$ext: resolver unavailable in final pass (recovery path) — no version-set artifact produced"
                log_warning "$ext: a local timeseries/full postgres build requires skopeo or a CI-produced version-set artifact"
                if [[ "$DRY_RUN" != "true" ]]; then
                    _delete_stale_versionset_artifact "$ext" "$major_ver"
                fi
            else
                log_error "$ext: resolver failed in final pass (publish path) — versionset artifact cannot be produced"
                _final_pass_failed=true
            fi
            continue
        fi
        version_set_json="$_RESOLVED_VERSION_SET_JSON"

        local set_size
        set_size=$(echo "$version_set_json" | jq 'length')
        if [[ "$set_size" -le 1 ]]; then
            _delete_stale_versionset_artifact "$ext" "$major_ver"
            continue
        fi

        # Determine the effective do_push for this final pass.
        # Use arg 5 when provided (threaded from main()); otherwise re-derive from
        # LOCAL_ONLY/PULL_ONLY for backward compatibility with direct callers.
        local _do_push_fp
        if [[ -n "${5:-}" ]]; then
            _do_push_fp="$5"
        else
            _do_push_fp="true"
            [[ "${LOCAL_ONLY:-false}" == "true" || "${PULL_ONLY:-false}" == "true" ]] && _do_push_fp="false"
        fi

        # AV-2 single-write guard: if _bundle_and_write_artifact was already called for
        # this (ext, major_ver) on the BUILD PATH (in build_tag_push_extensions), a
        # sentinel file was written to ${_BUILT_THIS_RUN_DIR}/bundle-<ext>-<major_ver>.
        # Skip the final pass for this (ext, major_ver) to prevent a second write
        # in the same run.  The all-cached path (no build) writes no sentinel, so
        # those always go through the final pass as before.
        local _bundle_sentinel_fp="${_BUILT_THIS_RUN_DIR}/bundle-${ext}-${major_ver}"
        if [[ -f "$_bundle_sentinel_fp" ]]; then
            log_info "$ext pg${major_ver}: artifact already written on build path — skipping final pass for this extension (AV-2 guard)"
            continue
        fi

        # Write the versionset artifact. _bundle_and_write_artifact handles the
        # 3-state probe, fail-closed gates, stale artifact deletion, and the
        # CI no-push guard.
        local _bwa_rc=0
        _bundle_and_write_artifact "$ext" "$config_file" "$major_ver" "$version_set_json" "$ceiling" "$_do_push_fp" || _bwa_rc=$?
        if [[ "$_bwa_rc" -ne 0 ]]; then
            _final_pass_failed=true
        fi
    done <<< "$ext_list"

    if [[ "$_final_pass_failed" == "true" ]]; then
        return 1
    fi
}

# Remove the versionset artifact for a specific (ext, major_ver) when a
# skip-without-write path is taken, so any pre-existing stale artifact does not
# mislead the consumer into using an out-of-date available[].
# Only removes ext-<ext>-pg<major>-versionset.json — never touches per-version
# duration lineage files or any other extension's artifacts.
# Must only be called from non-DRY_RUN paths (callers check DRY_RUN before use).
# Args: ext major_ver
_delete_stale_versionset_artifact() {
    local ext="$1" major_ver="$2"
    local _vs_file="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-versionset.json"
    rm -f "$_vs_file"
}

# Write (or refresh) the versionset artifact for a resolver-backed extension
# using a pure presence-based pass — no build occurs.
# Args: ext config_file major_ver version_set_json ceiling
# Does nothing under DRY_RUN.
# When set_size <= 1: deletes any stale versionset artifact and returns 0
#   (single-version extensions produce no artifact; consumer uses single-version path).
_emit_versionset_artifact() {
    local ext="$1" config_file="$2" major_ver="$3" version_set_json="$4" ceiling="$5"

    [[ "$DRY_RUN" == "true" ]] && return 0

    local set_size
    set_size=$(echo "$version_set_json" | jq 'length')
    if [[ "$set_size" -le 1 ]]; then
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    local available_versions=()
    local excluded_entries=()
    local ver

    # Load built-this-run set for this (ext, major_ver) to union with the probe.
    # Guards against GHCR/Docker Hub propagation lag: a version whose push succeeded
    # this run is counted available even if the registry probe returns absent.
    # Musl-failed versions are never recorded here (they never reach the
    # built-this-run write in build_tag_push_extensions).
    local _built_this_run_file="${_BUILT_THIS_RUN_DIR:-/dev/null}/${ext}-${major_ver}"
    local -A _built_this_run_set=()
    if [[ -f "$_built_this_run_file" ]]; then
        while IFS= read -r _btr_ver; do
            [[ -n "$_btr_ver" ]] && _built_this_run_set["$_btr_ver"]=1
        done < "$_built_this_run_file"
    fi

    local _probe_error=false
    while IFS= read -r ver; do
        local ver_image
        ver_image=$(ext_image_name "$ext" "$ver" "$major_ver") || return 1

        # Use 3-state probe to distinguish PRESENT / ABSENT / ERROR.
        # Versions in the built-this-run set are always PRESENT (propagation-lag guard).
        if [[ -n "${_built_this_run_set[$ver]:-}" ]]; then
            available_versions+=("$ver")
        else
            local _probe_rc=0
            _image_present_3state "$ver_image" || _probe_rc=$?
            case "$_probe_rc" in
                0)  # PRESENT
                    available_versions+=("$ver")
                    ;;
                1)  # ABSENT (definitive) — legitimate musl-failed / never-built
                    excluded_entries+=("{\"version\":\"${ver}\",\"reason\":\"not available\"}")
                    ;;
                *)  # ERROR (transient probe failure) — fail closed
                    log_error "$ext: registry probe for $ver (pg${major_ver}) returned an ambiguous error — cannot determine availability; versionset artifact suppressed (fail-closed)"
                    _probe_error=true
                    ;;
            esac
        fi
    done < <(echo "$version_set_json" | jq -r '.[]')

    # Fail closed: if any probe returned ERROR, do not write a potentially-incomplete artifact.
    # A transient network blip must never silently drop a previously-published retained version.
    # Remove any stale artifact so the consumer's self-heal triggers instead of reading old data.
    if [[ "$_probe_error" == "true" ]]; then
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 1
    fi

    # Gate: only write the artifact when it is USEFUL.
    # An artifact is useful iff available is non-empty AND contains the ceiling.
    # An empty available[] or a ceiling-absent artifact misleads the consumer:
    # it may reference ext-<ext>:pg<major>-<ceiling> which doesn't exist, causing
    # the downstream postgres build to fail. With no artifact, the consumer's
    # self-heal path runs (resolve + probe) and correctly fails closed.
    local _ceiling_in_available=false
    local _av
    for _av in "${available_versions[@]+"${available_versions[@]}"}"; do
        if [[ "$_av" == "$ceiling" ]]; then
            _ceiling_in_available=true
            break
        fi
    done

    if [[ ${#available_versions[@]} -eq 0 ]] || [[ "$_ceiling_in_available" == "false" ]]; then
        log_info "$ext: skipping versionset artifact — available is empty or ceiling ($ceiling) not present"
        # Remove any stale artifact from a prior run so the consumer's self-heal triggers
        # instead of reading an out-of-date available[].
        _delete_stale_versionset_artifact "$ext" "$major_ver"
        return 0
    fi

    local _vs_lineage_file="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-versionset.json"

    local available_json excluded_json resolved_json
    available_json=$(printf '%s\n' "${available_versions[@]+"${available_versions[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')
    excluded_json="[$(IFS=,; echo "${excluded_entries[*]+"${excluded_entries[*]}"}")]"
    resolved_json=$(echo "$version_set_json" | jq '.')

    if ! _write_lineage_artifact "$_vs_lineage_file" jq -nc \
        --arg ext "$ext" \
        --arg pg_major "$major_ver" \
        --arg ceiling "$ceiling" \
        --argjson resolved "$resolved_json" \
        --argjson available "$available_json" \
        --argjson excluded "$excluded_json" \
        '{ext:$ext, pg_major:$pg_major, ceiling:$ceiling, resolved:$resolved, available:$available, excluded:$excluded}'; then
        return 1
    fi
    log_info "Version-set lineage (presence-based): $_vs_lineage_file"
}

# _consolidate_version_duration_file <ext> <major_ver> <version>
#
# MAX-of-arch duration consolidation (AX-3 per-version unit).
# Merges ext-<ext>-pg<major>-<ver>-amd64.json + -arm64.json into a single
# canonical ext-<ext>-pg<major>-<ver>.json using the MAX duration, then deletes
# the arch-suffixed originals.  Idempotent: when neither arch file exists the
# canonical file is untouched and no error is raised.
#
# Called for EVERY extension path in finalize_multiarch_manifests (resolver and
# non-resolver) so the duration summer in extension-duration-utils.sh never sees
# double arch-suffixed files.
_consolidate_version_duration_file() {
    local ext="$1" major_ver="$2" version="$3"
    local ver_safe="${version//[^a-zA-Z0-9.-]/_}"
    local dur_amd64="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-${ver_safe}-amd64.json"
    local dur_arm64="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-${ver_safe}-arm64.json"
    local dur_canonical="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-${ver_safe}.json"

    local dp_amd64=0 dp_arm64=0 have_dur=false dur_source=""
    if [[ -f "$dur_amd64" ]]; then
        local _dp; _dp=$(jq -r '.duration_seconds // 0' "$dur_amd64" 2>/dev/null || echo 0)
        [[ "$_dp" =~ ^[0-9]+$ ]] && dp_amd64="$_dp"
        have_dur=true
        dur_source="$dur_amd64"
    fi
    if [[ -f "$dur_arm64" ]]; then
        local _dp; _dp=$(jq -r '.duration_seconds // 0' "$dur_arm64" 2>/dev/null || echo 0)
        [[ "$_dp" =~ ^[0-9]+$ ]] && dp_arm64="$_dp"
        have_dur=true
        [[ -z "$dur_source" ]] && dur_source="$dur_arm64"
    fi

    if [[ "$have_dur" == "true" ]] && [[ -n "$dur_source" ]]; then
        local max_dur
        max_dur=$(( dp_amd64 > dp_arm64 ? dp_amd64 : dp_arm64 ))
        local tmp_dur consolidation_status cleanup_status
        # GNU mv -T prevents an existing directory from being treated as a
        # destination directory.  A symlink to a directory needs an explicit
        # refusal because -T would replace the symlink itself.
        if [[ -L "$dur_canonical" && -d "$dur_canonical" ]]; then
            log_error "Duration consolidation failed: canonical destination is a symlink to a directory: $dur_canonical"
            return 1
        fi

        if ! tmp_dur=$(mktemp "${dur_canonical}.tmp.XXXXXX"); then
            log_error "Duration consolidation failed: temporary file creation failed for $dur_canonical"
            return 1
        fi

        if jq --argjson dur "$max_dur" '. + {duration_seconds: $dur}' "$dur_source" \
            > "$tmp_dur"; then
            :
        else
            consolidation_status=$?
            if rm -f "$tmp_dur"; then
                log_error "Duration consolidation failed: jq transformation failed for $dur_canonical (rc=$consolidation_status)"
            else
                cleanup_status=$?
                log_error "Duration consolidation failed: jq transformation failed for $dur_canonical (rc=$consolidation_status); temporary file retained: $tmp_dur (cleanup rc=$cleanup_status)"
            fi
            return "$consolidation_status"
        fi

        if mv -fT "$tmp_dur" "$dur_canonical"; then
            :
        else
            consolidation_status=$?
            if rm -f "$tmp_dur"; then
                log_error "Duration consolidation failed: canonical rename failed for $dur_canonical (rc=$consolidation_status)"
            else
                cleanup_status=$?
                log_error "Duration consolidation failed: canonical rename failed for $dur_canonical (rc=$consolidation_status); temporary file retained: $tmp_dur (cleanup rc=$cleanup_status)"
            fi
            return "$consolidation_status"
        fi

        if rm -f "$dur_amd64" "$dur_arm64"; then
            log_info "Duration consolidated (AX-3): $dur_canonical (amd64=${dp_amd64}s arm64=${dp_arm64}s max=${max_dur}s)"
        else
            cleanup_status=$?
            log_error "Duration consolidation failed: source measurement cleanup did not complete for $dur_canonical (rc=$cleanup_status; source state may be partial)"
            return "$cleanup_status"
        fi
    fi
}

# _write_nonresolver_versionset <ext> <pg_major> <ceiling> <ref>
#
# Record the verified multi-arch index digest of <ref> in the versionset schema
# for a non-resolver (single configured version) extension, so a downstream
# consumer can use the immutable source instead of re-resolving a mutable tag.
# Used both after creating the manifest and when an already-published manifest
# is reused: without it a reused manifest leaves no versionset for this major,
# and the final-image generator fails closed once another major of the same
# extension did write one (PUBLISHED_EXTENSION_DIGESTS declares the extension).
# Returns non-zero (fail-closed) on digest capture or write failure.
_write_nonresolver_versionset() {
    local ext="$1" major_ver="$2" ceiling="$3" ref="$4"
    local digest digest_rc=0 repository lineage_file

    digest=$(_capture_index_digest "$ref") || digest_rc=$?
    if [[ "$digest_rc" -ne 0 ]] || ! is_valid_oci_digest "$digest"; then
        log_error "$ext $ceiling pg${major_ver}: index digest capture failed for non-resolver manifest (got: '$(_sanitize_for_log "${digest:-<empty>}")') — fail closed"
        return 1
    fi
    repository=$(ext_image_repository "$ext") || return 1
    lineage_file="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-versionset.json"
    # shellcheck disable=SC2016 # jq program is intentionally single-quoted.
    _write_lineage_artifact "$lineage_file" jq -nc \
        --arg ext "$ext" \
        --arg pg_major "$major_ver" \
        --arg ceiling "$ceiling" \
        --arg digest "$digest" \
        --arg repository "$repository" \
        '{ext:$ext, pg_major:$pg_major, ceiling:$ceiling, resolved:[$ceiling], available:[$ceiling], excluded:[], version_digests:{($ceiling):$digest}, version_digests_repository:$repository}' \
        || return 1
    log_success "Versionset artifact written: $lineage_file"
}

# finalize_multiarch_manifests <config_file> <major_ver> <container_dir>
#
# Stage B (multi-arch): invoked after BOTH arch build legs finish.
# For each extension in scope:
#
#   Non-resolver extensions (single configured version):
#     Creates the un-suffixed multi-arch manifest from stable suffixed tags
#     (-amd64 / -arm64). No collector stage, no versionset artifact.
#
#   Resolver-backed extensions:
#     1. Re-resolves the version set (deterministic via resolver + retain_count).
#     2. AVAILABILITY = INTERSECTION: for each version, probe both
#        ext-<ext>:pg<major>-<ver>-amd64 AND ext-<ext>:pg<major>-<ver>-arm64.
#        A version present on BOTH arches → available; missing on either arch →
#        excluded (tolerated for non-ceiling) or FATAL (ceiling).
#     3. Creates per-version multi-arch manifests from the stable suffixed tags
#        for all AVAILABLE versions (including cached versions not rebuilt this
#        run — their suffixed tags persist in the registry from prior runs).
#     4. Immediately after each per-version manifest creation: captures the
#        index digest via _capture_index_digest and verifies both linux/amd64 and
#        linux/arm64 are covered; fail-closed on capture/validation/platform miss.
#     5. For set_size == 1 (single-version resolver result): still creates the
#        un-suffixed per-version manifest so the consumer's single-version path
#        finds it. No collector needed.
#     6. For available count >= 2: writes the versionset artifact with a
#        version_digests map {"<ver>":"sha256:..."} covering all available versions.
#        The consumer (generate_dockerfile) uses these digests to emit a collector
#        stage (FROM scratch AS ext_collect_<ext>) with one digest-pinned COPY per
#        version, and exactly ONE COPY --from=ext_collect_<ext> in the final stage.
#
# Stable-tag merge rationale: digest-pinned merge (reverted AX-1/AY-1 approach)
# was dropped because it excluded cached versions (not rebuilt this run, so no
# digest map entry) from the merge, silently dropping retention. Stable suffixed
# tags (-amd64/-arm64) persist in the registry across runs and are always present
# for any version that was ever successfully pushed. A cross-run tag race (a
# concurrent run overwriting the same suffixed tag between push and merge) is an
# accepted low-probability risk for this single-maintainer repo: auto-update PRs
# are serialized by the concurrency group, so same-ref concurrent pushes do not
# occur in practice.
#
# BH-1 accepted trade-off: the per-arch stable tags (-amd64/-arm64) are mutable.
# A concurrent same-ref run could push a new -amd64 while this job reads -arm64,
# resulting in a manifest mixing arches from different runs. The two robust fixes
# are: (a) run/SHA-scoped digest passing per arch leg — reverted because it
# silently dropped cached versions not rebuilt in that run; (b) serialize arch
# legs A+B into a single job — would ~double wall-clock (no parallel arch compile)
# against the speed goal. For this single-maintainer repo with serialized
# auto-update PRs, same-ref concurrent pushes do not occur in practice, so the
# race probability is near zero. This trade-off is explicit and documented here.
#
# Fail-closed: ceiling missing on either arch, imagetools create failure for
# ceiling, index digest capture/platform-check failure → fatal.
# Non-ceiling failures are tolerated (musl-compat contract from stage A).
#
# Called from main() when FINALIZE_MULTIARCH=true.
# Does nothing under DRY_RUN.
finalize_multiarch_manifests() {
    local config_file="$1" major_ver="$2" container_dir="$3"

    log_info "Stage B: merging per-arch manifests into multi-arch manifests (pg${major_ver})"

    local ext_list
    if [[ -n "${EXTENSION:-}" ]]; then
        ext_list="$EXTENSION"
    else
        if ! ext_list=$(list_extensions_by_priority "$config_file" "$major_ver"); then
            log_error "extension enumeration for multi-arch manifest finalization failed — aborting (fail-closed)"
            return 1
        fi
    fi

    local _failed=false run_force="${FORCE:-false}" FORCE
    local ext
    while IFS= read -r ext; do
        [[ -z "$ext" ]] && continue
        FORCE="$run_force"
        ! _is_stale "$ext" || FORCE=true

        local dockerfile="$container_dir/extensions/build/${ext}.Dockerfile"
        [[ ! -f "$dockerfile" ]] && continue

        local ceiling
        ceiling=$(ext_config "$ext" "version" "$config_file")

        # Determine whether this extension has a resolver-backed multi-version set.
        local _resolver_path
        _resolver_path=$(yq -r ".extensions.${ext}.version_set.resolver // \"\"" "$config_file" 2>/dev/null || true)

        if [[ -z "$_resolver_path" ]]; then
            # BG-1: Non-resolver extension (single configured version).
            # When FORCE=true: always create fresh manifest (skip reuse check).
            # Otherwise: use ext_ref_resolve to probe for existing manifest (canonical-first, PR-scoped fallback).
            local _nr_target=""
            if [[ "${FORCE:-false}" != "true" ]]; then
                local _nr_multiarch_rc=0 _nr_resolved_ref
                _nr_resolved_ref=$(ext_ref_resolve "$ext" "$ceiling" "$major_ver" "") || _nr_multiarch_rc=$?

                case "$_nr_multiarch_rc" in
                    0)
                        # Manifest present — verify it covers both target platforms before reusing.
                        local _nr_ma_rc=0
                        _reuse_ref_is_multiarch "$_nr_resolved_ref" || _nr_ma_rc=$?
                        case "$_nr_ma_rc" in
                            0)
                                log_info "$ext $ceiling pg${major_ver}: manifest present — reused (unchanged, non-resolver)"
                                # A reused manifest still needs its versionset: another major of
                                # this extension may have written one in this run.
                                _write_nonresolver_versionset "$ext" "$major_ver" "$ceiling" "$_nr_resolved_ref" || _failed=true
                                continue
                                ;;
                            1)
                                log_warning "$ext $ceiling pg${major_ver}: reused manifest is not multi-arch — re-creating from per-arch legs"
                                # Push/dispatch repairs the canonical ref selected by the resolver.
                                # A PR must never turn an incomplete canonical ref into a
                                # branch-controlled canonical write: derive its target through
                                # the shared scoped-tag helper below instead.
                                if [[ -z "${PR_TAG_SUFFIX:-}" ]]; then
                                    _nr_target="$_nr_resolved_ref"
                                fi
                                # Fall through to the CREATE path below.
                                ;;
                            *)
                                log_error "$ext $ceiling pg${major_ver}: imagetools inspect failed on reused non-resolver manifest — fail closed"
                                _failed=true
                                continue
                                ;;
                        esac
                        ;;
                    2)
                        log_error "$ext $ceiling pg${major_ver}: source reference resolution failed on non-resolver ref — fail closed"
                        _failed=true
                        continue
                        ;;
                esac
            fi
            # rc 1 → absent, or FORCE=true, or single-arch reuse → fall through to create.

            # Resolve per-arch source refs via ext_ref_resolve.
            local _nr_src_amd64 _nr_src_arm64 _nr_amd64_rc=0 _nr_arm64_rc=0
            _nr_src_amd64=$(ext_ref_resolve "$ext" "$ceiling" "$major_ver" "amd64") || _nr_amd64_rc=$?
            case "$_nr_amd64_rc" in
                1)
                    log_error "$ext $ceiling pg${major_ver}: amd64 per-arch source ref absent — fail closed"
                    _failed=true
                    continue
                    ;;
                2)
                    log_error "$ext $ceiling pg${major_ver}: source reference resolution failed on amd64 per-arch source ref — fail closed"
                    _failed=true
                    continue
                    ;;
            esac
            _nr_src_arm64=$(ext_ref_resolve "$ext" "$ceiling" "$major_ver" "arm64") || _nr_arm64_rc=$?
            case "$_nr_arm64_rc" in
                1)
                    log_error "$ext $ceiling pg${major_ver}: arm64 per-arch source ref absent — fail closed"
                    _failed=true
                    continue
                    ;;
                2)
                    log_error "$ext $ceiling pg${major_ver}: source reference resolution failed on arm64 per-arch source ref — fail closed"
                    _failed=true
                    continue
                    ;;
            esac

            # An absent probe or FORCE selects the configured scoped target;
            # a target resolved above remains selected for repair.
            if [[ -z "$_nr_target" ]]; then
                local _nr_image
                _nr_image=$(ext_image_name "$ext" "$ceiling" "$major_ver") || { _failed=true; continue; }
                _nr_target=$(_scoped_tag "$_nr_image")
            fi

            log_info "$ext $ceiling pg${major_ver}: imagetools create $_nr_target from $_nr_src_amd64 + $_nr_src_arm64 (non-resolver, stable suffixed tags)"
            local _nr_dry_run_out _nr_dry_run_rc=0
            _nr_dry_run_out=$(retry_with_backoff 3 5 $DOCKER buildx imagetools create \
                --dry-run \
                -t "$_nr_target" \
                "$_nr_src_amd64" "$_nr_src_arm64") || _nr_dry_run_rc=$?
            if [[ "$_nr_dry_run_rc" -ne 0 ]]; then
                log_error "$ext $ceiling pg${major_ver}: non-resolver imagetools dry-run failed (rc=$_nr_dry_run_rc) — final tag not written"
                _failed=true
                continue
            fi
            if ! _dry_run_output_is_single_json_index "$_nr_dry_run_out"; then
                log_error "$ext $ceiling pg${major_ver}: non-resolver imagetools dry-run did not produce a single JSON index — final tag not written"
                _failed=true
                continue
            fi
            if ! _multiarch_index_json_has_required_platforms "$_nr_dry_run_out"; then
                log_error "$ext $ceiling pg${major_ver}: non-resolver imagetools dry-run index does not cover both linux/amd64 and linux/arm64 — final tag not written"
                _failed=true
                continue
            fi
            local _nr_create_rc=0
            # retry_with_backoff 3 5: imagetools create is idempotent (same manifest list on retry).
            retry_with_backoff 3 5 $DOCKER buildx imagetools create \
                -t "$_nr_target" \
                "$_nr_src_amd64" "$_nr_src_arm64" 2>&1 \
                || _nr_create_rc=$?
            if [[ "$_nr_create_rc" -ne 0 ]]; then
                log_error "$ext $ceiling pg${major_ver}: non-resolver imagetools create failed (rc=$_nr_create_rc) — fail-closed"
                _failed=true
            else
                local _nr_created_ma_rc=0
                _reuse_ref_is_multiarch "$_nr_target" || _nr_created_ma_rc=$?
                if [[ "$_nr_created_ma_rc" -eq 2 ]]; then
                    log_error "$ext $ceiling pg${major_ver}: imagetools inspect failed after non-resolver manifest create — fail closed"
                    _failed=true
                elif [[ "$_nr_created_ma_rc" -ne 0 ]]; then
                    log_error "$ext $ceiling pg${major_ver}: created non-resolver manifest does not cover both linux/amd64 and linux/arm64 — fail closed"
                    _failed=true
                else
                    log_success "Multi-arch manifest created: $_nr_target (non-resolver)"

                    # Stage B published this single-version manifest.  Record its
                    # verified index digest in the existing versionset schema so a
                    # downstream consumer can use the immutable source rather than
                    # re-resolving this mutable tag.
                    _write_nonresolver_versionset "$ext" "$major_ver" "$ceiling" "$_nr_target" || _failed=true
                fi
            fi
            # AX-3: consolidate per-arch duration files so the summer counts the
            # ceiling once (MAX), not once per arch.
            if ! _consolidate_version_duration_file "$ext" "$major_ver" "$ceiling"; then
                log_error "$ext $ceiling pg${major_ver}: duration consolidation failed — see preceding diagnostic"
                _failed=true
            fi
            continue
        fi

        # Resolver-backed extension: resolve version set, validate, then merge.
        local version_set_json
        if ! _resolve_cached "$ext" "$major_ver" "$config_file"; then
            log_error "$ext: resolver failed in finalize-multiarch — cannot produce multi-arch manifests (fail-closed)"
            _failed=true
            continue
        fi
        version_set_json="$_RESOLVED_VERSION_SET_JSON"

        # Validate: must be semver + ceiling present.
        if ! validate_semver_set_json "$version_set_json" "$ceiling"; then
            log_error "$ext: semver/ceiling validation failed in finalize-multiarch (fail-closed)"
            _failed=true
            continue
        fi

        local set_size
        set_size=$(echo "$version_set_json" | jq 'length')

        # AX-3: Consolidate per-arch duration files into canonical files (MAX policy).
        # This runs for ALL set sizes so single-version resolver results also get
        # consolidated duration files. The consolidation is idempotent — if no
        # arch-suffixed files exist, the loop is a no-op.
        local _dur_ver_pre
        while IFS= read -r _dur_ver_pre; do
            [[ -z "$_dur_ver_pre" ]] && continue
            if ! _consolidate_version_duration_file "$ext" "$major_ver" "$_dur_ver_pre"; then
                log_error "$ext $_dur_ver_pre pg${major_ver}: duration consolidation failed — see preceding diagnostic"
                _failed=true
            fi
        done < <(echo "$version_set_json" | jq -r '.[]')

        # Step 1: compute AVAILABLE set via ext_ref_resolve (unified resolver).
        #
        # For each version, first probe the multi-arch manifest (arch=""):
        #   rc 0 → manifest present (canonical or PR-scoped when FORCE+PR) → reuse, skip imagetools create.
        #   rc 2 → transient error → fail closed.
        #   rc 1 → manifest absent → probe per-arch tags (amd64/arm64) and create manifest.
        #
        # Per-arch probe (when multi-arch manifest absent):
        #   Both rc 0 → create multi-arch manifest from those resolved refs.
        #   Any rc 2 → fail closed.
        #   Either rc 1 → absent on that arch → exclude non-ceiling; fatal for ceiling.
        local _confirmed_available=()
        local _excluded_entries=()
        local _ext_failed=false
        local -A _ver_index_digests=()  # version → multi-arch index digest
        local ver
        while IFS= read -r ver; do
            # When FORCE=true: skip reuse check, always create fresh manifest from arch tags.
            # Otherwise: probe multi-arch manifest via ext_ref_resolve (canonical-first, PR-scoped fallback, 3-state).
            if [[ "${FORCE:-false}" != "true" ]]; then
                local _ma_ref _ma_rc=0
                _ma_ref=$(ext_ref_resolve "$ext" "$ver" "$major_ver" "") || _ma_rc=$?

                if [[ "$_ma_rc" -eq 2 ]]; then
                    log_error "$ext $ver pg${major_ver}: transient registry probe error on multi-arch ref — fail closed"
                    _ext_failed=true
                    break
                fi

                if [[ "$_ma_rc" -eq 0 ]]; then
                    # Multi-arch manifest present → attempt reuse (canonical or PR-scoped).
                    # Capture its index digest for the version_digests artifact map.
                    log_info "$ext $ver pg${major_ver}: manifest present — reused (unchanged)"
                    local _reuse_digest _reuse_digest_rc=0
                    _reuse_digest=$(_capture_index_digest "$_ma_ref") || _reuse_digest_rc=$?
                    if [[ "$_reuse_digest_rc" -ne 0 ]] || ! is_valid_oci_digest "$_reuse_digest"; then
                        log_error "$ext $ver pg${major_ver}: reused manifest digest capture failed (got: '$(_sanitize_for_log "${_reuse_digest:-<empty>}")') — fail closed"
                        _ext_failed=true
                        break
                    fi
                    # Verify the reused manifest covers both target platforms.
                    # If it is single-arch (legacy / pre-multi-arch), fall through to the
                    # CREATE path to rebuild it from this run's per-arch legs instead of
                    # blindly accepting a stale single-arch manifest.
                    local _reuse_ma_rc=0
                    _reuse_ref_is_multiarch "$_ma_ref" || _reuse_ma_rc=$?
                    if [[ "$_reuse_ma_rc" -eq 2 ]]; then
                        log_error "$ext $ver pg${major_ver}: imagetools inspect failed on reused manifest ref — transient infra error — fail closed"
                        _ext_failed=true
                        break
                    fi
                    if [[ "$_reuse_ma_rc" -eq 0 ]]; then
                        _confirmed_available+=("$ver")
                        _ver_index_digests["$ver"]="$_reuse_digest"
                        continue
                    fi
                    log_warning "$ext $ver pg${major_ver}: reused manifest is not multi-arch — re-creating from per-arch legs"
                    # Fall through to the CREATE path below.
                fi
            fi

            # Multi-arch manifest absent (rc 1), or FORCE=true: probe per-arch tags and create manifest.
            local _ver_tag_amd64 _ver_tag_arm64
            _ver_tag_amd64=$(ext_ref_resolve "$ext" "$ver" "$major_ver" "amd64") || {
                local _a64_rc=$?
                if [[ "$_a64_rc" -eq 2 ]]; then
                    log_error "$ext $ver pg${major_ver}: transient registry probe error on amd64 arch tag — fail closed"
                    _ext_failed=true
                    break
                fi
                # rc 1 → amd64 absent.
                _ver_tag_amd64=""
            }
            _ver_tag_arm64=$(ext_ref_resolve "$ext" "$ver" "$major_ver" "arm64") || {
                local _a64_rc=$?
                if [[ "$_a64_rc" -eq 2 ]]; then
                    log_error "$ext $ver pg${major_ver}: transient registry probe error on arm64 arch tag — fail closed"
                    _ext_failed=true
                    break
                fi
                # rc 1 → arm64 absent.
                _ver_tag_arm64=""
            }

            # Exit the per-version loop immediately if a transient error was detected
            # (the break inside the || { } block cannot exit the outer while loop directly).
            [[ "$_ext_failed" == "true" ]] && break

            # Definitive absence on either arch.
            if [[ -z "$_ver_tag_amd64" ]] || [[ -z "$_ver_tag_arm64" ]]; then
                local _amd64_rc=0 _arm64_rc=0
                [[ -z "$_ver_tag_amd64" ]] && _amd64_rc=1
                [[ -z "$_ver_tag_arm64" ]] && _arm64_rc=1
                if [[ "$ver" == "$ceiling" ]]; then
                    log_error "$ext $ver pg${major_ver} (ceiling): suffixed tag missing on arch(es) — amd64_rc=$_amd64_rc arm64_rc=$_arm64_rc — fatal"
                    _ext_failed=true
                    break
                else
                    log_warning "$ext $ver pg${major_ver}: suffixed tag missing on arch(es) — amd64_rc=$_amd64_rc arm64_rc=$_arm64_rc — excluded"
                    _excluded_entries+=("{\"version\":\"${ver}\",\"reason\":\"suffixed tag missing on one or more arches\"}")
                    continue
                fi
            fi

            # Both arch tags confirmed PRESENT: create the multi-arch manifest.
            # Target is the scoped version ref (canonical on push, PR-scoped on PR).
            local ver_multiarch
            local _ver_image
            _ver_image=$(ext_image_name "$ext" "$ver" "$major_ver") || { _ext_failed=true; break; }
            ver_multiarch=$(_scoped_tag "$_ver_image")

            log_info "$ext $ver pg${major_ver}: imagetools create $ver_multiarch from $_ver_tag_amd64 + $_ver_tag_arm64"
            local _dry_run_out _dry_run_rc=0
            _dry_run_out=$(retry_with_backoff 3 5 $DOCKER buildx imagetools create \
                --dry-run \
                -t "$ver_multiarch" \
                "$_ver_tag_amd64" "$_ver_tag_arm64") || _dry_run_rc=$?
            if [[ "$_dry_run_rc" -ne 0 ]]; then
                log_error "$ext $ver pg${major_ver}: imagetools dry-run failed (rc=$_dry_run_rc) — final tag not written"
                _ext_failed=true
                break
            fi
            if ! _dry_run_output_is_single_json_index "$_dry_run_out"; then
                log_error "$ext $ver pg${major_ver}: imagetools dry-run did not produce a single JSON index — final tag not written"
                _ext_failed=true
                break
            fi
            if ! _multiarch_index_json_has_required_platforms "$_dry_run_out"; then
                log_error "$ext $ver pg${major_ver}: imagetools dry-run index does not cover both linux/amd64 and linux/arm64 — final tag not written"
                _ext_failed=true
                break
            fi
            local _create_rc=0
            # retry_with_backoff 3 5: imagetools create is idempotent (same manifest list on retry).
            retry_with_backoff 3 5 $DOCKER buildx imagetools create \
                -t "$ver_multiarch" \
                "$_ver_tag_amd64" "$_ver_tag_arm64" 2>&1 \
                || _create_rc=$?
            if [[ "$_create_rc" -ne 0 ]]; then
                log_error "$ext $ver pg${major_ver}: imagetools create failed (rc=$_create_rc) — sources confirmed present, infra error — fatal"
                _ext_failed=true
                break
            fi

            # Capture the multi-arch index digest immediately after creation.
            local _ver_digest _ver_digest_rc=0
            _ver_digest=$(_capture_index_digest "$ver_multiarch") || _ver_digest_rc=$?
            if [[ "$_ver_digest_rc" -ne 0 ]] || ! is_valid_oci_digest "$_ver_digest"; then
                log_error "$ext $ver pg${major_ver}: index digest capture failed after imagetools create (got: '$(_sanitize_for_log "${_ver_digest:-<empty>}")') — fail closed"
                _ext_failed=true
                break
            fi
            # Verify the created manifest covers both target platforms.
            local _inspect_out _inspect_rc=0
            _inspect_out=$($DOCKER buildx imagetools inspect "$ver_multiarch" 2>&1) || _inspect_rc=$?
            if [[ "$_inspect_rc" -ne 0 ]]; then
                log_error "$ext $ver pg${major_ver}: imagetools inspect failed after manifest create (rc=$_inspect_rc) — transient infra error — fail closed"
                _ext_failed=true
                break
            fi
            if ! _multiarch_index_text_has_required_platforms "$_inspect_out"; then
                if [[ "$ver" == "$ceiling" ]]; then
                    log_error "$ext $ver pg${major_ver} (ceiling): created manifest does not cover both linux/amd64 and linux/arm64 — fatal"
                    _ext_failed=true
                    break
                else
                    log_warning "$ext $ver pg${major_ver}: created manifest does not cover both arches (intersection) — excluded"
                    _excluded_entries+=("{\"version\":\"${ver}\",\"reason\":\"created manifest missing one or more arches (intersection)\"}")
                    continue
                fi
            fi
            log_info "$ext $ver pg${major_ver}: index digest: $_ver_digest"

            _confirmed_available+=("$ver")
            _ver_index_digests["$ver"]="$_ver_digest"
        done < <(echo "$version_set_json" | jq -r '.[]')

        # Ceiling merge failed → fatal for this extension.
        if [[ "$_ext_failed" == "true" ]]; then
            _delete_stale_versionset_artifact "$ext" "$major_ver"
            _failed=true
            continue
        fi

        # Ceiling must be in confirmed_available.
        local _ceiling_ok=false
        local _ca
        for _ca in "${_confirmed_available[@]+"${_confirmed_available[@]}"}"; do
            if [[ "$_ca" == "$ceiling" ]]; then
                _ceiling_ok=true
                break
            fi
        done
        if [[ "$_ceiling_ok" == "false" ]] || [[ ${#_confirmed_available[@]} -eq 0 ]]; then
            log_info "$ext pg${major_ver}: confirmed_available is empty or ceiling ($ceiling) absent after per-version merges — skipping artifact"
            _delete_stale_versionset_artifact "$ext" "$major_ver"
            continue
        fi

        # Single-version sets still need lineage.  The consumer's ordinary
        # single-version stage can then pin the manifest it consumes, and the
        # Stage-B output can name this extension without allowing tag fallback.

        # Validate: every version in confirmed_available must have a valid index digest.
        local _digest_ok=true
        local _dv
        for _dv in "${_confirmed_available[@]}"; do
            if ! is_valid_oci_digest "${_ver_index_digests[$_dv]:-}"; then
                log_error "$ext pg${major_ver}: version $(_sanitize_for_log "$_dv") missing valid index digest — fail closed"
                _digest_ok=false
            fi
        done
        if [[ "$_digest_ok" == "false" ]]; then
            _delete_stale_versionset_artifact "$ext" "$major_ver"
            _failed=true
            continue
        fi

        # Write versionset artifact with version_digests map (version → index digest).
        # The consumer (generate_dockerfile) uses these digests to emit
        # digest-pinned COPY --from= lines in the collector stage.
        local _vs_lineage_file="${ROOT_DIR}/.build-lineage/ext-${ext}-pg${major_ver}-versionset.json"

        local _available_json _excluded_json _resolved_json _version_digests_json _version_digests_repository
        _available_json=$(printf '%s\n' "${_confirmed_available[@]+"${_confirmed_available[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')
        _excluded_json="[$(IFS=,; echo "${_excluded_entries[*]+"${_excluded_entries[*]}"}")]"
        _resolved_json=$(echo "$version_set_json" | jq '.')
        _version_digests_repository=$(ext_image_repository "$ext") || { _failed=true; continue; }

        # Build version_digests JSON object: {"<ver>":"sha256:..."}
        local _vd_args=()
        local _vd_obj='{'
        local _vd_first=true
        for _dv in "${_confirmed_available[@]}"; do
            local _vd_digest="${_ver_index_digests[$_dv]}"
            _vd_args+=(--arg "vd_ver_${#_vd_args[@]}" "$_dv" --arg "vd_dig_${#_vd_args[@]}" "$_vd_digest")
            if [[ "$_vd_first" == "true" ]]; then
                _vd_obj+="\"${_dv}\":\"${_vd_digest}\""
                _vd_first=false
            else
                _vd_obj+=",\"${_dv}\":\"${_vd_digest}\""
            fi
        done
        _vd_obj+='}'
        _version_digests_json="$_vd_obj"

        if ! _write_lineage_artifact "$_vs_lineage_file" jq -nc \
            --arg ext "$ext" \
            --arg pg_major "$major_ver" \
            --arg ceiling "$ceiling" \
            --argjson resolved "$_resolved_json" \
            --argjson available "$_available_json" \
            --argjson excluded "$_excluded_json" \
            --argjson version_digests "$_version_digests_json" \
            --arg version_digests_repository "$_version_digests_repository" \
            '{ext:$ext, pg_major:$pg_major, ceiling:$ceiling, resolved:$resolved, available:$available, excluded:$excluded, version_digests:$version_digests, version_digests_repository:$version_digests_repository}'; then
            _failed=true
            continue
        fi
        log_success "Versionset artifact written: $_vs_lineage_file"

    done <<< "$ext_list"

    if [[ "$_failed" == "true" ]]; then
        return 1
    fi
    return 0
}

main() {
    # Successful resolver results live for exactly this main() invocation.
    # Bash dynamic scoping makes this map available to every helper main() calls.
    local -A _RESOLVED_VERSION_SETS=()

    parse_args "$@"
    log_dry_run_cache_mode

    # Validate the optional package axis before any prerequisite, registry, or
    # build action. A malformed suffix must never influence a reference.
    validate_extension_package_suffix || return 1
    _rotation_status_file_is_valid || return 1

    validate_prerequisites

    local container_dir="$ROOT_DIR/$CONTAINER"
    local config_file="$container_dir/extensions/config.yaml"

    # Detect major version
    local major_ver
    major_ver=$(detect_major_version)
    log_info "$CONTAINER major version: $major_ver"

    # Handle list mode
    if [[ "$LIST_ONLY" == "true" ]]; then
        list_extension_status "$config_file" "$major_ver"
        _ROTATION_BUILD_STATUS=success
        return 0
    fi

    # A run limited to one extension covers every major, so skip the majors
    # that extension does not support, as an unlimited run does.
    if [[ -n "$EXTENSION" && -f "$config_file" ]]; then
        local max_pg
        max_pg=$(ext="$EXTENSION" yq -r '.extensions[strenv(ext)].max_pg_version // 999' "$config_file") || return 1
        if [[ "$major_ver" -gt "$max_pg" ]]; then
            log_info "$EXTENSION supports PostgreSQL up to $max_pg; nothing to do for $major_ver"
            _ROTATION_BUILD_STATUS=success
            return 0
        fi
    fi

    # Handle finalize-multiarch mode (stage B: merge per-arch manifests, write artifact).
    # This is run AFTER both arch build legs have finished; does NOT build images.
    if [[ "$FINALIZE_MULTIARCH" == "true" ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            log_info "[DRY-RUN] Would merge per-arch manifests into multi-arch manifests for pg${major_ver}"
            _ROTATION_BUILD_STATUS=success
            return 0
        fi
        local _fm_rc=0
        finalize_multiarch_manifests "$config_file" "$major_ver" "$container_dir" || _fm_rc=$?
        if [[ "$_fm_rc" -eq 0 ]]; then
            _ROTATION_BUILD_STATUS=success
        fi
        return "$_fm_rc"
    fi

    # Check registry auth (unless local-only or dry-run)
    if [[ "$LOCAL_ONLY" != "true" ]] && [[ "$DRY_RUN" != "true" ]]; then
        check_registry_auth || log_warning "Continuing without registry auth check"
    fi

    # Determine push mode once for all paths in main().
    # LOCAL_ONLY=true → local-only build, no push (recovery path).
    # PULL_ONLY=true  → pull-only build, no push (final pass writes local artifact).
    # NO_PUSH=true    → explicit no-push context (e.g. CI fork PR with read-only
    #                   package permissions); artifact write is skipped.
    # do_push=false + not LOCAL_ONLY/PULL_ONLY → CI PR smoke: skip artifact write.
    local do_push="true"
    [[ "$LOCAL_ONLY" == "true" ]] && do_push="false"
    [[ "$PULL_ONLY" == "true" ]] && do_push="false"
    [[ "${NO_PUSH:-false}" == "true" ]] && do_push="false"

    # Handle pull-only mode — returns 0 on success, propagates exit 1 from
    # build_tag_push_extensions on failure. The final versionset pass runs
    # after the return so every pull-only success path has artifacts too.
    if [[ "$PULL_ONLY" == "true" ]]; then
        handle_pull_only_mode "$config_file" "$major_ver" "$container_dir"
        local _fp_rc=0
        _emit_final_versionset_pass "$config_file" "$major_ver" "$container_dir" "${EXTENSION:-}" "$do_push" || _fp_rc=$?
        if [[ "$_fp_rc" -eq 0 ]]; then
            _ROTATION_BUILD_STATUS=success
        fi
        return "$_fp_rc"
    fi

    # Build mode — determine which extensions to build.
    local extensions_to_build=()
    local ext _pre_clean_ext _btpe_ext _mixed_clean_ext
    local ext_list=""

    if [[ -z "$EXTENSION" ]]; then
        if ! ext_list=$(list_extensions_by_priority "$config_file" "$major_ver"); then
            log_error "extension enumeration for build mode failed — aborting (fail-closed)"
            exit 1
        fi
    fi

    if [[ -n "$EXTENSION" ]]; then
        # Strict typo check: explicit --extension must have a real Dockerfile
        local _explicit_dockerfile="$container_dir/extensions/build/${EXTENSION}.Dockerfile"
        if [[ ! -f "$_explicit_dockerfile" ]]; then
            log_error "Extension '$EXTENSION': no Dockerfile at $_explicit_dockerfile"
            return 1
        fi
        local _rc=0
        _should_build_extension "$EXTENSION" "$config_file" "$major_ver" "$container_dir" || _rc=$?
        case "$_rc" in
            0) extensions_to_build=("$EXTENSION") ;;
            1) : ;;
            *) log_error "$EXTENSION: version-set resolver failed — aborting (fail-closed)"; _record_rotation_build_status infra; return 1 ;;
        esac
    else
        while IFS= read -r ext; do
            [[ -z "$ext" ]] && continue
            local _rc=0
            _should_build_extension "$ext" "$config_file" "$major_ver" "$container_dir" || _rc=$?
            case "$_rc" in
                0) extensions_to_build+=("$ext") ;;
                1) : ;;
                *) log_error "$ext: version-set resolver failed — aborting (fail-closed)"; _record_rotation_build_status infra; return 1 ;;
            esac
        done <<< "$ext_list"
    fi

    if [[ ${#extensions_to_build[@]} -eq 0 ]]; then
        if [[ -n "$EXTENSION" ]]; then
            log_success "$EXTENSION already up to date"
        else
            log_success "All extensions are up to date"
        fi
        # Pre-clean stale per-version duration files before the final versionset pass.
        # On an all-cached run build_tag_push_extensions is never called, so the
        # cleanup that lives at the top of that function never runs — do it here instead.
        # This ensures sum_flavor_extension_durations sees 0 (no new builds),
        # not stale durations from a previous run.
        #
        # Scoping rule: when $EXTENSION is set (scoped run), only clean that
        # extension's duration files.  Cleaning other extensions' files on a
        # scoped run would destroy duration data written by an earlier scoped
        # invocation in the same job (before artifact upload) and cause
        # sum_flavor_extension_durations to under-report (DEFECT KK).
        if [[ -n "$EXTENSION" ]]; then
            _cleanup_stale_duration_files "$EXTENSION" "$major_ver"
        else
            while IFS= read -r _pre_clean_ext; do
                [[ -z "$_pre_clean_ext" ]] && continue
                _cleanup_stale_duration_files "$_pre_clean_ext" "$major_ver"
            done <<< "$ext_list"
        fi

        # Write versionset artifacts for all in-scope resolver-backed extensions.
        # This covers both the "all-cached" and "all-DRY_RUN" sub-paths.
        # Pass do_push so the final pass honors the same push decision as the
        # rest of main() — prevents the all-cached path from writing on CI PR smoke.
        local _fp_rc=0
        _emit_final_versionset_pass "$config_file" "$major_ver" "$container_dir" "${EXTENSION:-}" "$do_push" || _fp_rc=$?

        if [[ "$_fp_rc" -eq 0 ]]; then
            _ROTATION_BUILD_STATUS=success
        fi
        return "$_fp_rc"
    fi

    log_info "Extensions to build: ${extensions_to_build[*]}"

    # Mixed run: clean stale per-version duration files for all resolver-backed
    # extensions that are in-scope but NOT in extensions_to_build (all-cached).
    # build_tag_push_extensions runs its own cleanup for extensions it processes,
    # but cached extensions are never passed to it — their stale files would
    # survive and inflate sum_flavor_extension_durations (DEFECT QQ).
    # Scoping rule: only when $EXTENSION is unset (full run). A scoped run only
    # has one extension in scope; if it needs building it goes to build_tag_push;
    # if it's cached the all-cached branch above handles it.
    if [[ -z "${EXTENSION:-}" ]]; then
        # Build a set of extensions that WILL be cleaned by build_tag_push_extensions.
        local -A _btpe_set=()
        for _btpe_ext in "${extensions_to_build[@]}"; do
            _btpe_set["$_btpe_ext"]=1
        done
        while IFS= read -r _mixed_clean_ext; do
            [[ -z "$_mixed_clean_ext" ]] && continue
            # Skip extensions that will be cleaned inside build_tag_push_extensions.
            [[ -n "${_btpe_set[$_mixed_clean_ext]:-}" ]] && continue
            _cleanup_stale_duration_files "$_mixed_clean_ext" "$major_ver"
        done <<< "$ext_list"
    fi

    build_tag_push_extensions "$config_file" "$major_ver" "$container_dir" "$do_push" "${extensions_to_build[@]}"

    # Final pass: emit presence-based versionset artifacts for ALL in-scope
    # resolver-backed extensions — including those that were skipped by
    # build_tag_push_extensions (already cached) and those just built.
    # This is the single source of truth for skipped extensions on mixed runs.
    # Resolver results are already cached from _should_build_extension calls above.
    # Pass do_push so the final pass honors the same push decision as build_tag_push.
    local _fp_rc=0
    _emit_final_versionset_pass "$config_file" "$major_ver" "$container_dir" "${EXTENSION:-}" "$do_push" || _fp_rc=$?
    if [[ "$_fp_rc" -ne 0 ]]; then
        return "$_fp_rc"
    fi
    _ROTATION_BUILD_STATUS=success
    return 0
}

# Only run main when executed directly, not when sourced (e.g. by unit tests)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
