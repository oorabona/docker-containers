#!/usr/bin/env bats
# Unit tests for helpers/bake-buildresult.sh — ADR-013 R2 slice (#595 emission)
#
# Mutation guards (named per test):
#   Change success condition (e.g. ignore digest) → success count wrong
#   Remove fail-closed on absent metadata → absent file yields success
#   Use wrong field name (e.g. "status" instead of "result") → shape mismatch
#   Use arch from cells instead of arg → arch field wrong
#   Omit warning on absent metadata → no ::warning:: annotation
#   target_id mismatch → all cells become failure even with valid metadata

load "../test_helper"
load "../bake_job"

setup() {
    export PROJECT_ROOT
    export HELPERS_DIR

    # Bake-buildresult script under test
    export BBR="${HELPERS_DIR}/bake-buildresult.sh"

    # The run of a test is not the one of the machine.
    unset "${!GITHUB_@}"

    # Suppress GHA annotations in variant-utils / list_build_matrix
    export GITHUB_ACTIONS=""
    export _DEPGRAPH_LINEAGE_DIR=/nonexistent

    # Create a per-test output directory (scope guard allows writes under
    # PROJECT_ROOT only; use mktemp under /tmp and source the script).
    export TEST_OUT_DIR
    TEST_OUT_DIR=$(mktemp -d)
    # tests/bake_job.bash makes its checkout there.
    TEST_TEMP_DIR="$TEST_OUT_DIR"
}

teardown() {
    cd "$PROJECT_ROOT"
    rm -rf "$TEST_OUT_DIR"
}

# ---------------------------------------------------------------------------
# Helper: read the real --cells output and build a complete metadata fixture
# that marks EVERY cell as success.
# ---------------------------------------------------------------------------
_all_success_meta() {
    local container="$1"
    # Get cells JSON; build a metadata object with one key per target_id.
    local cells
    cells=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells "$container")
    # Construct metadata: {target_id: {"containerimage.digest":"sha256:…"}}
    echo "$cells" | jq -c '
        reduce .[] as $cell (
            {};
            . + {($cell.target_id): {"containerimage.digest":("sha256:" + "a" * 64), "image.name":"ghcr.io/test"}}
        )
    '
}

# ---------------------------------------------------------------------------
# Helper: build a partial metadata fixture — all cells EXCEPT the last one.
# ---------------------------------------------------------------------------
_partial_meta() {
    local container="$1"
    local cells
    cells=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells "$container")
    local n
    n=$(echo "$cells" | jq 'length')
    # Include n-1 cells (exclude the last)
    echo "$cells" | jq -c --argjson n "$n" '
        .[0:($n-1)] |
        reduce .[] as $cell (
            {};
            . + {($cell.target_id): {"containerimage.digest":("sha256:" + "a" * 64), "image.name":"ghcr.io/test"}}
        )
    '
}

# ---------------------------------------------------------------------------
# MB1 + shape: all-success case — every emitted result is "success";
#              shape is exactly {container, variant, tag, arch, result}.
# ---------------------------------------------------------------------------
@test "all cells success when metadata contains every target_id with digest" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    # Every emitted file must have result="success"
    local fail_count
    fail_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^failure$' || true)
    [ "$fail_count" -eq 0 ]

    # Must have emitted at least one file
    local file_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    [ "$file_count" -gt 0 ]

    # MB3 / shape parity: each file has exactly the 5 keys defined by auto-build.yaml:1054-1061
    local shape_fail
    shape_fail=$(find "$TEST_OUT_DIR/out" -name '*.json' -exec jq -e '
        has("container") and has("variant") and has("tag") and has("arch") and has("result")
    ' {} \; | grep -c '^false$' || true)
    [ "$shape_fail" -eq 0 ]
}

# ---------------------------------------------------------------------------
# arch field in emitted files matches the supplied arch argument
# ---------------------------------------------------------------------------
@test "emitted build-result files carry the supplied arch field" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" arm64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    local wrong_arch
    wrong_arch=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.arch' {} \; | grep -cv '^arm64$' || true)
    [ "$wrong_arch" -eq 0 ]
}

# ---------------------------------------------------------------------------
# partial: missing target → failure; others → success
# ---------------------------------------------------------------------------
@test "partial metadata — cell absent from metadata emits result=failure" {
    local meta_file="$TEST_OUT_DIR/meta_partial.json"
    _partial_meta web-shell > "$meta_file"

    local cells
    cells=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells web-shell)
    local n
    n=$(echo "$cells" | jq 'length')

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    # Exactly 1 failure (the last cell)
    local fail_count
    fail_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^failure$' || true)
    [ "$fail_count" -eq 1 ]

    # n-1 successes
    local success_count
    success_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^success$' || true)
    [ "$success_count" -eq $(( n - 1 )) ]
}

# ---------------------------------------------------------------------------
# MB2 + MB5: absent metadata → fail-closed (all failure) + ::warning::
# ---------------------------------------------------------------------------
@test "absent metadata file → all cells failure (fail-closed)" {
    run bash "$BBR" "$TEST_OUT_DIR/nonexistent.json" amd64 "$TEST_OUT_DIR/out" web-shell 2>&1
    [ "$status" -eq 0 ]

    # All results must be failure
    local success_count
    success_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^success$' || true)
    [ "$success_count" -eq 0 ]

    # Must have emitted files (fail-closed writes artifacts, not just errors)
    local file_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    [ "$file_count" -gt 0 ]
}

@test "absent metadata file emits a ::warning:: annotation" {
    # Run with stderr captured to combined output (bats 'run' merges them)
    run bash "$BBR" "$TEST_OUT_DIR/nonexistent.json" amd64 "$TEST_OUT_DIR/out" web-shell 2>&1
    [ "$status" -eq 0 ]
    # ::warning:: must appear in stderr (captured via 2>&1 by run)
    [[ "$output" == *"::warning::"* ]]
}

# ---------------------------------------------------------------------------
# File naming: build-result-<container>-<tag>-<arch>.json (parity with auto-build.yaml:1061)
# ---------------------------------------------------------------------------
@test "emitted filenames match build-result-<container>-<tag>-<arch>.json pattern" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    # Each filename must conform to the naming convention
    local bad_names
    bad_names=0
    while IFS= read -r f; do
        local fname
        fname=$(basename "$f")
        # Must match build-result-<container>-<tag>-amd64.json
        if [[ "$fname" != build-result-web-shell-*-amd64.json ]]; then
            (( bad_names++ )) || true
        fi
    done < <(find "$TEST_OUT_DIR/out" -name '*.json')
    [ "$bad_names" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Shape: emitted JSON has EXACTLY 5 keys (no extras)
# ---------------------------------------------------------------------------
@test "emitted JSON has exactly 5 keys: container variant tag arch result" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    local wrong_count
    wrong_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq 'keys | length' {} \; | grep -cv '^5$' || true)
    [ "$wrong_count" -eq 0 ]
}

# ---------------------------------------------------------------------------
# container field matches the container arg
# ---------------------------------------------------------------------------
@test "emitted container field matches the requested container name" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    local wrong_container
    wrong_container=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.container' {} \; | grep -cv '^web-shell$' || true)
    [ "$wrong_container" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Cell count parity: number of emitted files equals number of --cells entries
# ---------------------------------------------------------------------------
@test "number of emitted build-result files equals --cells entry count for web-shell" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    local expected_count
    expected_count=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" \
        --cells web-shell | jq 'length')

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    local file_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    [ "$file_count" -eq "$expected_count" ]
}

# ---------------------------------------------------------------------------
# target_id key-join correctness — a metadata keyed by ACTUAL target_ids
# yields success; swapping to wrong keys yields failure (join is tight).
# ---------------------------------------------------------------------------
@test "wrong target_id keys in metadata → all cells failure (join must be tight)" {
    # Build a metadata file with wrong keys (e.g. containerids with a bogus prefix)
    jq -cn '{
        "WRONG_KEY_1": {"containerimage.digest":("sha256:" + "a" * 64),"image.name":"ghcr.io/test"},
        "WRONG_KEY_2": {"containerimage.digest":("sha256:" + "b" * 64),"image.name":"ghcr.io/test"}
    }' > "$TEST_OUT_DIR/meta_wrong.json"

    run bash "$BBR" "$TEST_OUT_DIR/meta_wrong.json" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    # All cells must be failure — none of the right target_ids are in the metadata
    local success_count
    success_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^success$' || true)
    [ "$success_count" -eq 0 ]
}

# ---------------------------------------------------------------------------
# tag field in emitted file matches cells tag (not overridden by arch arg)
# ---------------------------------------------------------------------------
@test "emitted tag field matches the cell tag (not the arch argument)" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell
    [ "$status" -eq 0 ]

    # Get expected tags from --cells
    local expected_tags
    expected_tags=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" \
        --cells web-shell | jq -r '.[].tag' | sort)

    # Get actual tags from emitted files
    local actual_tags
    actual_tags=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.tag' {} \; | sort)

    [ "$expected_tags" = "$actual_tags" ]
}

# ---------------------------------------------------------------------------
# ::notice:: summary always emitted (success path)
# ---------------------------------------------------------------------------
@test "::notice:: summary is emitted on success" {
    local meta_file="$TEST_OUT_DIR/meta_all.json"
    _all_success_meta web-shell > "$meta_file"

    run bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" web-shell 2>&1
    [ "$status" -eq 0 ]
    [[ "$output" == *"::notice::bake-buildresult:"* ]]
}

# ---------------------------------------------------------------------------
# FIX C: BAKE_GENERATE_ALL_RETAINED env controls --all-retained in --cells
# ---------------------------------------------------------------------------

# Helper: get cells count from generator directly (with or without --all-retained)
_latest_cell_count() {
    bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells "$1" | jq 'length'
}
_retained_cell_count() {
    bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells --all-retained "$1" | jq 'length'
}

@test "without BAKE_GENERATE_ALL_RETAINED, emit covers latest-only cells" {
    # terraform has more retained cells than latest-only cells.
    local latest_count
    latest_count=$(_latest_cell_count terraform)
    local retained_count
    retained_count=$(_retained_cell_count terraform)
    # Prerequisite: retained set is strictly larger than latest-only set.
    [ "$retained_count" -gt "$latest_count" ]

    # Build a metadata fixture that marks ALL cells (retained) as success so
    # the file-count diff is purely from cell enumeration, not from missing metadata.
    local meta_file="$TEST_OUT_DIR/meta_retained.json"
    cells_all=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells --all-retained terraform)
    echo "$cells_all" | jq -c '
        reduce .[] as $cell (
            {};
            . + {($cell.target_id): {"containerimage.digest":("sha256:" + "a" * 64), "image.name":"ghcr.io/test"}}
        )
    ' > "$meta_file"

    # Run WITHOUT the retained env (default: latest-only).
    run env -u BAKE_GENERATE_ALL_RETAINED bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" terraform
    [ "$status" -eq 0 ]

    local file_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    # Must match latest-only count, NOT retained count.
    [ "$file_count" -eq "$latest_count" ]
}

@test "with BAKE_GENERATE_ALL_RETAINED=true, emit covers all retained cells" {
    local retained_count
    retained_count=$(_retained_cell_count terraform)

    # Build a metadata fixture that marks ALL retained cells as success.
    local meta_file="$TEST_OUT_DIR/meta_retained.json"
    cells_all=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells --all-retained terraform)
    echo "$cells_all" | jq -c '
        reduce .[] as $cell (
            {};
            . + {($cell.target_id): {"containerimage.digest":("sha256:" + "a" * 64), "image.name":"ghcr.io/test"}}
        )
    ' > "$meta_file"

    # Run WITH BAKE_GENERATE_ALL_RETAINED=true.
    run env BAKE_GENERATE_ALL_RETAINED=true bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" terraform
    [ "$status" -eq 0 ]

    local file_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    # Must match the full retained count.
    [ "$file_count" -eq "$retained_count" ]
}

@test "scoped build-result enumeration ignores scoped-out terraform flavors" {
    local scoped_cells
    scoped_cells=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" \
        --cells --scope-flavors aws terraform)

    local scoped_count
    scoped_count=$(echo "$scoped_cells" | jq 'length')
    [ "$scoped_count" -eq 1 ]

    local meta_file="$TEST_OUT_DIR/meta_scoped.json"
    echo "$scoped_cells" | jq -c '
        reduce .[] as $cell (
            {};
            . + {($cell.target_id): {"containerimage.digest":("sha256:" + "a" * 64), "image.name":"ghcr.io/test"}}
        )
    ' > "$meta_file"

    run env SCOPE_FLAVORS=aws bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" terraform
    [ "$status" -eq 0 ]

    local file_count fail_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    fail_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^failure$' || true)

    [ "$file_count" -eq "$scoped_count" ]
    [ "$fail_count" -eq 0 ]

    local expected_tags actual_tags
    expected_tags=$(echo "$scoped_cells" | jq -r '.[].tag' | sort)
    actual_tags=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.tag' {} \; | sort)
    [ "$actual_tags" = "$expected_tags" ]
}

@test "container_scopes build-result enumeration ignores scoped-out github-runner flavors" {
    local container_scopes='{"github-runner":{"flavors":"debian-trixie"}}'
    local scoped_cells
    scoped_cells=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" \
        --cells --container-scopes "$container_scopes" github-runner)

    local scoped_count unscoped_count
    scoped_count=$(echo "$scoped_cells" | jq 'length')
    unscoped_count=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" \
        --cells github-runner | jq 'length')
    [ "$scoped_count" -gt 0 ]
    [ "$unscoped_count" -gt "$scoped_count" ]

    local meta_file="$TEST_OUT_DIR/meta_container_scopes.json"
    echo "$scoped_cells" | jq -c '
        reduce .[] as $cell (
            {};
            . + {($cell.target_id): {"containerimage.digest":("sha256:" + "a" * 64), "image.name":"ghcr.io/test"}}
        )
    ' > "$meta_file"

    run env CONTAINER_SCOPES="$container_scopes" bash "$BBR" "$meta_file" amd64 "$TEST_OUT_DIR/out" github-runner
    [ "$status" -eq 0 ]

    local file_count fail_count
    file_count=$(find "$TEST_OUT_DIR/out" -name 'build-result-*.json' | wc -l)
    fail_count=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.result' {} \; | grep -c '^failure$' || true)

    [ "$file_count" -eq "$scoped_count" ]
    [ "$fail_count" -eq 0 ]

    local expected_tags actual_tags
    expected_tags=$(echo "$scoped_cells" | jq -r '.[].tag' | sort)
    actual_tags=$(find "$TEST_OUT_DIR/out" -name '*.json' \
        -exec jq -r '.tag' {} \; | sort)
    [ "$actual_tags" = "$expected_tags" ]
}

# ---------------------------------------------------------------------------
# emit_bake_build_results reads CONTAINER_SCOPES from the environment. The generator
# refuses a filter that names a container outside the request.
# ---------------------------------------------------------------------------
_retained_scope_full='{"openvpn":{"versions":"0.0.0-none"},"terraform":{}}'
_retained_scope_narrowed='{"terraform":{}}'

_emit_retained_terraform() {
    ( BAKE_GENERATE_ALL_RETAINED=true CONTAINER_SCOPES="$1"
      source "$BBR"
      emit_bake_build_results "$TEST_OUT_DIR/absent-meta.json" amd64 "$TEST_OUT_DIR" terraform )
}

@test "retained emission: map keyed to a container outside the request is refused" {
    run _emit_retained_terraform "$_retained_scope_full"
    [ "$status" -eq 1 ]
    [[ "$output" == *"matched no Linux build cells for requested container(s): terraform"* ]]
}

@test "retained emission: map with the requested containers only enumerates their cells" {
    run _emit_retained_terraform "$_retained_scope_narrowed"
    [ "$status" -eq 0 ]
    [[ "$output" != *"matched no Linux build cells"* ]]
    compgen -G "$TEST_OUT_DIR/build-result-terraform-*-amd64.json" >/dev/null
}

# ---------------------------------------------------------------------------
# The requests to the generator: auto-build.yaml steps, executed as written.
#
# Each scenario starts from the cells routed to bake, runs a job's "Resolve bake
# container names" step, then the job's other steps with the environment their `env:`
# block declares. Only docker, the generator, the manifest merge and the mirror are
# replaced.
#
# The replacements log each request as "<latest|retained> <scopes> <containers>
# <other options>", with the scope map's keys sorted. They do not apply filters: for
# each container the generator plans the tags "new" and "old" with --all-retained, and
# "new" without. The "run:" tests cover which cells the real generator selects.
# ---------------------------------------------------------------------------
# _condition <if: of a job or a step> < <context>: prints true or false.
_condition() {
    python3 "${TESTS_DIR}/gha_expression.py" if "$1"
}

_workflow_step() {
    yq -o=json ".jobs.\"$1\".steps[] | select(.name == \"$2\")" \
        "${PROJECT_ROOT}/.github/workflows/auto-build.yaml"
}

_cells() {
    # <container>:<tag and version>:<is_latest_version>[:<flavor>] ...
    printf '%s\n' "$@" | jq -Rc 'split(":") | {container: .[0], tag: .[1], version: .[1], flavor: (.[3] // ""), is_latest_version: (.[2] == "true")}' | jq -sc .
}

# Writes to the file "step-env" the NAME=value pairs a step receives, each ended by a
# null character: its expressions are evaluated with the outputs of the resolver and the
# outcome of the manifest merge (by those steps' own ids), the lists of the run, those of
# the tested images and the job's environment. The detection has one more container, which
# no step may read there.
_step_env() {
    jq -cn --argjson step "$1" --argjson resolver "$2" --rawfile outputs outputs --arg builds "$builds" --arg final "$FINAL_BUILDS" \
        --arg merge_id "$(_workflow_step bake-merge "$MERGE_STEP" | jq -r .id)" --arg outcome "${STEP_MERGE_OUTCOME:-success}" \
        --arg amd64 "${TESTED_AMD64:-}" --arg arm64 "${TESTED_ARM64:-}" '
        ($outputs | split("\n") | map(select(contains("=")) | capture("^(?<key>[^=]+)=(?<value>.*)$")) | from_entries) as $resolved
        | {text: ($step.env // {} | to_entries | map("\(.key)=\(.value)\u0000") | add // ""),
           context: {github: {event_name: "push", repository_owner: "oorabona"}, inputs: {}, env: env,
            secrets: {DOCKERHUB_USERNAME: (env.DOCKERHUB_USERNAME // "")},
            steps: ({($merge_id): {outcome: $outcome}} + if $resolver.id then {($resolver.id): {outputs: $resolved}} else {} end),
            needs: {"test-images-amd64": {outputs: {passed_cells: $amd64}}, "test-images-arm64": {outputs: {passed_cells: $arm64}},
                "select-builds": {outputs: {bake_builds: $builds, bake_final_builds: $final}},
                "detect-containers": {outputs: {bake_final_builds: "[\"detected\"]",
                    bake_builds: ($builds | fromjson + [{container: "detected", tag: "1", is_latest_version: true}] | tojson)}}}}}' \
        | python3 "${TESTS_DIR}/gha_expression.py" render | sed -z '/^\n$/d' > step-env
}

MERGE_STEP="Canonical GHCR manifest merge (strict, fail-closed)"

# Runs one step of a job in the current directory. CONTAINER_SCOPES starts as the map
# of the run, like the variable of the workflow that a step sees unless it overrides it.
_run_plan_step() {
    local job="$1" step="$2" builds="$3" scopes="$4" resolver definition
    local -a step_env=()
    local FINAL_BUILDS="${FINAL_BUILDS:-[]}" dry_run
    # The workflow gives DRY_RUN to its jobs, from the input of the run.
    dry_run=$(yq -o=json '.env' "${PROJECT_ROOT}/.github/workflows/auto-build.yaml" \
        | jq -c --argjson input "${STEP_DRY_RUN:-false}" '{text: .DRY_RUN, context: {inputs: {dry_run: $input}}}' \
        | python3 "${TESTS_DIR}/gha_expression.py" render) || return 96
    resolver=$(_workflow_step "$job" "Resolve bake container names")
    definition=$(_workflow_step "$job" "$step")
    [[ -n "$resolver" && -n "$definition" ]] || return 90
    # The step must run after a merge that had this outcome.
    [[ "$(jq -cn --arg outcome "${STEP_MERGE_OUTCOME:-success}" --arg dry_run "$dry_run" \
        '{status: $outcome, env: {DRY_RUN: $dry_run}, steps: {"bake-merge-step": {outcome: $outcome},
            "bake-containers": {outputs: {containers: "the list"}}}}' \
        | _condition "$(jq -r '.if // ""' <<< "$definition")")" == true ]] || return 94
    mkdir -p runner
    export CONTAINER_SCOPES="$scopes" GITHUB_OUTPUT=outputs RUNNER_TEMP="$PWD/runner" \
        DRY_RUN="$dry_run" DOCKER_NO_CACHE=false
    : > outputs
    _step_env "$resolver" '{}' || return 91
    mapfile -d '' -t step_env < step-env
    env "${step_env[@]}" bash -c "$(jq -r .run <<< "$resolver")" > resolver-log || return 92
    # The scopes stay out of the job log.
    [[ ! -s resolver-log ]] || return 95
    _step_env "$definition" "$resolver" || return 93
    mapfile -d '' -t step_env < step-env
    env "${step_env[@]}" bash -c "$(jq -r .run <<< "$definition")"
}

_logging_checkout() {
    mkdir -p "$TEST_OUT_DIR/repo/scripts" "$TEST_OUT_DIR/repo/helpers" "$TEST_OUT_DIR/bin"
    cd "$TEST_OUT_DIR/repo" || return 1
    cp "${PROJECT_ROOT}"/helpers/*.sh helpers/
    local container
    for container in debian php postgres terraform wordpress; do
        mkdir -p "$container"
        cp "${PROJECT_ROOT}/$container/variants.yaml" "$container/"
    done
    export PLAN_LOG="$TEST_OUT_DIR/plan.log"
    cat > scripts/log-request.sh <<'EOF'
#!/usr/bin/env bash
plan=latest scopes=- tags='["new"]' output=bake
[[ "${BAKE_GENERATE_ALL_RETAINED:-}" == "true" ]] && plan=retained
containers=() options=()
[[ "${BAKE_GENERATE_FINAL_BUILD:-}" == "true" && "$*" != *--include-final-build* ]] && options+=(--include-final-build)
while [[ $# -gt 0 ]]; do
    case "$1" in
        --all-retained) plan=retained ;;
        --cells) output=cells ;;
        --container-scopes) scopes=$(jq -cS . <<< "$2"); shift ;;
        --scope*) options+=("$1=$2"); shift ;;
        --*) options+=("$1") ;;
        *) containers+=("$1") ;;
    esac
    shift
done
[[ "$plan" == "retained" ]] && tags='["new","old"]'
echo "$plan $scopes ${containers[*]}${options[*]:+ ${options[*]}}" >> "$PLAN_LOG"
jq -cn --arg output "$output" --argjson tags "$tags" '
    [$ARGS.positional[] as $c | $tags[] | {container: $c, tag: ., target_id: "\($c)_\(.)"}] as $cells
    | if $output == "cells" then ($cells | map(. + if .tag == "new"
        then {matrix_version: "2", variant: "", flavor: ""}
        else {matrix_version: "1", variant: "old-slim", flavor: "slim"} end))
        + if env.PLAN_HOLDS_BUILDS == "true" then env.BAKE_BUILDS_JSON | fromjson | map({container, tag, selected: true}) else [] end
      else {variable: {}, target: ($cells | map({(.target_id): {}}) | add),
            group: {default: {targets: ($cells | map(.target_id))}}}
      end' --args "${containers[@]}"
EOF
    chmod +x scripts/log-request.sh
    cp scripts/log-request.sh scripts/generate-bake-hcl.sh
    {
        cat scripts/log-request.sh
        echo 'echo "dry_run=${DRY_RUN:-false}" >> "$PLAN_LOG.merge"'
        echo 'echo "$BAKE_TESTED_AMD64 $BAKE_TESTED_ARM64" >> "$PLAN_LOG.tested"'
        echo '[[ "${MERGE_REFUSES:-false}" != true ]]'
    } > scripts/bake-merge-manifests.sh
    chmod +x scripts/bake-merge-manifests.sh
    echo 'mirror_to_dockerhub() { bash scripts/log-request.sh "$@"; }' > helpers/mirror-dockerhub.sh
    # docker buildx bake <options> -f <file> ...: records the targets it is asked to build.
    printf '%s\n' '#!/bin/sh' '[ "$1 $2 $4" = "buildx bake -f" ] || exit 1' \
        'jq -r ".group.default.targets[]" "$5" > built-targets' > "$TEST_OUT_DIR/bin/docker"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$TEST_OUT_DIR/bin/sleep"
    chmod +x "$TEST_OUT_DIR/bin/docker" "$TEST_OUT_DIR/bin/sleep"
    PATH="$TEST_OUT_DIR/bin:$PATH"
}

_plan_steps() {
    cat <<'EOF'
bake-plan|Compute bake lineage plan
bake-build-amd64|Generate bake HCL and build (amd64)
bake-build-amd64|Emit build-result artifacts (amd64)
bake-build-arm64|Generate bake HCL and build (arm64)
bake-build-arm64|Emit build-result artifacts (arm64)
bake-merge|Canonical GHCR manifest merge (strict, fail-closed)
bake-merge|Best-effort DockerHub mirror (bake)
bake-merge|Emit manifest build-result artifacts (bake)
EOF
}

# Prints the "<container>_<tag>" cells a step hands to the rest of the run.
_delivered_cells() {
    case "$1" in
        Compute*) jq -r '.[] | select(.selected | not) | "\(.container)_\(.tag)"' bake-plan.json ;;
        Generate*) cat built-targets ;;
        Emit*) jq -r '"\(.container)_\(.tag)\(if .result == "success" then "" else ":" + .result end)"' \
            .build-lineage/build-result-*.json ;;
    esac | sort | paste -sd' '
}

# <cells routed to bake> <dispatched scopes> <expected requests> <expected cells>
_assert_every_step_requests() {
    local builds="$1" scopes="$2" expected="$3" expected_cells="$4" job step cells count=0
    while IFS='|' read -r job step; do
        : > "$PLAN_LOG"
        rm -rf .build-lineage runner bake-plan.json built-targets
        # Each architecture's build leaves its own metadata; the other file is absent.
        mkdir runner
        jq -cn '[$ARGS.positional[] | {(.): {"containerimage.digest": ("sha256:" + "a" * 64)}}] | add' \
            --args $expected_cells > "runner/bake-metadata-${job##*-}.json"
        # The merge recorded every cell as published.
        printf '%s\n' $expected_cells | jq -Rc 'split("_") | {container: .[0], tag: .[1], published_tags: [.[1]]}' \
            > .bake-merge-published-tags.jsonl
        # The plan must hold the selected images: the stand-in adds them, marked.
        PLAN_HOLDS_BUILDS=$([[ "$step" != Compute* ]] || echo true) run _run_plan_step "$job" "$step" "$builds" "$scopes"
        cells="$expected_cells"
        case "$step" in
            Compute*|Generate*|Emit*) [[ "$status" -ne 0 ]] || cells=$(_delivered_cells "$step") ;;
        esac
        if [[ "$status" -ne 0 || "$(cat "$PLAN_LOG")" != "$expected" || "$cells" != "$expected_cells" ]]; then
            printf '%s / %s: status %s\n%s\nrequests:\n%s\nexpected:\n%s\ncells: %s\nexpected: %s\n' \
                "$job" "$step" "$status" "$output" "$(cat "$PLAN_LOG")" "$expected" "$cells" "$expected_cells"
            return 1
        fi
        count=$((count + 1))
    done < <(_plan_steps)
    [ "$count" -eq 8 ]
}

@test "every step asks for the versions and the flavors of the cells of the run, once" {
    _logging_checkout
    # The map of the run has a container that gave no cell, and no filter for another.
    FINAL_BUILDS='["postgres"]' _assert_every_step_requests \
        "$(_cells debian:trixie:true wordpress:6.9.4-alpine:false postgres:17:false:base postgres:17:false:vector postgres:16:false:base)" \
        '{"php":{"versions":"8.5.14-fpm-alpine"},"wordpress":{"versions":"6.9.4-alpine"}}' \
        'retained {"debian":{"versions":"trixie"},"postgres":{"flavors":"base,vector","versions":"16,17"},"wordpress":{"versions":"6.9.4-alpine"}} debian postgres wordpress --include-final-build' \
        'debian_new debian_old postgres_new postgres_old wordpress_new wordpress_old'
}

@test "every step asks without a filter on flavors for a container with a cell that has none" {
    _logging_checkout
    _assert_every_step_requests "$(_cells debian:trixie:true debian:bookworm:false:slim)" '' \
        'retained {"debian":{"versions":"bookworm,trixie"}} debian' 'debian_new debian_old'
}

@test "every step gives the scope of the run to the generator" {
    _logging_checkout
    BUILD_SCOPE=debian-trixie-base _assert_every_step_requests "$(_cells debian:trixie:true)" '' \
        'retained {"debian":{"versions":"trixie"}} debian --scope=debian-trixie-base' 'debian_new debian_old'
}

@test "the manifest merge knows that a run is dry" {
    local dry_run
    _logging_checkout
    for dry_run in true false; do
        rm -f "$PLAN_LOG" "$PLAN_LOG.merge"
        STEP_DRY_RUN=$dry_run run _run_plan_step bake-merge "$MERGE_STEP" "$(_cells debian:trixie:true)" ''
        [ "$status" -eq 0 ]
        [ "$(cat "$PLAN_LOG")" = 'retained {"debian":{"versions":"trixie"}} debian' ]
        [ "$(cat "$PLAN_LOG.merge")" = "dry_run=$dry_run" ]
    done
}

@test "the merge receives both lists of tested images, and its refusal makes the step fail" {
    _logging_checkout
    MERGE_REFUSES=true TESTED_AMD64='["amd64"]' TESTED_ARM64='["arm64"]' \
        run _run_plan_step bake-merge "$MERGE_STEP" "$(_cells debian:trixie:true)" ''
    [ "$status" -eq 1 ]
    [ "$(cat "$PLAN_LOG.tested")" = '["amd64"] ["arm64"]' ]
}

@test "the Docker Hub copy runs after a merge that refused a cell" {
    _logging_checkout
    STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Best-effort DockerHub mirror (bake)" \
        "$(_cells debian:trixie:true)" ''
    [ "$status" -eq 0 ]
    [ "$(cat "$PLAN_LOG")" = 'retained {"debian":{"versions":"trixie"}} debian' ]
}

@test "a cell is recorded as merged when the merge recorded its tags, whatever else says" {
    local builds
    _logging_checkout
    builds=$(_cells debian:trixie:true wordpress:6.9.4-alpine:false)
    # Tags of another container, or another tag, do not count.
    printf '%s\n' '{"container":"debian","tag":"new","published_tags":["new"]}' \
        '{"container":"wordpress","tag":"old","published_tags":["old"]}' > .bake-merge-published-tags.jsonl
    STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" "$builds" ''
    [ "$status" -eq 0 ]
    [ "$(_delivered_cells Emit)" = "debian_new debian_old:failure wordpress_new:failure wordpress_old" ]

    # A receipt is not that record, nor is the success of the step.
    BAKE_MERGE_RECEIPT_DIR="$PWD/.bake-merge-receipts" DRY_RUN=false bash -c \
        'source "$1/scripts/bake-merge-manifests.sh"; _emit_merge_receipt wordpress new' _ "$PROJECT_ROOT"
    [ "$(jq -r '.container + ":" + .tag' .bake-merge-receipts/*.json)" = "wordpress:new" ]
    run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" "$builds" ''
    [ "$status" -eq 0 ]
    [ "$(_delivered_cells Emit)" = "debian_new debian_old:failure wordpress_new:failure wordpress_old" ]
}

@test "a dry run, which records no tags, keeps the result of the merge step" {
    _logging_checkout
    STEP_DRY_RUN=true run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" \
        "$(_cells debian:trixie:true)" ''
    [ "$status" -eq 0 ]
    [ "$(_delivered_cells Emit)" = "debian_new debian_old" ]
}

@test "each bake build gives the list of its pushed cells, once per cell" {
    local arch a b c malformed
    c="sha256:$(printf 'c%.0s' {1..64})"
    a="sha256:$(printf 'a%.0s' {1..64})"
    b="sha256:$(printf 'b%.0s' {1..64})"
    _logging_checkout
    while read -r arch malformed; do
        rm -rf runner .build-lineage
        mkdir runner
        # terraform_old has the tag of debian_old.
        # wordpress has no usable digest, terraform_new has none at all.
        jq -cn --arg a "$a" --arg b "$b" --arg c "$c" --argjson malformed "$malformed" '{debian_new: $a, debian_old: $b,
            terraform_old: $c, wordpress_new: ($a | ascii_upcase | sub("SHA"; "sha")),
            wordpress_old: $malformed} | map_values({"containerimage.digest": .})' > "runner/bake-metadata-$arch.json"
        run _run_plan_step "bake-build-$arch" "Emit build-result artifacts ($arch)" \
            "$(_cells debian:trixie:true debian:bookworm:false wordpress:7.2.0-alpine:true wordpress:6.9.4-alpine:false terraform:1.17.2-alpine:false)" ''
        # The list leaves the step, which names the others and is red.
        [ "$status" -eq 1 ]
        [ "$(grep -o '^::error::[^ ]* ([a-z0-9]*)' <<< "$output" | sort | paste -sd' ')" = \
            "::error::terraform:new ($arch) ::error::wordpress:new ($arch) ::error::wordpress:old ($arch)" ]
        # The job gives what this step wrote.
        [ "$(yq -o=json ".jobs.\"bake-build-$arch\".outputs" "${PROJECT_ROOT}/.github/workflows/auto-build.yaml" \
            | jq -c --arg id "$(_workflow_step "bake-build-$arch" "Emit build-result artifacts ($arch)" | jq -r .id)" \
                '{text: .pushed_cells, context: {steps: {($id): {outputs: {pushed_cells: "the list"}}}}}' \
            | python3 "${PROJECT_ROOT}/tests/gha_expression.py" render)" = "the list" ]
        [ "$(grep '^pushed_cells=' outputs)" = "pushed_cells=[\
{\"container\":\"debian\",\"tag\":\"new\",\"version\":\"2\",\"variant\":\"\",\"flavor\":\"\",\"digest\":\"$a\"},\
{\"container\":\"debian\",\"tag\":\"old\",\"version\":\"1\",\"variant\":\"old-slim\",\"flavor\":\"slim\",\"digest\":\"$b\"},\
{\"container\":\"terraform\",\"tag\":\"old\",\"version\":\"1\",\"variant\":\"old-slim\",\"flavor\":\"slim\",\"digest\":\"$c\"}]" ]
    done <<EOF
amd64 "sha256:0"
amd64 "${b}b"
arm64 "$b\n"
EOF
}

# The checkout, with the real merge and mirror. debian:bad is in neither list of
# passed images, and wordpress:new did not pass on arm64.
_real_merge_checkout() {
    local arch list='' calls="$TEST_OUT_DIR/calls"
    declare -gA digests=([amd64]="sha256:$(printf 'a%.0s' {1..64})" [arm64]="sha256:$(printf 'b%.0s' {1..64})")
    _logging_checkout
    cp "$PROJECT_ROOT/scripts/bake-merge-manifests.sh" scripts/
    cp "$PROJECT_ROOT/helpers/mirror-dockerhub.sh" helpers/
    cat > scripts/generate-bake-hcl.sh <<'EOF'
#!/bin/sh
jq -cn '["debian:new","debian:bad","wordpress:new","wordpress:old"] | map(split(":") | {container: .[0], tag: .[1], variant: "", flavor: "",
    os: "linux", is_default: true, is_latest_version: (.[1] == "new"), matrix_version: .[1], full_version: "",
    intermediate_ref: "ghcr.io/oorabona/\(.[0]):\(.[1])"})'
EOF
    cat > "$TEST_OUT_DIR/bin/docker" <<EOF
#!/bin/sh
case "\$*" in
    "buildx imagetools create"*) echo "\$*" >> "$calls" ;;
    *-amd64) echo '{"digest":"${digests[amd64]}"}' ;;
    *-arm64) echo '{"digest":"${digests[arm64]}"}' ;;
    *) exit 1 ;;
esac
EOF
    for arch in amd64 arm64; do
        list=$(jq -cn --arg digest "${digests[$arch]}" --arg arch "$arch" '["debian:new", "wordpress:old", "wordpress:new"]
            | map(select($arch == "amd64" or . != "wordpress:new") | split(":")
            | {container: .[0], tag: .[1], version: .[1], variant: "", flavor: "", digest: $digest})')
        export "TESTED_${arch^^}=$list"
    done
    export DOCKERHUB_USERNAME=me
}

@test "the workflow publishes, copies and records the tested cells, and nothing of a refused one" {
    local builds upload calls="$TEST_OUT_DIR/calls"
    _real_merge_checkout
    builds=$(_cells debian:trixie:true wordpress:6.9.4-alpine:false)

    run _run_plan_step bake-merge "$MERGE_STEP" "$builds" ''
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::debian:bad refused"* ]]
    [[ "$output" == *"::error::wordpress:new refused"* ]]
    STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Best-effort DockerHub mirror (bake)" "$builds" ''
    [ "$status" -eq 0 ]
    STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" "$builds" ''
    [ "$status" -eq 0 ]

    [ "$(grep -v ' docker.io/me/' "$calls")" = "\
buildx imagetools create -t ghcr.io/oorabona/debian:new -t ghcr.io/oorabona/debian:latest ghcr.io/oorabona/debian@${digests[amd64]} ghcr.io/oorabona/debian@${digests[arm64]}
buildx imagetools create -t ghcr.io/oorabona/wordpress:old ghcr.io/oorabona/wordpress@${digests[amd64]} ghcr.io/oorabona/wordpress@${digests[arm64]}" ]
    [ "$(grep -o 'docker.io/me/.*' "$calls")" = "docker.io/me/debian:new ghcr.io/oorabona/debian:new
docker.io/me/debian:latest ghcr.io/oorabona/debian:latest
docker.io/me/wordpress:old ghcr.io/oorabona/wordpress:old" ]
    [ "$(_delivered_cells Emit)" = "debian_bad:failure debian_new wordpress_new:failure wordpress_old" ]
    # The step that uploads these results also runs after a red merge, and finds them.
    upload=$(_workflow_step bake-merge "Upload manifest build-result artifacts (bake)")
    [ "$(_condition "$(jq -r .if <<< "$upload")" <<< '{"status":"failure"}')" = true ]
    [ "$(compgen -G "$(jq -r .with.path <<< "$upload")" | wc -l)" -eq 4 ]
    # The checkpoint takes the artifacts with such a name.
    [[ "$(jq -r .with.name <<< "$upload")" == build-result-* ]]

    # Without the record of the published tags, the receipts prove nothing.
    [ "$(cat .bake-merge-receipts/*.json | wc -l)" -eq 2 ]
    rm .bake-merge-published-tags.jsonl
    STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" "$builds" ''
    [ "$status" -eq 0 ]
    [ "$(_delivered_cells Emit)" = "debian_bad:failure debian_new:failure wordpress_new:failure wordpress_old:failure" ]
}

@test "the merge step of a re-run publishes only while its branch or tag points to its commit" {
    local attempt ref at dry_run expected tree other tested_amd64 origin="$TEST_OUT_DIR/origin.git" builds calls="$TEST_OUT_DIR/calls" arch all
    _real_merge_checkout
    builds=$(_cells debian:trixie:true wordpress:6.9.4-alpine:false)
    # Every image passed.
    for arch in amd64 arm64; do
        export "TESTED_${arch^^}=$(jq -cn --arg digest "${digests[$arch]}" '["debian:new", "debian:bad", "wordpress:new", "wordpress:old"]
            | map(split(":") | {container: .[0], tag: .[1], version: .[1], variant: "", flavor: "", digest: $digest})')"
    done
    all='debian:new debian:latest debian:bad wordpress:new wordpress:latest wordpress:old'
    export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
    export GITHUB_SERVER_URL="file://$TEST_OUT_DIR" GITHUB_REPOSITORY=origin.git GITHUB_SHA
    git init -q --bare "$origin"
    tree=$(git -C "$origin" mktree < /dev/null)
    GITHUB_SHA=$(git -C "$origin" commit-tree -m one "$tree")
    other=$(git -C "$origin" commit-tree -m two "$tree")
    while read -r attempt ref at dry_run expected; do
        : > "$calls"
        git -C "$origin" update-ref refs/heads/main "${!at}"
        git -C "$origin" tag -f -a -m release v1 "${!at}" > /dev/null
        # An amd64 build that could not read its plan gave no image to test. The
        # architecture tags of the first attempt are still in the registry.
        tested_amd64="$TESTED_AMD64"
        [[ "$expected" != "no usable entry"* ]] || export TESTED_AMD64=''
        # A dry run has no list of tested images.
        [[ "$dry_run" == false ]] || export TESTED_AMD64='' TESTED_ARM64=''
        GITHUB_RUN_ATTEMPT=$attempt GITHUB_REF=refs/$ref STEP_DRY_RUN=$dry_run \
            run _run_plan_step bake-merge "$MERGE_STEP" "$builds" ''
        case "$expected" in
            published)
                [ "$status" -eq 0 ]
                [ "$(grep -o -- '-t [^ ]*' "$calls" | sed 's|-t ghcr.io/oorabona/||' | paste -sd' ')" = "$all" ]
                ;;
            planned)
                [ "$status" -eq 0 ]
                [ ! -s "$calls" ]
                [ "$(grep 'DRY-RUN: docker buildx imagetools create' <<< "$output" | grep -o -- '-t [^ ]*' \
                    | sed 's|-t ghcr.io/oorabona/||' | paste -sd' ')" = "$all" ]
                ;;
            "no usable entry"*)
                [ "$status" -eq 1 ]
                [ ! -s "$calls" ]
                [ "$(grep -c "^::error::.* refused: $expected\." <<< "$output")" -eq 4 ]
                export TESTED_AMD64="$tested_amd64"
                ;;
            *)
                [ "$status" -eq 1 ]
                [ ! -s "$calls" ]
                [ "$(grep -c "^::error::These versions are not published: .*refs/$ref.*Start a new run" <<< "$output")" -eq 1 ]
                [[ "$output" == *"$expected"* ]]
                ;;
        esac
    done <<'EOF'
2 heads/main GITHUB_SHA false published
2 heads/main other false moved
2 heads/gone GITHUB_SHA false could not read
2 heads/main GITHUB_SHA false no usable entry in the list of tested images of amd64
2 tags/v1 GITHUB_SHA false published
2 tags/v1 other false moved
2 tags/gone GITHUB_SHA false could not read
1 heads/main other false published
2 heads/main other true planned
EOF
}

# _play_bake <context>: once the lists are computed, runs the plan, the two builds, the
# two test jobs and the merge, in the checkout of tests/bake_job.bash, each with what
# the jobs before it gave. The plan can have openresty:new, sslh:new and, when the final
# images are asked for, postgres:18. $STAND_IN/refused lists the images that a test job
# refuses, as <arch> <container>.
# BAKE_PLAYED has the result of each job, BAKE_PUSHED the jobs that pushed an image of
# an architecture, and BAKE_TAGS the tags that were written.
_play_bake() {
    local context job given arch calls="$TEST_OUT_DIR/calls"
    setup_bake_job
    cp "$PROJECT_ROOT/scripts/bake-merge-manifests.sh" scripts/
    : > "$calls"
    : > "$STAND_IN/plans"
    : > "$STAND_IN/served"
    rm -rf "$TEST_TEMP_DIR/play-artifacts"
    touch "$STAND_IN/refused"
    extension_records
    jq -c 'def cell(c; t): (.[0] | .container = c | .tag = t | .target_id = "\(c)_\(t)" | .version = t | .matrix_version = t
            | . + {full_version: "", os: "linux", intermediate_ref: "ghcr.io/me/\(c):\(t)"});
        [cell("openresty"; "new"), cell("sslh"; "new"), cell("postgres"; "18") + {final: true}]' "$STAND_IN/cells.json" > "$STAND_IN/cells"
    mv "$STAND_IN/cells" "$STAND_IN/cells.json"
    cat > scripts/test-pushed-images.sh <<'EOF'
#!/usr/bin/env bash
passed=$(jq -c --arg arch "$1" --rawfile refused "$STAND_IN/refused" \
    'map(select("\($arch) \(.container)" as $image | $refused | split("\n") | index($image) | not))' <<< "$PUSHED_CELLS")
echo "passed_cells=$passed" >> "$GITHUB_OUTPUT"
[[ "$passed" == "$PUSHED_CELLS" ]]
EOF
    chmod +x scripts/*.sh
    # The tags of each architecture name what its build pushed.
    mkdir -p "$TEST_OUT_DIR/registry-bin"
    cat > "$TEST_OUT_DIR/registry-bin/docker" <<EOF
#!/usr/bin/env bash
case "\$*" in
    "buildx imagetools create"*) echo "\$*" >> "$calls" ;;
    "buildx imagetools inspect"*-a[mr][dm]64) grep "^\${!#} " "$STAND_IN/served" | cut -d' ' -f2- ;;
    *) exec "$TEST_TEMP_DIR/bin/docker" "\$@" ;;
esac
EOF
    chmod +x "$TEST_OUT_DIR/registry-bin/docker"
    PATH="$TEST_OUT_DIR/registry-bin:$PATH"
    context=$(with_lists "$1") || return 1
    BAKE_PLAYED=''
    BAKE_PUSHED=''
    for job in bake-plan bake-build-amd64 bake-build-arm64 test-images-amd64 test-images-arm64 bake-merge; do
        rm -rf .build-lineage .bake-plan .sbom-attest bake-plan.json bake-base-descriptors.json
        arch="${job##*-}"
        export JOB_PLATFORM="linux/$arch"
        bake_attempts "$([[ "$arch" == arm64 ]] && echo 'openresty_new=d sslh_new=e postgres_18=f' || echo 'openresty_new=a sslh_new=b postgres_18=c')"
        given=$(play_job "$job" "$context" '.prepared = ["Ensure /dev/net/tun"]') || return 1
        BAKE_PLAYED+=" $(jq -r .result <<< "$given")"
        # The next job clears this file.
        [[ ! -s "$STAND_IN/writes" ]] || BAKE_PUSHED+=" $job"
        context=$(jq -c --arg job "$job" --argjson given "$given" '.needs[$job] = ($given | {result, outputs})' <<< "$context")
        [[ "$job" != bake-build-* ]] || jq -r --arg arch "$arch" '.outputs.pushed_cells // "" | if . == "" then "[]" else . end | fromjson[]
            | "ghcr.io/me/\(.container):\(.tag)-\($arch) {\"digest\":\"\(.digest)\"}"' <<< "$given" >> "$STAND_IN/served"
    done
    BAKE_TAGS=$(sed 's/^buildx imagetools create //' "$calls" | grep -o -- '-t [^ ]*\|^docker.io/me/[^ ]*' | sed 's/^-t //' | sort -u | paste -sd' ')
}

OPENRESTY_TAGS='docker.io/me/openresty:latest docker.io/me/openresty:new ghcr.io/me/openresty:latest ghcr.io/me/openresty:new'

@test "bake: after a failed extension job openresty is built, tested and published, and nothing is written for PostgreSQL" {
    local change
    for change in "$EXTENSION_FAILED" "$MERGE_FAILED" "$MERGE_CANCELLED"; do
        _play_bake "$(run_context "$change")"
        [ "$BAKE_PLAYED" = ' success success success success success success' ]
        [ "$BAKE_PUSHED" = ' bake-build-amd64 bake-build-arm64' ]
        [ "$BAKE_TAGS" = "$OPENRESTY_TAGS" ]
        [ "$(grep -c postgres "$TEST_OUT_DIR/calls")" -eq 0 ]
        # The last tags join what the two builds pushed.
        [[ "$(grep -- '-t ghcr.io/me/openresty:new' "$TEST_OUT_DIR/calls")" == *" ghcr.io/me/openresty@$(index_digest a) ghcr.io/me/openresty@$(index_digest d)" ]]
        # No job asks for the final images of the containers that have extensions.
        [ "$(sort -u "$STAND_IN/plans")" = false ]
    done
}

@test "bake: beside a PostgreSQL held back, an image that the test of one architecture refuses is not published" {
    local arch
    for arch in amd64 arm64; do
        mkdir -p "$TEST_OUT_DIR/stand-in"
        echo "$arch sslh" > "$TEST_OUT_DIR/stand-in/refused"
        _play_bake "$(run_context "$EXTENSION_FAILED | .needs.\"detect-containers\".outputs.bake_builds |= (fromjson
            | . + [.[0] | .container = \"sslh\"] | tojson)")"
        [ "$BAKE_PLAYED" = "$([[ "$arch" == amd64 ]] && echo ' success success success failure success failure' || echo ' success success success success failure failure')" ]
        [ "$BAKE_TAGS" = "$OPENRESTY_TAGS" ]
    done
}

@test "bake: PostgreSQL alone with green extensions is built, tested and published" {
    _play_bake "$(run_context "$MERGE_GREEN"' | .needs."detect-containers".outputs |= (.bake_builds |= (fromjson | map(select(.container == "postgres")) | tojson))')"
    [ "$BAKE_PLAYED" = ' success success success success success success' ]
    [ "$BAKE_TAGS" = 'docker.io/me/postgres:18 docker.io/me/postgres:latest ghcr.io/me/postgres:18 ghcr.io/me/postgres:latest' ]
    # Each job asks for the final images.
    [ "$(sort -u "$STAND_IN/plans")" = true ]
}

@test "bake: a dry run writes no tag, with green and with failed extensions" {
    local change
    for change in . "$EXTENSION_FAILED"; do
        _play_bake "$(run_context "$change | .github.event_name = \"workflow_dispatch\" | .inputs = {dry_run: true, rebuild: \"force\"}")"
        [ "$BAKE_PLAYED" = ' success success success skipped skipped success' ]
        [ ! -s "$TEST_OUT_DIR/calls" ]
        [ "$BAKE_PUSHED" = '' ]
    done
}

@test "a bake build that pushed nothing gives an empty list, and its step is red" {
    _logging_checkout
    run _run_plan_step bake-build-amd64 "Emit build-result artifacts (amd64)" "$(_cells debian:trixie:true)" ''
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::debian:new (amd64) was not built and pushed"* ]]
    [ "$(grep '^pushed_cells=' outputs)" = 'pushed_cells=[]' ]
}

# ---------------------------------------------------------------------------
# A bake build whose images do not all build: the whole job of an architecture, in
# the checkout of tests/bake_job.bash, which describes the images and the attempts.
# ---------------------------------------------------------------------------
# _build <arch> <attempt>...
_build() {
    local arch="$1"
    shift
    if [[ -z "$(sent bake-plan-77)" ]]; then
        run_job bake-plan || return 1
        [[ "$(color)" == success ]] || return 1
    fi
    bake_attempts "$@"
    run_job "bake-build-$arch"
}

# _assert_build <arch> <color> <attempts made> <list for the tests> <images named> <attempt>...
# An image is in the list or it is named in the log and has a failure result.
_assert_build() {
    local arch="$1" color="$2" attempts="$3" list="$4" named="$5" image expected=''
    _build "$arch" "${@:6}" || return 1
    for image in debian:new debian:old php:new sslh:new wordpress:new; do
        [[ " $named " == *" $image "* ]] && expected+=" $image=failure" || expected+=" $image=success"
    done
    if [[ "$(color)" != "$color" || "$(attempts_made)" != "$attempts" || "$(pushed)" != "$list" ||
        "$(sed -n "s/^::error::\([^ ]*\) ($arch) was not built and pushed.*/\1/p" <<< "$output" | paste -sd' ')" != "$named" ||
        " $(results "$arch")" != "$expected" ]]; then
        printf '%s: %s\n' arch "$arch" color "$(color)" attempts "$(attempts_made)" list "$(pushed)" \
            results "$(results "$arch")" log "$output"
        return 1
    fi
}

@test "an image that does not build leaves the others in the list, and the build is red and names it" {
    local arch
    setup_bake_job
    for arch in amd64 arm64; do
        # wordpress is built on php, and base_dep is no image of the plan.
        _assert_build "$arch" failure 3 'debian:new=a debian:old=b sslh:new=c' 'php:new wordpress:new' \
            'debian_new=a debian_old=b php_new=- sslh_new=c wordpress_new=- base_dep=d' \
            'debian_new=a debian_old=b php_new=- sslh_new=c wordpress_new=- base_dep=d' \
            'debian_new=a debian_old=b php_new=- sslh_new=c wordpress_new=- base_dep=d'
        # base_dep does not build either: only the image on it is named.
        _assert_build "$arch" failure 3 'debian:new=a debian:old=b php:new=c wordpress:new=d' 'sslh:new' \
            'debian_new=a debian_old=b php_new=c sslh_new=- wordpress_new=d base_dep=-' \
            'debian_new=a debian_old=b php_new=c sslh_new=- wordpress_new=d base_dep=-' \
            'debian_new=a debian_old=b php_new=c sslh_new=- wordpress_new=d base_dep=-'
        # Two independent failures, and an image built on one of them.
        _assert_build "$arch" failure 3 'debian:old=b sslh:new=c' 'debian:new php:new wordpress:new' \
            'debian_new=- debian_old=b php_new=- sslh_new=c wordpress_new=- base_dep=d' \
            'debian_new=- debian_old=b php_new=- sslh_new=c wordpress_new=- base_dep=d' \
            'debian_new=- debian_old=b php_new=- sslh_new=c wordpress_new=- base_dep=d'
    done
}

@test "an image has the digest of its last attempt that gave a valid one" {
    local arch last
    setup_bake_job
    for arch in amd64 arm64; do
        # debian:new changes, the second attempt loses debian:old, the third php:new.
        _assert_build "$arch" failure 3 'debian:new=e debian:old=b php:new=f sslh:new=c' 'wordpress:new' \
            'debian_new=a debian_old=b php_new=- sslh_new=c wordpress_new=-' \
            'debian_new=d debian_old=- php_new=f sslh_new=c wordpress_new=-' \
            'debian_new=e debian_old=- php_new=- sslh_new=c wordpress_new=-'
    done
    # Upper case letters, and a line break after the digits.
    _assert_build amd64 failure 3 'debian:new=a debian:old=e php:new=c sslh:new=f' 'wordpress:new' \
        'debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new=-' \
        'debian_new=A debian_old=e php_new=b+ sslh_new=f wordpress_new=-' stop
    # The last attempt leaves no metadata, or something that is not one object.
    for last in stop truncated two-documents; do
        _assert_build amd64 failure 3 'debian:new=d debian:old=b sslh:new=c' 'php:new wordpress:new' \
            'debian_new=a debian_old=b php_new=- sslh_new=c wordpress_new=-' \
            'debian_new=d debian_old=- php_new=- sslh_new=c wordpress_new=-' "$last"
    done
}

@test "an attempt whose metadata cannot be written fails, and leaves what was kept" {
    local arch refused ready all='debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new=e'
    setup_bake_job
    for arch in amd64 arm64; do
        _assert_build "$arch" success 2 'debian:new=f debian:old=b php:new=c sslh:new=d wordpress:new=e' '' \
            "full $all" "${all/=a/=f}"
        [[ "$output" == *"::warning::The metadata of a bake attempt cannot be written"* ]]
        _assert_build "$arch" failure 3 'debian:new=f debian:old=b sslh:new=d' 'php:new wordpress:new' \
            'debian_new=f debian_old=b php_new=- sslh_new=d wordpress_new=-' "full $all" "full $all"
    done
}

@test "a build result that cannot be read makes the job red" {
    local arch content all='debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new=e'
    setup_bake_job
    mkdir "$STAND_IN/left"
    for arch in amd64 arm64; do
        for content in '' '{"container":'; do
            printf '%s' "$content" > "$STAND_IN/left/build-result-other-1-$arch.json"
            _build "$arch" "$all"
            [ "$(color)" = failure ]
            [[ "$output" == *"::error::build-result-other-1-$arch.json ($arch) was not built and pushed"* ]]
            [ "$(pushed)" = 'debian:new=a debian:old=b php:new=c sslh:new=d wordpress:new=e' ]
        done
    done
}

@test "an image whose only digest is not valid makes the job of a green build red" {
    local arch
    setup_bake_job
    for arch in amd64 arm64; do
        _assert_build "$arch" failure 1 'debian:new=a php:new=c wordpress:new=e' 'debian:old sslh:new' \
            'debian_new=a debian_old=b+ php_new=c sslh_new=D wordpress_new=e'
        [ "$(outcome "Generate bake HCL and build ($arch)")" = success ]
    done
}

@test "a build is green when its last attempt is, and red when it is not, whatever the list holds" {
    local arch all='debian:new=a debian:old=b php:new=c sslh:new=d wordpress:new=e'
    setup_bake_job
    for arch in amd64 arm64; do
        _assert_build "$arch" success 2 "$all" '' \
            'debian_new=f debian_old=- php_new=- sslh_new=- wordpress_new=-' \
            'debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new=e'
        _assert_build "$arch" success 3 "$all" '' stop \
            'debian_new=f debian_old=- php_new=- sslh_new=- wordpress_new=-' \
            'debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new=e'
        # The attempt that recovers says nothing of the images it did not push again.
        _assert_build "$arch" success 2 "$all" '' \
            'debian_new=a debian_old=b php_new=- sslh_new=d wordpress_new=-' 'php_new=c wordpress_new=e'
        # Each attempt lost one image, and together they give them all.
        _assert_build "$arch" failure 3 "$all" '' \
            'debian_new=- debian_old=b php_new=c sslh_new=d wordpress_new=e' \
            'debian_new=a debian_old=- php_new=c sslh_new=d wordpress_new=e' \
            'debian_new=a debian_old=b php_new=- sslh_new=d wordpress_new=e'
    done
}

@test "a build of a pull request stops at its first failure and pushes nothing" {
    local arch image='debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new'
    setup_bake_job
    run_job bake-plan '.github.event_name = "pull_request"'
    for arch in amd64 arm64; do
        bake_attempts "$image=e"
        run_job "bake-build-$arch" '.github.event_name = "pull_request"'
        [ "$(color)" = success ]
        [[ "$(cat "$STAND_IN/docker-calls")" != *--jobs* ]]
        [ "$(attempts_made)" -eq 1 ]
        [ ! -e "$STAND_IN/writes" ]
        bake_attempts "$image=-" "$image=-" "$image=-"
        run_job "bake-build-$arch" '.github.event_name = "pull_request"'
        [ "$(color)" = failure ]
        [ "$(attempts_made)" -eq 3 ]
        [ ! -e "$STAND_IN/writes" ]
    done
}

# _build_runner <arch> <versions of github-runner in the run> <attempt>...: the archive of
# a version that the file refused names cannot be prepared. The file prepared has the
# calls of the script, one on each line. RUN_CHANGE changes the context of the run.
_build_runner() {
    local arch="$1" builds
    builds=$(jq -c --arg versions "$2" '. + ($versions | split(" ") | map(select(. != "")
        | (., "\(.)-dev") as $tag | {container: "github-runner", tag: $tag, version: $tag | rtrimstr("-dev"), is_latest_version: false}))' <<< "$BAKE_BUILDS")
    rm -rf github-runner/runner*
    : > "$STAND_IN/prepared"
    bake_attempts "${@:3}"
    BAKE_BUILDS="$builds" run_job "bake-build-$arch" "${RUN_CHANGE:-.}"
}

@test "each architecture prepares the archive of each selected version of the runner, and builds without those it could not prepare" {
    local arch refused ready all='debian_new=a debian_old=b php_new=c sslh_new=d wordpress_new=e'
    setup_bake_job
    # The same plan with an image of each version of the runner.
    cp "$STAND_IN/cells.json" "$STAND_IN/five.json"
    jq '. + [("2.339.1", "2.339.0") as $version | .[0] + {container: "github-runner", tag: $version, version: $version,
        matrix_version: $version, target_id: "github-runner_\($version)"}]' "$STAND_IN/five.json" > "$STAND_IN/with-runner.json"
    run_job bake-plan
    : > "$STAND_IN/refused"
    cat > github-runner/prepare-build-context.sh <<'EOF'
echo "$*" >> "$STAND_IN/prepared"
! grep -qxF "$1" "$STAND_IN/refused" || exit 1
echo "$*" > "github-runner/runner-$1.tar.gz"
EOF
    for arch in amd64 arm64; do
        # An older version and the latest one, whatever the plan calls latest.
        _build_runner "$arch" "2.339.1 2.339.0" "$all"
        [ "$(color)" = success ]
        [ "$(sort "$STAND_IN/prepared")" = "2.339.0 $arch linux
2.339.1 $arch linux" ]
        [ "$(cat "$STAND_IN/context")" = "runner-2.339.0.tar.gz: 2.339.0 $arch linux
runner-2.339.1.tar.gz: 2.339.1 $arch linux" ]

        _build_runner "$arch" 2.339.0 "$all"
        [ "$(cat "$STAND_IN/prepared")" = "2.339.0 $arch linux" ]

        # Without an image of the runner, nothing is downloaded.
        _build_runner "$arch" '' "$all"
        [ "$(color)" = success ]
        [ ! -s "$STAND_IN/prepared" ]

        # Nor in a dry run, which builds no image.
        RUN_CHANGE='.github.event_name = "workflow_dispatch" | .inputs.dry_run = true' _build_runner "$arch" "2.339.1 2.339.0" "$all"
        [ "$(color)" = success ]
        [ "$(attempts_made)" -eq 0 ]
        [ ! -s "$STAND_IN/prepared" ]

        # One version cannot be prepared, the first or the last: the other one is, and the
        # build starts. The stand-in fails the build of this image: the other one keeps its digest.
        cp "$STAND_IN/with-runner.json" "$STAND_IN/cells.json"
        for refused in 2.339.0 2.339.1; do
            ready=$([[ "$refused" == 2.339.0 ]] && echo 2.339.1 || echo 2.339.0)
            echo "$refused" > "$STAND_IN/refused"
            _build_runner "$arch" "2.339.1 2.339.0" "$all github-runner_$ready=f github-runner_$refused=-"{,,}
            [ "$(color)" = failure ]
            [ "$(attempts_made)" -eq 3 ]
            [ "$(asked)" = 'debian_new debian_old github-runner_2.339.0 github-runner_2.339.1 php_new sslh_new wordpress_new' ]
            [ "$(cat "$STAND_IN/context")" = "runner-$ready.tar.gz: $ready $arch linux" ]
            [ "$(pushed | tr ' ' '\n' | sort | paste -sd' ')" = "debian:new=a debian:old=b github-runner:$ready=f php:new=c sslh:new=d wordpress:new=e" ]
            [[ "$output" == *"::warning::The runner archive $refused ($arch) could not be prepared"* ]]
            [[ "$output" != *"The runner archive $ready"* ]]
        done
        : > "$STAND_IN/refused"
        cp "$STAND_IN/five.json" "$STAND_IN/cells.json"
    done

    # The same without the script.
    rm github-runner/prepare-build-context.sh
    _build_runner amd64 2.339.0 "$all"
    [ "$(attempts_made)" -eq 1 ]
    [[ "$output" == *"::warning::The runner archive 2.339.0 (amd64) could not be prepared"* ]]
}

@test "without the list of an architecture, nothing is published and every image has a failure record" {
    local arch builds calls="$TEST_OUT_DIR/calls"
    _real_merge_checkout
    builds=$(_cells debian:trixie:true wordpress:6.9.4-alpine:false)
    for arch in amd64 arm64; do
        rm -f "$calls" .bake-merge-published-tags.jsonl
        (
            export "TESTED_${arch^^}="
            run _run_plan_step bake-merge "$MERGE_STEP" "$builds" ''
            [ "$status" -eq 1 ]
            [ "$(grep -c "^::error::.* refused: no usable entry in the list of tested images of $arch\." <<< "$output")" -eq 4 ]
        )
        [ ! -e "$calls" ]
        STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" "$builds" ''
        [ "$status" -eq 0 ]
        [ "$(_delivered_cells Emit)" = "debian_bad:failure debian_new:failure wordpress_new:failure wordpress_old:failure" ]
    done
}

@test "failed merge: the cells are recorded as failed" {
    _logging_checkout
    STEP_MERGE_OUTCOME=failure run _run_plan_step bake-merge "Emit manifest build-result artifacts (bake)" \
        "$(_cells debian:trixie:true wordpress:6.9.4-alpine:false)" ''
    [ "$status" -eq 0 ]
    [ "$(_delivered_cells Emit)" = "debian_new:failure debian_old:failure wordpress_new:failure wordpress_old:failure" ]
}

# ---------------------------------------------------------------------------
# Whole runs, with the real detection, generator, results, merge and copy. Only the
# registries, the network, the builds, the image test and the downloads are replaced.
# The checkout has five containers of the repository with fixed versions, so that the
# expected lists do not follow the updates.
# ---------------------------------------------------------------------------
_setup_fleet() {
    local container bin="$TEST_TEMP_DIR/bin"
    FLEET="$TEST_TEMP_DIR/fleet"
    export FLEET
    mkdir -p "$FLEET" "$bin" "$TEST_TEMP_DIR/repository/scripts"
    cd "$TEST_TEMP_DIR/repository" || return 1
    cp -r "$PROJECT_ROOT"/{make,helpers} .
    cp -r "$PROJECT_ROOT"/scripts/* scripts/
    for container in debian github-runner php postgres wordpress; do
        cp -r "$PROJECT_ROOT/$container" .
    done
    rm -rf github-runner/runner*
    _fix_versions php 8.6.1-fpm-alpine 8.5.14-fpm-alpine
    _fix_versions wordpress 7.2.0-alpine 6.9.4-alpine
    _fix_versions github-runner 2.339.1 2.339.0
    _fix_versions postgres 18 17
    yq -i '.versions[].variants |= map(select(.name == "base" or .name == "vector")) | .tests.e2e.flavor = "vector"' postgres/variants.yaml
    printf '%s\n' '#!/bin/sh' 'case "$1" in --tag-suffix) echo -alpine ;; 17) [ -e "$FLEET/detected" ] && echo 17.10-alpine || echo 17.9-alpine ;; *) echo 18.3-alpine ;; esac' > postgres/version.sh
    # The test of the images accepts them all.
    printf '%s\n' '#!/bin/sh' 'echo "passed_cells=$PUSHED_CELLS" >> "$GITHUB_OUTPUT"' > scripts/test-pushed-images.sh
    chmod +x scripts/*.sh postgres/version.sh
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$bin/sleep"
    printf '%s\n' '#!/bin/sh' 'exit 1' | tee "$bin/gh" "$bin/skopeo" "$bin/syft" > /dev/null
    # curl gives the runner archives, and nothing else.
    cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *https://github.com/actions/runner/releases/download/* ]] || exit 22
echo "${*: -3:1}" >> "$FLEET/downloads"
echo "${*: -3:1}" > "${!#}"
EOF
    # docker builds what it is asked for, the targets that the command names or else the
    # default group, and the targets on which these are based. It
    # logs the images by name, without the suffix of the architecture, and the image of the
    # run that each one is built on. Without one, BuildKit reads the FROM in the registry:
    # for wordpress, the log has the reference that the call gives.
    # Each image has its own digest on each architecture, which the file digests describes,
    # and each tag is logged with the images that it joins, or the tag that it copies.
    cat > "$bin/docker" <<'EOF'
#!/usr/bin/env bash
digest_of() {
    local digest
    digest="sha256:$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)"
    echo "$digest $1" >> "$FLEET/digests"
    echo "$digest"
}
case "$*" in
    "buildx bake"*)
        shift 2
        asked=()
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -f) file="$2"; shift ;;
                --metadata-file) metadata="$2"; shift ;;
                --set) arch="${2##*/}"; shift ;;
                -*) ;;
                *) asked+=("$1") ;;
            esac
            shift
        done
        jq -r --arg arch "$arch" '.target as $targets | ($ARGS.positional | if . == [] then ["default"] else . end) as $names
            | .group as $groups | [$names[] | $groups[.].targets // [.] | .[]] as $asked
            | ($asked - ($targets | keys) | if . != [] then error("no target \(.)") else . end)
            | def image: $targets[.].tags[0] | split("/")[-1] | rtrimstr("${ARCH_SUFFIX}");
            def bases: [$targets[.].contexts // {} | .[] | select(startswith("target:")) | ltrimstr("target:")];
            ($asked[] | "asked \($arch) \(image)"),
            ([$asked[] | recurse(bases[])] | unique[] | "built \($arch) \(image)"),
            ($asked[] | (if startswith("wordpress_") then $targets[.] | "\(.args.REMOTE_CR)/php:\(.args.PHP_TAG)" as $from | .contexts[$from, ($from | rtrimstr(":latest"))] // $from
                else "its FROM" end) as $named | "base \($arch) \(image) on \([bases[] | image] | join(",") | if . != "" then . else $named end)")' "$file" --args "${asked[@]}" >> "$FLEET/log" || exit 1
        while read -r target image; do
            jq -n --arg target "$target" --arg digest "$(digest_of "$image-$arch")" '{($target): {"containerimage.digest": $digest}}'
        done < <(jq -r '.target | to_entries[] | "\(.key) \(.value.tags[0] | split("/")[-1] | rtrimstr("${ARCH_SUFFIX}"))"' "$file") \
            | jq -s add > "$metadata"
        ;;
    "buildx imagetools create"*)
        shift 3
        tags=() sources=()
        while [[ "$1" == -t ]]; do tags+=("$2"); shift 2; done
        for source in "$@"; do
            [[ "$source" != *@* ]] || source="${source%@*}@$(sed -n "s/^${source##*@} //p" "$FLEET/digests" | sort -u)"
            sources+=("$source")
        done
        for tag in "${tags[@]}"; do
            echo "tag $tag" >> "$FLEET/log"
            echo "sources $tag $(printf '%s\n' "${sources[@]}" | sort | paste -sd+)" >> "$FLEET/log"
        done
        ;;
    *"json .Image"*) echo '{"config":{"Env":["PG_VERSION=17.9"]}}' ;;
    *-amd64 | *-arm64) printf '{"digest":"%s"}\n' "$(digest_of "$(basename "${!#}")")" ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$bin"/*
    PATH="$bin:$PATH"
}

# _fix_versions <container> <latest> <older>
_fix_versions() {
    latest="$2" older="$3" yq -i '.versions = [.versions[0] * {"tag": strenv(latest)}, .versions[0] * {"tag": strenv(older)}]' "$1/variants.yaml"
}

# _play_run <jq change to a context: the event and the inputs of the run>: plays the
# detection, the lists and the bake jobs, each with what the jobs before it gave.
# PLAYED has the jobs that started and their results.
_play_run() {
    local context job given
    : > "$FLEET/log"
    : > "$FLEET/downloads"
    rm -rf "$TEST_TEMP_DIR/play-artifacts" "$FLEET/detected"
    context=$(jq -cn '{inputs: {}, secrets: {GITHUB_TOKEN: "token", DOCKERHUB_USERNAME: "me", DOCKERHUB_TOKEN: "token"},
        github: {event_name: "workflow_dispatch", ref: "refs/heads/master", repository: "me/repo", repository_owner: "me", actor: "me",
            run_id: "77", run_attempt: "1", event: {}},
        needs: {"plan-extension-legs": {result: "skipped"}, "build-extensions": {result: "skipped"},
            "merge-extension-manifests": {result: "skipped"}, "sync-base-images": {result: "success"}}}' | jq -c "$1")
    PLAYED=''
    for job in detect-containers select-builds bake-plan bake-build-amd64 bake-build-arm64 test-images-amd64 test-images-arm64 bake-merge; do
        rm -rf .build-lineage .bake-merge* bake-plan.json bake-base-descriptors.json github-runner/runner*
        given=$(play_job "$job" "$context" '.inside = ["detect-containers"] | .prepared = ["Ensure /dev/net/tun"]') || return 1
        context=$(jq -c --arg job "$job" --argjson given "$given" '.needs[$job] = ($given | {result, outputs})' <<< "$context")
        [[ "$(jq -r .result <<< "$given")" == skipped ]] || PLAYED+=" $job=$(jq -r .result <<< "$given")"
        case "$job" in
            # A new PostgreSQL appears upstream once the run has read its version.
            detect-containers) touch "$FLEET/detected" ;;
            select-builds)
                _log_images selected <<< "$(jq -r .outputs.bake_builds <<< "$given")"
                _log_images matrix <<< "$(jq -r .outputs.matrix_builds <<< "$given")"
                ;;
            bake-plan) [[ ! -e bake-plan.json ]] || _log_images planned < bake-plan.json ;;
            bake-build-*)
                _log_images "result ${job##*-}" <<< "$(jq -r '.outputs.pushed_cells // "" | if . == "" then "[]" else . end' <<< "$given")"
                # The results that the next jobs download.
                find "$TEST_TEMP_DIR/play-artifacts/build-result-bake-${job##*-}-77" -name '*.json' -exec cat {} + 2> /dev/null \
                    | jq -r --arg arch "${job##*-}" '"handed \($arch) \(.container):\(.tag)" + (if .result == "success" and .arch == $arch then "" else " \(.result) \(.arch)" end)' >> "$FLEET/log"
                ;;
        esac
    done
}

_log_images() {
    jq -r --arg as "$1" '.[] | "\($as) \(.container):\(.tag)"' >> "$FLEET/log"
}

# _logged <what>: what the last run logged under this name, sorted, with its repetitions.
_logged() {
    sed -n "s|^$1 ||p" "$FLEET/log" | sort | paste -sd' '
}

# _assert_published <images> <tags>: every stage of the last run has exactly these images,
# each once, and the merge and the copy wrote exactly these tags, each once. A tag that is
# not the one of its image is written <tag>=<image>. The merge joins the image of each
# architecture, and the copy takes the tag that the merge wrote.
_assert_published() {
    local images tags stage expected tag image
    images=$(printf '%s\n' $1 | sort | paste -sd' ')
    tags=$(printf '%s\n' $2 | sed 's/=.*//' | sort | paste -sd' ')
    for tag in $2; do
        image="${tag#*=}" tag="${tag%%=*}"
        echo "sources docker.io/me/$tag ghcr.io/me/$tag"
        echo "sources ghcr.io/me/$tag ghcr.io/me/${image%%:*}@$image-amd64+ghcr.io/me/${image%%:*}@$image-arm64"
    done | sort > "$FLEET/expected-sources"
    diff <(grep '^sources ' "$FLEET/log" | sort) "$FLEET/expected-sources" || { tail -60 "$TEST_TEMP_DIR/play-log"; return 1; }
    for stage in selected planned 'asked amd64' 'asked arm64' 'result amd64' 'result arm64' 'handed amd64' 'handed arm64' 'tag ghcr.io/me/' 'tag docker.io/me/'; do
        [[ "$stage" == tag* ]] && expected="$tags" || expected="$images"
        if [[ "$(sed -n "s|^$stage *||p" "$FLEET/log" | sort | paste -sd' ')" != "$expected" ]]; then
            printf '%s:\n%s\nexpected:\n%s\n' "$stage" "$(grep "^$stage" "$FLEET/log")" "$expected"
            tail -60 "$TEST_TEMP_DIR/play-log"
            return 1
        fi
    done
    [[ "$PLAYED" == ' detect-containers=success select-builds=success bake-plan=success bake-build-amd64=success bake-build-arm64=success test-images-amd64=success test-images-arm64=success bake-merge=success' ]] || { echo "$PLAYED"; return 1; }
}

RUNNER_IMAGES='github-runner:2.339.0 github-runner:2.339.0-dev github-runner:2.339.0-debian-trixie github-runner:2.339.0-debian-trixie-dev
github-runner:2.339.1 github-runner:2.339.1-dev github-runner:2.339.1-debian-trixie github-runner:2.339.1-debian-trixie-dev'
RUNNER_TAGS="$RUNNER_IMAGES github-runner:latest=github-runner:2.339.1 github-runner:latest-ubuntu-2404-dev=github-runner:2.339.1-dev
github-runner:latest-debian-trixie-base=github-runner:2.339.1-debian-trixie github-runner:latest-debian-trixie-dev=github-runner:2.339.1-debian-trixie-dev"

ONE_VARIANT='.inputs = {rebuild: "none", container: "github-runner", scope_versions: "2.339.0", scope: "debian-trixie-base"}'

@test "run: a push that changes one container builds, tests and publishes all its versions, and its Windows images go to the matrix" {
    local before
    _setup_fleet
    export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
    git init -q .
    git add . && git commit -q -m one
    before=$(git rev-parse HEAD)
    echo '# changed' >> github-runner/Dockerfile.linux
    git commit -q -a -m two
    _play_run ".github |= (.event_name = \"push\" | .ref = \"refs/heads/main\" | .event.before = \"$before\" | .sha = \"$(git rev-parse HEAD)\")"
    _assert_published "$RUNNER_IMAGES" "$RUNNER_TAGS"
    [ "$(_logged matrix)" = 'github-runner:2.339.0-windows-ltsc2022 github-runner:2.339.0-windows-ltsc2022-dev github-runner:2.339.1-windows-ltsc2022 github-runner:2.339.1-windows-ltsc2022-dev' ]
}

@test "run: an older version of one container and the latest of another, and nothing else" {
    _setup_fleet
    _play_run '.inputs = {rebuild: "none", container_scopes: "{\"php\":{\"versions\":\"8.5.14-fpm-alpine\"},\"debian\":{}}"}'
    _assert_published 'debian:trixie php:8.5.14-fpm-alpine' 'debian:trixie debian:latest=debian:trixie php:8.5.14-fpm-alpine'
}

@test "run: a dry run plans the same images, and builds and writes nothing" {
    _setup_fleet
    _play_run '.inputs = {rebuild: "none", dry_run: true, container_scopes: "{\"php\":{\"versions\":\"8.5.14-fpm-alpine\"},\"debian\":{}}"}'
    [ "$PLAYED" = ' detect-containers=success select-builds=success bake-plan=success bake-build-amd64=success bake-build-arm64=success bake-merge=success' ]
    [ "$(_logged selected)" = 'debian:trixie php:8.5.14-fpm-alpine' ]
    [ "$(_logged planned)" = 'debian:trixie php:8.5.14-fpm-alpine' ]
    [ "$(grep -v '^selected\|^planned' "$FLEET/log")" = '' ]
    # The merge says what it would write.
    [ "$(grep 'DRY-RUN: docker buildx imagetools create' "$TEST_TEMP_DIR/play-log" | grep -o -- '-t ghcr[^ ]*' | paste -sd' ')" = \
        '-t ghcr.io/me/debian:trixie -t ghcr.io/me/debian:latest -t ghcr.io/me/php:8.5.14-fpm-alpine' ]
    : > "$TEST_TEMP_DIR/play-log"

    # One variant of one older version, as in the run that publishes it.
    _play_run "$ONE_VARIANT | .inputs.dry_run = true"
    [ "$PLAYED" = ' detect-containers=success select-builds=success bake-plan=success bake-build-amd64=success bake-build-arm64=success bake-merge=success' ]
    [ "$(_logged selected)" = github-runner:2.339.0-debian-trixie ]
    [ "$(_logged planned)" = github-runner:2.339.0-debian-trixie ]
    [ "$(grep -v '^selected\|^planned' "$FLEET/log")" = '' ]
    [ "$(grep 'DRY-RUN: docker buildx imagetools create' "$TEST_TEMP_DIR/play-log" | grep -o -- '-t ghcr[^ ]*' | paste -sd' ')" = \
        '-t ghcr.io/me/github-runner:2.339.0-debian-trixie' ]
}

@test "run: one older version of PostgreSQL is published alone, with the alias of its precise version" {
    _setup_fleet
    _play_run '.inputs = {rebuild: "none", container: "postgres", scope_versions: "17"}'
    _assert_published 'postgres:17-alpine postgres:17-alpine-vector' \
        'postgres:17-alpine postgres:17.9-alpine=postgres:17-alpine postgres:17-alpine-vector postgres:17.9-alpine-vector=postgres:17-alpine-vector'
}

@test "run: the weekly rebuild publishes every Linux version once" {
    _setup_fleet
    _play_run '.inputs = {rebuild: "all", build_all_retained: "true", skip_extensions: "true", scope: "linux"}'
    _assert_published "$RUNNER_IMAGES debian:trixie php:8.5.14-fpm-alpine php:8.6.1-fpm-alpine postgres:17-alpine postgres:17-alpine-vector
        postgres:18-alpine postgres:18-alpine-vector wordpress:6.9.4-alpine wordpress:7.2.0-alpine" \
        "$RUNNER_TAGS debian:trixie debian:latest=debian:trixie php:8.5.14-fpm-alpine php:8.6.1-fpm-alpine php:latest=php:8.6.1-fpm-alpine
        postgres:17-alpine postgres:17.9-alpine=postgres:17-alpine postgres:17-alpine-vector postgres:17.9-alpine-vector=postgres:17-alpine-vector
        postgres:18-alpine postgres:latest=postgres:18-alpine postgres:18-alpine-vector postgres:latest-vector=postgres:18-alpine-vector
        wordpress:6.9.4-alpine wordpress:7.2.0-alpine wordpress:latest=wordpress:7.2.0-alpine"
    [ "$(_logged matrix)" = '' ]
}

@test "run: a container alone is built on the latest version of its base, which has no result and no tag" {
    _setup_fleet
    _play_run '.inputs = {rebuild: "none", container: "wordpress"}'
    _assert_published wordpress:7.2.0-alpine 'wordpress:7.2.0-alpine wordpress:latest=wordpress:7.2.0-alpine'
    [ "$(_logged 'built amd64')" = 'php:8.6.1-fpm-alpine wordpress:7.2.0-alpine' ]
    [ "$(_logged 'built arm64')" = 'php:8.6.1-fpm-alpine wordpress:7.2.0-alpine' ]
    [ "$(_logged 'base amd64')" = 'wordpress:7.2.0-alpine on php:8.6.1-fpm-alpine' ]
    [ "$(_logged 'base arm64')" = 'wordpress:7.2.0-alpine on php:8.6.1-fpm-alpine' ]
}

@test "run: a container and an older version of its base publish both, and not the latest base" {
    _setup_fleet
    _play_run '.inputs = {rebuild: "none", container_scopes: "{\"php\":{\"versions\":\"8.5.14-fpm-alpine\"},\"wordpress\":{}}"}'
    _assert_published 'php:8.5.14-fpm-alpine wordpress:7.2.0-alpine' 'php:8.5.14-fpm-alpine wordpress:7.2.0-alpine wordpress:latest=wordpress:7.2.0-alpine'
    # wordpress is built on php:latest, which is not the php of this run.
    [ "$(_logged 'base amd64')" = 'php:8.5.14-fpm-alpine on its FROM wordpress:7.2.0-alpine on ghcr.io/me/php:latest' ]
    [ "$(_logged 'base arm64')" = 'php:8.5.14-fpm-alpine on its FROM wordpress:7.2.0-alpine on ghcr.io/me/php:latest' ]
}

@test "run: one variant of one older version leaves out the other variant of its distribution" {
    _setup_fleet
    _play_run "$ONE_VARIANT"
    _assert_published github-runner:2.339.0-debian-trixie github-runner:2.339.0-debian-trixie
    [ "$(_logged 'built amd64')" = github-runner:2.339.0-debian-trixie ]
    [ "$(_logged 'built arm64')" = github-runner:2.339.0-debian-trixie ]
}

# _refused_run <container and tag> <message>: the last run stopped at its plan, which
# named the image, and built nothing.
_refused_run() {
    [ "$PLAYED" = ' detect-containers=success select-builds=success bake-plan=failure' ] || { echo "$PLAYED"; return 1; }
    [[ " $(_logged selected) " == *" $1 "* ]] || { _logged selected; return 1; }
    grep -qF -- "$2" "$TEST_TEMP_DIR/play-log" || { tail -20 "$TEST_TEMP_DIR/play-log"; return 1; }
}

@test "run: when the plan cannot hold exactly the images selected, the run names the container and builds nothing" {
    _setup_fleet
    printf '%s\n' '#!/bin/sh' 'echo "$DEBIAN_VERSION"' > debian/version.sh
    local declared="$FLEET/variants.yaml"
    cp debian/variants.yaml "$declared"

    # Variants without a list of versions.
    yq -i 'del(.versions) | .variants = [{"name": "base", "suffix": "", "default": true}]' debian/variants.yaml
    DEBIAN_VERSION=1.2.3 _play_run '.inputs = {rebuild: "none", container: "debian"}'
    _refused_run debian:1.2.3 '::error::Bake plan: no target for debian:1.2.3'

    # A version that only version.sh gives.
    versions='[{"tag": "latest"}]' yq '.versions = env(versions)' "$declared" > debian/variants.yaml
    DEBIAN_VERSION=1.2.3 _play_run '.inputs = {rebuild: "none", container: "debian"}'
    _refused_run debian:1.2.3 'matched no Linux build cells for requested container(s): debian'

    # The latest version is the beginning of an older one, which the run did not select.
    versions='[{"tag": "18"}, {"tag": "18.1"}]' yq '.versions = env(versions)' "$declared" > debian/variants.yaml
    DEBIAN_VERSION=18 _play_run '.inputs = {rebuild: "none", container: "debian"}'
    _refused_run debian:18 'could not resolve authoritative full_version for bake cell debian version=18.1'

    # Two tags that give one name of target.
    versions='[{"tag": "1.2-a"}, {"tag": "1.2_a"}]' yq '.versions = env(versions)' "$declared" > debian/variants.yaml
    DEBIAN_VERSION=1.2-a _play_run '.inputs = {rebuild: "none", container: "debian", build_all_retained: "true"}'
    _refused_run debian:1.2_a 'several images have the same bake target debian_1_2_a: debian:1.2-a debian:1.2_a'

    # Two containers that give one name of target.
    local container
    for container in sample-app sample_app; do
        cp -r debian "$container"
        versions='[{"tag": "1"}]' yq '.versions = env(versions)' "$declared" > "$container/variants.yaml"
    done
    DEBIAN_VERSION=1 _play_run '.inputs = {rebuild: "none", container_scopes: "{\"sample-app\":{},\"sample_app\":{}}"}'
    _refused_run sample_app:1 'several images have the same bake target sample_app_1: sample-app:1 sample_app:1'
    # The document of the builds refuses them too.
    DEBIAN_VERSION=1 GITHUB_REPOSITORY_OWNER=me REMOTE_CR=ghcr.io/me run ./scripts/generate-bake-hcl.sh sample-app sample_app
    [ "$status" -ne 0 ]
    [[ "$output" == *'sample-app:1 and sample_app:1 have the same bake target sample_app_1'* ]]
}

@test "run: two bases with one bake target are named, and nothing is built" {
    _setup_fleet
    _fix_versions php 1.2-a 1.2_a
    _play_run '.inputs = {rebuild: "none", container: "wordpress"}'
    [[ "$PLAYED" == *' bake-build-amd64=failure bake-build-arm64=failure '* ]]
    [ "$(grep -c 'php:1.2-a and php:1.2_a have the same bake target php_1_2_a' "$TEST_TEMP_DIR/play-log")" -ge 2 ]
    [ "$(grep '^asked\|^built\|^result\|^tag' "$FLEET/log")" = '' ]
}

@test "run: a job that stops before it reads the list of its containers writes a result for no image" {
    _setup_fleet
    local context job given stopped
    context=$(jq -cn '{inputs: {}, secrets: {GITHUB_TOKEN: "token"},
        github: {event_name: "workflow_dispatch", ref: "refs/heads/master", repository: "me/repo", repository_owner: "me", actor: "me",
            run_id: "77", run_attempt: "1", event: {}},
        needs: ({"detect-containers": {}, "select-builds": {bake_final_builds: "[]",
                bake_builds: ([{container: "debian", tag: "trixie", version: "trixie", variant: "", flavor: ""}] | tojson)},
            "sync-base-images": {}, "bake-plan": {}, "bake-build-amd64": {}, "bake-build-arm64": {},
            "test-images-amd64": {}, "test-images-arm64": {}} | map_values({result: "success", outputs: .}))}')
    for job in bake-build-amd64 bake-build-arm64 bake-merge; do
        # With the list, the results are those of the selected image.
        rm -rf .build-lineage .bake-merge*
        play_job "$job" "$context" > /dev/null
        [ "$(jq -r '"\(.container):\(.tag)"' .build-lineage/build-result-*.json)" = debian:trixie ]

        for stopped in "Checkout repository" "Log in to container registries"; do
            rm -rf .build-lineage .bake-merge*
            given=$(play_job "$job" "$context" ".fail = [\"$stopped\"]")
            [ "$(jq -r '"\(.result) \(.steps | length > 0)"' <<< "$given")" = 'failure true' ]
            [ "$(find . -name 'build-result-*.json')" = '' ]
        done
    done
}
