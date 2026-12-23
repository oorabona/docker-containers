#!/usr/bin/env bats
#
# Regression lock for create-manifest.sh tag computation.
# Guards the "version-specific tag" block against emitting a CROSS-VERSION,
# base-suffix-stripped alias for full-version-tag containers (terraform), while
# preserving postgres's legitimate major->specific version tag (18 -> 18.3).

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  # shellcheck source=/dev/null
  source "$ROOT_DIR/helpers/create-manifest.sh"
}

@test "create_registry_manifest returns a failed tag plan without publishing a fallback" {
  local published_file="$BATS_TEST_TMPDIR/manifest-published"
  export TAG="18-alpine-vector" VERSION="18" FULL_VERSION="18.3-alpine"
  export VARIANT="vector" IS_DEFAULT="false" IS_LATEST_VERSION="true"

  _compute_tag_args() {
    printf 'simulated rolling alias enumeration failure\n' >&2
    return 37
  }
  retry_with_backoff() {
    printf '%s\n' "$*" >> "$published_file"
  }

  run create_registry_manifest "ghcr.io/example/postgres" "ghcr.io/example/postgres"

  [ "$status" -eq 37 ]
  [[ "$output" == *"simulated rolling alias enumeration failure"* ]]
  [ ! -e "$published_file" ] || [ ! -s "$published_file" ]
}

# ── terraform: full-version tags, version.sh returns latest for every cell ──

@test "terraform retained cell does NOT get a cross-version stripped tag" {
  # 1.15.4 retained cell built with FULL_VERSION = latest (1.15.6) — the bug case.
  export TAG="1.15.4-alpine-base" VERSION="1.15.4-alpine" FULL_VERSION="1.15.6-alpine"
  export VARIANT="base" IS_DEFAULT="false" IS_LATEST_VERSION="false"
  run _compute_tag_args "ghcr.io/o/terraform"
  [ "$status" -eq 0 ]
  # must NOT alias the latest version onto this retained image
  [[ "$output" != *"1.15.6"* ]]
  # must NOT emit a base-suffix-stripped tag of this version either
  [[ "$output" != *":1.15.4-base"* ]]
  # the correct versioned tag is still present
  [[ "$output" == *"-t ghcr.io/o/terraform:1.15.4-alpine-base"* ]]
}

@test "terraform latest cell does NOT get a base-stripped tag" {
  export TAG="1.15.6-alpine-base" VERSION="1.15.6-alpine" FULL_VERSION="1.15.6-alpine"
  export VARIANT="base" IS_DEFAULT="false" IS_LATEST_VERSION="true"
  run _compute_tag_args "ghcr.io/o/terraform"
  [ "$status" -eq 0 ]
  [[ "$output" != *":1.15.6-base"* ]]
  [[ "$output" == *"-t ghcr.io/o/terraform:1.15.6-alpine-base"* ]]
}

@test "_compute_version_specific_tag_args (fallback) skips cross-version for terraform" {
  export TAG="1.15.4-alpine-base" VERSION="1.15.4-alpine" FULL_VERSION="1.15.6-alpine"
  run _compute_version_specific_tag_args "ghcr.io/o/terraform"
  [ "$status" -eq 0 ]
  [[ "$output" != *"1.15.6"* ]]
  # Path C: TAG itself is the version-specific form
  [[ "$output" == "-t ghcr.io/o/terraform:1.15.4-alpine-base" ]]
}

# ── postgres: legitimate major -> specific version tag must be preserved ──

# Publishes one cell through the entry point the workflows call, and prints
# the arguments docker received, one per line, quoted so an empty one shows.
_publish_cell() {
  export TAG="$1" VERSION="$2" FULL_VERSION="$3" VARIANT="$4" IS_DEFAULT="$5" IS_LATEST_VERSION="$6"
  export DOCKER_ARGS_FILE="$BATS_TEST_TMPDIR/docker-args"
  : > "$DOCKER_ARGS_FILE"
  record_docker_args() { printf '%q\n' "$@" >> "$DOCKER_ARGS_FILE"; }
  DOCKER=record_docker_args
  create_registry_manifest "ghcr.io/o/image" "ghcr.io/o/image" >/dev/null 2>&1 || return 1
  cat "$DOCKER_ARGS_FILE"
}

@test "a retained runner version publishes only its own tag" {
  # recreate-manifests.yaml leaves FULL_VERSION empty when it asks for latest.
  local full_version
  for full_version in "2.339.0" ""; do
    run _publish_cell "2.339.0" "2.339.0" "$full_version" "ubuntu-2404" "true" "false"
    [ "$status" -eq 0 ]
    [ "$output" = "buildx
imagetools
create
-t
ghcr.io/o/image:2.339.0
ghcr.io/o/image:2.339.0-amd64
ghcr.io/o/image:2.339.0-arm64" ]

    run _publish_cell "2.339.0-dev" "2.339.0" "$full_version" "ubuntu-2404-dev" "false" "false"
    [ "$status" -eq 0 ]
    [ "$output" = "buildx
imagetools
create
-t
ghcr.io/o/image:2.339.0-dev
ghcr.io/o/image:2.339.0-dev-amd64
ghcr.io/o/image:2.339.0-dev-arm64" ]
  done
}

@test "the newest version publishes its own tag and its latest alias, no major tag" {
  local full_version
  for full_version in "2.339.1" ""; do
    run _publish_cell "2.339.1" "2.339.1" "$full_version" "ubuntu-2404" "true" "true"
    [ "$status" -eq 0 ]
    [ "$output" = "buildx
imagetools
create
-t
ghcr.io/o/image:2.339.1
-t
ghcr.io/o/image:latest
ghcr.io/o/image:2.339.1-amd64
ghcr.io/o/image:2.339.1-arm64" ]

    run _publish_cell "2.339.1-dev" "2.339.1" "$full_version" "ubuntu-2404-dev" "false" "true"
    [ "$status" -eq 0 ]
    [ "$output" = "buildx
imagetools
create
-t
ghcr.io/o/image:2.339.1-dev
-t
ghcr.io/o/image:latest-ubuntu-2404-dev
ghcr.io/o/image:2.339.1-dev-amd64
ghcr.io/o/image:2.339.1-dev-arm64" ]
  done

  # web-shell
  for full_version in "1.7.7" ""; do
    run _publish_cell "1.7.7-alpine" "1.7.7" "$full_version" "alpine" "false" "true"
    [ "$status" -eq 0 ]
    [ "$output" = "buildx
imagetools
create
-t
ghcr.io/o/image:1.7.7-alpine
-t
ghcr.io/o/image:latest-alpine
ghcr.io/o/image:1.7.7-alpine-amd64
ghcr.io/o/image:1.7.7-alpine-arm64" ]
  done
}

@test "postgres rolling major cell still gets the specific version tag" {
  # 18-alpine-vector rolling tag, FULL_VERSION 18.3-alpine -> add 18.3-alpine-vector
  export TAG="18-alpine-vector" VERSION="18" FULL_VERSION="18.3-alpine"
  export VARIANT="vector" IS_DEFAULT="false" IS_LATEST_VERSION="true"
  run _compute_tag_args "ghcr.io/o/postgres"
  [ "$status" -eq 0 ]
  [[ "$output" == *"-t ghcr.io/o/postgres:18.3-alpine-vector"* ]]
  [[ "$output" == *"-t ghcr.io/o/postgres:18-alpine-vector"* ]]
}
