#!/usr/bin/env bats
# Unit tests for helpers/bake-managed.sh: what goes to bake, and the names of the
# containers of the repository.

load "../test_helper"

setup() {
    export PROJECT_ROOT
    export HELPERS_DIR
    export BM="${HELPERS_DIR}/bake-managed.sh"
    export GITHUB_ACTIONS=""
    unset BAKE_MANAGED_CONTAINERS || true
    setup_temp_dir
}

teardown() {
    unset BAKE_MANAGED_CONTAINERS || true
    teardown_temp_dir
}

# Cells of the repository's containers and of one that no file names, of a latest and
# of older versions. Some do not say their system, or leave it empty.
_mixed_builds() {
    jq -cn '[
      {container: "github-runner", tag: "2-debian", os: "linux", flavor: "dev", is_latest_version: true},
      {container: "github-runner", tag: "1-debian", os: "linux", flavor: "dev", is_latest_version: false},
      {container: "github-runner", tag: "2-windows", os: "windows", is_latest_version: true},
      {container: "php", tag: "8", is_latest_version: true},
      {container: "php", tag: "7", is_latest_version: false},
      {container: "postgres", tag: "17", os: "linux", is_latest_version: false},
      {container: "unheard-of", tag: "3", os: "linux", is_latest_version: true},
      {container: "unheard-of", tag: "2", os: "", is_latest_version: false},
      {container: "unheard-of", tag: "1-windows", os: "windows", is_latest_version: false},
      {container: "web-shell", tag: "1", os: "linux"}]'
}

# The cells of a partition, in order.
_cells_of() {
    jq -r --arg side "$2" '.[$side] | map("\(.container):\(.tag)") | join(" ")' <<< "$1"
}

@test "every Linux cell goes to bake, whatever its container and its version, and the Windows cells to the matrix" {
    local result
    source "$BM"
    result=$(partition_builds "$(_mixed_builds)")
    [ "$(_cells_of "$result" bake)" = "github-runner:2-debian github-runner:1-debian php:8 php:7 postgres:17 unheard-of:3 unheard-of:2 web-shell:1" ]
    [ "$(_cells_of "$result" matrix)" = "github-runner:2-windows unheard-of:1-windows" ]
    # The command line gives the same, and the cells keep their fields.
    [ "$(bash "$BM" partition "$(_mixed_builds)")" = "$result" ]
    [ "$(jq -c '.bake[1]' <<< "$result")" = '{"container":"github-runner","tag":"1-debian","os":"linux","flavor":"dev","is_latest_version":false}' ]
}

@test "the override of the names does not change what goes to bake" {
    source "$BM"
    [ "$(BAKE_MANAGED_CONTAINERS=php partition_builds "$(_mixed_builds)" | jq -c '.bake | length')" = 8 ]
}

@test "when the matrix is forced, every cell goes there" {
    local result
    source "$BM"
    result=$(partition_builds "$(_mixed_builds)" true)
    [ "$(jq -c .bake <<< "$result")" = '[]' ]
    [ "$(_cells_of "$result" matrix)" = "github-runner:2-debian github-runner:1-debian github-runner:2-windows php:8 php:7 postgres:17 unheard-of:3 unheard-of:2 unheard-of:1-windows web-shell:1" ]
}

@test "an empty list gives two empty partitions" {
    source "$BM"
    [ "$(partition_builds '[]')" = '{"bake":[],"matrix":[]}' ]
}

@test "an input that is not a list is refused" {
    local input
    source "$BM"
    for input in '{"not":"an array"}' '' 'no json'; do
        run partition_builds "$input"
        [ "$status" -eq 1 ]
        [[ "$output" == "::error::partition_builds: "* ]]
    done
}

@test "the names are those of the containers of the repository, a new one included" {
    mkdir -p "$TEST_TEMP_DIR/repo"/{helpers,debian,unheard-of,windows-only,docs}
    cp "$HELPERS_DIR"/*.sh "$TEST_TEMP_DIR/repo/helpers/"
    touch "$TEST_TEMP_DIR/repo"/{debian/Dockerfile,unheard-of/Dockerfile,windows-only/Dockerfile.windows,docs/README.md}
    # Wherever the caller is.
    cd /
    run bash -c 'source "$1/helpers/bake-managed.sh"; bake_managed_containers' _ "$TEST_TEMP_DIR/repo"
    [ "$status" -eq 0 ]
    [ "$output" = "debian unheard-of windows-only" ]

    # An empty override is none; one of spaces names nothing.
    [ "$(BAKE_MANAGED_CONTAINERS='' bash -c 'source "$1/helpers/bake-managed.sh"; bake_managed_containers' _ "$TEST_TEMP_DIR/repo")" = "debian unheard-of windows-only" ]
    [ "$(BAKE_MANAGED_CONTAINERS='php tor' bash -c 'source "$1/helpers/bake-managed.sh"; bake_managed_containers' _ "$TEST_TEMP_DIR/repo")" = "php tor" ]
    [ "$(BAKE_MANAGED_CONTAINERS='  ' bash -c 'source "$1/helpers/bake-managed.sh"; read -ra names <<< "$(bake_managed_containers)"; echo "${#names[@]}"' _ "$TEST_TEMP_DIR/repo")" = 0 ]
}

# Cells of PostgreSQL, of a latest and of older versions.
_postgres_builds() {
    jq -cn '["18", "17", "16"] | map({container: "postgres", os: "linux", tag: "\(.)-alpine", version: ., is_latest_version: (. == "18")})'
}

# ---------------------------------------------------------------------------
# _has_extension_pipeline detects containers with extensions/config.yaml.
# ---------------------------------------------------------------------------
@test "_has_extension_pipeline returns true for postgres and false for debian" {
    # shellcheck disable=SC1090
    source "$BM"

    run _has_extension_pipeline "postgres"
    [[ "$status" -eq 0 ]]

    run _has_extension_pipeline "debian"
    [[ "$status" -eq 1 ]]
}

# ---------------------------------------------------------------------------
# extension_containers_in returns sorted-unique extension/final-build
#         container lists from build-cell JSON.
# ---------------------------------------------------------------------------
@test "extension_containers_in returns postgres for mixed builds and empty for postgres-free builds" {
    # shellcheck disable=SC1090
    source "$BM"

    postgres_fixture=$(_postgres_builds)
    mixed_fixture=$(jq -cn --argjson pg "$postgres_fixture" '
      $pg + [
        {"container":"debian","os":"linux","tag":"bookworm-13.0.0","is_latest_version":true},
        {"container":"debian","os":"linux","tag":"bookworm-12.0.0","is_latest_version":false}
      ]')
    postgres_free_fixture=$(jq -cn '
      [
        {"container":"debian","os":"linux","tag":"bookworm-13.0.0","is_latest_version":true},
        {"container":"web-shell","os":"linux","tag":"alpine-2.0.0","is_latest_version":true}
      ]')

    extension_builds=$(extension_containers_in "$mixed_fixture" "any")
    [[ "$extension_builds" == '["postgres"]' ]]

    bake_final_builds=$(extension_containers_in "$mixed_fixture" "final")
    [[ "$bake_final_builds" == '["postgres"]' ]]

    extension_builds_empty=$(extension_containers_in "$postgres_free_fixture" "any")
    [[ "$extension_builds_empty" == '[]' ]]

    bake_final_builds_empty=$(extension_containers_in "$postgres_free_fixture" "final")
    [[ "$bake_final_builds_empty" == '[]' ]]
}
