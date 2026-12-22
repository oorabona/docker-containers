#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
    TEST_DIR=$(mktemp -d)
    ORIG_DIR="$PWD"
    cd "$TEST_DIR" || exit 1

    source "$ORIG_DIR/helpers/variant-utils.sh"
    source "$ORIG_DIR/helpers/container-scopes.sh"

    create_postgres_variants "postgres"
    create_debian_variants "debian"
}

teardown() {
    cd "$ORIG_DIR" || true
    rm -rf "$TEST_DIR"
}

create_postgres_variants() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/variants.yaml" <<'YAML'
build:
  base_suffix: "-alpine"
  requires_extensions: true

versions:
  - tag: "18"
    variants:
      - name: base
        suffix: ""
        flavor: base
        default: true
      - name: full
        suffix: "-full"
        flavor: full
  - tag: "17"
    variants:
      - name: base
        suffix: ""
        flavor: base
        default: true
      - name: full
        suffix: "-full"
        flavor: full
YAML
}

create_debian_variants() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/variants.yaml" <<'YAML'
build:
  base_suffix: ""

versions:
  - tag: "12"
    variants:
      - name: bookworm
        suffix: ""
        flavor: base
        default: true
      - name: slim
        suffix: "-slim"
        flavor: slim
YAML
}

normalize_json() {
    jq -S -c . <<< "$1"
}

@test "version recovery batch merges disjoint container scopes" {
    mkdir -p fragments
    jq -n '{"postgres":{"versions":"17"}}' > fragments/ver-postgres.json
    jq -n '{"debian":{}}' > fragments/ver-debian.json

    run jq -s -c 'reduce .[] as $o ({}; . * $o)' fragments/ver-*.json

    [ "$status" -eq 0 ]
    expected='{"postgres":{"versions":"17"},"debian":{}}'
    [ "$(normalize_json "$output")" = "$(normalize_json "$expected")" ]
    [ "$(jq 'length' <<< "$output")" -eq 2 ]
}

@test "dependency recovery batch merges disjoint container scopes" {
    mkdir -p fragments
    jq -n '{"postgres":{"flavors":"full","extensions":"pgvector"}}' > fragments/dep-postgres.json
    jq -n '{"debian":{}}' > fragments/dep-debian.json

    run jq -s -c 'reduce .[] as $o ({}; . * $o)' fragments/dep-*.json

    [ "$status" -eq 0 ]
    expected='{"postgres":{"flavors":"full","extensions":"pgvector"},"debian":{}}'
    [ "$(normalize_json "$output")" = "$(normalize_json "$expected")" ]
    [ "$(jq 'length' <<< "$output")" -eq 2 ]
}

@test "version and dependency recovery scopes stay source separated for same container" {
    mkdir -p recovery-scopes-version recovery-scopes-dependency
    jq -n '{"postgres":{"versions":"17"}}' > recovery-scopes-version/ver-postgres.json
    jq -n '{"postgres":{"flavors":"full","extensions":"pgvector"}}' > recovery-scopes-dependency/dep-postgres.json

    run jq -s -c 'reduce .[] as $o ({}; . * $o)' recovery-scopes-version/ver-*.json
    [ "$status" -eq 0 ]
    version_scopes="$output"

    run jq -s -c 'reduce .[] as $o ({}; . * $o)' recovery-scopes-dependency/dep-*.json
    [ "$status" -eq 0 ]
    dependency_scopes="$output"

    [ "$(normalize_json "$version_scopes")" = "$(normalize_json '{"postgres":{"versions":"17"}}')" ]
    [ "$(normalize_json "$dependency_scopes")" = "$(normalize_json '{"postgres":{"flavors":"full","extensions":"pgvector"}}')" ]
    [ "$(jq -r '.postgres | keys | sort | join(",")' <<< "$version_scopes")" = "versions" ]
    [ "$(jq -r '.postgres | keys | sort | join(",")' <<< "$dependency_scopes")" = "extensions,flavors" ]
}

@test "empty object container_scopes normalizes to empty string" {
    run --separate-stderr normalize_container_scopes '{}'

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "container_scopes map applies per-container versions and leaves unscoped containers unfiltered" {
    scopes=$(normalize_container_scopes '{"postgres":{"versions":"17"},"debian":{}}')

    run --separate-stderr expand_variants_for_containers \
        '["postgres","debian"]' \
        '{"postgres":"18","debian":"12"}' \
        '{"postgres":false,"debian":false}' \
        "$scopes" \
        "" \
        "" \
        ""

    [ "$status" -eq 0 ]
    [ "$(jq -r '[.[] | select(.container == "postgres") | .version] | unique | join(",")' <<< "$output")" = "17" ]
    [ "$(jq '[.[] | select(.container == "debian")] | length' <<< "$output")" -eq 2 ]
    [ "$(jq -r '[.[] | select(.container == "debian") | .variant] | sort | join(",")' <<< "$output")" = "bookworm,slim" ]
}

@test "container_scopes map applies per-container flavor filter" {
    scopes=$(normalize_container_scopes '{"postgres":{"flavors":"full"}}')

    run --separate-stderr expand_variants_for_containers \
        '["postgres"]' \
        '{"postgres":"18"}' \
        '{"postgres":false}' \
        "$scopes" \
        "" \
        "" \
        ""

    [ "$status" -eq 0 ]
    [ "$(jq 'length' <<< "$output")" -eq 1 ]
    [ "$(jq -r '.[0].container' <<< "$output")" = "postgres" ]
    [ "$(jq -r '.[0].flavor' <<< "$output")" = "full" ]
}

_expand_scoped() {
    expand_variants_for_containers '["debian","postgres"]' '{"debian":"12","postgres":"18"}' \
        '{"debian":false,"postgres":false}' "$1" "" "" ""
}

@test "container_scopes rejects a version or flavor filter that matches no build cell" {
    run --separate-stderr _expand_scoped '{"debian":{},"postgres":{"versions":"9.9"}}'
    [ "$status" -eq 1 ]
    [[ "$stderr" == *'::error::container_scopes: the versions/flavors filter of postgres matches no build cell'* ]]

    run --separate-stderr _expand_scoped '{"debian":{},"postgres":{"flavors":"missing"}}'
    [ "$status" -eq 1 ]
    [[ "$stderr" == *'::error::container_scopes: the versions/flavors filter of postgres matches no build cell'* ]]
}

@test "container_scopes accepts an extensions-only entry as an unfiltered container" {
    run --separate-stderr _expand_scoped '{"debian":{},"postgres":{"extensions":"vector"}}'
    [ "$status" -eq 0 ]
    [ "$(jq -r '[.[].container] | unique | join(" ")' <<< "$output")" = "debian postgres" ]
}

@test "container_scopes rejects invalid container keys" {
    scopes=$(normalize_container_scopes '{"nonexistent":{}}')

    run --separate-stderr validate_container_scope_keys "$scopes" $'postgres\ndebian'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"nonexistent"* ]]
}

@test "container_scopes rejects regex-like container keys" {
    run --separate-stderr validate_container_scope_keys '{"post.*":{}}' $'postgres\ndebian'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"post.*"* ]]
}

@test "container_scopes rejects keys containing newlines" {
    run --separate-stderr validate_container_scope_keys '{"postgres\ndebian":{"versions":"17"}}' $'postgres\ndebian'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"postgres"* ]]
    [[ "$stderr" == *"debian"* ]]
}

@test "container_scopes rejects keys containing control characters" {
    run --separate-stderr validate_container_scope_keys '{"postgres\u0001":{"versions":"17"}}' $'postgres\ndebian'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"postgres"* ]]
}

@test "container_scopes accepts valid multiple container keys" {
    run --separate-stderr validate_container_scope_keys '{"postgres":{"versions":"17"},"debian":{}}' $'postgres\ndebian'

    [ "$status" -eq 0 ]
}

@test "container_scopes rejects malformed JSON with workflow error annotation" {
    run --separate-stderr normalize_container_scopes '{"postgres":'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"::error::container_scopes"* ]]
}

@test "container_scopes rejects an unknown per-container property" {
    # Catches: accepting unknown properties makes this scope a pass-all map.
    run --separate-stderr normalize_container_scopes '{"terraform":{"flavours":"aws"}}'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"flavours"* ]]
    [[ "$stderr" == *"terraform"* ]]
}

@test "container_scopes accepts the documented extensions property" {
    run --separate-stderr normalize_container_scopes '{"postgres":{"extensions":"pgvector"}}'

    [ "$status" -eq 0 ]
    [ "$(normalize_json "$output")" = "$(normalize_json '{"postgres":{"extensions":"pgvector"}}')" ]
}

@test "container_scopes rejects an empty CSV element" {
    run --separate-stderr normalize_container_scopes '{"terraform":{"flavors":"aws,"}}'

    [ "$status" -ne 0 ]
    [[ "$stderr" == *"flavors"* ]]
    [[ "$stderr" == *"terraform"* ]]
    [[ "$stderr" == *"empty CSV element"* ]]
}

@test "container_scopes names every wrong-typed field and a non-object container value" {
    # Catches: evaluating split/to_entries in an `as` binding before the
    # diagnostic branch, which returned only the generic schema error.
    local input field
    for input in \
        '{"terraform":{"versions":42}}' \
        '{"terraform":{"flavors":42}}' \
        '{"terraform":{"extensions":42}}' \
        '{"terraform":42}'; do
        run --separate-stderr normalize_container_scopes "$input"

        [ "$status" -ne 0 ]
        [[ "$stderr" == *"terraform"* ]]
        if [[ "$input" == *'":42}}'* ]]; then
            field=$(jq -r '.terraform | keys[0]' <<< "$input")
            [[ "$stderr" == *"$field"* ]]
            [[ "$stderr" == *"must be a string"* ]]
        else
            [[ "$stderr" == *"must be an object"* ]]
        fi
        [[ "$stderr" != *"must be a valid JSON object whose values are objects"* ]]
    done
}

@test "empty object container_scopes preserves legacy global scope_versions filtering" {
    scopes=$(normalize_container_scopes '{}')
    [ -z "$scopes" ]

    run --separate-stderr container_scope_keys "$scopes"
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    all_postgres=$(list_container_builds "postgres" "18" "true")
    expected=$(filter_builds_by_version_flavor_scope "$all_postgres" "17" "")

    run --separate-stderr expand_variants_for_containers \
        '["postgres"]' \
        '{"postgres":"18"}' \
        '{"postgres":false}' \
        "$scopes" \
        "17" \
        "" \
        ""

    [ "$status" -eq 0 ]
    [ "$(normalize_json "$output")" = "$(normalize_json "$expected")" ]
}

@test "empty container_scopes preserves legacy global scope_versions filtering" {
    all_postgres=$(list_container_builds "postgres" "18" "true")
    expected=$(filter_builds_by_version_flavor_scope "$all_postgres" "17" "")

    run --separate-stderr expand_variants_for_containers \
        '["postgres"]' \
        '{"postgres":"18"}' \
        '{"postgres":false}' \
        "" \
        "17" \
        "" \
        ""

    [ "$status" -eq 0 ]
    [ "$(normalize_json "$output")" = "$(normalize_json "$expected")" ]
}

@test "empty container_scopes and empty scopes preserve unfiltered legacy matrix" {
    postgres_builds=$(list_container_builds "postgres" "18" "true")
    debian_builds=$(list_container_builds "debian" "12" "false")
    expected=$(jq -c --argjson pg "$postgres_builds" --argjson deb "$debian_builds" '$pg + $deb' <<< '{}')

    run --separate-stderr expand_variants_for_containers \
        '["postgres","debian"]' \
        '{"postgres":"18","debian":"12"}' \
        '{"postgres":true,"debian":false}' \
        "" \
        "" \
        "" \
        ""

    [ "$status" -eq 0 ]
    [ "$(normalize_json "$output")" = "$(normalize_json "$expected")" ]
}

@test "exported scope filter retains its predicate across an exec boundary" {
    # Catches mutation: making _CONTAINER_SCOPE_FILTER_JQ readonly again leaves
    # the exported function without a jq program in a fresh bash process.
    local builds='[{"version":"1.16","flavor":"aws"},{"version":"1.16","flavor":"gcp"}]'

    run --separate-stderr bash -c '
        filter_builds_by_version_flavor_scope "$1" "" "aws"
    ' bash "$builds"

    [ "$status" -eq 0 ]
    [ "$(normalize_json "$output")" = "$(normalize_json '[{"version":"1.16","flavor":"aws"}]')" ]
}

@test "exported scope expansion retains its filter across an exec boundary" {
    # Catches mutation: making _CONTAINER_SCOPE_FILTER_JQ readonly again lets
    # an exported expansion return an empty successful build plan.
    run --separate-stderr bash -c '
        expand_variants_for_containers \
            "[\"postgres\"]" \
            "{\"postgres\":\"18\"}" \
            "{\"postgres\":false}" \
            "" \
            "" \
            "full" \
            ""
    ' bash

    [ "$status" -eq 0 ]
    [ "$(jq 'length' <<< "$output")" -eq 1 ]
    [ "$(jq -r '.[0].flavor' <<< "$output")" = "full" ]
}

@test "scope expansion returns a filter failure instead of an empty plan" {
    # Catches mutation: removing the guarded assignment below converts a
    # filter failure into a successful empty plan.
    run --separate-stderr bash -c '
        source "$1/helpers/variant-utils.sh"
        source "$1/helpers/container-scopes.sh"
        filter_builds_by_version_flavor_scope() {
            echo "forced filter failure" >&2
            return 70
        }
        expand_variants_for_containers \
            "[\"postgres\"]" \
            "{\"postgres\":\"18\"}" \
            "{\"postgres\":false}" \
            "" \
            "" \
            "full" \
            ""
    ' bash "$ORIG_DIR"

    [ "$status" -ne 0 ]
    [ -z "$output" ]
    [[ "$stderr" == *"forced filter failure"* ]]
    [[ "$stderr" == *"postgres"* ]]
}

@test "container scopes library is re-sourceable under set -euo pipefail" {
    # Catches mutation: making _CONTAINER_SCOPE_FILTER_JQ readonly again
    # aborts the second source before the trailing marker.
    run --separate-stderr bash -euo pipefail -c '
        source "$1"
        source "$1"
        echo RESOURCE-OK
    ' bash "$ORIG_DIR/helpers/container-scopes.sh"

    [ "$status" -eq 0 ]
    [ "$output" = "RESOURCE-OK" ]
}
