#!/usr/bin/env bash

# `make` is the entry point. Keep its error semantics independent of the
# helpers it sources (sourced helpers must not set shell options for callers).
set -euo pipefail

# Establish a canonical PROJECT_ROOT from $0 BEFORE sourcing any helper.
# This overrides any inherited/stale/malicious PROJECT_ROOT from the environment.
# PROJECT_ROOT is a DATA-lookup variable (where .build-lineage / config.yaml live)
# and is intentionally overridable by tests — but $0 (this file) always lives at
# the repo root, so this is the authoritative ground truth.
PROJECT_ROOT="$(cd "$(dirname "$0")" && pwd)"
export PROJECT_ROOT

export DOCKER_CLI_EXPERIMENTAL=enabled
NPROC=$(nproc)
export NPROC
export DOCKERCOMPOSE=""
export DOCKEROPTS="${DOCKEROPTS:-}"

# Source shared logging utilities
source "$(dirname "$0")/helpers/logging.sh"
source "$(dirname "$0")/helpers/registry-utils.sh"
source "$(dirname "$0")/helpers/version-utils.sh"
source "$(dirname "$0")/helpers/sbom-utils.sh"
source "$(dirname "$0")/helpers/dependency-graph.sh"
source "$(dirname "$0")/helpers/artifact-utils.sh"

# Source focused utility scripts
source "$(dirname "$0")/scripts/check-version.sh"
source "$(dirname "$0")/scripts/build-container.sh"
source "$(dirname "$0")/scripts/push-container.sh"

# Source optional config files if they exist
# shellcheck disable=SC1090
[ -r "${CONFIG_MK:-}" ] && source "$CONFIG_MK"
# shellcheck disable=SC1090
[ -r "${DEPLOY_MK:-}" ] && source "$DEPLOY_MK"

targets=$(list_containers "$(dirname "$0")")

# Validate if a target is valid (has a Dockerfile)
validate_target() {
  local target="$1"
  if [[ -z "$target" ]]; then
    return 1
  fi
  
  if [[ ! -d "$target" ]]; then
    return 1
  fi
  
  if ! has_dockerfile "$target"; then
    return 1
  fi
  
  return 0
}

help() {
  echo Commands:
  log_help help "This help"
  log_help list "List all available containers"
  log_help "build <target> [version]" "Build <target> container using [version] (latest|current|specific version)"
  log_help "build-extensions <target> [version] [--local-only]" "Build (and push) extensions for <target>"
  log_help "push <target> [version]" "Push to all registries (GHCR primary, Docker Hub secondary)"
  log_help "push ghcr <target> [version]" "Push to GHCR only (GitHub Container Registry)"
  log_help "push dockerhub <target> [version]" "Push to Docker Hub only"
  log_help "run <target> [version]" "Run built <target> container [version]"
  log_help "version [target]" "Show latest upstream version for a container"
  log_help "check-updates [target]" "Check for upstream updates (JSON output for automation)"
  log_help "check-dep-updates [target]" "Check 3rd party dependency versions for updates"
  log_help "sizes [target]" "Show image sizes (all or specific container)"
  log_help "lineage [target]" "Show build lineage JSON (all or specific container)"
  log_help "list-builds <target> [version]" "List all builds for a container (CI-ready JSON)"
  log_help "sbom <target> [tag]" "Generate SBOM for a container image (requires syft)"
  log_help "list-deps <container>" "Show project-internal dependency graph (direct + transitive)"
  echo
  echo Where:
  log_help "[version]" "Version to use - defaults to 'latest' (auto-discover from upstream)"
  log_help "  latest" "Upstream version (fetched from source project/registry)"
  log_help "  current" "Published version (what we currently have built/tagged)"
  log_help "  <specific>" "Explicit version string (e.g., '1.2.3', '2024-01-15')"
  echo
  echo List of possible targets:
  log_help "$(echo $targets| tr ' ' '\n')"
}

# List all available containers (one per line, for automation).
# Named distinctly from helpers/logging.sh:list_containers (which takes a base
# dir and is used above to build $targets) so the two are never confused.
print_targets() {
  for target in $targets ; do
    echo "$target"
  done
}

check_updates_current_blocks_latest() {
  local current_version=$1
  local latest_version=$2
  local normalized_current=$current_version
  local normalized_latest=$latest_version
  local rc

  if ! command -v dpkg >/dev/null 2>&1; then
    return 3
  fi

  case "$normalized_current" in
    v*) normalized_current=${normalized_current#v} ;;
    V*) normalized_current=${normalized_current#V} ;;
  esac
  case "$normalized_latest" in
    v*) normalized_latest=${normalized_latest#v} ;;
    V*) normalized_latest=${normalized_latest#V} ;;
  esac

  if [[ "$normalized_current" =~ ^[0-9] && "$normalized_latest" =~ ^[0-9] ]]; then
    if dpkg --compare-versions "$normalized_current" gt "$normalized_latest" 2>/dev/null; then
      return 0
    else
      rc=$?
    fi
    if [ "$rc" -eq 1 ]; then
      return 1
    fi
    return 3
  fi

  local numeric_alias_image numeric_alias_pattern
  numeric_alias_image=$(./version.sh --numeric-alias-image 2>/dev/null | head -1 | tr -d '\n' || true)
  numeric_alias_pattern=$(./version.sh --numeric-alias-pattern 2>/dev/null | head -1 | tr -d '\n' || true)

  # Unknown flags in some older version.sh files fall through to the normal
  # latest-version lookup. Require an explicit image-like source to opt in.
  if [[ -n "$numeric_alias_image" && -n "$numeric_alias_pattern" && "$numeric_alias_image" == */* ]]; then
    local current_numeric_alias latest_numeric_alias
    if current_numeric_alias=$(../helpers/docker-tag resolve-numeric-alias "$numeric_alias_image" "$current_version" "$numeric_alias_pattern" 2>/dev/null); then
      :
    else
      rc=$?
      # Only a completed comparison with no alias (1) concludes.  Execution
      # failures and statuses not yet classified keep the guard indeterminate.
      case "$rc" in
        1) return 1 ;;
        *) return 3 ;;
      esac
    fi
    if latest_numeric_alias=$(../helpers/docker-tag resolve-numeric-alias "$numeric_alias_image" "$latest_version" "$numeric_alias_pattern" 2>/dev/null); then
      :
    else
      rc=$?
      # Keep this classification identical to the current-alias lookup above.
      case "$rc" in
        1) return 1 ;;
        *) return 3 ;;
      esac
    fi

    # A resolver success is usable only when it is exactly one non-empty
    # numeric line.  Do not normalize malformed output into a comparison.
    if [[ ! "$current_numeric_alias" =~ ^[0-9]+$ || ! "$latest_numeric_alias" =~ ^[0-9]+$ ]]; then
      return 3
    fi

    if dpkg --compare-versions "$current_numeric_alias" gt "$latest_numeric_alias" 2>/dev/null; then
      return 0
    else
      rc=$?
    fi
    if [ "$rc" -eq 1 ]; then
      return 1
    fi
    return 3
  fi

  # A non-numeric pair without declared numeric aliases was not compared.
  # Return the same indeterminate outcome used for failed alias resolution;
  # only return 1 after a completed comparison concludes current does not block.
  return 3
}

# Show project-internal dependency graph for a container
list_deps() {
  local container="${1:-}"
  if [[ -z "$container" ]]; then
    log_error "Usage: ./make list-deps <container>"
    exit 1
  fi

  # Validate container name: must be a known project container.
  # Use _depgraph_valid_containers which respects _DEPGRAPH_CONTAINERS_OVERRIDE
  # (test hook) and falls back to ./make list from PROJECT_ROOT.
  local valid_containers _vc_rc
  valid_containers=$(_depgraph_valid_containers)
  _vc_rc=$?
  if [[ $_vc_rc -ne 0 ]]; then
    log_error "Failed to enumerate registered containers (rc=${_vc_rc})"
    exit $_vc_rc
  fi
  if [[ " $valid_containers " != *" $container "* ]]; then
    log_error "Error: '$container' is not a registered container. Run './make list' to see valid set."
    exit 1
  fi

  local direct transitive _rc
  direct=$(_depgraph_get_deps "$container")
  _rc=$?
  if [[ $_rc -eq 2 ]]; then
    log_error "Error: dependency graph owner resolution failed for '${container}' — cannot list deps"
    return 2
  fi
  transitive=$(_depgraph_get_deps_transitive "$container")
  _rc=$?
  if [[ $_rc -eq 2 ]]; then
    log_error "Error: dependency graph owner resolution failed for '${container}' during transitive scan"
    return 2
  fi

  echo "container: $container"
  if [[ -n "$direct" ]]; then
    echo "direct: $direct"
  else
    echo "direct: (none — only external upstream)"
  fi
  if [[ -n "$transitive" ]]; then
    echo "transitive (leaves first): $transitive"
  else
    echo "transitive: (none)"
  fi
}

# Format bytes to human readable
format_size() {
  local bytes=$1
  if [[ -z "$bytes" || "$bytes" == "null" || "$bytes" -eq 0 ]]; then
    echo "-"
    return
  fi
  if [[ $bytes -ge 1073741824 ]]; then
    printf "%.1fGB" "$(echo "scale=1; $bytes/1073741824" | bc)"
  elif [[ $bytes -ge 1048576 ]]; then
    printf "%.1fMB" "$(echo "scale=1; $bytes/1048576" | bc)"
  elif [[ $bytes -ge 1024 ]]; then
    printf "%.1fKB" "$(echo "scale=1; $bytes/1024" | bc)"
  else
    printf "%dB" "$bytes"
  fi
}

# Thin wrappers over helpers/registry-utils.sh for backward compatibility
# with show_sizes() calling convention

# Get manifest sizes from Docker Hub API
# Usage: get_dockerhub_sizes "username" "repo" "tag"
get_dockerhub_sizes() {
  dockerhub_get_tag_sizes "$@"
}

# Get manifest sizes for GHCR
# Usage: get_ghcr_sizes "ghcr.io/owner/repo:tag"
get_ghcr_sizes() {
  local image="$1"
  # Parse full image string into owner/repo and tag
  local image_path tag
  image_path=$(echo "$image" | sed 's|ghcr.io/||' | cut -d':' -f1)
  tag=$(echo "$image" | cut -d':' -f2)
  ghcr_get_manifest_sizes "$image_path" "$tag"
}

# Check 3rd party dependency versions
check_dep_updates() {
  local target=${1:-""}
  local args=("--summary")

  if [ -n "$target" ]; then
    args+=("$target")
  else
    args+=("--all")
  fi

  "$(dirname "$0")/scripts/check-dependency-versions.sh" "${args[@]}"
}

# Show image sizes for containers
show_sizes() {
  local target="$1"
  local github_username="${GITHUB_REPOSITORY_OWNER:-oorabona}"
  local registries=("ghcr.io" "docker.io")

  echo ""
  echo "Container Image Sizes by Registry and Architecture"
  echo "==================================================="
  echo ""

  # Determine which containers to show
  local containers_to_show
  if [[ -n "$target" ]]; then
    if ! validate_target "$target"; then
      log_error "$target is not a valid target!"
      return 1
    fi
    containers_to_show="$target"
  else
    containers_to_show="$targets"
  fi

  for container in $containers_to_show; do
    echo "📦 $container"
    echo "   ├── Local:"

    # Show local images (collect in variable to avoid subshell)
    local local_images
    local_images=$(docker images --format "{{.Repository}}:{{.Tag}}\t{{.Size}}" 2>/dev/null \
      | grep -E "(ghcr.io|docker.io|localhost)/$github_username/$container:" || true)

    if [[ -n "$local_images" ]]; then
      while IFS=$'\t' read -r image size; do
        echo "   │   └── $image → $size"
      done <<< "$local_images"
    else
      echo "   │   └── (not built locally)"
    fi

    # Show registry sizes
    echo "   └── Registries:"

    # Get latest tag from version.sh if available, fallback to "latest"
    local latest_tag=""
    if [[ -f "$container/version.sh" ]]; then
      # Preserve the resolver's status: only a successful resolver supplies a
      # tag. This deliberately does not bound time; a resolver that writes one
      # line and then hangs is tracked separately in #1556.
      if latest_tag=$("$container/version.sh" 2>/dev/null | head -1; exit "${PIPESTATUS[0]}"); then
        :
      else
        latest_tag=""
      fi
    fi
    [[ -z "$latest_tag" ]] && latest_tag="latest"

    local reg_count=${#registries[@]}
    local reg_idx=0
    for registry in "${registries[@]}"; do
      reg_idx=$((reg_idx + 1))
      local display_registry
      [[ "$registry" == "ghcr.io" ]] && display_registry="GHCR" || display_registry="Docker Hub"

      local tree_prefix="├──"
      local sub_prefix="│  "
      [[ $reg_idx -eq $reg_count ]] && tree_prefix="└──" && sub_prefix="   "

      # Get manifest sizes using appropriate method per registry
      local sizes=""
      if [[ "$registry" == "docker.io" ]]; then
        sizes=$(get_dockerhub_sizes "$github_username" "$container" "$latest_tag" 2>/dev/null) || true
      else
        sizes=$(get_ghcr_sizes "$registry/$github_username/$container:$latest_tag" 2>/dev/null) || true
      fi

      if [[ -n "$sizes" && "$sizes" != *"null"* ]]; then
        echo "       $tree_prefix $display_registry ($latest_tag):"
        local line_count
        line_count=$(echo "$sizes" | grep -c . || echo "0")
        local line_idx=0
        while IFS=':' read -r arch size_bytes; do
          [[ -z "$arch" || "$arch" == "null" ]] && continue
          line_idx=$((line_idx + 1))
          local size_human
          size_human=$(format_size "$size_bytes")
          local item_prefix="├──"
          [[ $line_idx -ge $line_count ]] && item_prefix="└──"
          echo "       $sub_prefix  $item_prefix $arch: $size_human"
        done <<< "$sizes"
      else
        echo "       $tree_prefix $display_registry ($latest_tag): ✗"
      fi
    done
    echo ""
  done

  echo "Legend: Local = uncompressed | Registry = compressed | ✗ = not published"
}

version() {
  local target="$1"
  
  if [[ -z "$target" ]]; then
    echo "Usage: version <target>" >&2
    exit 1
  fi
  
  # Use focused version checking utility
  check_container_version "$target"
}

run() {
  if ! validate_target "$1"; then
    log_error "$1 is not a valid target (no Dockerfile found)!"
    exit 1
  fi
  local target=$1
  local wantedVersion=${2:-latest}
  ensure_compose_provider || return $?
  pushd ${target}
  log_success "Running ${target} ${wantedVersion}"
  TAG=${wantedVersion} $DOCKERCOMPOSE run $DOCKEROPTS --rm ${target}
  popd
}

do_it() {
  local op=$1
  local registry=${2:-""}

  # For build and push operations, use buildx for multi-registry support
  if [[ "$op" == "build" || "$op" == "push" ]]; then
    # First, check if there's a custom executable script to set build args
    if [ -x "$op" ]; then
      # shellcheck disable=SC1090
      . "$op"
    fi
    # Then proceed with buildx (whether or not custom script existed)
    do_buildx "$op" "$registry"
    return $?
  fi
}

do_buildx() {
  local op=$1
  local registry=${2:-""}
  local container
  container=$(basename "$PWD")

  if [[ "$op" == "build" ]]; then
    if [[ -n "${FLAVOR:-}" ]]; then
      # The generator refuses it too, but a Dockerfile without markers skips it.
      local missing_reason
      missing_reason=$(unavailable_variant_reason "$PWD" "$FLAVOR" "$(resolve_major_version "$PWD" "$VERSION")") || return 1
      if [[ -n "$missing_reason" ]]; then
        log_error "$container $VERSION has no $FLAVOR variant: $missing_reason"
        return 1
      fi
      # Single-flavor build (CI mode or explicit --flavor)
      log_info "Building $container with flavor: $FLAVOR${BUILD_FLAVOR:+ (build_flavor: $BUILD_FLAVOR)}"
      build_container "$container" "$VERSION" "$TAG" "$FLAVOR" "${DOCKERFILE:-Dockerfile}" "${BUILD_FLAVOR:-}" "${IS_DEFAULT:-}" "${variant:-}"
    elif container_has_variants "$container"; then
      # Full variant expansion (local build)
      # VERSION may be a full version (e.g., "18.1-alpine") but variants.yaml
      # uses major version tags (e.g., "18"). Resolve before calling.
      local major_ver
      major_ver=$(resolve_major_version "$PWD" "$VERSION")
      log_info "Container $container has variants - building all variants for version $major_ver..."
      build_container_variants "$container" "$major_ver"
    else
      # Simple container (no variants)
      build_container "$container" "$VERSION" "$TAG"
    fi
  elif [[ "$op" == "push" ]]; then
    # Use focused push utilities with registry selection
    case "$registry" in
      ghcr)
        push_ghcr "$container" "$VERSION" "$TAG" "$WANTED"
        ;;
      dockerhub)
        push_dockerhub "$container" "$VERSION" "$TAG" "$WANTED"
        ;;
      *)
        # Default: push to all registries (GHCR primary, Docker Hub secondary)
        push_container "$container" "$VERSION" "$TAG" "$WANTED"
        ;;
    esac
  else
    log_error "Unknown operation: $op (use 'build' or 'push')"
    return 1
  fi
}

make() {
  local op=$1 ; shift
  local registry=""

  # Check if first arg is a registry name (ghcr or dockerhub)
  if [[ "$1" == "ghcr" || "$1" == "dockerhub" ]]; then
    registry=$1
    shift
  fi

  # Parse named args (--flavor, --variant, --dockerfile) from remaining args
  # Keep variant local to this invocation: it must arrive explicitly, not from
  # an inherited environment variable.
  local variant=""
  local positional_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --flavor)
        [[ -z "${2:-}" || "${2:-}" == --* ]] && { log_error "--flavor requires a value"; return 1; }
        export FLAVOR="$2"
        shift 2
        ;;
      --dockerfile)
        [[ -z "${2:-}" || "${2:-}" == --* ]] && { log_error "--dockerfile requires a value"; return 1; }
        export DOCKERFILE="$2"
        shift 2
        ;;
      --build-flavor)
        [[ -z "${2:-}" || "${2:-}" == --* ]] && { log_error "--build-flavor requires a value"; return 1; }
        export BUILD_FLAVOR="$2"
        shift 2
        ;;
      --is-default)
        [[ -z "${2:-}" || "${2:-}" == --* ]] && { log_error "--is-default requires a value"; return 1; }
        export IS_DEFAULT="$2"
        shift 2
        ;;
      --variant)
        [[ -z "${2:-}" || "${2:-}" == --* ]] && { log_error "--variant requires a value"; return 1; }
        variant="$2"
        shift 2
        ;;
      *)
        positional_args+=("$1")
        shift
        ;;
    esac
  done
  if [[ ${#positional_args[@]} -gt 0 ]]; then
    set -- "${positional_args[@]}"
  else
    set --
  fi

  if ! validate_target "$1"; then
    log_error "$1 is not a valid target (no Dockerfile found)!"
    exit 1
  fi
  local target=$1
  local wantedVersion=${2:-latest}
  local wantedTag=${3:-""}  # Optional: explicit tag (for variants, differs from version)

  # Use focused version utility (before pushd, since get_build_version does its own pushd)
  local versions
  versions=$(get_build_version "$target" "$wantedVersion")
  if [ $? -ne 0 ]; then
    return 1
  fi

  pushd ${target}

  local _op_rc=0
  for version in $versions; do
    # Use explicit tag if provided, otherwise derive from version
    local effective_tag="${wantedTag:-$version}"
    export WANTED=$wantedVersion VERSION=$version TAG=$effective_tag
    if [[ -n "$registry" ]]; then
      log_success "$op $registry ${target} $WANTED (version: ${VERSION} tag: $TAG) | nproc: ${NPROC}"
    else
      log_success "$op ${target} $WANTED (version: ${VERSION} tag: $TAG) | nproc: ${NPROC}"
    fi
    do_it $op "$registry" || _op_rc=$?
  done
  popd
  return $_op_rc
}

# Emit a tab-separated registry lookup outcome and confirmed current version.
# Exit 1 remains "enumeration succeeded but matched nothing" in
# latest-docker-tag; exit 3 means the enumeration or its response failed.
check_updates_current_version() {
  local image=$1
  local pattern=$2
  local current_version rc

  if current_version=$(../helpers/latest-docker-tag "$image" "$pattern" 2>/dev/null); then
    rc=0
  else
    rc=$?
  fi
  current_version=$(printf '%s' "$current_version" | head -1 | tr -d '\n')

  case "$rc" in
    0)
      # no-published-version is a legacy caller sentinel, never a confirmed tag.
      if [[ -n "$current_version" && "$current_version" != "no-published-version" ]]; then
        printf 'matched\t%s\n' "$current_version"
      else
        printf 'no-match\t\n'
      fi
      ;;
    1) printf 'no-match\t\n' ;;
    *) printf 'failed\t\n' ;;
  esac
}

# An absent declaration preserves the historical behaviour (actionable when
# there is a confirmed update). Do not use yq's `// true` here: false is a
# valid declaration and must not be coalesced with an absent value.
check_updates_declared_actionable() {
  local container=$1
  local declaration field_present action_tag declared_actionable

  if [[ ! -e variants.yaml && ! -L variants.yaml ]]; then
    printf 'true\n'
    return
  fi

  if ! declaration=$(yq -r '[ (.build | has("upstream_monitor_actionable")), (.build.upstream_monitor_actionable | tag), .build.upstream_monitor_actionable] | @tsv' variants.yaml 2>/dev/null); then
    printf 'check-updates: %s: unable to read variants.yaml; refusing monitor PR\n' "$container" >&2
    printf 'false\n'
    return
  fi

  IFS=$'\t' read -r field_present action_tag declared_actionable <<< "$declaration"
  if [[ "$field_present" == "false" ]]; then
    printf 'true\n'
  elif [[ "$action_tag" == "!!bool" && ( "$declared_actionable" == "true" || "$declared_actionable" == "false" ) ]]; then
    printf '%s\n' "$declared_actionable"
  else
    printf 'check-updates: %s: upstream_monitor_actionable must be a JSON boolean; refusing monitor PR\n' "$container" >&2
    printf 'false\n'
  fi
}

# Release-artifact gate shared by every check_updates path (default and
# latest_per_major). Holds a candidate back while the artifact declared in
# config.yaml is not downloadable (the tag can exist before its assets).
# The probed version comes from the frozen candidate tag, never from a second
# version.sh query, so it is the version the Docker tag announces.
# Returns 0 when ready or undeclared, 1 when pending. A configuration error
# is explicit and fatal: it must never degrade to "pending" or "ready".
# Runs inside the container directory.
check_updates_artifact_ready() {
  local container=$1 candidate=$2 rc=0
  artifact_ready "." "$candidate" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1)
      printf 'check-updates: %s: %s detected but its release artifact is not downloadable yet (last status: %s); retrying next run\n' \
        "$container" "$candidate" "${ARTIFACT_PENDING_STATUS:-unknown}" >&2
      return 1
      ;;
    *)
      printf 'check-updates: %s: invalid artifact_url declaration in config.yaml; refusing to continue\n' "$container" >&2
      exit 1
      ;;
  esac
}

# JSON fragment describing why the last artifact gate held a candidate back
# (probed URLs + last status), merged into the entry of an artifact-pending
# candidate so scripts/track-artifact-pending.sh can escalate a long-pending one.
check_updates_pending_json() {
  jq -nc --arg urls "${ARTIFACT_PENDING_URLS:-}" --arg status "${ARTIFACT_PENDING_STATUS:-}" \
    '{pending_urls: ($urls | split(" ") | map(select(. != ""))), pending_status: $status}'
}

check_updates() {
  local target=${1:-""}
  local output_json="[]"
  
  # Determine targets to check
  local check_targets
  if [ -n "$target" ]; then
    if ! validate_target "$target"; then
      log_error "$target is not a valid target (no Dockerfile found)!"
      exit 1
    fi
    check_targets="$target"
  else
    check_targets="$targets"
  fi
  
  # Check each target
  for container in $check_targets; do
    if [ ! -f "$container/version.sh" ]; then
      continue # Skip containers without version.sh
    fi

    pushd "$container" > /dev/null

    # Read the declaration once after entering the container directory so both
    # retained-major and default paths use the same result.
    local declared_actionable
    declared_actionable=$(check_updates_declared_actionable "$container")

    # Detect retention strategy for multi-entry (latest_per_major) containers
    local strategy
    strategy=$(yq -r '.build.retention_strategy // ""' variants.yaml 2>/dev/null) || strategy=""

    if [[ "$strategy" == "latest_per_major" ]]; then
      # Multi-entry path: emit one entry per retained major.
      # The container field uses a composite key "container:major_line" so that
      # the check-upstream-versions action can include both entries in the
      # containers_with_updates array without deduplication.  Downstream
      # consumers (create-update-prs) split on ':' to recover the real
      # container name and the major line independently.
      local majors
      majors=$(yq -r '.build.retained_majors[]?' variants.yaml 2>/dev/null | sort -rn) || majors=""

      while IFS= read -r major; do
        [[ -z "$major" ]] && continue

        # Composite key used in the container field for routing
        local composite_key="${container}:${major}"

        # Current published version on GHCR matching ^N\. pattern for this major
        local major_pattern
        major_pattern="^${major}\\.[0-9]+\\.[0-9]+-alpine\$"
        local current_version registry_lookup lookup_info
        lookup_info=$(check_updates_current_version "ghcr.io/oorabona/$container" "$major_pattern")
        registry_lookup=${lookup_info%%$'\t'*}
        current_version=${lookup_info#*$'\t'}

        # Latest upstream version for this major line
        local latest_version="" upstream_lookup upstream_rc
        # Keep only the first line while recovering the resolver's status.
        # Time is intentionally unbounded here: the one-line-then-hang case is
        # #1556, not a reason to reintroduce a timeout harness.
        if latest_version=$(./version.sh --major "$major" 2>/dev/null | head -1; exit "${PIPESTATUS[0]}"); then
          upstream_rc=0
        else
          upstream_rc=$?
          latest_version=""
        fi
        if [[ "$upstream_rc" -eq 0 && -n "$latest_version" ]]; then
          upstream_lookup="matched"
        elif [[ "$upstream_rc" -eq 0 ]]; then
          upstream_lookup="no-match"
        else
          upstream_lookup="failed"
        fi
        # Admission happens at the state-machine boundary, before this value
        # reaches either comparison or first-publication branch (or JSON).
        if [[ "$upstream_lookup" == "matched" && ! "$latest_version" =~ $major_pattern ]]; then
          upstream_lookup="failed"
          latest_version=""
        fi

        # Determine update status
        local update_available="false"
        local actionable="false"
        local status="up_to_date"

        if [[ "$registry_lookup" == "failed" ]]; then
          status="registry-lookup-failed"
        elif [[ "$upstream_lookup" == "failed" ]]; then
          status="upstream-lookup-failed"
        elif [[ "$upstream_lookup" == "no-match" ]]; then
          status="upstream-no-match"
        elif [[ "$registry_lookup" == "no-match" ]]; then
          # The candidate was admitted before entering this branch.
          update_available="true"
          status="new-container"
        elif [ -n "$latest_version" ] && [ "$current_version" != "$latest_version" ]; then
          if check_updates_current_blocks_latest "$current_version" "$latest_version"; then
            :
          else
            local downgrade_guard_rc=$?
            if [ "$downgrade_guard_rc" -eq 1 ]; then
              update_available="true"
              status="update-available"
            else
              status="downgrade-guard-failed"
            fi
          fi
        fi

        if [[ "$update_available" == "true" ]] && ! check_updates_artifact_ready "$container" "$latest_version"; then
          update_available="false"
          status="artifact-pending"
        fi

        if [[ "$update_available" == "true" && "$registry_lookup" != "failed" && "$upstream_lookup" != "failed" && "$declared_actionable" == "true" ]]; then
          actionable="true"
        fi

        # Build per-major JSON entry.
        # container field = composite key (for action routing)
        # major_line field = the plain major number (for human-readable outputs)
        local container_json
        container_json=$(jq -n \
          --arg container "$composite_key" \
          --arg major_line "$major" \
          --arg current "$current_version" \
          --arg latest "$latest_version" \
          --argjson update_available "$update_available" \
          --argjson actionable "$actionable" \
          --arg registry_lookup "$registry_lookup" \
          --arg upstream_lookup "$upstream_lookup" \
          --arg status "$status" \
          '{
            container: $container,
            major_line: $major_line,
            current_version: $current,
            latest_version: $latest,
            update_available: $update_available,
            actionable: $actionable,
            registry_lookup: $registry_lookup,
            upstream_lookup: $upstream_lookup,
            status: $status
          }')
        if [[ "$status" == "artifact-pending" ]]; then
          container_json=$(jq -c ". + $(check_updates_pending_json)" <<< "$container_json")
        fi

        output_json=$(echo "$output_json" | jq ". + [$container_json]")
      done <<< "$majors"

      popd > /dev/null
      continue  # skip the default single-entry path for this container
    fi

    # Default single-entry path (no latest_per_major strategy)
    # Get current and latest versions using container-specific patterns
    # Query GHCR (primary registry) to avoid stale Docker Hub data causing duplicate PRs
    local pattern current_version registry_lookup lookup_info
    lookup_info=$'failed\t'
    if pattern=$(./version.sh --registry-pattern 2>/dev/null); then
      pattern=$(printf '%s' "$pattern" | head -1 | tr -d '\n')
      if [[ -n "$pattern" ]]; then
        lookup_info=$(check_updates_current_version "ghcr.io/oorabona/$container" "$pattern")
      fi
    fi
    registry_lookup=${lookup_info%%$'\t'*}
    current_version=${lookup_info#*$'\t'}
    local upstream_lookup upstream_rc
    # Keep only the first line while recovering the resolver's status. Time is
    # intentionally unbounded: the one-line-then-hang case is tracked in #1556.
    if latest_version=$(./version.sh 2>/dev/null | head -1; exit "${PIPESTATUS[0]}"); then
      upstream_rc=0
    else
      upstream_rc=$?
      latest_version=""
    fi
    if [[ "$upstream_rc" -eq 0 && -n "$latest_version" ]]; then
      upstream_lookup="matched"
    elif [[ "$upstream_rc" -eq 0 ]]; then
      upstream_lookup="no-match"
    else
      upstream_lookup="failed"
    fi
    # Admission happens at the state-machine boundary, before this value
    # reaches either comparison or first-publication branch (or JSON).
    if [[ "$upstream_lookup" == "matched" && ! "$latest_version" =~ $pattern ]]; then
      upstream_lookup="failed"
      latest_version=""
    fi

    # Determine update status
    local update_available="false"
    local actionable="false"
    local status="up_to_date"

    if [[ "$registry_lookup" == "failed" ]]; then
      status="registry-lookup-failed"
    elif [[ "$upstream_lookup" == "failed" ]]; then
      status="upstream-lookup-failed"
    elif [[ "$upstream_lookup" == "no-match" ]]; then
      status="upstream-no-match"
    elif [[ "$registry_lookup" == "no-match" ]]; then
      # The candidate was admitted before entering this branch.
      update_available="true"
      status="new-container"
    elif [ -n "$latest_version" ] && [ "$current_version" != "$latest_version" ]; then
      if check_updates_current_blocks_latest "$current_version" "$latest_version"; then
        :
      else
        local downgrade_guard_rc=$?
        if [ "$downgrade_guard_rc" -eq 1 ]; then
          update_available="true"
          status="update-available"
        else
          status="downgrade-guard-failed"
        fi
      fi
    fi

    # A tag can exist before the release artifact is uploaded: hold the
    # candidate back (not an error; the next run re-evaluates it).
    if [[ "$update_available" == "true" ]] && ! check_updates_artifact_ready "$container" "$latest_version"; then
      update_available="false"
      status="artifact-pending"
    fi

    if [[ "$update_available" == "true" && "$registry_lookup" != "failed" && "$upstream_lookup" != "failed" && "$declared_actionable" == "true" ]]; then
      actionable="true"
    fi

    # Build JSON object for this container
    container_json=$(jq -n \
      --arg container "$container" \
      --arg current "$current_version" \
      --arg latest "$latest_version" \
      --argjson update_available "$update_available" \
      --argjson actionable "$actionable" \
      --arg registry_lookup "$registry_lookup" \
      --arg upstream_lookup "$upstream_lookup" \
      --arg status "$status" \
      '{
        container: $container,
        current_version: $current,
        latest_version: $latest,
        update_available: $update_available,
        actionable: $actionable,
        registry_lookup: $registry_lookup,
        upstream_lookup: $upstream_lookup,
        status: $status
      }')
    if [[ "$status" == "artifact-pending" ]]; then
      container_json=$(jq -c ". + $(check_updates_pending_json)" <<< "$container_json")
    fi

    # Add to output array
    output_json=$(echo "$output_json" | jq ". + [$container_json]")

    popd > /dev/null
  done
  
  # Output the JSON array
  echo "$output_json"
}

# Build extensions for a container (wrapper for scripts/build-extensions.sh)
# Usage: build_extensions <target> [version] [--local-only]
build_extensions() {
  local target="$1"
  local version="${2:-}"
  local local_only=""

  # Check for --local-only flag in any position
  for arg in "$@"; do
    if [[ "$arg" == "--local-only" ]]; then
      local_only="--local-only"
    fi
  done

  # Validate target
  if ! validate_target "$target"; then
    log_error "$target is not a valid target (no Dockerfile found)!"
    return 1
  fi

  # Check if container has extensions config
  if [[ ! -f "$target/extensions/config.yaml" ]]; then
    log_warning "$target has no extensions configuration (extensions/config.yaml)"
    return 0
  fi

  # Build version args
  local version_args=""
  if [[ -n "$version" && "$version" != "--local-only" ]]; then
    version_args="--major-version $version"
  fi

  # Call the extensions build script
  log_info "Building extensions for $target ${version:+(version: $version)} ${local_only:+(local only)}"
  ./scripts/build-extensions.sh "$target" $version_args $local_only
}

# List all builds for a container (CI-ready JSON output)
# Usage: list_builds <target> [version]
list_builds() {
    local target="$1"
    local wanted_version="${2:-latest}"

    if ! validate_target "$target"; then
        log_error "$target is not a valid target!" >&2
        return 1
    fi

    local version
    version=$(get_build_version "$target" "$wanted_version")
    if [[ $? -ne 0 || -z "$version" ]]; then
        log_error "Failed to resolve version for $target" >&2
        return 1
    fi

    # 3rd arg "true" = include all retained versions in the introspection output.
    # The CI matrix's latest-only default is a workflow concern, not an introspection concern;
    # local users and downstream consumers (cleanup-outdated-tags.sh) need the FULL set.
    list_container_builds "$target" "$version" "true"
}

# Generate SBOM for a container image
# Usage: generate_sbom_local <target> [tag]
generate_sbom_local() {
    local target="${1:-}"
    local tag="${2:-latest}"
    local github_username="${GITHUB_REPOSITORY_OWNER:-oorabona}"

    if [[ -z "$target" ]]; then
        log_error "Usage: sbom <target> [tag]"
        return 1
    fi

    if ! validate_target "$target"; then
        log_error "$target is not a valid target!"
        return 1
    fi

    install_syft || return 1

    local image_ref="ghcr.io/${github_username}/${target}:${tag}"
    local sbom_file=".build-lineage/${target}-${tag}.sbom.json"

    generate_sbom "$image_ref" "$sbom_file"
    log_info "Package summary:"
    extract_sbom_summary "$sbom_file" | jq '.'
}

show_lineage() {
  local target="${1:-}"
  local lineage_dir=".build-lineage"

  if [[ ! -d "$lineage_dir" ]]; then
    log_warning "No build lineage data found. Run './make build' first."
    return 0
  fi

  if [[ -n "$target" ]]; then
    # Show lineage for specific container
    local files
    files=$(find "$lineage_dir" -name "${target}*.json" 2>/dev/null)
    if [[ -z "$files" ]]; then
      log_warning "No lineage data for '$target'"
      return 0
    fi
    for f in $files; do
      jq '.' "$f"
    done
  else
    # Show summary of all containers
    echo "Build Lineage Summary"
    echo "====================="
    for f in "$lineage_dir"/*.json; do
      [[ -f "$f" ]] || continue
      jq -r '"  \(.container):\(.tag) | \(.platform) | \(.built_at) | digest:\(.build_digest)"' "$f"
    done
  fi
}

# Resolve a compose provider only on paths that will invoke one.  In
# particular, discovery commands such as `list` must not require Docker.
ensure_compose_provider() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    DOCKERCOMPOSE="docker compose"
    log_success "Found 'docker compose', continuing."
    return 0
  fi

  if command -v podman-compose >/dev/null 2>&1 && podman-compose version >/dev/null 2>&1; then
    DOCKERCOMPOSE="podman-compose"
    log_success "Found 'podman-compose', continuing."
    return 0
  fi

  log_error "No compose provider found (looked for docker compose and podman-compose)."
  return 1
}

case "${1:-}" in
  build ) make "$@" ;;
  build-extensions ) shift; build_extensions "$@" ;;
  push ) make "$@" ;;
  run ) run "${2:-}" "${3:-}" ;;
  version ) shift; version "$@" ;;
  check-updates ) check_updates "${2:-}" ;;
  check-dep-updates ) check_dep_updates "${2:-}" ;;
  list ) print_targets ;;
  list-deps ) list_deps "${2:-}" ;;
  sizes ) show_sizes "${2:-}" ;;
  lineage ) show_lineage "${2:-}" ;;
  list-builds ) shift; list_builds "$@" ;;
  sbom ) shift; generate_sbom_local "$@" ;;
  * ) help ;;
esac
