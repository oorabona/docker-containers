#!/usr/bin/env bats

# Unit tests for helpers/coverage-checkpoint-utils.sh
# Tests the state-machine functions used by the publish-coverage-checkpoint job
# and the detect-containers action, then the end of a run: that job and the summary.

load "../test_helper"
load "../gh_issues"

setup() {
    ORIG_DIR="$PWD"
    source "$ORIG_DIR/helpers/coverage-checkpoint-utils.sh"
}

teardown() {
    :
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Compare two compact JSON arrays for equality (whitespace/order-insensitive)
json_eq() {
    local a="$1" b="$2"
    [[ "$(echo "$a" | jq -c 'sort')" == "$(echo "$b" | jq -c 'sort')" ]]
}

# ---------------------------------------------------------------------------
# checkpoint_failed_containers — parse annotated tag message
# ---------------------------------------------------------------------------

@test "checkpoint_failed_containers: valid state JSON returns failed_containers array" {
    state='{"sha":"abc","run_id":"1","failed_containers":["github-runner","web-shell"]}'
    run checkpoint_failed_containers "$state"
    [ "$status" -eq 0 ]
    json_eq "$output" '["github-runner","web-shell"]'
}

@test "checkpoint_failed_containers: empty failed_containers array returns []" {
    state='{"sha":"abc","run_id":"2","failed_containers":[]}'
    run checkpoint_failed_containers "$state"
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "checkpoint_failed_containers: arbitrary commit message (non-JSON) returns []" {
    # A lightweight tag stores a bare commit message, not our JSON.
    run checkpoint_failed_containers "chore: bump versions"
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "checkpoint_failed_containers: JSON object without failed_containers returns []" {
    run checkpoint_failed_containers '{"sha":"abc","run_id":"3"}'
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "checkpoint_failed_containers: failed_containers not an array returns []" {
    run checkpoint_failed_containers '{"sha":"abc","failed_containers":"github-runner"}'
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "checkpoint_failed_containers: empty string returns []" {
    run checkpoint_failed_containers ""
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "checkpoint_failed_containers: failed_containers with non-string elements returns []" {
    run checkpoint_failed_containers '{"sha":"abc","failed_containers":[1,2]}'
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

# ---------------------------------------------------------------------------
# extract_failed_recovered — classify jobs against matrix
# ---------------------------------------------------------------------------

# Build a minimal jobs JSON as the gh run view --json jobs output would look.
# Args: pairs of "name:conclusion" where conclusion may be a string value or the
# special token "null" (emitted as JSON null, matching the real GH API for in-progress jobs).
make_jobs_json() {
    local pairs=("$@")
    local jobs_arr="["
    local first=1
    for pair in "${pairs[@]}"; do
        local name="${pair%%:*}"
        local concl="${pair##*:}"
        [[ "$first" -eq 0 ]] && jobs_arr+=","
        # Emit real JSON null for in-progress jobs — the GH API sends null, not the string "null".
        if [[ "$concl" == "null" ]]; then
            jobs_arr+="{\"name\":$(echo -n "$name" | jq -Rs .),\"conclusion\":null}"
        else
            jobs_arr+="{\"name\":$(echo -n "$name" | jq -Rs .),\"conclusion\":\"$concl\"}"
        fi
        first=0
    done
    jobs_arr+="]"
    echo "{\"jobs\":${jobs_arr}}"
}

@test "extract_failed_recovered: failed job lands in failed_this_run" {
    jobs=$(make_jobs_json \
        "Build and push github-runner (ubuntu-2404):failure" \
        "Build and push postgres (alpine):success")
    run extract_failed_recovered "$jobs" '["github-runner","postgres"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    json_eq "$failed" '["github-runner"]'
    json_eq "$recovered" '["postgres"]'
}

@test "extract_failed_recovered: all green gives empty failed_this_run and all in recovered" {
    jobs=$(make_jobs_json \
        "Build and push github-runner (ubuntu-2404):success" \
        "Build and push postgres (alpine):success")
    run extract_failed_recovered "$jobs" '["github-runner","postgres"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    [ "$failed" = "[]" ]
    json_eq "$recovered" '["github-runner","postgres"]'
}

@test "extract_failed_recovered: cancelled counts as failure (fail-closed)" {
    jobs=$(make_jobs_json \
        "Build and push postgres (alpine):cancelled")
    run extract_failed_recovered "$jobs" '["postgres"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    json_eq "$failed" '["postgres"]'
}

@test "extract_failed_recovered: timed_out counts as failure (fail-closed)" {
    jobs=$(make_jobs_json \
        "Build and push postgres (alpine):timed_out")
    run extract_failed_recovered "$jobs" '["postgres"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    json_eq "$failed" '["postgres"]'
}

@test "extract_failed_recovered: token-boundary web-shell does NOT match web-shell-debian" {
    # The key correctness property: web-shell-debian job must NOT attribute to web-shell.
    jobs=$(make_jobs_json \
        "Build and push web-shell-debian (alpine):failure" \
        "Build and push web-shell (alpine):success")
    run extract_failed_recovered "$jobs" '["web-shell","web-shell-debian"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # web-shell should be recovered (its own job succeeded), not failed
    json_eq "$failed" '["web-shell-debian"]'
    json_eq "$recovered" '["web-shell"]'
}

@test "extract_failed_recovered: token-boundary github-runner does NOT match github-runner-debian-trixie" {
    jobs=$(make_jobs_json \
        "Build and push github-runner-debian-trixie (amd64):failure" \
        "Build and push github-runner (ubuntu-2404):success")
    run extract_failed_recovered "$jobs" '["github-runner","github-runner-debian-trixie"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    json_eq "$failed" '["github-runner-debian-trixie"]'
    json_eq "$recovered" '["github-runner"]'
}

@test "extract_failed_recovered: unmapped_failure true when bad job matches no matrix container" {
    # A failed job whose container is not in the matrix
    jobs=$(make_jobs_json \
        "Build extension timescaledb (pg17):failure")
    run extract_failed_recovered "$jobs" '["postgres","web-shell"]'
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$unmapped" = "true" ]
}

@test "extract_failed_recovered: unmapped_failure false when all bad jobs map to matrix" {
    jobs=$(make_jobs_json \
        "Build and push postgres (alpine):failure")
    run extract_failed_recovered "$jobs" '["postgres"]'
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$unmapped" = "false" ]
}

@test "extract_failed_recovered: null-conclusion meta jobs are ignored — no unmapped_failure" {
    # The checkpoint job and summary job are still running (conclusion null) when
    # gh run view is called from inside the checkpoint step.  They must not count
    # as bad jobs; unmapped_failure must remain false even though they match no
    # container token.
    # Mutation locked: before the fix (.conclusion != "success" and != "skipped"
    # treated null as bad), this test returns unmapped_failure=true.
    jobs=$(make_jobs_json \
        "Build and push github-runner (ubuntu-2404):success" \
        "Publish coverage checkpoint tag:null" \
        "Summary:null")
    run extract_failed_recovered "$jobs" '["github-runner"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$failed" = "[]" ]
    json_eq "$recovered" '["github-runner"]'
    [ "$unmapped" = "false" ]
}

@test "extract_failed_recovered: terminal failure detected alongside null-conclusion meta job" {
    # A real container failure must still be captured even when the jobs list
    # also contains in-progress meta jobs with null conclusion.
    # Mutation locked: if null exclusion accidentally excluded ALL non-success jobs
    # (including real failures), failed_this_run would be empty — test goes RED.
    jobs=$(make_jobs_json \
        "Build and push github-runner (ubuntu-2404):failure" \
        "Publish coverage checkpoint tag:null")
    run extract_failed_recovered "$jobs" '["github-runner"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    json_eq "$failed" '["github-runner"]'
    # The only bad job (github-runner failure) maps to a container — no unmapped.
    [ "$unmapped" = "false" ]
}

# ---------------------------------------------------------------------------
# merge_failed_set — carry-forward state machine
# ---------------------------------------------------------------------------

@test "merge_failed_set: accumulate never drop — prior a carried when not in matrix" {
    # a NOT in matrix (never attempted), b newly failed, c recovered
    # Result must contain BOTH a (carried) AND b (newly failed)
    run merge_failed_set '["a"]' '["b"]' '["c"]' '["b","c"]' "false"
    [ "$status" -eq 0 ]
    json_eq "$output" '["a","b"]'
    # Mutation guard: if difference used recovered_candidates directly (not intersected
    # with prior), "a" would be dropped because c∈recovered_cand but a∉prior is fine —
    # what matters is: if we forgot the ∩ prior step, "a" would still survive (a∉recovered_cand).
    # The real regression this catches: if we did (prior ∪ failed) − recovered_cand instead
    # of − (recovered_cand ∩ prior), then when a=prior-only container, it would be
    # dropped if a ever appeared in recovered_cand by coincidence. Anchored by this test.
}

@test "merge_failed_set: recover on real success — attempted and green clears the set" {
    run merge_failed_set '["github-runner"]' '[]' '["github-runner"]' '["github-runner"]' "false"
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
    # Mutation guard: if recovered = recovered_candidates (no ∩ prior), containers
    # that appear in recovered_cand but are NOT in prior would also be "recovered",
    # meaning they'd be removed from the output even if they were never failing.
    # This test passes in both correct and wrong implementations, but the partner
    # test "accumulate never drop" catches the wrong case.
}

@test "merge_failed_set: partial success does NOT recover — stays in failed set" {
    run merge_failed_set '["github-runner"]' '["github-runner"]' '[]' '["github-runner"]' "false"
    [ "$status" -eq 0 ]
    json_eq "$output" '["github-runner"]'
}

@test "merge_failed_set: fail-closed on unmapped failure — matrix union prior" {
    # unmapped_failure=true: we don't know what failed, so carry all.
    run merge_failed_set '["a"]' '[]' '[]' '["b","c"]' "true"
    [ "$status" -eq 0 ]
    json_eq "$output" '["a","b","c"]'
    # Mutation guard: if unmapped_failure check was skipped (treated as false),
    # result would be ["a"] (only prior). This test goes RED in that case.
}

@test "merge_failed_set: stable when no containers failed or in prior" {
    run merge_failed_set '[]' '[]' '["postgres"]' '["postgres"]' "false"
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "merge_failed_set: multiple containers, some recovered some not" {
    # prior: a, b, c. This run: a failed, b recovered, c not in matrix (not attempted).
    run merge_failed_set '["a","b","c"]' '["a"]' '["b"]' '["a","b"]' "false"
    [ "$status" -eq 0 ]
    # recovered = ["b"] ∩ ["a","b","c"] = ["b"]
    # new_failed = (["a","b","c"] ∪ ["a"]) − ["b"] = ["a","c"]
    json_eq "$output" '["a","c"]'
}

# ---------------------------------------------------------------------------
# compute_carry_forward — union logic for carry-forward queue + carried set
# ---------------------------------------------------------------------------

@test "compute_carry_forward: codex-bug-lock — already-queued container still lands in carried" {
    # Locks the mutation: old inline loop skipped 'continue' branch recording,
    # so postgres (already queued by the shared-infra canary) was NEVER added to
    # carried_forward → compute_expand_retained_map returned postgres:false →
    # latest-only retry → failed retained version falsely marked recovered.
    run compute_carry_forward '["postgres"]' '["postgres"]' '["postgres","jekyll"]'
    [ "$status" -eq 0 ]
    carried=$(echo "$output" | jq -c '.carried')
    queued=$(echo "$output" | jq -c '.queued')
    # carried must include postgres even though it was already in the queue
    [ "$(echo "$carried" | jq -c 'sort')" = '["postgres"]' ]
    # queued must contain postgres exactly once (no dup)
    [ "$(echo "$queued" | jq -c 'sort')" = '["postgres"]' ]
}

@test "compute_carry_forward: not-yet-queued container is added to both queued and carried" {
    # github-runner was not queued by diff; it was in baseline_failed and is valid.
    run compute_carry_forward '["jekyll"]' '["github-runner"]' '["github-runner","jekyll"]'
    [ "$status" -eq 0 ]
    carried=$(echo "$output" | jq -c '.carried')
    queued=$(echo "$output" | jq -c '.queued | sort')
    [ "$(echo "$carried" | jq -c 'sort')" = '["github-runner"]' ]
    [ "$queued" = '["github-runner","jekyll"]' ]
}

@test "compute_carry_forward: invalid container filtered out (not in valid list)" {
    # 'ghost' is in baseline_failed but not in valid → must NOT appear in carried or queued.
    run compute_carry_forward '["jekyll"]' '["ghost"]' '["jekyll","postgres"]'
    [ "$status" -eq 0 ]
    carried=$(echo "$output" | jq -c '.carried')
    queued=$(echo "$output" | jq -c '.queued | sort')
    [ "$carried" = '[]' ]
    [ "$queued" = '["jekyll"]' ]
}

@test "compute_carry_forward: empty baseline_failed produces empty carried, queued unchanged" {
    run compute_carry_forward '["ansible","jekyll"]' '[]' '["ansible","jekyll","postgres"]'
    [ "$status" -eq 0 ]
    carried=$(echo "$output" | jq -c '.carried')
    queued=$(echo "$output" | jq -c '.queued | sort')
    [ "$carried" = '[]' ]
    [ "$queued" = '["ansible","jekyll"]' ]
}

@test "compute_carry_forward: dedup and sort — queued and baseline_failed overlap multiple containers" {
    # queued=["b","a"], baseline_failed=["a","c"], valid=["a","b","c"]
    # carried = ["a","c"]  (both valid prior-failed)
    # queued_out = ["a","b"] ∪ ["a","c"] = ["a","b","c"]
    run compute_carry_forward '["b","a"]' '["a","c"]' '["a","b","c"]'
    [ "$status" -eq 0 ]
    queued=$(echo "$output" | jq -c '.queued')
    carried=$(echo "$output" | jq -c '.carried')
    [ "$queued" = '["a","b","c"]' ]
    [ "$carried" = '["a","c"]' ]
}

# ---------------------------------------------------------------------------
# ARG_MAX regression tests — large jobs payload (>128 KB) must NOT E2BIG
# ---------------------------------------------------------------------------
#
# Production bug (exit 126): on a build-all run (~237 jobs), gh run view returns
# full job objects with steps/URLs/timestamps.  Passing that JSON via
# `jq --argjson jobs "$jobs_json"` exceeds the kernel per-arg limit
# (MAX_ARG_STRLEN, 128 KB) → E2BIG → bash reports exit 126.
# The fix routes jobs_json via stdin (printf '%s' ... | jq -c) instead.
# These tests verify the fix by constructing a payload that genuinely exceeds
# 128 KB and asserting that extract_failed_recovered succeeds AND returns the
# correct classification — making the test vacuous if the payload is too small.

@test "extract_failed_recovered: large jobs payload (>128KB) succeeds without E2BIG — ARG_MAX regression lock" {
    # Mutation locked: if jobs were passed via `jq --argjson jobs` instead of stdin,
    # this >128KB single argument would trigger E2BIG → exit 126 (the production bug);
    # the test would report status=126 instead of 0 and the classification assertions
    # would never be reached.

    # Build one job object ~400 bytes via name padding so 600 copies exceed 128 KB.
    # Two specific jobs carry meaningful conclusions for the assertion:
    #   - "Build github-runner (ubuntu-2404)" → failure  (maps to github-runner)
    #   - "Build jekyll:4.3.4 (amd64)"       → success  (maps to jekyll)
    # The remaining 598 are synthetic padding jobs with success conclusions and
    # names that do not match any matrix container.
    local pad_job
    pad_job=$(jq -cn '
        {
            name: ("padding-job-XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"),
            conclusion: "success"
        }
    ')
    local big
    big=$(jq -cn \
        --argjson real_fail '{"name":"Build github-runner (ubuntu-2404)","conclusion":"failure"}' \
        --argjson real_ok   '{"name":"Build jekyll:4.3.4 (amd64)","conclusion":"success"}' \
        --argjson pad "$pad_job" \
        '{jobs: ([$real_fail, $real_ok] + [range(598) | $pad])}')

    # Guard: verify the fixture actually exceeds 128 KB; if it does not, the test is
    # vacuous (it would pass even with the buggy --argjson path because the payload
    # would fit in the kernel per-arg limit and E2BIG would never fire).
    local big_len="${#big}"
    [ "$big_len" -gt 131072 ] || {
        echo "FIXTURE TOO SMALL: ${big_len} bytes — padding insufficient, fix the test" >&2
        return 1
    }

    local matrix='["github-runner","jekyll"]'
    run extract_failed_recovered "$big" "$matrix"
    [ "$status" -eq 0 ]

    local failed recovered
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    json_eq "$failed"    '["github-runner"]'
    json_eq "$recovered" '["jekyll"]'
}

# ---------------------------------------------------------------------------
# aggregate_build_results — machine-readable artifact attribution (slice 2)
# ---------------------------------------------------------------------------

# Build a minimal results JSON array from pairs of "container:result".
make_results_json() {
    local pairs=("$@")
    local arr="["
    local first=1
    for pair in "${pairs[@]}"; do
        local container="${pair%%:*}"
        local result="${pair##*:}"
        [[ "$first" -eq 0 ]] && arr+=","
        arr+="{\"container\":$(echo -n "$container" | jq -Rs .),\"result\":\"$result\"}"
        first=0
    done
    arr+="]"
    echo "$arr"
}

@test "aggregate_build_results: Proof A — web-shell failure does NOT collide with debian success" {
    # Mutation locked: if attribution used token matching (extract_failed_recovered
    # path), "Build web-shell:debian" failure would falsely attribute to "debian"
    # because "debian" is a token in the job name. With exact container field
    # matching, only the record whose .container=="web-shell" is a failure.
    results=$(make_results_json \
        "web-shell:failure" \
        "debian:success" \
        "postgres:success")
    matrix='["web-shell","debian","postgres"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates | sort')
    json_eq "$failed" '["web-shell"]'
    # "debian" must NOT be in failed_this_run
    [ "$(echo "$failed" | jq 'index("debian")')" = "null" ]
    # "debian" must be in recovered_candidates
    [ "$(echo "$recovered" | jq 'index("debian") != null')" = "true" ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: Proof B — infra job absence keeps unmapped_failure false" {
    # Mutation locked: if infra jobs emitted records, a failed "Sync base images"
    # record with no matching matrix container would set unmapped_failure=true,
    # triggering carry-all of all 13 containers. This test verifies that when
    # NO infra record is present (only container records), unmapped_failure stays
    # false even when github-runner fails.
    results=$(make_results_json \
        "github-runner:failure" \
        "ansible:success" \
        "debian:success" \
        "jekyll:success" \
        "openresty:success" \
        "openvpn:success" \
        "php:success" \
        "postgres:success" \
        "sslh:success" \
        "vector:success" \
        "web-shell:success" \
        "web-shell-debian:success" \
        "wordpress:success")
    matrix='["github-runner","ansible","debian","jekyll","openresty","openvpn","php","postgres","sslh","vector","web-shell","web-shell-debian","wordpress"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    json_eq "$failed" '["github-runner"]'
    # Must NOT carry all 13 — only github-runner is in failed_this_run
    [ "$(echo "$failed" | jq 'length')" = "1" ]
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: Proof C — postgres extension record attributes failure to postgres" {
    # Mutation locked: build-extensions and merge-extension-manifests emit records
    # with container:"postgres". A failure must land postgres in failed_this_run
    # with unmapped_failure=false (it IS in the matrix).
    results=$(make_results_json \
        "postgres:failure" \
        "debian:success")
    matrix='["postgres","debian"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    json_eq "$failed" '["postgres"]'
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: multi-record same container — any failure means failed" {
    # Two records for postgres (amd64 and arm64); one failure → postgres in failed.
    results='[{"container":"postgres","arch":"amd64","result":"failure"},{"container":"postgres","arch":"arm64","result":"success"}]'
    matrix='["postgres","debian"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    json_eq "$failed" '["postgres"]'
    # debian has no records — must be in neither list
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    [ "$(echo "$recovered" | jq 'index("debian")')" = "null" ]
}

@test "aggregate_build_results: all-success container goes to recovered_candidates" {
    results=$(make_results_json "ansible:success" "jekyll:success")
    matrix='["ansible","jekyll","postgres"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    [ "$failed" = "[]" ]
    # ansible and jekyll are recovered; postgres had no records → neither list
    json_eq "$recovered" '["ansible","jekyll"]'
    [ "$(echo "$recovered" | jq 'index("postgres")')" = "null" ]
}

@test "aggregate_build_results: container with zero records is in neither list" {
    # postgres appears in matrix but has no artifact records (skipped build).
    # It must not appear in failed_this_run or recovered_candidates.
    results=$(make_results_json "ansible:success")
    matrix='["ansible","postgres"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    [ "$failed" = "[]" ]
    json_eq "$recovered" '["ansible"]'
    [ "$(echo "$recovered" | jq 'index("postgres")')" = "null" ]
}

@test "aggregate_build_results: out-of-matrix failure sets unmapped_failure true" {
    # A failure record for a container NOT in the matrix (defensive fail-closed).
    results='[{"container":"ghost-container","result":"failure"}]'
    matrix='["ansible","debian"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$unmapped" = "true" ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    [ "$failed" = "[]" ]
}

@test "aggregate_build_results: invalid results_json treated as empty (fail-safe)" {
    run aggregate_build_results "not-json" '["ansible"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$failed" = "[]" ]
    [ "$recovered" = "[]" ]
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: empty results_json returns all-empty (no records = nothing attempted)" {
    run aggregate_build_results '[]' '["ansible","debian","postgres"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$failed" = "[]" ]
    [ "$recovered" = "[]" ]
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: multi-arch missing-record false-recovery lock (COUNT invariant)" {
    # Mutation locked: the arm64 leg crashes before the always() emit step — no failure
    # record is written; only the amd64 success record exists.
    # COUNT invariant: bad_build_job_count=1 ("Build postgres:full (arm64)" matches
    # {postgres}), failure_record_count=0 (no failure records in matrix) →
    # 1 > 0 → unmapped_failure=true. merge_failed_set carries (prior ∪ matrix).
    # failed_this_run is artifact-precise: postgres has no failure record → [] .
    # postgres is NOT in recovered_candidates because it also has unmapped=true
    # (merge_failed_set carry-all prevents it from being dropped from prior).
    # Mutation that this locks: if COUNT gap were ignored, postgres would appear in
    # recovered_candidates (success record only) → merge yields [] → arm64 stranded.
    results='[{"container":"postgres","arch":"amd64","result":"success"}]'
    jobs='{"jobs":[{"name":"Build postgres:full (arm64)","conclusion":"failure"}]}'
    matrix='["postgres","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # unmapped=true: bad_build_job_count(1) > failure_record_count(0)
    [ "$unmapped" = "true" ]
    # failed_this_run is artifact-precise: no failure records → empty
    [ "$failed" = "[]" ]
    # postgres is in recovered_candidates (has a success record, no failure record)
    # but merge_failed_set's carry-all path (unmapped=true) will carry postgres anyway
    [ "$(echo "$recovered" | jq 'index("postgres") != null')" = "true" ]
}

@test "aggregate_build_results: legit multi-arch recovery passes when no failed jobs" {
    # Complement of the false-recovery test: when both arch legs succeed (no
    # terminal-failed job in jobs_json), the success record should still promote
    # the container to recovered_candidates.
    # COUNT invariant: bad_build_job_count=0 (no bad jobs), failure_record_count=0
    # → 0 > 0 = false, out_of_matrix=false → unmapped=false. Recovery passes.
    results='[{"container":"postgres","arch":"amd64","result":"success"}]'
    jobs='{"jobs":[{"name":"Build postgres:full (amd64)","conclusion":"success"},{"name":"Build postgres:full (arm64)","conclusion":"success"}]}'
    matrix='["postgres","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # postgres should be in recovered_candidates (success record, no failed job)
    [ "$(echo "$recovered" | jq 'index("postgres") != null')" = "true" ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    [ "$(echo "$failed" | jq 'index("postgres")')" = "null" ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: 2-arg backward-compat — no jobs_json means no recovery gate" {
    # Existing tests call aggregate_build_results with 2 args. Without jobs_json,
    # the recovery gate must be a no-op (no bad jobs → gate passes every candidate).
    # This test explicitly verifies the 2-arg form still recovers a success record.
    results=$(make_results_json "ansible:success")
    matrix='["ansible","postgres"]'
    run aggregate_build_results "$results" "$matrix"
    [ "$status" -eq 0 ]
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    json_eq "$recovered" '["ansible"]'
    failed=$(echo "$output" | jq -c '.failed_this_run')
    [ "$failed" = "[]" ]
}

@test "aggregate_build_results: collision prevented — web-shell:debian job does NOT add debian to failed" {
    # The "Build web-shell:debian (alpine)" job token-matches both {web-shell, debian}.
    # COUNT invariant: bad_build_job_count=1 (the job matches ≥1 matrix container),
    # failure_record_count=1 (web-shell has a failure record) → 1 > 1 = false →
    # unmapped=false. failed_this_run is artifact-precise: only web-shell.
    # debian has a success record and no failure record → recovered_candidates.
    # Mutation locked: if COUNT comparison were bad_build_job_count > failure_record_count
    # replaced by e.g. "> 0 regardless", unmapped=true → carry-all → debian not recovered.
    results=$(make_results_json "web-shell:failure" "debian:success")
    jobs='{"jobs":[{"name":"Build web-shell:debian (alpine)","conclusion":"failure"}]}'
    matrix='["web-shell","debian","postgres"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    # Only web-shell has a failure RECORD → artifact-precise
    json_eq "$failed" '["web-shell"]'
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # bad_build_job_count(1) == failure_record_count(1) → unmapped=false
    [ "$unmapped" = "false" ]
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # debian has a success record, no failure record → IS in recovered_candidates
    [ "$(echo "$recovered" | jq 'index("debian") != null')" = "true" ]
    # postgres has no records at all — neither failed nor recovered
    [ "$(echo "$recovered" | jq 'index("postgres")')" = "null" ]
    [ "$(echo "$failed" | jq 'index("postgres")')" = "null" ]
}

@test "aggregate_build_results: stranding lock — COUNT gap reaches merge_failed_set carry-all" {
    # Locks the full stranding scenario end-to-end: postgres amd64 success record,
    # arm64 terminal-failed (no record). prior=["postgres"].
    # COUNT invariant: bad_build_job_count=1, failure_record_count=0 → unmapped=true.
    # merge_failed_set with unmapped=true carries (prior ∪ matrix) = ["debian","postgres"].
    # Mutation: if COUNT gap were not detected → unmapped=false → merge could drop postgres.
    results='[{"container":"postgres","arch":"amd64","result":"success"}]'
    jobs='{"jobs":[{"name":"Build postgres:full (arm64)","conclusion":"failure"}]}'
    matrix='["postgres","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    ftr=$(echo "$output" | jq -c '.failed_this_run')
    rec=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq -r '.unmapped_failure')
    # unmapped=true: gap detected (1 bad build job, 0 failure records)
    [ "$unmapped" = "true" ]
    # merge_failed_set with prior=["postgres"] and unmapped=true must carry all
    run merge_failed_set '["postgres"]' "$ftr" "$rec" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    # carry-all: prior(["postgres"]) ∪ matrix(["postgres","debian"]) = ["debian","postgres"]
    json_eq "$output" '["debian","postgres"]'
}

@test "aggregate_build_results: infra job ignored — unmapped stays false, no spurious container added" {
    # A failed "Sync base images (push scope)" job matches no matrix container.
    # COUNT invariant: bad_build_job_count=0 (infra job matches nothing → not counted),
    # failure_record_count=0 → 0 > 0 = false → unmapped=false. All-13 regression fixed.
    # Mutation locked: if infra jobs were counted in bad_build_job_count (even when
    # matching nothing), count would be 1 > 0 → unmapped=true → all-13 regression.
    results=$(make_results_json "ansible:success" "debian:success" "postgres:success")
    jobs='{"jobs":[{"name":"Sync base images (push scope)","conclusion":"failure"},
                   {"name":"Build ansible (amd64)","conclusion":"success"},
                   {"name":"Build debian (amd64)","conclusion":"success"},
                   {"name":"Build postgres (amd64)","conclusion":"success"}]}'
    matrix='["ansible","debian","postgres"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # No container should be in failed_this_run (infra job matched nothing)
    [ "$failed" = "[]" ]
    [ "$unmapped" = "false" ]
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # All 3 containers have success records and are not unrepresented → all recovered
    json_eq "$recovered" '["ansible","debian","postgres"]'
}

@test "aggregate_build_results: collision stays dead + debian recovers (COUNT path)" {
    # Reproduction of the codex collision scenario: web-shell has a failure record;
    # debian has a success record; a "Build web-shell:debian (arm64)" job is terminal-
    # failed. Token-match: {web-shell, debian}.
    # COUNT invariant: bad_build_job_count=1 (job matches ≥1 matrix container),
    # failure_record_count=1 (web-shell failure record) → 1 > 1 = false → unmapped=false.
    # failed_this_run is artifact-precise: only web-shell. debian recovers normally.
    # Mutation locked: if bad_build_job_count were counted per matched container (2 for
    # this job) instead of per job (1), count would be 2 > 1 → unmapped=true →
    # debian never recovered.
    results=$(make_results_json "web-shell:failure" "debian:success")
    jobs='{"jobs":[{"name":"Build web-shell:debian (arm64)","conclusion":"failure"}]}'
    matrix='["web-shell","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # web-shell failed via artifact; debian must NOT be in failed_this_run
    json_eq "$failed" '["web-shell"]'
    # debian has a success record and no failure record → IS recovered
    json_eq "$recovered" '["debian"]'
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # bad_build_job_count(1) == failure_record_count(1) → unmapped=false
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: COUNT-normal — two failures, two bad jobs, unmapped=false" {
    # Complete normal run: github-runner and web-shell each have a failure record;
    # debian has a success record. Two bad build jobs, each matching one container.
    # COUNT invariant: bad_build_job_count=2, failure_record_count=2 → 2 > 2 = false
    # → unmapped=false. failed_this_run is artifact-precise.
    # Mutation locked: off-by-one (> vs >=) would set unmapped=true → carry-all →
    # debian never recovered.
    results=$(make_results_json \
        "github-runner:failure" \
        "web-shell:failure" \
        "debian:success")
    jobs=$(make_jobs_json \
        "Build and push github-runner (ubuntu-2404):failure" \
        "Build and push web-shell (alpine):failure" \
        "Build and push debian (amd64):success")
    matrix='["github-runner","web-shell","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run | sort')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # Two failure records → two entries in failed_this_run
    json_eq "$failed" '["github-runner","web-shell"]'
    # debian has a success record and no failure record → recovered
    [ "$(echo "$recovered" | jq 'index("debian") != null')" = "true" ]
    # COUNT balanced → unmapped=false
    [ "$unmapped" = "false" ]
}

@test "aggregate_build_results: COUNT-multiarch-crash — amd64 success + arm64 terminal → unmapped=true" {
    # Multi-arch stranding via COUNT: postgres amd64 emits a success record; arm64
    # crashes before emit (no record). Terminal-failed job matches {postgres}.
    # bad_build_job_count=1, failure_record_count=0 → 1 > 0 → unmapped=true.
    # merge_failed_set carry-all: prior(["postgres"]) ∪ matrix(["postgres"]) = ["postgres"].
    # Mutation locked: if COUNT gap not detected → unmapped=false → postgres in
    # recovered_candidates → merge yields [] → arm64 stranded forever.
    results='[{"container":"postgres","arch":"amd64","result":"success"}]'
    jobs='{"jobs":[{"name":"Build postgres:full (arm64)","conclusion":"failure"}]}'
    matrix='["postgres"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # COUNT gap → unmapped=true
    [ "$unmapped" = "true" ]
    # failed_this_run artifact-precise: no failure record → empty
    [ "$failed" = "[]" ]
    # merge_failed_set carry-all carries prior ∪ matrix
    run merge_failed_set '["postgres"]' "$failed" "$recovered" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    json_eq "$output" '["postgres"]'
}

@test "aggregate_build_results: COUNT-collision-crash — codex adversarial edge → unmapped=true" {
    # Codex adversarial edge: debian has a failure record; web-shell has a success
    # record; "Build web-shell:debian (arm64)" is terminal-failed, matching {web-shell,debian}.
    # A SECOND unrelated bad job "Build web-shell (amd64)" also matches {web-shell}.
    # bad_build_job_count=2 (two jobs each match ≥1 matrix container),
    # failure_record_count=1 (only debian failure record) → 2 > 1 → unmapped=true.
    # web-shell is NOT in recovered_candidates even though it has a success record,
    # because merge_failed_set carry-all overrides everything.
    # Mutation locked: if COUNT gap were ignored → unmapped=false → web-shell appears
    # in recovered_candidates → a crashed web-shell build is silently dropped.
    results=$(make_results_json "debian:failure" "web-shell:success")
    jobs='{"jobs":[
        {"name":"Build web-shell:debian (arm64)","conclusion":"failure"},
        {"name":"Build web-shell (amd64)","conclusion":"failure"}
    ]}'
    matrix='["web-shell","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    # COUNT gap: 2 bad build jobs > 1 failure record → unmapped=true
    [ "$unmapped" = "true" ]
    # failed_this_run is artifact-precise: only debian has a failure record
    json_eq "$failed" '["debian"]'
    # merge_failed_set carry-all: prior ∪ matrix carries everything
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    run merge_failed_set '["web-shell","debian"]' "$failed" "$recovered" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    json_eq "$output" '["debian","web-shell"]'
}

@test "aggregate_build_results: COUNT-infra-ignored — infra failure + all-success records → unmapped=false" {
    # Infrastructure failure with all containers succeeding:
    # "Sync base images" fails but matches no matrix container → bad_build_job_count=0.
    # All containers have success records → failure_record_count=0.
    # 0 > 0 = false, out_of_matrix=false → unmapped=false.
    # All containers recover normally — the all-13 regression is definitively blocked.
    # Mutation locked: if infra jobs were included in bad_build_job_count regardless of
    # matrix match, count=1 > 0 → unmapped=true → all containers carried forward forever.
    results=$(make_results_json \
        "ansible:success" \
        "debian:success" \
        "postgres:success" \
        "web-shell:success")
    jobs='{"jobs":[
        {"name":"Sync base images (push scope)","conclusion":"failure"},
        {"name":"Build ansible (amd64)","conclusion":"success"},
        {"name":"Build debian (amd64)","conclusion":"success"},
        {"name":"Build postgres (amd64)","conclusion":"success"},
        {"name":"Build web-shell (alpine)","conclusion":"success"}
    ]}'
    matrix='["ansible","debian","postgres","web-shell"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates | sort')
    # infra job not counted → unmapped=false
    [ "$unmapped" = "false" ]
    [ "$failed" = "[]" ]
    # all 4 containers recover
    json_eq "$recovered" '["ansible","debian","postgres","web-shell"]'
}

@test "aggregate_build_results: crashed PostgreSQL Extensions job triggers unmapped (alias lock)" {
    # Locks the postgres extension-pipeline alias in maps_to_container.
    # Scenario: build-and-push succeeded (record: postgres success); "Build PostgreSQL
    # Extensions (arm64)" crashed before its always() emit → no extension failure record.
    # The job name contains no lowercase "postgres" token, so without the alias it would
    # NOT be counted → bad_build_job_count=0, failure_record_count=0 → 0>0=false →
    # unmapped=false → postgres falsely recovered → arm64 extension retried never.
    # With alias: maps_to_container("Build PostgreSQL Extensions (arm64)"; "postgres")=true
    # → bad_build_job_count=1, failure_record_count=0 → 1>0=true → unmapped=true →
    # merge_failed_set carries postgres forward.
    # Mutation locked: removing the alias from maps_to_container → bad_build_job_count=0
    # → unmapped=false → postgres wrongly recovered.
    results='[{"container":"postgres","variant":"vector","result":"success"}]'
    jobs='{"jobs":[{"name":"Build PostgreSQL Extensions (arm64)","conclusion":"failure"}]}'
    matrix='["postgres","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # alias counts the crashed ext job → 1 bad build job > 0 failure records → unmapped=true
    [ "$unmapped" = "true" ]
    # failed_this_run is artifact-precise: no failure records → empty
    [ "$failed" = "[]" ]
    # postgres is in recovered (success record, no failure record) but merge will carry-all
    [ "$(echo "$recovered" | jq 'index("postgres") != null')" = "true" ]
    # merge_failed_set carry-all: prior ∪ matrix keeps postgres in the retry set
    run merge_failed_set '["postgres"]' "$failed" "$recovered" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq 'index("postgres") != null')" = "true" ]
}

@test "aggregate_build_results: crashed Merge Extension Manifests job triggers unmapped (alias lock)" {
    # Same shape as the Extension job test but with "Merge Extension Manifests (multi-arch)".
    # Both display names must be covered by the alias regex "PostgreSQL Extensions|Extension Manifests".
    # Mutation locked: if the alias regex omitted "Extension Manifests", this job would go
    # uncounted → bad_build_job_count=0 → unmapped=false → postgres falsely recovered.
    results='[{"container":"postgres","variant":"full","result":"success"}]'
    jobs='{"jobs":[{"name":"Merge Extension Manifests (multi-arch)","conclusion":"timed_out"}]}'
    matrix='["postgres","web-shell"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    # alias counts the merge job → 1 bad build job > 0 failure records → unmapped=true
    [ "$unmapped" = "true" ]
    [ "$failed" = "[]" ]
    # carry-all keeps postgres in retry set
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    run merge_failed_set '["postgres"]' "$failed" "$recovered" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq 'index("postgres") != null')" = "true" ]
}

@test "aggregate_build_results: succeeded PostgreSQL Extensions job is NOT counted — no spurious unmapped" {
    # Negative: when the extension job SUCCEEDS it must not increment bad_build_job_count.
    # All jobs success, all records success → bad_build_job_count=0, failure_record_count=0
    # → unmapped=false → postgres recovers normally.
    # Mutation locked: if successful extension jobs were included in bad_build_job_count
    # (e.g. by counting all extension jobs regardless of conclusion), count=1 > 0 →
    # unmapped=true → postgres carried forward on every green run → never cleared.
    results='[{"container":"postgres","variant":"full","result":"success"}]'
    jobs='{"jobs":[
        {"name":"Build PostgreSQL Extensions (amd64)","conclusion":"success"},
        {"name":"Build PostgreSQL Extensions (arm64)","conclusion":"success"},
        {"name":"Merge Extension Manifests (multi-arch)","conclusion":"success"}
    ]}'
    matrix='["postgres"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # No bad jobs → unmapped=false
    [ "$unmapped" = "false" ]
    [ "$failed" = "[]" ]
    # postgres has a success record → recovered normally
    [ "$(echo "$recovered" | jq 'index("postgres") != null')" = "true" ]
}

@test "aggregate_build_results: zero-artifact glob payload degrades safely (FIX-1 regression lock)" {
    # Mutation locked: before FIX-1, a failed gh run download left the bres/ dir
    # empty; the glob "$RUNNER_TEMP/bres/*/*.json" did NOT expand (nullglob off) so
    # jq received the literal un-expanded path string, producing the two-document
    # stream "[]\n[]" (one [] per path segment parsed as empty). That string is
    # non-empty and != "[]", so the PRIMARY branch was taken with effectively empty
    # data — all failures silently dropped. This test feeds the exact malformed
    # string to aggregate_build_results and asserts safe degradation: the helper
    # must return exit 0 with all-empty classification (fromjson? handles it).
    # In production FIX-1 prevents this string from ever reaching the helper by
    # using find+mapfile to count files before calling jq.
    malformed=$'[]\n[]'
    run aggregate_build_results "$malformed" '["postgres","web-shell"]'
    [ "$status" -eq 0 ]
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    [ "$failed" = "[]" ]
    [ "$recovered" = "[]" ]
    [ "$unmapped" = "false" ]
}

# ---------------------------------------------------------------------------
# Bake alias tests — maps_to_container bake leg
# ---------------------------------------------------------------------------

@test "aggregate_build_results: bake-leg crash — web-shell success record NOT cleanly recovered (bake alias lock)" {
    # Reproduction of codex's shape: matrix contains web-shell (a bake-managed
    # container) and others.  The arm64 bake leg crashes before its emit step —
    # no failure record is written; only a web-shell success record exists.
    # Without the bake alias, bad_build_job_count=0, failure_record_count=0 →
    # 0 > 0 = false → unmapped=false → web-shell would falsely appear in
    # recovered_candidates as a clean recovery.
    # With the bake alias: maps_to_container("Bake build (arm64)"; "web-shell")=true
    # (web-shell ∈ bake_managed) → bad_build_job_count=1, failure_record_count=0 →
    # 1 > 0 = true → unmapped=true → web-shell is NOT a clean recovery.
    # Mutation locked: removing the bake alias → bad_build_job_count=0 → unmapped=false
    # → web-shell wrongly recovered — the bake-managed container gap is silently lost.
    results=$(make_results_json "web-shell:success" "debian:success")
    jobs='{"jobs":[
        {"name":"Bake build (arm64)","conclusion":"failure"},
        {"name":"Build debian (amd64)","conclusion":"success"}
    ]}'
    matrix='["web-shell","debian","ansible"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # bake alias counts the crashed bake leg → 1 bad build job > 0 failure records
    [ "$unmapped" = "true" ]
    # failed_this_run is artifact-precise: no failure records → empty
    [ "$failed" = "[]" ]
    # web-shell appears in recovered (success record, no failure record) but
    # merge_failed_set carry-all path (unmapped=true) will carry it anyway
    # — the key assertion is that unmapped=true fires, blocking silent recovery
    [ "$(echo "$recovered" | jq 'index("web-shell") != null')" = "true" ]
    # merge_failed_set carry-all: prior ∪ matrix keeps web-shell in retry set
    run merge_failed_set '["web-shell"]' "$failed" "$recovered" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq 'index("web-shell") != null')" = "true" ]
}

@test "aggregate_build_results: a container that no file names stays to be built again after a bake build that stopped without its result" {
    local repository="$BATS_TEST_TMPDIR/repository" matrix='["unheard-of"]'
    mkdir -p "$repository/unheard-of" "$repository/debian"
    cp -r "$PROJECT_ROOT/helpers" "$repository/"
    touch "$repository/unheard-of/Dockerfile" "$repository/debian/Dockerfile"
    source "$repository/helpers/coverage-checkpoint-utils.sh"
    # amd64 gave its green result, and arm64 stopped.
    run aggregate_build_results "$(make_results_json "unheard-of:success")" "$matrix" '{"jobs":[
        {"name":"Bake build (amd64)","conclusion":"success"}, {"name":"Bake build (arm64)","conclusion":"failure"}]}'
    [ "$status" -eq 0 ]
    [ "$(jq -c . <<< "$output")" = '{"failed_this_run":[],"recovered_candidates":["unheard-of"],"unmapped_failure":true}' ]
    run merge_failed_set '[]' '[]' '["unheard-of"]' "$matrix" "$(jq .unmapped_failure <<< "$output")"
    [ "$output" = '["unheard-of"]' ]
}

@test "aggregate_build_results: bake build amd64 job name triggers anchored alias" {
    # "Bake build (amd64)" starts with "Bake build" → matched by "^Bake build" anchor.
    # Mutation locked: if the alias were removed or the anchor changed to not match this
    # name, bad_build_job_count=0 → unmapped=false → bake-managed container falsely recovered.
    results=$(make_results_json "github-runner:success")
    jobs='{"jobs":[{"name":"Bake build (amd64)","conclusion":"failure"}]}'
    matrix='["github-runner","wordpress"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # bad_build_job_count=1 (Bake build maps to github-runner via alias),
    # failure_record_count=0 → unmapped=true
    [ "$unmapped" = "true" ]
}

@test "aggregate_build_results: non-bake container still maps via token — no alias regression" {
    # Non-bake container "openresty" maps via token match, not the bake alias.
    # "Build openresty (amd64)" contains the token "openresty" → maps normally.
    # bad_build_job_count=1, failure_record_count=0 → unmapped=true (COUNT gap).
    # This confirms the token path is unaffected by the bake alias addition.
    results=$(make_results_json "openresty:success")
    jobs='{"jobs":[{"name":"Build openresty (amd64)","conclusion":"failure"}]}'
    matrix='["openresty"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    # token match fires → bad_build_job_count=1 > 0 → unmapped=true
    [ "$unmapped" = "true" ]
}

@test "aggregate_build_results: postgres alias still works alongside bake alias" {
    # Regression guard: the bake alias must not disturb the postgres alias.
    # A crashed "Build PostgreSQL Extensions (arm64)" job (no record produced)
    # must still be counted for "postgres" via the postgres alias.
    results='[{"container":"postgres","variant":"vector","result":"success"}]'
    jobs='{"jobs":[{"name":"Build PostgreSQL Extensions (arm64)","conclusion":"failure"}]}'
    matrix='["postgres","web-shell"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    # postgres alias counts the ext job → 1 bad build job > 0 failure records → unmapped=true
    [ "$unmapped" = "true" ]
    [ "$failed" = "[]" ]
}

@test "aggregate_build_results: successful bake jobs not counted — bake alias only fires on bad jobs" {
    # Negative: when ALL bake legs succeed, bad_build_job_count=0 (no bad jobs to alias),
    # failure_record_count=0 → unmapped=false → bake-managed containers recover normally.
    # Mutation locked: if bake jobs were counted regardless of conclusion, count > 0 →
    # unmapped=true on every green bake run → bake-managed containers never cleared.
    results=$(make_results_json "web-shell:success" "github-runner:success")
    jobs='{"jobs":[
        {"name":"Bake build (amd64)","conclusion":"success"},
        {"name":"Bake build (arm64)","conclusion":"success"}
    ]}'
    matrix='["web-shell","github-runner"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    recovered=$(echo "$output" | jq -c '.recovered_candidates | sort')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    # No bad jobs → unmapped=false
    [ "$unmapped" = "false" ]
    [ "$failed" = "[]" ]
    # Both bake-managed containers have success records → recovered normally
    json_eq "$recovered" '["github-runner","web-shell"]'
}

@test "aggregate_build_results: advisory Trivy scan (bake) WITH container token does NOT poison checkpoint" {
    # Realistic job name: "Trivy scan (bake) web-shell:1.7.7 (amd64)" contains the
    # container token "web-shell" as a boundary-matched substring.  Without the advisory
    # exclusion guard, token_re("web-shell") fires → bad_build_job_count=1 > 0 failure
    # records → unmapped=true → web-shell carried forward even though it built successfully.
    # The guard short-circuits maps_to_container to false for any job starting with
    # "Trivy scan (bake)" BEFORE token matching runs, so the advisory failure does not
    # inflate bad_build_job_count regardless of what tokens appear in the name.
    # Mutation locked: removing the advisory exclusion → token_re fires → unmapped=true
    # → web-shell poisoned on every Trivy SARIF-upload failure.
    results=$(make_results_json "web-shell:success" "debian:success")
    jobs='{"jobs":[
        {"name":"Trivy scan (bake) web-shell:1.7.7 (amd64)","conclusion":"failure"},
        {"name":"Build debian (amd64)","conclusion":"success"}
    ]}'
    matrix='["web-shell","debian"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates | sort')
    # advisory guard fires → bad_build_job_count=0 → unmapped=false
    [ "$unmapped" = "false" ]
    [ "$failed" = "[]" ]
    # web-shell and debian both have success records → cleanly recovered
    json_eq "$recovered" '["debian","web-shell"]'
}

@test "aggregate_build_results: advisory Attest SBOM (bake) WITH container token does NOT poison checkpoint" {
    # Realistic job name: "Attest SBOM (bake) web-shell:1.7.7" contains the container
    # token "web-shell". Without the advisory exclusion, token_re fires → unmapped=true.
    # The guard returns false before token matching → bad_build_job_count=0 → unmapped=false.
    # Mutation locked: removing the guard → token_re("web-shell") fires → unmapped=true
    # → web-shell poisoned on every attest failure.
    results=$(make_results_json "web-shell:success")
    jobs='{"jobs":[
        {"name":"Attest SBOM (bake) web-shell:1.7.7","conclusion":"failure"}
    ]}'
    matrix='["web-shell","ansible"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    # advisory guard fires → bad_build_job_count=0 → unmapped=false
    [ "$unmapped" = "false" ]
    [ "$failed" = "[]" ]
    # web-shell has a success record → IS cleanly recovered
    [ "$(echo "$recovered" | jq 'index("web-shell") != null')" = "true" ]
}

@test "aggregate_build_results: Bake merge manifests job crash triggers gate (producer alias lock)" {
    # "Bake merge manifests + DockerHub mirror" starts with "Bake merge" → INCLUDED.
    # This is a build-result-producing job; a crash before emit means no failure record.
    # COUNT invariant: bad_build_job_count=1 (job matches every bake-managed container),
    # failure_record_count=0 → 1 > 0 → unmapped=true → carry-all.
    # Mutation locked: if "Bake merge" were excluded from the alias, bad_build_job_count=0
    # → unmapped=false → bake-managed containers falsely recovered after a merge crash.
    results=$(make_results_json "web-shell:success" "github-runner:success")
    jobs='{"jobs":[
        {"name":"Bake merge manifests + DockerHub mirror","conclusion":"failure"}
    ]}'
    matrix='["web-shell","github-runner"]'
    run aggregate_build_results "$results" "$matrix" "$jobs"
    [ "$status" -eq 0 ]
    unmapped=$(echo "$output" | jq '.unmapped_failure')
    failed=$(echo "$output" | jq -c '.failed_this_run')
    # producer crash counted → bad_build_job_count=1 > 0 failure records → unmapped=true
    [ "$unmapped" = "true" ]
    [ "$failed" = "[]" ]
    # carry-all: prior ∪ matrix keeps bake-managed containers in retry set
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    run merge_failed_set '["web-shell"]' "$failed" "$recovered" "$matrix" "$unmapped"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq 'index("web-shell") != null')" = "true" ]
}

@test "extract_failed_recovered: bare-array form of large payload (>128KB) succeeds — stdin normalisation" {
    # Same as the previous test but the payload is a bare JSON array [...] rather than
    # {"jobs":[...]}.  Verifies that the stdin-path normalisation
    # (`. | if type == "object" then .jobs // [] else . end`) handles both forms
    # even at scale.
    local pad_job
    pad_job=$(jq -cn '
        {
            name: ("padding-job-XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"),
            conclusion: "success"
        }
    ')
    local big_bare
    big_bare=$(jq -cn \
        --argjson real_fail '{"name":"Build github-runner (ubuntu-2404)","conclusion":"failure"}' \
        --argjson real_ok   '{"name":"Build jekyll:4.3.4 (amd64)","conclusion":"success"}' \
        --argjson pad "$pad_job" \
        '[$real_fail, $real_ok] + [range(598) | $pad]')

    local big_len="${#big_bare}"
    [ "$big_len" -gt 131072 ] || {
        echo "FIXTURE TOO SMALL: ${big_len} bytes — padding insufficient, fix the test" >&2
        return 1
    }

    local matrix='["github-runner","jekyll"]'
    run extract_failed_recovered "$big_bare" "$matrix"
    [ "$status" -eq 0 ]

    local failed recovered
    failed=$(echo "$output" | jq -c '.failed_this_run')
    recovered=$(echo "$output" | jq -c '.recovered_candidates')
    json_eq "$failed"    '["github-runner"]'
    json_eq "$recovered" '["jekyll"]'
}

# ---------------------------------------------------------------------------
# workflow_job_timeout_limits (#2338)
# ---------------------------------------------------------------------------

@test "workflow_job_timeout_limits: reads literal and expression values" {
    wf="$BATS_TEST_TMPDIR/wf.yaml"
    cat > "$wf" <<'YAML'
jobs:
  a:
    timeout-minutes: 30
    steps:
      - name: x
        timeout-minutes: 7
  b:
    timeout-minutes: ${{ matrix.build.os == 'windows' && 120 || 60 }}
YAML
    run workflow_job_timeout_limits "$wf"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | tr '\n' ' ')" = "30 60 120 " ]
}

@test "workflow_job_timeout_limits: missing file fails" {
    run workflow_job_timeout_limits "$BATS_TEST_TMPDIR/nope.yaml"
    [ "$status" -ne 0 ]
}

@test "workflow_job_timeout_limits: auto-build matrix build limits (60 and 120) are recognised" {
    run workflow_job_timeout_limits "$ORIG_DIR/.github/workflows/auto-build.yaml"
    [ "$status" -eq 0 ]
    echo "$output" | grep -qx 60
    echo "$output" | grep -qx 120
}

@test "aggregate_build_results: a red image test is not a missing result, only the refused container is retried" {
    local workflow="${ORIG_DIR}/.github/workflows/auto-build.yaml" jobs results result
    # The names GitHub shows for the jobs of a run where the amd64 test of sslh failed.
    jobs=$(yq -o=json '.jobs' "$workflow" | jq -c '. as $jobs | {jobs: ({
        "bake-build-amd64": "success", "bake-build-arm64": "success", "test-images-arm64": "success",
        "test-images-amd64": "failure", "bake-merge": "failure"}
        | to_entries | map({name: $jobs[.key].name, conclusion: .value}))}')
    [ "$(jq '.jobs | length' <<< "$jobs")" -eq 5 ]
    [ "$(jq '[.jobs[].name | strings] | length' <<< "$jobs")" -eq 5 ]
    results='[{"container":"sslh","variant":"","tag":"v2","arch":"amd64","result":"success"},
        {"container":"sslh","variant":"","tag":"v2","arch":"arm64","result":"success"},
        {"container":"sslh","variant":"","tag":"v2","arch":"manifest","result":"failure"},
        {"container":"vector","variant":"","tag":"0.59","arch":"amd64","result":"success"},
        {"container":"vector","variant":"","tag":"0.59","arch":"arm64","result":"success"},
        {"container":"vector","variant":"","tag":"0.59","arch":"manifest","result":"success"}]'
    result=$(aggregate_build_results "$results" '["sslh","vector"]' "$jobs")
    [ "$(jq -c .failed_this_run <<< "$result")" = '["sslh"]' ]
    [ "$(jq -c .recovered_candidates <<< "$result")" = '["vector"]' ]
    [ "$(jq -c .unmapped_failure <<< "$result")" = 'false' ]

    # At the end of that run, which had both images to build again: only sslh is left.
    _setup_end sslh vector
    _issue_of sslh 4
    _issue_of vector 5
    jq -c '.[]' <<< "$results" | split -l1 --additional-suffix=.json - "$GH_STORE/results/"
    _end_of_run '["sslh","vector"]' '{"bake-plan":"success","bake-build-amd64":"success","bake-build-arm64":"success",
        "test-images-amd64":"failure","test-images-arm64":"success","bake-merge":"failure"}'
    [ "$(_left)" = '77 sslh' ]
    [ "$(issues 'map("\(.number) \(.state)") | join(" ")')" = '4 open 5 closed' ]
}

# ---------------------------------------------------------------------------
# The end of a run: the publish-coverage-checkpoint job, then the summary job, as
# the workflow writes them, with a git remote that holds the containers left to
# build again and the issues of tests/gh_issues.bash.
# ---------------------------------------------------------------------------
TAG=auto-build-coverage-master

# _setup_end [<container that an earlier run left to build again>...]
_setup_end() {
    cd "$ORIG_DIR" && rm -rf "${BATS_TEST_TMPDIR:?}"/* || return 1
    REMOTE="$BATS_TEST_TMPDIR/remote.git"
    setup_gh_issues "$BATS_TEST_TMPDIR/gh"
    yq -o=json "$PROJECT_ROOT/.github/workflows/auto-build.yaml" > "$BATS_TEST_TMPDIR/workflow.json"
    export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig"
    git config --global user.name t
    git config --global user.email t@example.test
    git config --global "url.file://$REMOTE.insteadOf" "https://x-access-token:token@github.com/me/repo"
    git init -q --bare "$REMOTE"
    mkdir -p "$BATS_TEST_TMPDIR/checkout/.github/workflows" "$BATS_TEST_TMPDIR/checkout/scripts"
    cd "$BATS_TEST_TMPDIR/checkout" || return 1
    cp -r "$PROJECT_ROOT/helpers" .
    cp "$PROJECT_ROOT/scripts/open-dep-failure-issue.sh" scripts/
    cp "$PROJECT_ROOT/.github/workflows/auto-build.yaml" .github/workflows/
    # The advice on versions that drifted reads the registries: it is not run here.
    printf '%s\n' '#!/bin/sh' 'echo "[]"' > scripts/check-version-drift.sh
    git init -q
    git remote add origin "file://$REMOTE"
    git commit -q --allow-empty -m 'chore: something'
    git tag -a -m "$(jq -cn '{sha: "x", run_id: "1", failed_containers: $ARGS.positional}' --args "$@")" "$TAG"
    git push -q origin "$TAG"
}

@test "the end of a run: a container that no file names stays to be built again after a bake job that stopped without its result" {
    _setup_end
    mkdir -p unheard-of debian
    touch unheard-of/Dockerfile debian/Dockerfile
    # amd64 gave its green result, and arm64 stopped.
    _result unheard-of 1 amd64 success
    _end_of_run '["unheard-of"]' '{"bake-plan":"success","bake-build-amd64":"success","bake-build-arm64":"failure"}' '[{"container":"unheard-of"}]'
    [ "$(_left)" = '77 unheard-of' ]

    # Both builds are green, and the merge stopped without its results.
    _setup_end
    mkdir -p unheard-of debian
    touch unheard-of/Dockerfile debian/Dockerfile
    _result unheard-of 1 amd64 success
    _result unheard-of 1 arm64 success
    _end_of_run '["unheard-of"]' '{"bake-plan":"success","bake-build-amd64":"success","bake-build-arm64":"success","bake-merge":"failure"}' '[{"container":"unheard-of"}]'
    [ "$(_left)" = '77 unheard-of' ]
}

# _issue_of <container> <number>: its issue is open.
_issue_of() {
    jq -c --arg name "$1" --argjson number "$2" '. + [{number: $number, title: "Build failed for \($name)", state: "open",
        labels: ["build-failure", "automation", "dep-attributed", "dep:\($name)"], comments: []}]' \
        "$GH_STORE/issues.json" > "$GH_STORE/new" && mv "$GH_STORE/new" "$GH_STORE/issues.json"
}

# _general_issue <number>: the general issue is open.
_general_issue() {
    jq -c --argjson number "$1" '. + [{number: $number, title: "Auto Build Failed - 2026-06-01", state: "open",
        labels: ["build-failure", "automation"], comments: []}]' "$GH_STORE/issues.json" > "$GH_STORE/new" \
        && mv "$GH_STORE/new" "$GH_STORE/issues.json"
}

# _result <container> <tag> <arch> <result>: a result file of the run.
_result() {
    jq -cn '{container: $ARGS.positional[0], variant: "", tag: $ARGS.positional[1], arch: $ARGS.positional[2],
        result: $ARGS.positional[3]}' --args "$@" > "$GH_STORE/results/$1-$2-$3.json"
}

# _end_of_run <containers> <results of jobs> [<bake images to build>]: the jobs not
# named were skipped, except the one that computes the lists of images. The run is a
# push, or the event named by EVENT. Only a push writes a checkpoint.
_end_of_run() {
    local context job published='{}' result builds='[{"container":"php"}]'
    [[ $# -lt 3 ]] || builds="$3"
    jq -c --argjson results "$2" '.jobs as $jobs | $results | to_entries
        | map(select(.value != "skipped") | {name: $jobs[.key].name, conclusion: .value, databaseId: 1})' \
        "$BATS_TEST_TMPDIR/workflow.json" > "$GH_STORE/jobs.json"
    GITHUB_SHA=$(git rev-parse HEAD)
    output=
    for job in publish-coverage-checkpoint summary; do
        mkdir -p "$BATS_TEST_TMPDIR/artifacts"
        rm -rf "$BATS_TEST_TMPDIR/temp"
        mkdir "$BATS_TEST_TMPDIR/temp"
        context=$(jq -c --arg job "$job" --argjson results "$2" --arg containers "$1" --arg sha "$GITHUB_SHA" \
            --arg builds "$builds" --argjson published "$published" --arg event "${EVENT:-push}" '{secrets: {GITHUB_TOKEN: "token"}, inputs: {},
            github: {event_name: $event, ref: "refs/heads/master", ref_name: "master", repository: "me/repo", sha: $sha, run_id: "77",
                server_url: "https://github.com", event: {head_commit: {message: "chore: something"}}},
            needs: (.jobs[$job].needs | map({(.): {result: ($results[.] // "skipped"), outputs: {}}}) | add
                | ."detect-containers" = {result: "success", outputs: {containers: $containers, count: "1", bake_builds: "[{\"container\":\"detected\"}]"}}
                | ."select-builds" = {result: ($results."select-builds" // "success"), outputs: {bake_builds: $builds}}
                | if has("publish-coverage-checkpoint") then ."publish-coverage-checkpoint" = $published else . end)}' \
            "$BATS_TEST_TMPDIR/workflow.json")
        result=$(jq -cn --argjson context "$context" --arg at "$BATS_TEST_TMPDIR" \
            '{context: $context, artifacts: "\($at)/artifacts", temp: "\($at)/temp"}' \
            | python3 "$TESTS_DIR/gha_job.py" "$BATS_TEST_TMPDIR/workflow.json" "$job" 2> "$BATS_TEST_TMPDIR/log") \
            || { cat "$BATS_TEST_TMPDIR/log"; return 1; }
        output+=$(< "$BATS_TEST_TMPDIR/log")
        [[ "$(jq -r .result <<< "$result")" == success || "$job ${EVENT:-push} $(jq -r .result <<< "$result")" == 'publish-coverage-checkpoint workflow_dispatch skipped' ]] \
            || { echo "$job: $result"; cat "$BATS_TEST_TMPDIR/log"; return 1; }
        published=$(jq -c '{result, outputs}' <<< "$result")
        [[ "$job" == summary ]] || ISSUE_MODE=$(jq -r '.outputs.issue_mode // ""' <<< "$result")
    done
}

# _left: the run that wrote the checkpoint and the containers left to build again.
_left() {
    git -C "$REMOTE" for-each-ref --format='%(contents)' "refs/tags/$TAG" | jq -r '"\(.run_id) \(.failed_containers | join(" "))"'
}

# _general_issues: the state of the general issues, one per line.
_general_issues() {
    issues 'map(select(.title | startswith("Auto Build Failed")) | .state) | join(" ")'
}

GREEN='{"bake-plan":"success","bake-build-amd64":"success","bake-build-arm64":"success",
    "test-images-amd64":"success","test-images-arm64":"success","bake-merge":"success"}'

@test "after a partial bake run every container stays to be built again, and none of their issues is closed" {
    local amd64 arm64 merge arch result
    # Earlier runs left debian and vector. This one builds debian and not vector.
    while read -r amd64 arm64 merge; do
        _setup_end debian vector
        _issue_of debian 4
        for arch in amd64 arm64 manifest; do
            [[ "$merge$arch" != skippedmanifest ]] || continue
            _result debian new "$arch" success
            _result sslh new "$arch" success
            result=failure
            [[ "$arch" == manifest ]] || result="${!arch}"
            _result php new "$arch" "$result"
        done
        _end_of_run '["debian","php","sslh"]' "{\"bake-plan\":\"success\",\"bake-build-amd64\":\"$amd64\",
            \"bake-build-arm64\":\"$arm64\",\"bake-merge\":\"$merge\"}"
        [ "$(_left)" = '77 debian php sslh vector' ]
        [ "$ISSUE_MODE" = generic ]
        [ "$(_general_issues)" = open ]
        # php has its own issue, and the one of debian was not touched.
        [ "$(issues 'map(select(.labels | index("dep:php")) | .state) | join(" ")')" = open ]
        [ "$(issues '.[] | select(.number == 4) | "\(.state) \(.comments | length)"')" = 'open 0' ]
        [ "$(issues length)" -eq 3 ]
    done <<'EOF'
failure failure failure
failure success failure
success failure failure
failure failure skipped
EOF
}

@test "after a plan or builds that did not run, a container with a green Windows job stays to be built again" {
    local plan builds
    while read -r plan builds; do
        _setup_end github-runner
        _issue_of github-runner 4
        _result github-runner windows-ltsc2022 amd64 success
        _end_of_run '["debian","github-runner"]' "{\"build-and-push\":\"success\",\"create-manifest\":\"success\",
            \"bake-plan\":\"$plan\",\"bake-build-amd64\":\"$builds\",\"bake-build-arm64\":\"$builds\"}"
        [ "$(_left)" = '77 debian github-runner' ]
        [ "$(_general_issues)" = open ]
        [ "$(issues '.[] | select(.number == 4) | "\(.state) \(.comments | length)"')" = 'open 0' ]
        [ "$(issues length)" -eq 2 ]
    done <<'EOF'
failure skipped
skipped skipped
success skipped
EOF
}

@test "a run that a newer one has overtaken writes no checkpoint and no issue, red or green" {
    local php jobs
    for php in failure success; do
        _setup_end debian
        _general_issue 3
        _result debian new amd64 success
        _result php new amd64 "$php"
        git commit -q --allow-empty -m newer
        git tag -f -a -m '{"sha":"y","run_id":"99","failed_containers":["vector"]}' "$TAG"
        git push -q -f origin "$TAG"
        git reset -q --hard HEAD~1
        jobs="$GREEN"
        [[ "$php" == success ]] || jobs='{"bake-plan":"success","bake-build-amd64":"failure","bake-build-arm64":"success","bake-merge":"failure"}'
        _end_of_run '["debian","php"]' "$jobs"
        [ "$(_left)" = '99 vector' ]
        [ "$ISSUE_MODE" = deferred ]
        [ "$(issue_writes)" -eq 0 ]
    done
}

@test "the summary finds the general issue behind those of the containers, and not one without its labels" {
    local plan='{"bake-plan":"failure"}' failure
    # The general issue is older than 250 issues of containers. An older one has its title only.
    _setup_end
    jq -nc '[{number: 3, title: "Auto Build Failed - 2026-06-01", labels: ["build-failure"]},
        {number: 7, title: "Auto Build Failed - 2026-06-01", labels: ["build-failure", "automation"]}]
        + [range(8; 258) | {number: ., title: "Build failed for c\(.)", labels: ["build-failure", "automation", "dep:c\(.)"]}]
        | map(. + {state: "open", comments: []})' > "$GH_STORE/issues.json"
    cp "$GH_STORE/issues.json" before
    _end_of_run '["debian"]' "$plan"
    [ "$ISSUE_MODE" = generic ]
    [ "$(issue_writes)" -eq 1 ]
    [ "$(issues 'map(select(.comments != []) | "\(.number) \(.comments | length)") | join(" ")')" = '7 1' ]

    # Without it, one is opened.
    jq -c 'map(select(.number != 7))' before > "$GH_STORE/issues.json"
    _end_of_run '["debian"]' "$plan"
    [ "$(issue_writes)" -eq 2 ]
    [ "$(issues 'map(select(.comments != [])) | length')" -eq 0 ]
    [[ "$(issues '.[] | select(.number > 257) | "\(.number) \(.labels | join(",")) \(.title)"')" == "258 build-failure,automation Auto Build Failed - "* ]]

    # The search fails, or stops after its first answer: nothing is written.
    for failure in none cut; do
        cp before "$GH_STORE/issues.json"
        : > "$GH_STORE/calls"
        : > "$GH_STORE/fails"
        echo 1 > "$GH_STORE/cut"
        [[ "$failure" == cut ]] || echo '^api ' > "$GH_STORE/fails"
        run _end_of_run '["debian"]' "$plan"
        [ "$status" -eq 1 ]
        [[ "$output" == *"::error::The build failure has no general issue: whether one is open could not be read."* ]]
        [ "$(issue_writes)" -eq 0 ]
    done
}

@test "a green run removes its container from the list and closes its issue and the general one" {
    local arch
    _setup_end debian vector
    _issue_of debian 4
    _general_issue 3
    for arch in amd64 arm64 manifest; do
        _result debian new "$arch" success
    done
    _end_of_run '["debian"]' "$GREEN"
    [ "$(_left)" = '77 vector' ]
    [ "$ISSUE_MODE" = per-container ]
    [ "$(issues 'map("\(.number) \(.state)") | join(" ")')" = '4 closed 3 closed' ]
}

@test "a green run started by hand on master writes no checkpoint and closes the general issue" {
    local arch
    _setup_end debian
    _issue_of debian 4
    _general_issue 3
    for arch in amd64 arm64 manifest; do
        _result debian new "$arch" success
    done
    EVENT=workflow_dispatch _end_of_run '["debian"]' "$GREEN"
    [ "$(_left)" = '1 debian' ]
    [ "$ISSUE_MODE" = '' ]
    [ "$(issues 'map("\(.number) \(.state)") | join(" ")')" = '4 open 3 closed' ]
}

@test "a run without a bake image keeps only the containers that failed" {
    local builds
    for builds in '[]' '' null; do
        _setup_end postgres
        _issue_of postgres 4
        _result openresty 1 amd64 failure
        _result postgres 18 amd64 success
        _end_of_run '["openresty","postgres"]' '{"build-and-push":"success"}' "$builds"
        [ "$(_left)" = '77 openresty' ]
        [ "$ISSUE_MODE" = per-container ]
        [ "$(_general_issues)" = '' ]
        [ "$(issues '.[] | select(.number == 4) | .state')" = closed ]
    done
}

@test "two containers that fail in one run each have their issue, which gives no cause" {
    local arch name
    _setup_end
    # sslh has an issue already, and wordpress is built on php.
    _issue_of sslh 4
    for arch in amd64 arm64 manifest; do
        _result php new "$arch" failure
        _result wordpress new "$arch" failure
        _result sslh new "$arch" failure
        _result debian new "$arch" success
    done
    _end_of_run '["debian","php","sslh","wordpress"]' '{"bake-plan":"success","bake-build-amd64":"failure","bake-build-arm64":"failure","bake-merge":"failure"}'
    for name in php wordpress; do
        [ "$(issues "map(select(.labels | index(\"dep:$name\")) | .state) | join(\" \")")" = open ]
        [ "$(issues ".[] | select(.labels | index(\"dep:$name\")) | .title")" = "🚨 [$name] Image not published (commit ${GITHUB_SHA:0:8})" ]
        [ "$(issues ".[] | select(.labels | index(\"dep:$name\")) | .body")" = "## Image not published

The run below did not publish at least one image of this container: read its log.

| Property | Value |
|----------|-------|
| **Container** | \`$name\` |
| **Commit** | \`${GITHUB_SHA:0:8}\` (\`chore: something\`) |
| **Trigger** | \`push\` |
| **Run** | [77](https://github.com/me/repo/actions/runs/77) |

---
_Auto-generated by \`scripts/open-dep-failure-issue.sh\`_" ]
    done
    [ "$(issues '.[] | select(.number == 4) | .state')" = open ]
    [ "$(issues '.[] | select(.number == 4) | .comments[] | sub("[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} UTC"; "<time>")')" = \
"## Another run that did not publish an image of this container

| Property | Value |
|----------|-------|
| **Run** | [77](https://github.com/me/repo/actions/runs/77) |
| **Trigger** | \`push\` |
| **Ref** | \`master\` |
| **Time** | <time> |" ]
    [ "$(issues 'map(select(.labels | index("dep:debian"))) | length')" -eq 0 ]
}

# _extensions_end <results of jobs> [<bake images to build>]: the end of a run of
# openresty, published, and PostgreSQL, after a run that left openresty and tor. The
# test writes the other results of the run before. OPENRESTY_ISSUE is the state of the
# issue of openresty and its comments: untouched unless the test says otherwise.
_extensions_end() {
    local arch
    _issue_of openresty 4
    _issue_of tor 5
    for arch in amd64 arm64 manifest; do
        _result openresty new "$arch" success
    done
    _end_of_run '["openresty","postgres"]' "$@"
    [ "$(_left)" = '77 openresty postgres tor' ]
    [ "$ISSUE_MODE" = generic ]
    [ "$(_general_issues)" = open ]
    [ "$(issues 'map(select(.number == 4 or .number == 5) | "\(.state) \(.comments | length)") | join(" ")')" = "${OPENRESTY_ISSUE:-open 0} open 0" ]
}

# _postgres_issue: the state of the issue of PostgreSQL, if it has one.
_postgres_issue() {
    issues 'map(select(.labels | index("dep:postgres")) | .state) | join(" ")'
}

# The bake jobs of a run whose extension job failed are green: PostgreSQL is not in them.
@test "after an extension plan that failed alone, every container stays to be built again and the general issue is opened" {
    local result
    for result in failure cancelled; do
        _setup_end openresty tor
        _extensions_end "$(jq -c --arg result "$result" '. + {"plan-extension-legs": $result}' <<< "$GREEN")"
        [ "$(_postgres_issue)" = '' ]
    done
}

@test "after a failed extension build that left its record, PostgreSQL also has its issue" {
    _setup_end openresty tor
    _result postgres '' amd64 failure
    _result postgres '' arm64 success
    _extensions_end "$(jq -c '. + {"plan-extension-legs": "success", "build-extensions": "failure"}' <<< "$GREEN")"
    [ "$(_postgres_issue)" = open ]
}

@test "after a cancelled extension build that left a failure record, every container stays to be built again" {
    _setup_end openresty tor
    _result postgres '' amd64 failure
    _extensions_end "$(jq -c '. + {"plan-extension-legs": "success", "build-extensions": "cancelled"}' <<< "$GREEN")"
    [ "$(_postgres_issue)" = open ]
}

@test "after a failed extension build without record, two failure records of another job do not hide it" {
    _setup_end openresty tor
    _result openresty old manifest failure
    _result openresty older manifest failure
    # These two are a failure of openresty, which its issue receives.
    OPENRESTY_ISSUE='open 1' _extensions_end "$(jq -c '. + {"plan-extension-legs": "success", "build-extensions": "failure", "test-images-amd64": "failure",
        "bake-merge": "failure"}' <<< "$GREEN")"
    [ "$(_postgres_issue)" = '' ]
}

@test "after a failed or cancelled extension merge every container stays to be built again, also PostgreSQL with green builds" {
    local result record
    for result in cancelled failure; do
        for record in with without; do
            _setup_end openresty tor
            _result postgres '' amd64 success
            _result postgres '' arm64 success
            [[ "$record" == without ]] || _result postgres '' multiarch failure
            _extensions_end "$(jq -c --arg result "$result" '. + {"plan-extension-legs": "success", "build-extensions": "success",
                "merge-extension-manifests": $result}' <<< "$GREEN")"
            [ "$(_postgres_issue)" = "$([[ "$record" == without ]] || echo open)" ]
        done
    done
}

@test "after a run whose lists were not computed every container stays to be built again" {
    local result extensions
    # The records of openresty are those of an earlier attempt.
    for result in failure cancelled skipped; do
        for extensions in skipped success; do
            _setup_end openresty tor
            _extensions_end "{\"select-builds\":\"$result\",\"plan-extension-legs\":\"$extensions\",
                \"build-extensions\":\"$extensions\",\"merge-extension-manifests\":\"$extensions\"}" ''
        done
    done
}

@test "after green extensions the containers of the run leave the list" {
    local arch
    _setup_end openresty tor
    _issue_of openresty 4
    for arch in amd64 arm64 manifest; do
        _result openresty new "$arch" success
        _result postgres 18 "$arch" success
    done
    _end_of_run '["openresty","postgres"]' "$(jq -c '. + {"plan-extension-legs": "success", "build-extensions": "success",
        "merge-extension-manifests": "success"}' <<< "$GREEN")"
    [ "$(_left)" = '77 tor' ]
    [ "$ISSUE_MODE" = per-container ]
    [ "$(issues '.[] | select(.number == 4) | .state')" = closed ]
    [ "$(_general_issues)" = '' ]
}
