#!/usr/bin/env bats
# What auto-build.yaml does with the result of the extension jobs, of the bake jobs
# and of the image test jobs: the lists of images, which jobs run, and the verdict of
# build-gate. The conditions and the scripts are the ones of the
# workflow, evaluated by tests/gha_expression.py.

load "../test_helper"
load "../bake_job"

setup() {
    setup_temp_dir
    cd "$PROJECT_ROOT" || return 1
    WORKFLOW=$(yq -o=json .github/workflows/auto-build.yaml)
}

teardown() {
    cd "$PROJECT_ROOT"
    teardown_temp_dir
}

# runs <job> <jq change to the context of a normal push>: prints true or false.
runs() {
    starts "$1" "$(jq -cn '{github: {event_name: "push", repository: "me/repo"}, inputs: {},
        needs: {"detect-containers": {result: "success", outputs: {bake_builds: "[{\"container\":\"detected\"}]", e2e_builds: "[{}]"}},
            "select-builds": {result: "success", outputs: {bake_builds: "[{\"container\":\"sslh\"}]"}},
            "build-extensions": {result: "skipped"}, "merge-extension-manifests": {result: "skipped"}, "sync-base-images": {result: "success"},
            "bake-build-amd64": {result: "success", outputs: {pushed_cells: "[{\"container\":\"sslh\"}]"}},
            "bake-build-arm64": {result: "success", outputs: {pushed_cells: "[{\"container\":\"sslh\"}]"}},
            "test-images-amd64": {result: "success"}, "test-images-arm64": {result: "success"}}}' | jq -c "$2")"
}

@test "a job whose condition names no status function does not start after a job that was skipped" {
    local result cancelled condition expected
    while read -r result cancelled condition expected; do
        [ "$(python3 tests/gha_expression.py starts "$(jq -cn --arg condition "$condition" '{needs: ["a", "b"], if: $condition}')" \
            <<< "{\"cancelled\":$cancelled,\"needs\":{\"a\":{\"result\":\"success\"},\"b\":{\"result\":\"$result\"},\"c\":{\"result\":\"failure\"}}}")" = "$expected" ] \
            || { echo "$result $cancelled $condition"; return 1; }
    done <<'EOF'
success false true true
skipped false true false
cancelled false true false
failure false true false
success true true false
skipped false always() true
skipped true always() true
skipped false !cancelled() true
cancelled false !cancelled() true
skipped true !cancelled() false
skipped false failure() false
failure false failure() true
EOF
    # A single job can be named without a list.
    [ "$(python3 tests/gha_expression.py starts '{"needs": "build", "if": "success()"}' \
        <<< '{"needs":{"build":{"result":"success"},"b":{"result":"failure"}}}')" = true ]
}

@test "the image test jobs start for a build that publishes, and only then" {
    local job
    for job in test-images-amd64 test-images-arm64; do
        [ "$(runs "$job" .)" = true ]
        [ "$(runs "$job" '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "force"}')" = true ]
        [ "$(runs "$job" '.github.event_name = "workflow_dispatch" | .inputs.dry_run = true')" = false ]
        [ "$(runs "$job" '.github.event_name = "pull_request"')" = false ]
        [ "$(runs "$job" '.inputs.rebuild = "sync"')" = false ]
        [ "$(runs "$job" '.needs."select-builds".outputs.bake_builds = "[]"')" = false ]
        [ "$(runs "$job" '.cancelled = true')" = false ]
    done
}

@test "an architecture with a list is tested after a red build of either one, and not without a list" {
    local arch red list stopped built
    for arch in amd64 arm64; do
        for red in amd64 arm64; do
            [ "$(runs "test-images-$arch" ".needs.\"bake-build-$red\".result = \"failure\"")" = true ]
            # A build that did not end gives no list to trust, whatever it says.
            for stopped in cancelled skipped; do
                [ "$(runs "test-images-$arch" ".needs.\"bake-build-$red\".result = \"$stopped\"")" = false ]
            done
        done
        [ "$(runs "test-images-$arch" '.needs."bake-build-amd64".result = "failure" | .needs."bake-build-arm64".result = "failure"')" = true ]
        # No output at all, an output never written, and an empty list.
        for list in 'del(.needs."bake-build-ARCH".outputs)' '.needs."bake-build-ARCH".outputs.pushed_cells = ""' \
            '.needs."bake-build-ARCH".outputs.pushed_cells = "[]"'; do
            for built in failure success; do
                [ "$(runs "test-images-$arch" ".needs.\"bake-build-$arch\".result = \"$built\" | ${list//ARCH/$arch}")" = false ]
                # The other architecture has its list.
                [ "$(runs "test-images-$([[ "$arch" == amd64 ]] && echo arm64 || echo amd64)" \
                    ".needs.\"bake-build-$arch\".result = \"$built\" | ${list//ARCH/$arch}")" = true ]
            done
        done
    done
}

@test "the merge runs after bake builds that ended, green or red, and only then" {
    local amd64 arm64 tests expected
    for amd64 in success failure cancelled skipped; do
        for arm64 in success failure cancelled skipped; do
            expected=true
            [[ "$amd64$arm64" != *cancelled* && "$amd64$arm64" != *skipped* ]] || expected=false
            # An architecture without a list has its tests skipped.
            for tests in 'success success' 'success skipped' 'skipped success' 'skipped skipped'; do
                [ "$(runs bake-merge ".needs.\"bake-build-amd64\".result = \"$amd64\"
                    | .needs.\"bake-build-arm64\".result = \"$arm64\" | .needs.\"test-images-amd64\".result = \"${tests% *}\"
                    | .needs.\"test-images-arm64\".result = \"${tests#* }\"")" = "$expected" ]
            done
        done
    done
    # Two green builds of a pull request published nothing.
    [ "$(runs bake-merge '.github.event_name = "pull_request" | .needs."test-images-amd64".result = "skipped" | .needs."test-images-arm64".result = "skipped"')" = false ]
}

@test "the signatures start after a red amd64 build" {
    [ "$(runs bake-attest '.needs."bake-build-amd64".result = "failure"')" = true ]
}

@test "a run cancelled before its end publishes no coverage checkpoint" {
    local push='.github = {event_name: "push", ref: "refs/heads/master"}'
    [ "$(runs publish-coverage-checkpoint "$push | .needs.\"bake-build-amd64\".result = \"failure\"")" = true ]
    [ "$(runs publish-coverage-checkpoint "$push | .cancelled = true")" = false ]
}

@test "the merge runs whatever the image tests gave, except in a cancelled run" {
    # status is "failure" for a job whose needs contain a failed or cancelled one.
    [ "$(runs bake-merge .)" = true ]
    local arch result event
    for arch in amd64 arm64; do
        for result in failure cancelled; do
            for event in '.github.event_name = "push"' \
                '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "changed"}'; do
                [ "$(runs bake-merge "$event | .needs.\"test-images-$arch\".result = \"$result\"")" = true ]
            done
        done
    done
    [ "$(runs bake-merge '.inputs.dry_run = true | .needs."test-images-amd64".result = "skipped" | .needs."test-images-arm64".result = "skipped"')" = true ]
    [ "$(runs bake-merge '.cancelled = true')" = false ]
}

# The two kinds of pull request whose images are all in the matrix.
PULL_REQUEST='.github.event_name = "pull_request" | .github.event.pull_request.number = 7
    | .needs."select-builds".outputs.matrix_builds = "[{\"container\":\"sslh\"}]" | .needs."build-and-push".result = "success"'
FORK="$PULL_REQUEST | .github.event.pull_request.head.repo.full_name = \"other/repo\""
WITH_TESTS="$PULL_REQUEST | .github.event.pull_request.head.repo.full_name = \"me/repo\" | .inputs.run_tests = true"

@test "a pull request builds the images of the matrix, and starts no job that writes a last tag" {
    local change job
    for change in "$PULL_REQUEST" "$FORK" "$WITH_TESTS"; do
        [ "$(runs build-and-push "$change")" = true ]
        for job in create-manifest bake-merge sync-registries; do
            [ "$(runs "$job" "$change | .needs.\"detect-containers\".outputs.builds_count = 1")" = false ]
        done
    done
    # After a push with the same lists, both jobs start.
    [ "$(runs create-manifest "$PULL_REQUEST | .github.event_name = \"push\"")" = true ]
    [ "$(runs bake-merge "$PULL_REQUEST | .github.event_name = \"push\"")" = true ]
}

@test "a copy run starts neither the bake plan, nor a bake build, nor the merge" {
    local job by_hand='.github.event_name = "workflow_dispatch" | .needs."bake-plan".result = "success"'
    for job in bake-plan bake-build-amd64 bake-build-arm64 bake-merge; do
        [ "$(runs "$job" "$by_hand | .inputs.rebuild = \"sync\"")" = false ]
        [ "$(runs "$job" "$by_hand | .inputs.rebuild = \"all\"")" = true ]
    done
}

@test "a pull request, and a run with a red build, start no scan of the bake images" {
    local arch
    [ "$(runs bake-trivy .)" = true ]
    [ "$(runs bake-trivy '.github.event_name = "pull_request"')" = false ]
    for arch in amd64 arm64; do
        [ "$(runs bake-trivy ".needs.\"bake-build-$arch\".result = \"failure\"")" = false ]
    done
}

@test "with run_tests, a base image runs its bats after a green amd64 build, and none after a red one" {
    local container flavor expected context given
    [ "$(runs bake-test '.inputs.run_tests = true')" = true ]
    # The build of the other architecture does not count.
    [ "$(runs bake-test '.inputs.run_tests = true | .needs."bake-build-arm64".result = "failure"')" = true ]
    [ "$(runs bake-test '.inputs.run_tests = true | .needs."bake-build-amd64".result = "failure"')" = false ]
    [ "$(runs bake-test .)" = false ]

    # The job itself, with a stand-in for docker and one for bats, which logs its call.
    mkdir -p "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/checkout/github-runner/tests" "$TEST_TEMP_DIR/checkout/sslh"
    cp -r helpers "$TEST_TEMP_DIR/checkout/"
    cp github-runner/tests/test-runner-linux.bats "$TEST_TEMP_DIR/checkout/github-runner/tests/"
    printf '%s\n' '#!/bin/sh' 'cat > /dev/null' > "$TEST_TEMP_DIR/bin/docker"
    printf '%s\n' '#!/bin/sh' 'echo "bats $*" >> "$BATS_CALLS"' > "$TEST_TEMP_DIR/bin/bats"
    chmod +x "$TEST_TEMP_DIR/bin"/*
    export BATS_CALLS="$TEST_TEMP_DIR/bats-calls"
    cd "$TEST_TEMP_DIR/checkout"
    while IFS='|' read -r container flavor expected; do
        : > "$BATS_CALLS"
        context=$(jq -cn --arg container "$container" --arg flavor "$flavor" '
            {container: $container, tag: "1", build_flavor: $flavor} as $build
            | {inputs: {run_tests: true}, secrets: {GITHUB_TOKEN: "token"}, matrix: {build: $build},
               github: {event_name: "workflow_dispatch", repository_owner: "me", actor: "me"},
               needs: {"detect-containers": {result: "success"}, "bake-build-amd64": {result: "success"},
                   "select-builds": {result: "success", outputs: {bake_builds: ([$build] | tojson)}}}}')
        given=$(PATH="$TEST_TEMP_DIR/bin:$PATH" play_job bake-test "$context")
        [ "$(jq -r .result <<< "$given")" = success ]
        [ "$(cat "$BATS_CALLS")" = "$expected" ]
    done <<'EOF'
github-runner|base|bats github-runner/tests/test-runner-linux.bats
github-runner||bats github-runner/tests/test-runner-linux.bats
github-runner|dev|
sslh||
EOF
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

# gate <results of jobs, JSON object> [<bake images to build>] [<inputs>]: runs the summary then build-gate, if their
# conditions allow it. A run with inputs is one started by hand, "pull_request" instead
# of inputs is a pull request, and the others are pushes.
# As on GitHub, the summary only sees the jobs of its own
# `needs`, and build-gate only what the summary declares in its outputs.
gate() {
    local context script outputs gate_env job builds='[{"container":"sslh"}]'
    [[ $# -lt 2 ]] || builds="$2"
    context=$(jq -c --argjson results "$1" --arg builds "$builds" --argjson inputs "${3:-null}" \
        '{github: {event_name: (if $inputs == "pull_request" then $inputs elif $inputs then "workflow_dispatch" else "push" end)},
        inputs: ($inputs | objects // {}), env: {DRY_RUN: "false"},
        needs: ({summary: {result: "success"}} + (.jobs.summary.needs | map({(.): {result: ($results[.] // "success"),
            outputs: (if . == "detect-containers" then {count: "1", containers: "[\"sslh\"]", bake_builds: "[{\"container\":\"detected\"}]"}
                elif . == "select-builds" then {bake_builds: $builds} else {} end)}}) | add))}' <<< "$WORKFLOW")
    for job in summary build-gate; do
        [ "$(starts "$job" "$context")" = true ] || { echo "$job does not run"; return 91; }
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

@test "build-gate fails when the bake plan or a bake build is not green, skipped included" {
    local job result inputs
    for inputs in null '{"rebuild":"changed","dry_run":false}' '"pull_request"'; do
        for job in bake-plan bake-build-amd64 bake-build-arm64; do
            for result in failure cancelled skipped; do
                gate "{\"$job\":\"$result\",\"build-and-push\":\"success\"}" '[{"container":"sslh"}]' "$inputs"
                [ "$status" -eq 1 ]
                [[ "$output" == *"build-gate FAIL"* ]]
            done
        done
    done
    # What a plan that failed, or that was skipped, leaves behind it.
    for result in failure skipped; do
        gate "{\"bake-plan\":\"$result\",\"bake-build-amd64\":\"skipped\",\"bake-build-arm64\":\"skipped\",
            \"test-images-amd64\":\"skipped\",\"test-images-arm64\":\"skipped\",\"bake-merge\":\"skipped\"}"
        [ "$status" -eq 1 ]
    done
}

@test "build-gate does not wait for a bake that the run does not have" {
    local builds none='{"bake-plan":"skipped","bake-build-amd64":"skipped","bake-build-arm64":"skipped",
        "test-images-amd64":"skipped","test-images-arm64":"skipped","bake-merge":"skipped"}'
    for builds in '[]' '' null; do
        gate "$none" "$builds"
        [ "$status" -eq 0 ]
    done
    # A copy of the registries has bake images in its list and builds none.
    gate "$none" '[{"container":"sslh"}]' '{"rebuild":"sync"}'
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# The lists of images of the run, after the extension jobs
# ---------------------------------------------------------------------------
LISTS="bake_builds matrix_builds bake_final_builds"
# The jobs that work on the images of a list.
BAKE_JOBS="bake-plan bake-build-amd64 bake-build-arm64 bake-test bake-trivy test-images-amd64 test-images-arm64 bake-merge bake-attest"
MATRIX_JOBS="build-and-push create-manifest"

# _selected <context>: the result of the job that computes the lists, then each list
# that the job gives. A cell that is, whole, one of the detection is <container>:<tag>,
# and any other is printed whole.
_selected() {
    play_job select-builds "$1" | jq -r --argjson context "$1" '($context.needs."detect-containers".outputs
            | (.bake_builds, .matrix_builds) |= fromjson) as $detected
        | def cells($given): map(. as $cell | if any($given[]; . == $cell) and .version then "\(.container):\(.tag)" else tojson end);
        [.result, (.outputs | map_values(fromjson)
            | (.bake_builds | cells($detected.bake_builds)), (.matrix_builds | cells($detected.matrix_builds)), .bake_final_builds
            | join(" "))] | join(" | ")'
}

@test "a failed or cancelled extension job takes the containers that have extensions off the three lists, and nothing else" {
    local job result
    # Two images of PostgreSQL in each list of cells.
    local two='.needs."detect-containers".outputs |= (.bake_builds |= (fromjson + [{container: "postgres", tag: "18-vector", version: "18"}] | tojson)
        | .matrix_builds |= (fromjson + [{container: "postgres", tag: "17-vector", version: "17"}] | tojson))'
    [ "$(_selected "$(run_context "$two")")" = \
        'success | openresty:new postgres:18 postgres:18-vector | openresty:old postgres:17 github-runner:3-windows-ltsc2022 postgres:17-vector | postgres' ]
    for job in plan-extension-legs build-extensions merge-extension-manifests; do
        for result in failure cancelled; do
            # The jobs after a red one are skipped, the jobs before it are green.
            [ "$(_selected "$(run_context "$two | .needs.\"$job\".result = \"$result\"
                | if \"$job\" == \"plan-extension-legs\" then .needs.\"build-extensions\".result = \"skipped\" else . end
                | if \"$job\" != \"merge-extension-manifests\" then .needs.\"merge-extension-manifests\".result = \"skipped\" else . end")")" = \
                'success | openresty:new | openresty:old github-runner:3-windows-ltsc2022 | ' ]
        done
    done
}

@test "the containers taken off the lists are those that the detection gives, and the other cells keep every character" {
    local cell given
    # A literal substitution, quotes, an encoded line break and a marker.
    cell=$(jq -cn '{container: "app", tag: "1", version: "1", note: "$(touch ran) `touch ran` \"a\" \u0027b\u0027\nbake_builds=[] %0A<<EOF"}')
    cd "$TEST_TEMP_DIR"
    given=$(play_job select-builds "$(run_context "$EXTENSION_FAILED" | jq -c --argjson cell "$cell" '
        .needs."detect-containers".outputs += {extension_builds: "[\"search\",\"graph db\"]", bake_final_builds: "[\"search\",\"postgres\",\"graph db\"]",
            bake_builds: ([$cell, {container: "search", tag: "1"}, {container: "postgres", tag: "18"}] | tojson),
            matrix_builds: ([{container: "graph db", tag: "1"}, $cell, {container: "research", tag: "1"}] | tojson)}')")
    [ "$(jq -r .result <<< "$given")" = success ]
    [ "$(jq -c '.outputs.bake_builds | fromjson' <<< "$given")" = "[$cell,{\"container\":\"postgres\",\"tag\":\"18\"}]" ]
    [ "$(jq -c '.outputs.matrix_builds | fromjson' <<< "$given")" = "[$cell,{\"container\":\"research\",\"tag\":\"1\"}]" ]
    [ "$(jq -r .outputs.bake_final_builds <<< "$given")" = '["postgres"]' ]
    [ ! -e ran ]
}

@test "without a failed extension job the lists are those of the detection" {
    local change skipped='.needs."build-extensions".result = "skipped" | .needs."merge-extension-manifests".result = "skipped"'
    local fork='.github.event_name = "pull_request" | .github.event.pull_request = {number: 1, head: {repo: {fork: true, full_name: "other/repo"}}}'
    # Green extensions, skip_extensions, and the pull request of a fork.
    for change in . "$skipped | .needs.\"plan-extension-legs\".result = \"skipped\" | .inputs.skip_extensions = true" \
        "$skipped | $fork"; do
        [ "$(_selected "$(run_context "$change")")" = \
            'success | openresty:new postgres:18 | openresty:old postgres:17 github-runner:3-windows-ltsc2022 | postgres' ]
    done
    # On a fork too, a plan that failed leaves PostgreSQL out.
    [ "$(_selected "$(run_context "$skipped | $fork | .needs.\"plan-extension-legs\".result = \"failure\"")")" = \
        'success | openresty:new | openresty:old github-runner:3-windows-ltsc2022 | ' ]
}

@test "the job of the lists fails, and gives none, when an input is absent or is not a list" {
    local list value change given
    for list in $LISTS extension_builds; do
        # Green extensions do not excuse an absent list.
        for change in . "$EXTENSION_FAILED"; do
            for value in '' null '{}' '"postgres"' '[' '[] []'; do
                given=$(play_job select-builds "$(run_context "$change" | jq -c --arg list "$list" --arg value "$value" \
                    '.needs."detect-containers".outputs[$list] = $value')")
                [ "$(jq -r '"\(.result) \(.outputs | map(select(. != "")) | length)"' <<< "$given")" = 'failure 0' ] \
                    || { echo "$list=$value: $given"; return 1; }
            done
        done
        given=$(play_job select-builds "$(run_context "del(.needs.\"detect-containers\".outputs.$list)")")
        [ "$(jq -r '"\(.result) \(.outputs | map(select(. != "")) | length)"' <<< "$given")" = 'failure 0' ]
    done
}

@test "the job of the lists accepts empty lists" {
    local change empty='.needs."detect-containers".outputs += {bake_builds: "[]", matrix_builds: "[]", bake_final_builds: "[]", extension_builds: "[]"}'
    for change in . "$EXTENSION_FAILED"; do
        [ "$(play_job select-builds "$(run_context "$change | $empty")" | jq -c '[.result, .outputs]')" = \
            '["success",{"bake_builds":"[]","matrix_builds":"[]","bake_final_builds":"[]"}]' ]
        # No container of the run has extensions.
        [ "$(_selected "$(run_context "$change | .needs.\"detect-containers\".outputs += {extension_builds: \"[]\", bake_final_builds: \"[]\"}")")" = \
            'success | openresty:new postgres:18 | openresty:old postgres:17 github-runner:3-windows-ltsc2022 | ' ]
    done
}

@test "the job of the lists has no right on the repository" {
    [ "$(jq -c '.jobs."select-builds".permissions' <<< "$WORKFLOW")" = '{}' ]
}

# _read_by <job> <context>: every value that the job computes: its conditions, its
# matrix, its variables and the texts of its steps.
_read_by() {
    jq -c --arg job "$1" --argjson context "$(own_needs "$1" "$2")" '.jobs[$job]
        | {context: $context,
           text: ([(.if, .steps[]?.if) | strings | if test("\\$\\{\\{") then . else "${{ \(.) }}" end] + [.. | strings] | join("\n"))}' \
        <<< "$WORKFLOW" | python3 tests/gha_expression.py render
}

# _given_by <job> <context>: the images of the matrix of the job, and what the variables
# of each of its steps say of the images, one per line.
_given_by() {
    jq -c --arg job "$1" --argjson context "$(own_needs "$1" "$2")" '.jobs[$job] | {context: $context,
        text: ([(.strategy.matrix.build | strings | "matrix: \(.)"), (.steps[] | .name as $step | .env // {} | to_entries[]
            | select(.key | IN("BAKE_BUILDS_JSON", "BAKE_FINAL_BUILDS", "BAKE_GENERATE_FINAL_BUILD")) | "\($step): \(.key) \(.value)")] | join("\n"))}' \
        <<< "$WORKFLOW" | python3 tests/gha_expression.py render
}

@test "each job of the images has the images of its list in its matrix and in each of its steps" {
    local job context
    context=$(run_context '.needs."select-builds" = {result: "success", outputs: {bake_builds: "[\"b\"]", matrix_builds: "[\"m\"]", bake_final_builds: "[\"f\"]"}}')
    for job in $BAKE_JOBS $MATRIX_JOBS; do
        echo "== $job"
        _given_by "$job" "$context" || return 1
    done > "$TEST_TEMP_DIR/given"
    diff - "$TEST_TEMP_DIR/given" <<'EOF'
== bake-plan
Resolve bake container names: BAKE_BUILDS_JSON ["b"]
Compute bake lineage plan: BAKE_BUILDS_JSON ["b"]
Compute bake lineage plan: BAKE_FINAL_BUILDS ["f"]
== bake-build-amd64
Resolve bake container names: BAKE_BUILDS_JSON ["b"]
Prepare the github-runner archives (amd64): BAKE_BUILDS_JSON ["b"]
Generate bake HCL and build (amd64): BAKE_FINAL_BUILDS ["f"]
Emit build-result artifacts (amd64): BAKE_GENERATE_FINAL_BUILD true
== bake-build-arm64
Resolve bake container names: BAKE_BUILDS_JSON ["b"]
Prepare the github-runner archives (arm64): BAKE_BUILDS_JSON ["b"]
Generate bake HCL and build (arm64): BAKE_FINAL_BUILDS ["f"]
Emit build-result artifacts (arm64): BAKE_GENERATE_FINAL_BUILD true
== bake-test
matrix: ["b"]
== bake-trivy
matrix: ["b"]
== test-images-amd64

== test-images-arm64

== bake-merge
Resolve bake container names: BAKE_BUILDS_JSON ["b"]
Canonical GHCR manifest merge (strict, fail-closed): BAKE_BUILDS_JSON ["b"]
Canonical GHCR manifest merge (strict, fail-closed): BAKE_FINAL_BUILDS ["f"]
Best-effort DockerHub mirror (bake): BAKE_BUILDS_JSON ["b"]
Best-effort DockerHub mirror (bake): BAKE_GENERATE_FINAL_BUILD true
Emit manifest build-result artifacts (bake): BAKE_FINAL_BUILDS ["f"]
== bake-attest
matrix: ["b"]
== build-and-push
matrix: ["m"]
== create-manifest
matrix: ["m"]
EOF
}

@test "every job reads the lists of images after the extension jobs, and none of those of the detection" {
    local job list other context result
    for result in success failure; do
        context=$(run_context '.inputs.run_tests = true | .matrix = {build: {container: "kept", tag: "1", variant: "", os: "linux"}, arch: "amd64"}
            | .env = {DRY_RUN: "false", REBUILD_MODE: "none"} | .steps = {}' | jq -c --arg result "$result" '
            .needs."select-builds" = {result: "success", outputs: {bake_final_builds: "[\"kept\"]",
                bake_builds: "[{\"container\":\"kept\",\"tag\":\"1\"}]", matrix_builds: "[{\"container\":\"kept\",\"tag\":\"2\"}]"}}
            | .needs += (["bake-plan", "bake-build-amd64", "bake-build-arm64", "build-and-push"]
                | map({(.): {result: "success", outputs: {pushed_cells: "[{}]"}}}) | add)
            | .needs."bake-plan".result = $result')
        for job in $(jq -r '.jobs | keys_unsorted[] | select(. != "detect-containers" and . != "select-builds")' <<< "$WORKFLOW"); do
            _read_by "$job" "$context" > "$TEST_TEMP_DIR/with" || { echo "$job cannot be read"; return 1; }
            _read_by "$job" "$(jq -c '.needs."detect-containers".outputs += {bake_builds: "[]", matrix_builds: "[]", bake_final_builds: "[]"}' \
                <<< "$context")" > "$TEST_TEMP_DIR/without"
            diff "$TEST_TEMP_DIR/with" "$TEST_TEMP_DIR/without" || { echo "$job reads a list of the detection"; return 1; }
        done
        # These read the new ones; the last two need them after a red plan.
        for job in $([[ "$result" == success ]] && echo "$BAKE_JOBS $MATRIX_JOBS" || echo "publish-coverage-checkpoint summary"); do
            list=bake_builds
            [[ " $MATRIX_JOBS " != *" $job "* ]] || list=matrix_builds
            _read_by "$job" "$context" > "$TEST_TEMP_DIR/with"
            _read_by "$job" "$(jq -c --arg list "$list" '.needs."select-builds".outputs[$list] = "[]"' <<< "$context")" > "$TEST_TEMP_DIR/without" || return 1
            ! cmp -s "$TEST_TEMP_DIR/with" "$TEST_TEMP_DIR/without" || { echo "$job does not read $list"; return 1; }
            # A job of the images does not read the list of the other path.
            [[ "$result" == success ]] || continue
            other=matrix_builds
            [[ "$list" == bake_builds ]] || other=bake_builds
            _read_by "$job" "$(jq -c --arg list "$other" '.needs."select-builds".outputs[$list] = "[]"' <<< "$context")" > "$TEST_TEMP_DIR/without"
            diff "$TEST_TEMP_DIR/with" "$TEST_TEMP_DIR/without" || { echo "$job reads $other"; return 1; }
        done
    done
}

# _started <context>: the jobs of the images that start after this context, when the jobs
# before them, other than the one of the lists, gave what lets them start.
_started() {
    local job context
    context=$(jq -c '.inputs.run_tests = true
        | .needs += (["bake-plan", "bake-build-amd64", "bake-build-arm64", "build-and-push"]
            | map({(.): {result: "success", outputs: {pushed_cells: "[{}]"}}}) | add)' <<< "$1")
    for job in $BAKE_JOBS $MATRIX_JOBS; do
        case "$(starts "$job" "$context")" in
            true) echo "$job" ;;
            false) ;;
            *) echo "$job cannot be read" ;;
        esac
    done | paste -sd' '
}

@test "no job of the images starts when the lists were not computed" {
    local context result change
    context=$(with_lists "$(run_context)")
    [ "$(_started "$context")" = "$BAKE_JOBS $MATRIX_JOBS" ]
    for result in failure cancelled skipped; do
        [ "$(_started "$(jq -c --arg result "$result" '.needs."select-builds".result = $result' <<< "$context")")" = '' ]
    done
    # That job fails on an absent list, and does not start in a run cancelled before it or
    # after a detection that failed: it gives no list.
    while read -r result change; do
        context=$(with_lists "$(run_context "$change")")
        [ "$(jq -r '.needs."select-builds" | "\(.result) \(.outputs | map(select(. != "")) | length)"' <<< "$context")" = "$result 0" ]
        [ "$(_started "$context")" = '' ]
        # The same absent lists, should the job be green.
        [ "$(_started "$(jq -c 'del(.cancelled) | .needs."select-builds".result = "success"' <<< "$context")")" = '' ]
    done <<'EOF'
failure .needs."detect-containers".outputs.extension_builds = ""
skipped .cancelled = true
skipped .needs."detect-containers".result = "failure"
EOF
}

@test "a job of the images starts only when its own list has an image" {
    local job result
    local only='.needs."detect-containers".outputs |= (.bake_builds |= (fromjson | map(select(.container == "postgres")) | tojson)
        | .matrix_builds |= (fromjson | map(select(.container == "postgres")) | tojson))'
    # PostgreSQL alone, with extensions that failed, then with green ones.
    [ "$(_started "$(with_lists "$(run_context "$EXTENSION_FAILED | $only")")")" = '' ]
    [ "$(_started "$(with_lists "$(run_context "$only")")")" = "$BAKE_JOBS $MATRIX_JOBS" ]
    # Beside other images, whatever the extension job that failed.
    for job in plan-extension-legs build-extensions merge-extension-manifests; do
        for result in failure cancelled; do
            [ "$(_started "$(with_lists "$(run_context ".needs.\"$job\".result = \"$result\"")")")" = "$BAKE_JOBS $MATRIX_JOBS" ]
        done
    done
    # Another container in one of the two lists.
    [ "$(_started "$(with_lists "$(run_context "$EXTENSION_FAILED | $only
        | .needs.\"detect-containers\".outputs.matrix_builds = \"[{\\\"container\\\":\\\"openresty\\\"}]\"")")")" = "$MATRIX_JOBS" ]
    [ "$(_started "$(with_lists "$(run_context "$EXTENSION_FAILED | $only
        | .needs.\"detect-containers\".outputs.bake_builds = \"[{\\\"container\\\":\\\"openresty\\\"}]\"")")")" = "$BAKE_JOBS" ]
}

@test "the builds start after a sync of the base images that ended success or skipped, and only then" {
    local job result expected change
    for change in . "$EXTENSION_FAILED"; do
        while read -r result expected; do
            for job in build-and-push bake-plan bake-build-amd64 bake-build-arm64; do
                [ "$(starts "$job" "$(with_lists "$(run_context "$change | .needs.\"sync-base-images\".result = \"$result\"")" \
                    | jq -c '.needs."bake-plan".result = "success"')")" = "$expected" ]
            done
        done <<'EOF'
success true
skipped true
failure false
cancelled false
EOF
    done
}

@test "beside a PostgreSQL held back, openresty is built without the steps of the final extension images" {
    local change expected arch condition context
    for change in . "$EXTENSION_FAILED"; do
        expected=true
        [[ "$change" == . ]] || expected=false
        context=$(with_lists "$(run_context "$change")")
        for arch in amd64 arm64; do
            [ "$(starts "bake-build-$arch" "$(jq -c '.needs."bake-plan".result = "success"' <<< "$context")")" = true ]
            condition=$(jq -r --arg job "bake-build-$arch" '.jobs[$job].steps[] | select(.uses == "./.github/actions/install-skopeo") | .if' <<< "$WORKFLOW")
            [ "$(own_needs "bake-build-$arch" "$(jq -c '.status = "success"' <<< "$context")" | python3 tests/gha_expression.py if "$condition")" = "$expected" ]
        done
    done
}

# _assert_extensions_given <context> <expected>: what each job that builds receives
# about the extensions, "<digests> / <forced>".
_assert_extensions_given() {
    local job given
    for job in build-and-push bake-plan bake-build-amd64 bake-build-arm64; do
        given=$(jq -c --arg job "$job" --argjson context "$(own_needs "$job" "$1")" '{text: (.jobs[$job].env | "\(.PUBLISHED_EXTENSION_DIGESTS) / \(.FORCE_SCOPED_EXTENSION_REFS)"),
            context: $context}' <<< "$WORKFLOW" | python3 tests/gha_expression.py render) || { echo "$job cannot be read"; return 1; }
        [[ "$given" == "$2" ]] || { echo "$job receives $given"; return 1; }
    done
}

@test "the builds receive the extensions of a green merge, and the forced ones only when the detection asks for them" {
    # timescaledb was not rebuilt: the merge gives it too.
    local merged='.needs."merge-extension-manifests".outputs.published_extension_digests = "pgvector,timescaledb"'
    local scope='.needs."detect-containers".outputs.container_scopes = "{\"postgres\":{\"extensions\":\"pgvector\"}}"'
    local force='.needs."detect-containers".outputs.force_extension_builds = "true"'
    _assert_extensions_given "$(run_context "$merged | $scope")" 'pgvector,timescaledb / '
    _assert_extensions_given "$(run_context "$merged | $scope | $force")" 'pgvector,timescaledb / pgvector'
    _assert_extensions_given "$(run_context "$merged | $force")" 'pgvector,timescaledb / *'
}

@test "the builds receive nothing of an extension merge that is not green, whatever it gave" {
    local result force
    for result in failure cancelled skipped; do
        for force in true false; do
            _assert_extensions_given "$(run_context ".needs.\"merge-extension-manifests\" = {result: \"$result\",
                outputs: {published_extension_digests: \"pgvector,timescaledb\"}}
                | .needs.\"detect-containers\".outputs += {force_extension_builds: \"$force\",
                    container_scopes: \"{\\\"postgres\\\":{\\\"extensions\\\":\\\"pgvector\\\"}}\"}")" ' / '
        done
    done
}

@test "a matrix build whose declared extensions did not arrive stops before its build" {
    local given
    given=$(cd "$TEST_TEMP_DIR" && play_job build-and-push "$(with_lists "$(run_context '.needs."merge-extension-manifests".outputs.published_extension_digests = "pgvector"
        | .matrix = {build: {container: "postgres", tag: "17", variant: "base", os: "linux"}, arch: "amd64"}')")" \
        '.prepared = ["Refuse a re-run whose branch or tag moved", "Generate build summary"]')
    [ "$(jq -r '.steps | ."Require declared extension lineage" + " " + ."Build container with retry logic"' <<< "$given")" = 'failure skipped' ]
    [ "$(jq -c '.calls | map(select(startswith("./")))' <<< "$given")" = '[]' ]
}

@test "build-gate fails after a failed or cancelled extension job, whatever the others gave" {
    local job result builds
    for job in plan-extension-legs build-extensions merge-extension-manifests; do
        for result in failure cancelled; do
            for builds in '[{"container":"sslh"}]' '[]'; do
                gate "{\"$job\":\"$result\"}" "$builds"
                [ "$status" -eq 1 ]
                [ "$output" = 'build-gate FAIL: the summary reports a run that failed or is incomplete; read it' ]
            done
        done
        # A run without extensions.
        gate "{\"$job\":\"skipped\"}"
        [ "$status" -eq 0 ]
    done
}

@test "build-gate fails when the lists were not computed, skipped included" {
    local result builds
    for result in failure cancelled skipped; do
        for builds in '[{"container":"sslh"}]' '[]' ''; do
            gate "{\"select-builds\":\"$result\"}" "$builds"
            [ "$status" -eq 1 ]
            [ "$output" = 'build-gate FAIL: the summary reports a run that failed or is incomplete; read it' ]
        done
    done
}

@test "build-gate passes when every job is green, with images or with empty lists" {
    local builds
    for builds in '[{"container":"sslh"}]' '[]'; do
        gate '{}' "$builds"
        [ "$status" -eq 0 ]
    done
}

@test "the job of the coverage checkpoint starts after a failed or cancelled extension job, and without the lists" {
    local job result
    for job in plan-extension-legs build-extensions merge-extension-manifests select-builds; do
        for result in failure cancelled; do
            [ "$(runs publish-coverage-checkpoint ".github = {event_name: \"push\", ref: \"refs/heads/master\"} | .needs.\"$job\".result = \"$result\"")" = true ]
        done
    done
}
