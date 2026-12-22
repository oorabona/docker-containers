#!/usr/bin/env bats

# Exercise the composite action's extracted writer, as GitHub Actions executes it.

setup() {
    TEST_TEMP_DIR=$(mktemp -d)
    ORIG_DIR=$PWD
    PROJECT_ROOT=$(cd "$ORIG_DIR" && pwd)
    cd "$TEST_TEMP_DIR" || exit 1

    mkdir -p .github/actions/build-container
    cp "$PROJECT_ROOT/.github/actions/build-container/action.yaml" \
        .github/actions/build-container/action.yaml
    yq -r '.runs.steps[] | select(.id == "write-trivy-history") | .run' \
        .github/actions/build-container/action.yaml > write-trivy-history.sh
    chmod +x write-trivy-history.sh
    yq -r '.jobs."bake-trivy".steps[] | select(.name == "Write Trivy scan history (bake)") | .run' \
        "$PROJECT_ROOT/.github/workflows/auto-build.yaml" > write-bake-trivy-history.sh
    chmod +x write-bake-trivy-history.sh
}

teardown() {
    cd "$ORIG_DIR" || true
    rm -rf "$TEST_TEMP_DIR"
}

run_writer() {
    VULNERABILITY_SEVERITY='UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL' \
        CONTAINER=test CURRENT_TAG=latest PLATFORM=linux/amd64 \
        bash -e -o pipefail ./write-trivy-history.sh
}

run_bake_writer() {
    CONTAINER=test TAG=latest ARCH="${1:-amd64}" bash -e -o pipefail ./write-bake-trivy-history.sh
}

scan_file() {
    echo '.trivy-scan-history/test-latest-linux-amd64.json'
}

assert_undated_error_record() {
    run jq -e '.status == "error" and .alert_count == -1 and has("last_scan") == false' \
        "$(scan_file)"
    [ "$status" -eq 0 ]
}

@test "real clean Trivy SARIF writes a dated clean record" {
    cp "$PROJECT_ROOT/tests/fixtures/trivy-sarif-clean.json" trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]

    run jq -e '.status == "clean" and .alert_count == 0
        and .counts == {"critical":0,"high":0,"medium":0,"low":0,"info":0}
        and has("last_scan")' "$(scan_file)"
    [ "$status" -eq 0 ]

    last_scan=$(jq -r '.last_scan' "$(scan_file)")
    run date -d "$last_scan" +%s
    [ "$status" -eq 0 ]
}

@test "real findings Trivy SARIF writes a dirty normalized record" {
    cp "$PROJECT_ROOT/tests/fixtures/trivy-sarif-findings.json" trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]

    run jq -e '.status == "dirty" and .alert_count == 2
        and .counts == {"critical":0,"high":1,"medium":1,"low":0,"info":0}' \
        "$(scan_file)"
    [ "$status" -eq 0 ]
}

@test "structurally incomplete SARIF writes an undated error record" {
    printf '%s\n' '{"runs":[{"results":[]}]}' > trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]

    assert_undated_error_record
}

@test "absent SARIF writes an undated error record" {
    run run_writer
    [ "$status" -eq 0 ]

    assert_undated_error_record
}

@test "result without ruleId writes an undated error record" {
    printf '%s\n' '{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[{}]}]}' \
        > trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]
    assert_undated_error_record
}

@test "two concatenated SARIF documents write an undated error record" {
    valid='{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[]}]}'
    printf '%s\n%s\n' "$valid" "$valid" > trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]
    assert_undated_error_record
}

@test "two valid SARIF runs write an undated error record" {
    printf '%s\n' '{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[]},{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[]}]}' \
        > trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]
    assert_undated_error_record
}

@test "result whose ruleId is absent from its run writes an undated error record" {
    printf '%s\n' '{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[{"id":"known","properties":{"tags":["HIGH"]}}]}},"results":[{"ruleId":"missing"}]}]}' \
        > trivy-results.sarif

    run run_writer
    [ "$status" -eq 0 ]
    assert_undated_error_record
}

@test "bake producer rejects malformed results, documents, and runs" {
    local malformed_result='{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[{}]}]}'
    local valid_document='{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[]}]}'
    local multiple_runs='{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[]},{"tool":{"driver":{"name":"Trivy","rules":[]}},"results":[]}]}'
    local unresolved='{"runs":[{"tool":{"driver":{"name":"Trivy","rules":[{"id":"known","properties":{"tags":["HIGH"]}}]}},"results":[{"ruleId":"missing"}]}]}'
    local sarif

    for sarif in "$malformed_result" "$multiple_runs" "$unresolved"; do
        printf '%s\n' "$sarif" > trivy-results.sarif
        run run_bake_writer
        [ "$status" -eq 0 ]
        assert_undated_error_record
    done

    printf '%s\n%s\n' "$valid_document" "$valid_document" > trivy-results.sarif
    run run_bake_writer
    [ "$status" -eq 0 ]
    assert_undated_error_record
}

@test "bake producer warns when the scan left no usable result, and only then" {
    local warning='::warning::No usable Trivy result for test:latest (arm64)'
    local record='.trivy-scan-history/test-latest-linux-arm64.json'
    local fixture

    # No file, then a truncated one.
    run run_bake_writer arm64
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$warning" ]
    [ "$(jq -r .status "$record")" = error ]

    printf '{"runs":[' > trivy-results.sarif
    run run_bake_writer arm64
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$warning" ]
    [ "$(jq -r .status "$record")" = error ]

    for fixture in clean:clean findings:dirty; do
        cp "$PROJECT_ROOT/tests/fixtures/trivy-sarif-${fixture%:*}.json" trivy-results.sarif
        run run_bake_writer arm64
        [ "$status" -eq 0 ]
        [[ "$output" != *"::warning::"* ]]
        [ "$(jq -r .status "$record")" = "${fixture#*:}" ]
    done
}
