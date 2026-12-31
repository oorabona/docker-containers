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

# runs <job> <jq change to the context of a normal push>: prints true or false
runs() {
    local context condition
    context=$(jq -cn '{status: "success", github: {event_name: "push", repository: "me/repo"}, inputs: {},
        needs: {"detect-containers": {result: "success", outputs: {bake_builds: "[{\"container\":\"sslh\"}]", e2e_builds: "[{}]"}},
            "build-extensions": {result: "skipped"}, "merge-extension-manifests": {result: "skipped"}, "sync-base-images": {result: "success"},
            "bake-build-amd64": {result: "success"}, "bake-build-arm64": {result: "success"},
            "test-images-amd64": {result: "success"}, "test-images-arm64": {result: "success"}}}' | jq -c "$2")
    condition=$(jq -er --arg job "$1" '.jobs[$job].if' <<< "$WORKFLOW") || return 1
    python3 tests/gha_expression.py if "$condition" <<< "$context"
}

@test "the image test jobs start for a build that publishes, and only then" {
    local job
    for job in test-images-amd64 test-images-arm64; do
        [ "$(runs "$job" .)" = true ]
        [ "$(runs "$job" '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "force"}')" = true ]
        [ "$(runs "$job" '.inputs.dry_run = true')" = false ]
        [ "$(runs "$job" '.github.event_name = "pull_request"')" = false ]
        [ "$(runs "$job" '.inputs.rebuild = "sync"')" = false ]
        [ "$(runs "$job" '.needs."detect-containers".outputs.bake_builds = "[]"')" = false ]
        [ "$(runs "$job" '.needs."bake-build-amd64".result = "failure"')" = false ]
        [ "$(runs "$job" '.needs."bake-build-arm64".result = "failure"')" = false ]
        [ "$(runs "$job" '.status = "cancelled"')" = false ]
    done
}

@test "a pull request still tests its own images" {
    [ "$(runs e2e-test '.github.event_name = "pull_request" | .github.event.pull_request.head.repo.full_name = "me/repo"')" = true ]
}

@test "the merge runs whatever the image tests gave, except in a cancelled run" {
    # status is "failure" for a job whose needs contain a failed or cancelled one.
    [ "$(runs bake-merge .)" = true ]
    [ "$(runs bake-merge '.status = "failure" | .needs."test-images-amd64".result = "failure"')" = true ]
    [ "$(runs bake-merge '.status = "failure" | .needs."test-images-arm64".result = "cancelled"')" = true ]
    [ "$(runs bake-merge '.inputs.dry_run = true | .needs."test-images-amd64".result = "skipped" | .needs."test-images-arm64".result = "skipped"')" = true ]
    [ "$(runs bake-merge '.status = "cancelled"')" = false ]
}

@test "the merge waits for both image test jobs and reads the list of each" {
    [ "$(jq -c '.jobs."bake-merge".needs | map(select(startswith("test-images")))' <<< "$WORKFLOW")" = '["test-images-amd64","test-images-arm64"]' ]
    local arch machine
    while read -r arch machine; do
        jq -e --arg job "test-images-$arch" --arg machine "$machine" --arg arch "$arch" '.jobs[$job]
            | .needs as $needs | .["runs-on"] == $machine
            and (["bake-build-amd64", "bake-build-arm64"] - $needs == [])
            and .permissions == {contents: "read", packages: "read"}
            and .outputs.passed_cells == "${{ steps.test.outputs.passed_cells }}"
            and (.steps[] | select(.id == "test")
                | .run == "./scripts/test-pushed-images.sh \($arch)"
                and .env.PUSHED_CELLS == "${{ needs.bake-build-\($arch).outputs.pushed_cells }}")' <<< "$WORKFLOW" > /dev/null
    done <<'EOF'
amd64 ubuntu-latest
arm64 ubuntu-24.04-arm
EOF
}

# gate <results of jobs, JSON object>: runs the summary then build-gate. As on
# GitHub, the summary only sees the jobs of its own `needs`.
gate() {
    local context script
    context=$(jq -c --argjson results "$1" '{github: {}, env: {DRY_RUN: "false"},
        needs: (.jobs.summary.needs | map({(.): {result: ($results[.] // "success"),
            outputs: (if . == "detect-containers" then {count: "1", containers: "[\"sslh\"]"} else {} end)}}) | add)}' <<< "$WORKFLOW")
    script=$(jq -c --argjson context "$context" '{context: $context,
        text: (.jobs.summary.steps[] | select(.id == "summary") | .run)}' <<< "$WORKFLOW" \
        | python3 tests/gha_expression.py render)
    : > "$TEST_TEMP_DIR/output"
    (cd "$TEST_TEMP_DIR" && GITHUB_OUTPUT=output GITHUB_STEP_SUMMARY=summary bash -e -c "$script") > "$TEST_TEMP_DIR/log" 2>&1 \
        || { cat "$TEST_TEMP_DIR/log"; return 90; }
    SUMMARY_RESULT=success BUILD_FAILED=$(sed -n 's/^build_failed=//p' "$TEST_TEMP_DIR/output") \
        run bash -e -c "$(jq -r '.jobs."build-gate".steps[0].run' <<< "$WORKFLOW")"
}

@test "build-gate fails when an image test failed or was stopped, even with a green or skipped merge" {
    local arch result merge
    gate '{}'
    [ "$status" -eq 0 ]
    for arch in amd64 arm64; do
        for result in failure cancelled; do
            for merge in success skipped; do
                gate "{\"test-images-$arch\":\"$result\",\"bake-merge\":\"$merge\"}"
                [ "$status" -eq 1 ]
                [[ "$output" == *"build-gate FAIL"* ]]
            done
        done
    done
    # Nothing to test, as in a pull request.
    gate '{"test-images-amd64":"skipped","test-images-arm64":"skipped","bake-merge":"skipped"}'
    [ "$status" -eq 0 ]
}
