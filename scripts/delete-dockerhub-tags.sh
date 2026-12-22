#!/usr/bin/env bash
# Delete named Docker Hub tags that cleanup-outdated-tags.sh keeps because their
# names look current, such as <declared tag>-amd64.
#
# A tag is deleted only when GHCR no longer serves its digest. Every tag is
# checked before the first deletion, and a refusal at that stage deletes nothing.
# A failure later can leave part of the list deleted: look at which tags are
# still on Docker Hub, and run again with those, since a missing tag is refused.
# Required env vars: GH_TOKEN, OWNER, DOCKERHUB_USERNAME, DOCKERHUB_TOKEN
# Optional env vars: DRY_RUN (default: true; exactly true or false)
#
# Usage: delete-dockerhub-tags.sh <container> <tag> [<tag>...]

set -euo pipefail

# shellcheck source=scripts/cleanup-outdated-tags.sh
source "$(dirname "${BASH_SOURCE[0]}")/cleanup-outdated-tags.sh"

hub_digest() {
  local registry_token="$1" container="$2" tag="$3"
  dockerhub_manifest_digest "$registry_token" "$(dockerhub_path_segment "$DOCKERHUB_USERNAME")" "$container" "$tag"
}

delete_named_tags() {
  if [[ $# -lt 2 ]]; then
    echo "Usage: delete-dockerhub-tags.sh <container> <tag> [<tag>...]" >&2
    return 64
  fi
  local container="$1" tag hub_token registry_token ghcr_token result ghcr_status refused=0 failed=0
  local -A digests=()
  shift

  DRY_RUN="${DRY_RUN-true}"
  # shellcheck disable=SC2034 # Both are read by the sourced Docker Hub functions.
  DOCKERHUB_DRY_RUN="$DRY_RUN" DOCKERHUB_REQUESTS_USED=0
  validate_cleanup_authority || return 64
  : "${GH_TOKEN:?GH_TOKEN is required}" "${OWNER:?OWNER is required}"
  : "${DOCKERHUB_USERNAME:?DOCKERHUB_USERNAME is required}" "${DOCKERHUB_TOKEN:?DOCKERHUB_TOKEN is required}"
  if ! valid_container_target "$container"; then
    printf 'Invalid container name: %q\n' "$container" >&2
    return 64
  fi
  for tag in "$@"; do
    if [[ ! "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
      printf 'Invalid tag name: %q\n' "$tag" >&2
      return 64
    fi
  done

  registry_token=$(dockerhub_registry_token "$container") || { echo "Docker Hub registry login failed" >&2; return 1; }
  ghcr_token=$(ghcr_manifest_token "$container") || { echo "GHCR login failed" >&2; return 1; }

  for tag in "$@"; do
    result=$(hub_digest "$registry_token" "$container" "$tag")
    if [[ ! "$result" =~ ^200\|(sha256:[0-9a-f]{64})$ ]]; then
      echo "✗ $tag: no digest from Docker Hub (${result%%|*})" >&2
      refused=1
      continue
    fi
    digests["$tag"]="${BASH_REMATCH[1]}"
    ghcr_status=$(ghcr_manifest_status "$ghcr_token" "$container" "${digests[$tag]}")
    case "$ghcr_status" in
      404) echo "$tag: ${digests[$tag]} is absent from GHCR" ;;
      200) echo "✗ $tag: GHCR still serves ${digests[$tag]}" >&2; refused=1 ;;
      *) echo "✗ $tag: could not check GHCR ($ghcr_status)" >&2; refused=1 ;;
    esac
  done
  if [[ "$refused" -ne 0 ]]; then
    echo "Nothing deleted" >&2
    return 1
  fi

  if [[ "$DRY_RUN" == true ]]; then
    printf '[DRY RUN] Would delete %s\n' "${!digests[@]}"
    return 0
  fi

  hub_token=$(jq -n '{username: env.DOCKERHUB_USERNAME, password: env.DOCKERHUB_TOKEN}' \
    | curl -sf --connect-timeout "$DOCKERHUB_CURL_CONNECT_TIMEOUT" --max-time "$DOCKERHUB_CURL_MAX_TIME" \
      -X POST "https://hub.docker.com/v2/users/login" -H "Content-Type: application/json" -d @- \
    | jq -er '.token') || { echo "Docker Hub login failed" >&2; return 1; }

  for tag in "${!digests[@]}"; do
    result=$(hub_digest "$registry_token" "$container" "$tag")
    if [[ "$result" != "200|${digests[$tag]}" ]]; then
      echo "✗ $tag: kept, second read gave $result instead of ${digests[$tag]}" >&2
      failed=1
    elif _cleanup_outdated_tags_delete dockerhub-tag "$hub_token" "$container" "$tag"; then
      echo "✓ Deleted $tag"
    else
      echo "✗ $tag: deletion failed" >&2
      failed=1
    fi
  done
  return "$failed"
}

delete_named_tags "$@"
