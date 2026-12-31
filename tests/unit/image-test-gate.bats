#!/usr/bin/env bats
# What auto-build.yaml does with the result of the image test jobs: which jobs run,
# and the verdict of build-gate. The conditions and the scripts are the ones of the
# workflow, evaluated by tests/gha_expression.py.

load "../test_helper"

setup() {
    setup_temp_dir
    cd "$PROJECT_ROOT" || return 1
    WORKFLOW=$(yq -o=json .github/workflows/auto-build.yaml)
}

teardown() {
    teardown_temp_dir
}

# runs <job> <jq change to the context of a normal push>: prints true or false.
# As on GitHub, a job sees only the results of its own `needs`.
runs() {
    local context condition
    context=$(jq -cn '{status: "success", github: {event_name: "push", repository: "me/repo"}, inputs: {},
        needs: {"detect-containers": {result: "success", outputs: {bake_builds: "[{\"container\":\"sslh\"}]", e2e_builds: "[{}]"}},
            "build-extensions": {result: "skipped"}, "merge-extension-manifests": {result: "skipped"}, "sync-base-images": {result: "success"},
            "bake-build-amd64": {result: "success"}, "bake-build-arm64": {result: "success"},
            "test-images-amd64": {result: "success"}, "test-images-arm64": {result: "success"}}}' | jq -c "$2")
    context=$(jq -c --argjson needs "$(jq -c --arg job "$1" '.jobs[$job].needs' <<< "$WORKFLOW")" \
        '.needs |= with_entries(select(.key as $key | $needs | index($key)))' <<< "$context") || return 1
    condition=$(jq -er --arg job "$1" '.jobs[$job].if' <<< "$WORKFLOW") || return 1
    python3 tests/gha_expression.py if "$condition" <<< "$context"
}

@test "the image test jobs start for a build that publishes, and only then" {
    local job
    for job in test-images-amd64 test-images-arm64; do
        [ "$(runs "$job" .)" = true ]
        [ "$(runs "$job" '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "force"}')" = true ]
        [ "$(runs "$job" '.github.event_name = "workflow_dispatch" | .inputs.dry_run = true')" = false ]
        [ "$(runs "$job" '.github.event_name = "pull_request"')" = false ]
        [ "$(runs "$job" '.inputs.rebuild = "sync"')" = false ]
        [ "$(runs "$job" '.needs."detect-containers".outputs.bake_builds = "[]"')" = false ]
        [ "$(runs "$job" '.needs."bake-build-amd64".result = "failure"')" = false ]
        [ "$(runs "$job" '.needs."bake-build-arm64".result = "failure"')" = false ]
        [ "$(runs "$job" '.status = "cancelled"')" = false ]
    done
}

@test "the merge runs whatever the image tests gave, except in a cancelled run" {
    # status is "failure" for a job whose needs contain a failed or cancelled one.
    [ "$(runs bake-merge .)" = true ]
    local arch result event
    for arch in amd64 arm64; do
        for result in failure cancelled; do
            for event in '.github.event_name = "push"' \
                '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "changed"}'; do
                [ "$(runs bake-merge "$event | .status = \"failure\" | .needs.\"test-images-$arch\".result = \"$result\"")" = true ]
            done
        done
    done
    [ "$(runs bake-merge '.inputs.dry_run = true | .needs."test-images-amd64".result = "skipped" | .needs."test-images-arm64".result = "skipped"')" = true ]
    [ "$(runs bake-merge '.status = "cancelled"')" = false ]
}

@test "the merge waits for both image test jobs and reads the list of each" {
    [ "$(jq -c '.jobs."bake-merge".needs | map(select(startswith("test-images"))) | sort' <<< "$WORKFLOW")" = '["test-images-amd64","test-images-arm64"]' ]
    local arch machine step cells
    while read -r arch machine; do
        jq -e --arg job "test-images-$arch" --arg machine "$machine" --arg arch "$arch" '.jobs[$job]
            | .needs as $needs | .["runs-on"] == $machine
            and (["bake-build-amd64", "bake-build-arm64"] - $needs == [])
            and .permissions == {contents: "read", packages: "read"}
            and .outputs.passed_cells == "${{ steps.test.outputs.passed_cells }}"
            ' <<< "$WORKFLOW" > /dev/null
        # The step tests the list of its own architecture.
        mkdir -p "$TEST_TEMP_DIR/scripts"
        printf '%s\n' '#!/bin/sh' 'echo "$* $PUSHED_CELLS"' > "$TEST_TEMP_DIR/scripts/test-pushed-images.sh"
        chmod +x "$TEST_TEMP_DIR/scripts/test-pushed-images.sh"
        step=$(jq -c --arg job "test-images-$arch" '.jobs[$job].steps[] | select(.id == "test")' <<< "$WORKFLOW")
        cells=$(jq -c '{text: .env.PUSHED_CELLS, context: {needs: {
            "bake-build-amd64": {outputs: {pushed_cells: "cells of amd64"}},
            "bake-build-arm64": {outputs: {pushed_cells: "cells of arm64"}}}}}' <<< "$step" | python3 tests/gha_expression.py render)
        [ "$(cd "$TEST_TEMP_DIR" && PUSHED_CELLS="$cells" bash -e -c "$(jq -r .run <<< "$step")")" = "$arch cells of $arch" ]
    done <<'EOF'
amd64 ubuntu-latest
arm64 ubuntu-24.04-arm
EOF
}

# gate <results of jobs, JSON object>: runs the summary then build-gate, if their
# conditions allow it. As on GitHub, the summary only sees the jobs of its own
# `needs`, and build-gate only what the summary declares in its outputs.
gate() {
    local context script outputs gate_env job
    context=$(jq -c --argjson results "$1" '{github: {}, env: {DRY_RUN: "false"},
        status: (if any($results[]; . == "failure" or . == "cancelled") then "failure" else "success" end),
        needs: (.jobs.summary.needs | map({(.): {result: ($results[.] // "success"),
            outputs: (if . == "detect-containers" then {count: "1", containers: "[\"sslh\"]"} else {} end)}}) | add)}' <<< "$WORKFLOW")
    for job in summary build-gate; do
        [ "$(python3 tests/gha_expression.py if "$(jq -r --arg job "$job" '.jobs[$job].if // ""' <<< "$WORKFLOW")" <<< "$context")" = true ] \
            || { echo "$job does not run"; return 91; }
    done
    script=$(jq -c --argjson context "$context" '{context: $context,
        text: (.jobs.summary.steps[] | select(.id == "summary") | .run)}' <<< "$WORKFLOW" \
        | python3 tests/gha_expression.py render)
    : > "$TEST_TEMP_DIR/output"
    (cd "$TEST_TEMP_DIR" && GITHUB_OUTPUT=output GITHUB_STEP_SUMMARY=summary bash -e -c "$script") > "$TEST_TEMP_DIR/log" 2>&1 \
        || { cat "$TEST_TEMP_DIR/log"; return 90; }
    outputs=$(jq -c --rawfile written "$TEST_TEMP_DIR/output" '{text: (.jobs.summary.outputs | tojson), context: {steps: {summary: {outputs:
        ($written | split("\n") | map(select(test("^[a-z_]+=")) | capture("^(?<key>[a-z_]+)=(?<value>.*)$")) | from_entries)}}}}' <<< "$WORKFLOW" \
        | python3 tests/gha_expression.py render)
    gate_env=$(jq -c --argjson outputs "$outputs" '{text: (.jobs."build-gate".steps[0].env | tojson),
        context: {needs: (.jobs."build-gate".needs | map(select(. == "summary") | {(.): {result: "success", outputs: $outputs}}) | add)}}' <<< "$WORKFLOW" \
        | python3 tests/gha_expression.py render)
    mapfile -t gate_env < <(jq -r 'to_entries[] | "\(.key)=\(.value)"' <<< "$gate_env")
    run env "${gate_env[@]}" bash -e -c "$(jq -r '.jobs."build-gate".steps[0].run' <<< "$WORKFLOW")"
}

@test "build-gate fails when an image test failed or was stopped, even with a green or skipped merge" {
    local arch result merge matrix
    gate '{}'
    [ "$status" -eq 0 ]
    for arch in amd64 arm64; do
        for result in failure cancelled; do
            for merge in success skipped; do
                # A run that builds images on the bake path only skips the other one.
                for matrix in success skipped; do
                    gate "{\"test-images-$arch\":\"$result\",\"bake-merge\":\"$merge\",\"build-and-push\":\"$matrix\"}"
                    [ "$status" -eq 1 ]
                    [[ "$output" == *"build-gate FAIL"* ]]
                done
            done
        done
    done
    # Nothing to test, as in a pull request.
    gate '{"test-images-amd64":"skipped","test-images-arm64":"skipped","bake-merge":"skipped"}'
    [ "$status" -eq 0 ]
}
