#!/usr/bin/env bats

load "../test_helper"

setup() {
    setup_temp_dir
    export IS_FORK_PR="false"
}

teardown() {
    unset BUILDS VERIFICATION_BUILDS EVENT_NAME RUN_TESTS IS_FORK_PR GITHUB_ACTION_PATH GITHUB_OUTPUT SPLIT_BUILD_ENGINE_ROOT
    teardown_temp_dir
}

run_split_build_engine_step() {
    local builds="$1"
    local verification_builds="${2:-[]}"
    local script="$TEST_TEMP_DIR/split-build-engine.sh"
    yq -r '.runs.steps[] | select(.id == "split-build-engine") | .run' \
        "$PROJECT_ROOT/.github/actions/detect-containers/action.yaml" > "$script"

    export BUILDS="$builds"
    export VERIFICATION_BUILDS="$verification_builds"
    export EVENT_NAME="pull_request"
    export RUN_TESTS="false"
    export GITHUB_ACTION_PATH="$PROJECT_ROOT/.github/actions/detect-containers"
    export GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output"

    run bash -c 'cd "$1" && bash "$2"' _ "${SPLIT_BUILD_ENGINE_ROOT:-$PROJECT_ROOT}" "$script"
}

output_value() {
    local name="$1"
    sed -n "s/^${name}=//p" "$GITHUB_OUTPUT" | tail -1
}

add_e2e_config_fixture() {
    local container="$1"
    local flavor="${2:-}"

    mkdir -p "$TEST_TEMP_DIR/e2e-config-fixture/$container"
    {
        printf 'tests:\n  e2e:\n    enabled: true\n'
        [[ -z "$flavor" ]] || printf '    flavor: %s\n' "$flavor"
    } > "$TEST_TEMP_DIR/e2e-config-fixture/$container/variants.yaml"
    export SPLIT_BUILD_ENGINE_ROOT="$TEST_TEMP_DIR/e2e-config-fixture"
}

# Every real container is e2e-enabled, so the opt-in check needs its own one.
add_container_without_e2e_fixture() {
    local container="$1"

    mkdir -p "$TEST_TEMP_DIR/e2e-config-fixture/$container"
    printf 'versions:\n  - tag: 1.0-alpine\n' > "$TEST_TEMP_DIR/e2e-config-fixture/$container/variants.yaml"
    export SPLIT_BUILD_ENGINE_ROOT="$TEST_TEMP_DIR/e2e-config-fixture"
}

@test "deleting e2e filtering would stop an enabled changed container from running its latest Linux suite" {
    builds=$(jq -cn '
      [
        {"container":"sslh","version":"v2.3.1","tag":"v2.3.1-alpine","is_default":true,"is_latest_version":true,"os":"linux","runner":"ubuntu-latest"},
        {"container":"sslh","version":"v2.3.0","tag":"v2.3.0-alpine","is_default":false,"is_latest_version":false,"os":"linux","runner":"ubuntu-latest"},
        {"container":"sslh","version":"v2.3.1","tag":"v2.3.1-windows","is_default":false,"is_latest_version":true,"os":"windows","runner":"windows-latest"}
      ]')

    run_split_build_engine_step "$builds"

    [ "$status" -eq 0 ]
    e2e_builds=$(output_value e2e_builds)
    [ "$(echo "$e2e_builds" | jq 'length')" -eq 1 ]
    [ "$(echo "$e2e_builds" | jq -r '.[0].container')" = "sslh" ]
    [ "$(echo "$e2e_builds" | jq -r '.[0].tag')" = "v2.3.1-alpine" ]
}

@test "deleting the e2e opt-in check would run a non-enabled container's suite" {
    add_container_without_e2e_fixture no-e2e
    builds=$(jq -cn '
      [
        {"container":"no-e2e","version":"1.0","tag":"1.0-alpine","is_default":true,"is_latest_version":true,"os":"linux","runner":"ubuntu-latest"}
      ]')

    run_split_build_engine_step "$builds"

    [ "$status" -eq 0 ]
    e2e_builds=$(output_value e2e_builds)
    [ "$e2e_builds" = "[]" ]
}

@test "deleting the cell dedupe would run the same e2e variant twice for mixed source and test changes" {
    build=$(jq -cn '
      {"container":"sslh","version":"v2.3.1","tag":"v2.3.1-alpine","is_default":true,"is_latest_version":true,"os":"linux","runner":"ubuntu-latest"}')

    run_split_build_engine_step "[$build]" "[$build]"

    [ "$status" -eq 0 ]
    [ "$(output_value bake_builds)" != "[]" ]
    [ "$(output_value matrix_builds)" = "[]" ]
    e2e_builds=$(output_value e2e_builds)
    [ "$(echo "$e2e_builds" | jq 'length')" -eq 1 ]
    [ "$(echo "$e2e_builds" | jq -r '.[0].container + ":" + .[0].tag')" = "sslh:v2.3.1-alpine" ]
}

@test "deleting production isolation would schedule bake or matrix builds for a verification-only change" {
    verification_builds=$(jq -cn '
      [
        {"container":"sslh","version":"v2.3.1","tag":"v2.3.1-alpine","is_default":true,"is_latest_version":true,"os":"linux","runner":"ubuntu-latest"}
      ]')

    run_split_build_engine_step "[]" "$verification_builds"

    [ "$status" -eq 0 ]
    [ "$(output_value bake_builds)" = "[]" ]
    [ "$(output_value matrix_builds)" = "[]" ]
    [ "$(echo "$(output_value e2e_builds)" | jq 'length')" -eq 1 ]
}

@test "deleting the e2e opt-in check would run a verification-only non-enabled container" {
    add_container_without_e2e_fixture no-e2e
    verification_builds=$(jq -cn '
      [
        {"container":"no-e2e","version":"1.0","tag":"1.0-alpine","is_default":true,"is_latest_version":true,"os":"linux","runner":"ubuntu-latest"}
      ]')

    run_split_build_engine_step "[]" "$verification_builds"

    [ "$status" -eq 0 ]
    [ "$(output_value bake_builds)" = "[]" ]
    [ "$(output_value matrix_builds)" = "[]" ]
    [ "$(output_value e2e_builds)" = "[]" ]
}

@test "a declared e2e flavor selects exactly its matching latest Linux cell" {
    # Regression lock for tests.e2e.flavor: full contains every extension, so it
    # is a superset check rather than seven flavor-specific e2e jobs.
    add_e2e_config_fixture postgres full
    builds=$(jq -cn '
      [
        {"container":"postgres","tag":"18-alpine","flavor":"base","is_latest_version":true,"os":"linux"},
        {"container":"postgres","tag":"18-vector-alpine","flavor":"vector","is_latest_version":true,"os":"linux"},
        {"container":"postgres","tag":"18-full-alpine","flavor":"full","is_latest_version":true,"os":"linux"},
        {"container":"postgres","tag":"17-full-alpine","flavor":"full","is_latest_version":false,"os":"linux"}
      ]')

    run_split_build_engine_step "$builds"

    [ "$status" -eq 0 ]
    e2e_builds=$(output_value e2e_builds)
    [ "$(echo "$e2e_builds" | jq 'length')" -eq 1 ]
    [ "$(echo "$e2e_builds" | jq -r '.[0].flavor')" = "full" ]
    [ "$(echo "$e2e_builds" | jq -r '.[0].tag')" = "18-full-alpine" ]
}

@test "an e2e container without a declared flavor retains every eligible cell" {
    # Regression lock for backwards compatibility: without tests.e2e.flavor,
    # selection remains the existing latest-version non-Windows behavior.
    add_e2e_config_fixture unscoped
    builds=$(jq -cn '
      [
        {"container":"unscoped","tag":"2-base","flavor":"base","is_latest_version":true,"os":"linux"},
        {"container":"unscoped","tag":"2-full","flavor":"full","is_latest_version":true,"os":"linux"},
        {"container":"unscoped","tag":"2-windows","flavor":"full","is_latest_version":true,"os":"windows"},
        {"container":"unscoped","tag":"1-full","flavor":"full","is_latest_version":false,"os":"linux"}
      ]')

    run_split_build_engine_step "$builds"

    [ "$status" -eq 0 ]
    e2e_builds=$(output_value e2e_builds)
    [ "$(echo "$e2e_builds" | jq 'length')" -eq 2 ]
    [ "$(echo "$e2e_builds" | jq -r '.[].tag' | sort | tr '\n' ' ')" = "2-base 2-full " ]
}

@test "a declared e2e flavor with no matching latest cell errors instead of silently selecting none" {
    # Regression lock for the fail-closed configuration contract.
    add_e2e_config_fixture postgres full
    builds=$(jq -cn '
      [
        {"container":"postgres","tag":"18-alpine","flavor":"base","is_latest_version":true,"os":"linux"},
        {"container":"postgres","tag":"18-vector-alpine","flavor":"vector","is_latest_version":true,"os":"linux"}
      ]')

    run_split_build_engine_step "$builds"

    [ "$status" -ne 0 ]
    [[ "$output" == *"declares tests.e2e.flavor=full"* ]]
}

# _lists <jq change to a push>: runs the step with the environment that the action gives
# it, and prints the cells of the two lists, as <bake> / <matrix>.
_lists() {
    local action="$PROJECT_ROOT/.github/actions/detect-containers/action.yaml" at="$TEST_TEMP_DIR"
    yq -r '.runs.steps[] | select(.id == "split-build-engine") | .run' "$action" > "$at/split"
    yq -o=json '.runs.steps[] | select(.id == "split-build-engine") | .env' "$action" \
        | jq -c --arg builds "$PUBLISHED_BUILDS" --argjson context "$(jq -cn '{github: {event_name: "push", repository: "me/repo", event: {}},
            inputs: {run_tests: "false", build_all_retained: "false"}}' | jq -c "$1")" '
            {text: (to_entries | map("\(.key)=\(.value)\u0000") | add),
             context: ($context + {steps: {"expand-variants": {outputs: {builds: $builds}}, "expand-verification-variants": {outputs: {}}}})}' \
        | python3 "$TESTS_DIR/gha_expression.py" render | sed -z '/^\n$/d' > "$at/env"
    : > "$at/output"
    (
        local -a given
        mapfile -d '' -t given < "$at/env"
        cd "$PROJECT_ROOT" && env "${given[@]}" GITHUB_OUTPUT="$at/output" \
            GITHUB_ACTION_PATH="$PROJECT_ROOT/.github/actions/detect-containers" bash "$at/split" > /dev/null
    ) || return 1
    for list in bake_builds matrix_builds; do
        sed -n "s/^$list=//p" "$at/output" | jq -r 'map(.tag) | join(" ")'
    done | paste -sd/
}

# The latest and an older version of two containers, and a Windows image.
PUBLISHED_BUILDS='[{"container":"php","tag":"8","os":"linux","is_latest_version":true},{"container":"php","tag":"7","os":"linux","is_latest_version":false},
    {"container":"github-runner","tag":"2","os":"linux","is_latest_version":true},{"container":"github-runner","tag":"1","os":"linux","is_latest_version":false},
    {"container":"github-runner","tag":"1-windows","os":"windows","is_latest_version":false}]'

@test "in a push, the weekly rebuild and a manual run, the matrix has no Linux image" {
    local change
    for change in . '.github.event_name = "workflow_dispatch" | .inputs.build_all_retained = "true"' \
        '.github.event_name = "workflow_dispatch"' '.github.event_name = "workflow_dispatch" | .inputs.run_tests = "true"'; do
        [ "$(_lists "$change")" = '8 7 2 1/1-windows' ]
    done
    # A pull request from the repository, too.
    [ "$(_lists '.github |= (.event_name = "pull_request" | .event.pull_request.head.repo.full_name = "me/repo")')" = '8 7 2 1/1-windows' ]
}

@test "in a pull request from a fork, and in one with run_tests, every image is in the matrix" {
    [ "$(_lists '.github |= (.event_name = "pull_request" | .event.pull_request.head.repo.full_name = "other/repo")')" = '/8 7 2 1 1-windows' ]
    [ "$(_lists '.github |= (.event_name = "pull_request" | .event.pull_request.head.repo.full_name = "me/repo") | .inputs.run_tests = "true"')" = '/8 7 2 1 1-windows' ]
}
