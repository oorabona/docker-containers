#!/usr/bin/env bats

# Runs the shell steps of .github/workflows/examples.yaml as the workflow defines them.

load "../test_helper"

setup() {
    cd "$BATS_TEST_TMPDIR" || return 1
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output"
    : > "$GITHUB_OUTPUT"
}

step() {
    JOB="$1" STEP="$2" yq -r '.jobs[strenv(JOB)].steps[] | select(.name == strenv(STEP)) | .run' \
        "$PROJECT_ROOT/.github/workflows/examples.yaml"
}

add_example() {
    mkdir -p "examples/$1"
    : > "examples/$1/test.sh"
}

list_examples() {
    local script
    script=$(step discover 'List the examples')
    [ -n "$script" ]
    run bash -c "$script"
}

# report RESULT OPEN_ISSUES_JSON: runs the report step, records the gh calls that write
report() {
    local script
    script=$(step report 'Open, update or close the issue')
    [ -n "$script" ]
    mkdir -p bin
    cat > bin/gh <<'STUB'
#!/bin/bash
if [[ "$*" == "issue list --state open --label automation --limit 200 --json number,title" ]]; then
    printf '%s' "$OPEN_ISSUES"
elif [[ "$*" == "run list --workflow examples.yaml --branch master --limit 50 --json databaseId,event --jq "* ]]; then
    jq -r "${!#}" <<< "$RUNS"
else
    { printf '[%s]' "$@"; echo; } >> "$GH_CALLS"
fi
STUB
    chmod +x bin/gh
    : > calls
    run env PATH="$PWD/bin:$PATH" GH_CALLS="$PWD/calls" OPEN_ISSUES="$2" RESULT="$1" \
        RUN_ID=11 RUNS="${3:-$NEWEST}" \
        RUN_URL=https://example.test/run bash -c "$script"
}

NEWEST='[{"databaseId":12,"event":"pull_request"},{"databaseId":11,"event":"schedule"},{"databaseId":10,"event":"schedule"}]'
CREATED='[issue][create][--title][Examples failed with the published images][--label][automation][--body][The tests of the stacks under `examples/` failed or could not all run with the published images: https://example.test/run

Run it locally with `bash examples/<name>/test.sh`. The next run on master that passes closes this issue.]'
OURS='[{"number":7,"title":"Another automated issue"},{"number":42,"title":"Examples failed with the published images"}]'
OTHER='[{"number":7,"title":"Another automated issue"}]'

@test "every directory under examples/ is listed" {
    add_example alpha
    add_example "beta stack"
    add_example --demo
    : > examples/README.md
    list_examples
    [ "$status" -eq 0 ]
    [[ "$(cat "$GITHUB_OUTPUT")" == examples=* ]]
    [ "$(sed 's/^examples=//' "$GITHUB_OUTPUT" | jq -c sort)" = '["--demo","alpha","beta stack"]' ]
}

@test "an example without a test fails the run instead of being left out" {
    add_example alpha
    mkdir -p examples/untested
    list_examples
    [ "$status" -eq 1 ]
    [[ "$output" == *"examples/untested/test.sh"* ]]
    [ ! -s "$GITHUB_OUTPUT" ]
}

@test "no example at all fails the run" {
    mkdir examples
    list_examples
    [ "$status" -eq 1 ]
}

@test "the first failure opens an issue" {
    report failure "$OTHER"
    [ "$status" -eq 0 ]
    [ "$(cat calls)" = "$CREATED" ]
}

@test "examples that could not run count as a failure" {
    report skipped '[]'
    [ "$status" -eq 0 ]
    [ "$(cat calls)" = "$CREATED" ]
}

@test "a repeated failure comments on the open issue" {
    report failure "$OURS"
    [ "$status" -eq 0 ]
    [ "$(cat calls)" = "[issue][comment][42][--body][Still failing: https://example.test/run]" ]
}

@test "a run that passes closes the open issue" {
    report success "$OURS"
    [ "$status" -eq 0 ]
    [ "$(cat calls)" = "[issue][close][42][--comment][Every example passes again: https://example.test/run]" ]
}

@test "a run that passes writes nothing when no issue is open" {
    report success "$OTHER"
    [ "$status" -eq 0 ]
    [ ! -s calls ]
}

@test "a run older than the newest one leaves the issue alone" {
    report success "$OURS" '[{"databaseId":13,"event":"workflow_dispatch"},{"databaseId":11,"event":"schedule"}]'
    [ "$status" -eq 0 ]
    [ ! -s calls ]
}
