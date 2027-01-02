#!/usr/bin/env bats

# Execute the primary Windows manifest workflow body with a mocked registry.
# The GHCR aliases are required publication refs; Docker Hub remains secondary.
# Then the whole matrix path, from the lists of images to the last tag.

load "../test_helper"
load "../bake_job"

setup() {
    WORKFLOW="$PROJECT_ROOT/.github/workflows/auto-build.yaml"
    setup_temp_dir
    mkdir -p "$TEST_TEMP_DIR/bin"
    CALL_LOG="$TEST_TEMP_DIR/imagetools-calls"
    STEP_BODY=$(yq -r '.jobs."create-manifest".steps[] | select(.name == "Create GHCR multi-arch manifest (primary)") | .run' "$WORKFLOW")
}

teardown() {
    cd "$PROJECT_ROOT"
    teardown_temp_dir
}

_install_registry_mocks() {
    cat > "$TEST_TEMP_DIR/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

target=""
source_ref="${!#}"
while (($#)); do
    if [[ "$1" == "-t" ]]; then
        target="$2"
        shift 2
        continue
    fi
    shift
done

printf '%s\t%s\n' "$target" "$source_ref" >> "$DOCKER_CALL_LOG"
! grep -F -x -- "$target" <<< "${FAIL_REFS:-}"
EOF
    chmod +x "$TEST_TEMP_DIR/bin/docker"

    # Retries are part of the workflow contract; avoid making a refusal test
    # wait through the real backoff intervals.
    cat > "$TEST_TEMP_DIR/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$TEST_TEMP_DIR/bin/sleep"
}

_run_windows_manifest() {
    local failed_refs=${1:-}
    _install_registry_mocks

    run env \
        PATH="$TEST_TEMP_DIR/bin:$PATH" \
        DOCKER_CALL_LOG="$CALL_LOG" \
        FAIL_REFS="$failed_refs" \
        CELL_OS=windows \
        GITHUB_USERNAME=example \
        CONTAINER=runner \
        TAG=2.337.0-windows-ltsc2022-dev \
        IS_LATEST_VERSION=true \
        VARIANT=windows-ltsc2022-dev \
        FLAVOR=windows-ltsc2022 \
        IS_DEFAULT=false \
        bash -c 'cd "$1" && bash -c "$2"' _ "$PROJECT_ROOT" "$STEP_BODY"
}

_calls_for() {
    local destination=$1
    local source=$2
    printf '%s\t%s\n' "$destination" "$source" | grep -F -x -f - "$CALL_LOG" | wc -l
}

@test "a failed primary versioned GHCR alias fails the step after retrying and still attempts rolling aliases" {
    local versioned_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev"
    local rolling_ref="ghcr.io/example/runner:latest-windows-ltsc2022-dev"
    local source_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev-amd64"

    _run_windows_manifest "$versioned_ref"

    [ "$status" -eq 1 ] || {
        echo "ASSERTION FAILED: a failed required versioned GHCR alias must fail the primary manifest step" >&2
        return 1
    }
    [[ "$output" == *"::error::Failed to create required GHCR ref: $versioned_ref"* ]] || {
        echo "ASSERTION FAILED: the versioned-alias failure must name its GHCR ref" >&2
        return 1
    }
    [ "$(_calls_for "$versioned_ref" "$source_ref")" -eq 3 ] || {
        echo "ASSERTION FAILED: the failed versioned alias must use all three retry attempts" >&2
        return 1
    }
    [ "$(_calls_for "$rolling_ref" "$source_ref")" -eq 1 ] || {
        echo "ASSERTION FAILED: rolling aliases must still be attempted after a versioned-alias failure" >&2
        return 1
    }
}

@test "a failed primary rolling GHCR alias fails the step after retrying" {
    local rolling_ref="ghcr.io/example/runner:latest-windows-ltsc2022-dev"
    local source_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev-amd64"

    _run_windows_manifest "$rolling_ref"

    [ "$status" -eq 1 ] || {
        echo "ASSERTION FAILED: a failed required rolling GHCR alias must fail the primary manifest step" >&2
        return 1
    }
    [[ "$output" == *"::error::Failed to create required GHCR ref: $rolling_ref"* ]] || {
        echo "ASSERTION FAILED: the rolling-alias failure must name its GHCR ref" >&2
        return 1
    }
    [ "$(_calls_for "$rolling_ref" "$source_ref")" -eq 3 ] || {
        echo "ASSERTION FAILED: the failed rolling alias must use all three retry attempts" >&2
        return 1
    }
}

@test "all required primary GHCR aliases succeeding leaves the Windows manifest step green" {
    local versioned_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev"
    local rolling_ref="ghcr.io/example/runner:latest-windows-ltsc2022-dev"
    local source_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev-amd64"

    _run_windows_manifest

    [ "$status" -eq 0 ] || {
        echo "ASSERTION FAILED: successful required GHCR aliases must leave the primary manifest step green" >&2
        return 1
    }
    [ "$(_calls_for "$versioned_ref" "$source_ref")" -eq 1 ] || {
        echo "ASSERTION FAILED: the versioned alias must be created exactly once from the Windows amd64 image" >&2
        return 1
    }
    [ "$(_calls_for "$rolling_ref" "$source_ref")" -eq 1 ] || {
        echo "ASSERTION FAILED: the rolling alias must be created exactly once from the Windows amd64 image" >&2
        return 1
    }
}

@test "both failed required GHCR aliases are retried, reported, and aggregated" {
    local versioned_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev"
    local rolling_ref="ghcr.io/example/runner:latest-windows-ltsc2022-dev"
    local source_ref="ghcr.io/example/runner:2.337.0-windows-ltsc2022-dev-amd64"
    local failed_refs
    failed_refs=$(printf '%s\n%s' "$versioned_ref" "$rolling_ref")

    _run_windows_manifest "$failed_refs"

    [ "$status" -eq 1 ] || {
        echo "ASSERTION FAILED: failures of both required GHCR aliases must fail the primary manifest step" >&2
        return 1
    }
    [[ "$output" == *"::error::Failed to create required GHCR ref: $versioned_ref"* &&
       "$output" == *"::error::Failed to create required GHCR ref: $rolling_ref"* ]] || {
        echo "ASSERTION FAILED: each failed required GHCR alias must have its own error" >&2
        return 1
    }
    [[ "$output" == *"::error::Failed to create required GHCR refs after retries: $versioned_ref $rolling_ref"* ]] || {
        echo "ASSERTION FAILED: the aggregate error must name every failed required GHCR alias" >&2
        return 1
    }
    [ "$(_calls_for "$versioned_ref" "$source_ref")" -eq 3 ] || {
        echo "ASSERTION FAILED: the failed versioned alias must use all three retry attempts" >&2
        return 1
    }
    [ "$(_calls_for "$rolling_ref" "$source_ref")" -eq 3 ] || {
        echo "ASSERTION FAILED: the failed rolling alias must use all three retry attempts" >&2
        return 1
    }
}

@test "the Docker Hub manifest remains a secondary best-effort publisher" {
    local dockerhub_body continue_on_error
    dockerhub_body=$(yq -r '.jobs."create-manifest".steps[] | select(.name == "Create Docker Hub multi-arch manifest (secondary)") | .run' "$WORKFLOW")
    continue_on_error=$(yq -r '.jobs."create-manifest".steps[] | select(.name == "Create Docker Hub multi-arch manifest (secondary)") | ."continue-on-error"' "$WORKFLOW")

    [ "$continue_on_error" = true ] || {
        echo "ASSERTION FAILED: Docker Hub manifest publishing must remain continue-on-error" >&2
        return 1
    }
    [[ "$dockerhub_body" == *'docker buildx imagetools create -t "$dh_dst" "$dh_src" || echo "::warning::Failed to create Docker Hub tag alias"'* &&
       "$dockerhub_body" == *'"$dh_src" || true'* ]] || {
        echo "ASSERTION FAILED: Docker Hub Windows aliases must remain best-effort" >&2
        return 1
    }
}

# ---------------------------------------------------------------------------
# The matrix path: the job of the lists, then build-and-push with the steps of the
# build-container action, create-manifest and the copy to Docker Hub, as the workflow
# writes them, for each image of their matrix. WRITES has what reaches a registry:
# "push <image>", "tag <image> <sources>" and "copy <source> <target>". REGISTRY has the
# images that were pushed: a tag is refused when one of its sources is not there. TRIED
# has every push and every tag that was asked for, refused or not.
# ---------------------------------------------------------------------------
_matrix_checkout() {
    WRITES="$TEST_TEMP_DIR/writes"
    : > "$WRITES"
    REGISTRY="$TEST_TEMP_DIR/registry"
    : > "$REGISTRY"
    TRIED="$TEST_TEMP_DIR/tried"
    : > "$TRIED"
    export WRITES REGISTRY TRIED
    mkdir -p "$TEST_TEMP_DIR/checkout"
    cd "$TEST_TEMP_DIR/checkout" || return 1
    cp -r "$PROJECT_ROOT"/{helpers,scripts,openresty,postgres,github-runner} .
    printf '%s\n' '#!/bin/sh' 'echo "make $*"' > make
    # The image of each build is in the local store.
    cat > "$TEST_TEMP_DIR/bin/docker" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2 $3" != push* && "$1 $2 $3" != "buildx imagetools create" ]] || echo "$*" >> "$TRIED"
case "$1 $2 $3" in
    login*) cat > /dev/null ;; # the sign-in is red when nobody reads its password
    push*)
        echo "push $2" >> "$WRITES"
        echo "$2" >> "$REGISTRY"
        echo "digest: sha256:$(printf 'a%.0s' {1..64}) size: 1"
        ;;
    "buildx imagetools create")
        shift 3
        targets=()
        while [[ "$1" == -t || "$1" == --tag ]]; do targets+=("$2"); shift 2; done
        for source in "$@"; do grep -qxF -- "$source" "$REGISTRY" || { echo "$source: not found" >&2; exit 1; }; done
        for target in "${targets[@]}"; do echo "tag $target $*" >> "$WRITES"; done
        ;;
esac
EOF
    printf '%s\n' '#!/bin/sh' 'echo "$1 $3 $4" >> "$WRITES"' > "$TEST_TEMP_DIR/bin/skopeo"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$TEST_TEMP_DIR/bin/sleep"
    printf '%s\n' '#!/bin/sh' 'echo "no network in the tests" >&2' 'exit 1' > "$TEST_TEMP_DIR/bin/curl"
    chmod +x make "$TEST_TEMP_DIR"/bin/*
    PATH="$TEST_TEMP_DIR/bin:$PATH"
}

# _cells_of <job> <context>: the cells of the matrix of a job, one per line: each image
# with each architecture, without the pairs of "exclude" and with what "include" adds. As
# on GitHub, an entry of "include" that no cell can take is a cell of its own.
_cells_of() {
    local builds
    builds=$(jq -c --arg job "$1" --argjson context "$(own_needs "$1" "$2")" '{text: .jobs[$job].strategy.matrix.build, context: $context}' \
        "$(played_workflow)" | python3 "$TESTS_DIR/gha_expression.py" render) || return 1
    jq -c --arg job "$1" --argjson builds "$builds" '
        def takes($more): .arch == $more.arch;
        def has_all($wanted): . as $cell | all($wanted | paths(scalars); . as $at | ($cell | getpath($at)) == ($wanted | getpath($at)));
        .jobs[$job].strategy.matrix as $matrix
        | [{build: $builds[]}
            | if $matrix.arch then . + {arch: $matrix.arch[]} else . end
            | . as $cell | select(any($matrix.exclude[]?; . as $left_out | $cell | has_all($left_out)) | not)] as $cells
        | ($cells[] | reduce $matrix.include[]? as $more (.; if takes($more) then . + $more else . end)),
          ($matrix.include[]? | . as $more | select(any($cells[]; takes($more)) | not))' "$(played_workflow)"
}

# _play <context> [<job>...]: runs these jobs, or the three of the path, once the lists
# are computed, unless the context has them, for each cell that their matrix gives.
# PLAYED has the result of each: "skipped" when its condition, which GitHub reads before
# the matrix, does not hold, and "failure" when it starts without a cell. The steps
# named in FAILED_STEPS, a JSON list, fail.
_play() {
    local context job cell result given cells machine
    context="$1"
    jq -e '.needs | has("select-builds")' <<< "$context" > /dev/null || context=$(with_lists "$context") || return 1
    shift
    [[ $# -gt 0 ]] || set -- build-and-push create-manifest sync-registries
    PLAYED=''
    for job in "$@"; do
        result=skipped
        cells=''
        given=$(starts "$job" "$context") || return 1
        if [[ "$given" == true ]]; then
            cells=$(_cells_of "$job" "$context") || return 1
            [[ -n "$cells" ]] && result=success || result=failure
        fi
        while read -r cell; do
            [[ -n "$cell" ]] || continue
            # The system is the one of the machine that the job asks for.
            machine=$(jq -c --arg job "$job" --argjson cell "$cell" '{text: .jobs[$job]."runs-on", context: {matrix: $cell}}' \
                "$(played_workflow)" | python3 "$TESTS_DIR/gha_expression.py" render) || return 1
            given=$(play_job "$job" "$(jq -c --argjson cell "$cell" --arg machine "$machine" '.matrix = $cell
                | .runner.os = (if $machine | startswith("windows") then "Windows" else "Linux" end)' <<< "$context")" \
                ".fail = ${FAILED_STEPS:-[]} | "'.inside = ["build-container"] | .prepared = ["Install yq (Windows)", "Set up Docker Buildx (Windows)", "Flatten image layers",
                    "Generate SBOM", "Generate SBOM (Windows)"]') || return 1
            [[ "$(jq -r .result <<< "$given")" == success ]] || result=failure
        done <<< "$cells"
        PLAYED+=" $job=$result"
        context=$(jq -c --arg job "$job" --arg result "$result" '.needs[$job] = {result: $result, outputs: {}}' <<< "$context")
    done
    PLAYED="${PLAYED# }"
}

# _written: the images that received their last tag, a tag without an architecture.
_written() {
    sed -n 's/^tag \([^ ]*\) .*/\1/p; s/^copy .*docker:\/\/\([^ ]*\)$/\1/p' "$WRITES" | LC_ALL=C sort -u | paste -sd' '
}

# _pushed: the images that the builds pushed to GHCR, by architecture.
_pushed() {
    sed -n 's/^push \(ghcr[^ ]*\)$/\1/p' "$WRITES" | paste -sd' '
}

OPENRESTY="docker.io/me/openresty:old"
WINDOWS="docker.io/me/github-runner:3-windows-ltsc2022 docker.io/me/github-runner:latest-windows-ltsc2022 docker.io/me/github-runner:latest-windows-ltsc2022-base"
OPENRESTY_GHCR="ghcr.io/me/openresty:old"
PUSHED="ghcr.io/me/openresty:old-amd64 ghcr.io/me/openresty:old-arm64 ghcr.io/me/github-runner:3-windows-ltsc2022-amd64"
WINDOWS_GHCR="ghcr.io/me/github-runner:3-windows-ltsc2022 ghcr.io/me/github-runner:latest-windows-ltsc2022 ghcr.io/me/github-runner:latest-windows-ltsc2022-base"

@test "matrix: after a failed extension job the other images reach their last tags, and nothing is written for PostgreSQL" {
    local change
    _matrix_checkout
    for change in "$EXTENSION_FAILED" "$MERGE_FAILED" "$MERGE_CANCELLED"; do
        : > "$WRITES"
        : > "$REGISTRY"
        _play "$(run_context "$change")"
        [ "$PLAYED" = 'build-and-push=success create-manifest=success sync-registries=skipped' ]
        [ "$(_written)" = "$WINDOWS $OPENRESTY $WINDOWS_GHCR $OPENRESTY_GHCR" ]
        [ "$(grep -c postgres "$WRITES")" -eq 0 ]
        [ "$(_pushed)" = "$PUSHED" ]
        # The last tag of openresty joins the two architectures.
        [ "$(grep "^tag $OPENRESTY_GHCR " "$WRITES" | tail -n 1)" = "tag $OPENRESTY_GHCR $OPENRESTY_GHCR-amd64 $OPENRESTY_GHCR-arm64" ]
    done
}

@test "matrix: without an image in the list, or without the list, no job starts and nothing is written" {
    local outputs
    _matrix_checkout
    for outputs in '{matrix_builds: "[]"}' '{matrix_builds: ""}' '{}'; do
        _play "$(run_context ".needs.\"select-builds\" = {result: \"success\", outputs: $outputs}")"
        [ "$PLAYED" = 'build-and-push=skipped create-manifest=skipped sync-registries=skipped' ]
        [ ! -s "$WRITES" ]
    done
}

@test "matrix: PostgreSQL alone with green extensions is built and published" {
    _matrix_checkout
    extension_records
    _play "$(run_context "$MERGE_GREEN"' | .needs."detect-containers".outputs |= (.matrix_builds |= (fromjson | map(select(.container == "postgres")) | tojson))')"
    [ "$PLAYED" = 'build-and-push=success create-manifest=success sync-registries=skipped' ]
    [ "$(_written)" = 'docker.io/me/postgres:17 docker.io/me/postgres:latest ghcr.io/me/postgres:17 ghcr.io/me/postgres:latest' ]
    [ "$(_pushed)" = 'ghcr.io/me/postgres:17-amd64 ghcr.io/me/postgres:17-arm64' ]
}

@test "matrix: each build asks for a machine of its system and architecture" {
    local context cell machines=''
    _matrix_checkout
    context=$(with_lists "$(run_context)")
    while read -r cell; do
        machines+=" $(jq -r '"\(.build.container)-\(.arch)"' <<< "$cell")=$(jq -c --argjson cell "$cell" '{text: .jobs."build-and-push"."runs-on", context: {matrix: $cell}}' \
            "$(played_workflow)" | python3 "$TESTS_DIR/gha_expression.py" render)"
    done < <(_cells_of build-and-push "$context")
    [ "$machines" = ' openresty-amd64=ubuntu-latest openresty-arm64=ubuntu-24.04-arm postgres-amd64=ubuntu-latest postgres-arm64=ubuntu-24.04-arm github-runner-amd64=windows-latest' ]
}

@test "matrix: with Windows images only, there is one build for each image" {
    local context
    _matrix_checkout
    context=$(with_lists "$(run_context '.needs."detect-containers".outputs |= (.matrix_builds |= (fromjson | map(select(.os == "windows")) | tojson))')")
    [ "$(_cells_of build-and-push "$context" | jq -c '[.build.tag, .arch]')" = '["3-windows-ltsc2022","amd64"]' ]
    _play "$context"
    [ "$PLAYED" = 'build-and-push=success create-manifest=success sync-registries=skipped' ]
    [ "$(_written)" = "$WINDOWS $WINDOWS_GHCR" ]
    [ "$(_pushed)" = 'ghcr.io/me/github-runner:3-windows-ltsc2022-amd64' ]
}

@test "matrix: a dry run writes no tag, for Linux and for Windows, with green and with failed extensions" {
    local change event
    _matrix_checkout
    for change in . "$EXTENSION_FAILED"; do
        _play "$(run_context "$change | .github.event_name = \"workflow_dispatch\" | .inputs = {dry_run: true, rebuild: \"force\"}")"
        [ "$PLAYED" = 'build-and-push=success create-manifest=skipped sync-registries=skipped' ]
        [ ! -s "$WRITES" ]
    done
    # The same run without this input publishes, also the Windows image.
    _play "$(run_context '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "force"}')"
    [ "$PLAYED" = 'build-and-push=success create-manifest=success sync-registries=skipped' ]
    [ "$(_written | grep -o 'ghcr.io/me/github-runner:[^ ]*' | paste -sd' ')" = "$WINDOWS_GHCR" ]
}

@test "matrix: a pull request pushes no image and gives none a tag, from a fork and with run_tests" {
    local change pull_request='.github.event_name = "pull_request" | .github.event.pull_request = {number: 7, head: {repo: {full_name: "HEAD"}}}'
    _matrix_checkout
    # An earlier run left the tags of each architecture.
    printf '%s\n' $PUSHED ghcr.io/me/postgres:17-{amd64,arm64} > "$REGISTRY"
    for change in "${pull_request/HEAD/other/repo}" "${pull_request/HEAD/me\/repo} | .inputs.run_tests = true"; do
        _play "$(run_context "$change")"
        [ "$PLAYED" = 'build-and-push=success create-manifest=skipped sync-registries=skipped' ]
        [ "$(_written)$(_pushed)" = '' ]
        [ ! -s "$TRIED" ]
    done
}

@test "a copy run in a dry run copies nothing to Docker Hub" {
    _matrix_checkout
    _play "$(run_context '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: true, rebuild: "sync"}')"
    [ "$PLAYED" = 'build-and-push=skipped create-manifest=skipped sync-registries=skipped' ]
    [ ! -s "$WRITES" ]
    _play "$(run_context '.github.event_name = "workflow_dispatch" | .inputs = {dry_run: false, rebuild: "sync"}')"
    [ "$PLAYED" = 'build-and-push=skipped create-manifest=skipped sync-registries=success' ]
    [ "$(_written)" = 'docker.io/me/github-runner:3-windows-ltsc2022 docker.io/me/openresty:new docker.io/me/openresty:old docker.io/me/postgres:17 docker.io/me/postgres:18' ]
}

# _origin: the repository of the run, with its commit RUN_SHA and another, OTHER.
# ON_ORIGIN makes a run of that commit, as a change to run_context.
_origin() {
    local tree
    ORIGIN="$TEST_TEMP_DIR/me/repo"
    export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
    git init -q --bare "$ORIGIN"
    tree=$(git -C "$ORIGIN" mktree < /dev/null)
    RUN_SHA=$(git -C "$ORIGIN" commit-tree -m one "$tree")
    OTHER=$(git -C "$ORIGIN" commit-tree -m two "$tree")
    ON_ORIGIN=".github += {server_url: \"file://$TEST_TEMP_DIR\", sha: \"$RUN_SHA\"}"
}

# What create-manifest writes: the third tag of Windows comes from the build.
FROM_MANIFEST="docker.io/me/github-runner:3-windows-ltsc2022 docker.io/me/github-runner:latest-windows-ltsc2022-base $OPENRESTY"
FROM_MANIFEST+=" ghcr.io/me/github-runner:3-windows-ltsc2022 ghcr.io/me/github-runner:latest-windows-ltsc2022-base $OPENRESTY_GHCR"

@test "matrix: a re-run publishes only while its branch or tag points to its commit, and says to start a new run" {
    local attempt ref at expected jobs run change='.needs."build-and-push" = {result: "success", outputs: {}}'
    _matrix_checkout
    _origin
    while read -r attempt ref at expected; do
        git -C "$ORIGIN" update-ref refs/heads/main "${!at:-$RUN_SHA}"
        git -C "$ORIGIN" tag -f -a -m release v1 "${!at:-$RUN_SHA}" > /dev/null
        run=".github += {run_attempt: \"$attempt\", ref: \"refs/$ref\"}"
        # The repository does not answer.
        [[ "$at" != NONE ]] || run+=' | .github.server_url = "file:///nowhere"'
        # The whole path, then create-manifest alone after a build that was green: the first
        # line pushes its images.
        for jobs in 'build-and-push create-manifest' create-manifest; do
            : > "$WRITES"
            rm -f "$TEST_TEMP_DIR/play-log"
            # shellcheck disable=SC2086  # one word per job
            _play "$(run_context "$EXTENSION_FAILED | $change | $ON_ORIGIN | $run")" $jobs
            if [[ "$expected" == published ]]; then
                [ "$PLAYED" = "$(printf '%s=success ' $jobs | sed 's/ $//')" ]
                [ "$(_written)" = "$([[ "$jobs" == create-manifest ]] && echo "$FROM_MANIFEST" || echo "$WINDOWS $OPENRESTY $WINDOWS_GHCR $OPENRESTY_GHCR")" ]
                [ "$(_pushed)" = "$([[ "$jobs" == create-manifest ]] || echo "$PUSHED")" ]
            else
                [ "$PLAYED" = "$(printf '%s=failure ' $jobs | sed 's/ $//')" ]
                [ ! -s "$WRITES" ]
                [ "$(grep "^::error::.*refs/$ref.*Start a new run" "$TEST_TEMP_DIR/play-log" | grep -c "$expected")" \
                    -eq "$([[ "$jobs" == create-manifest ]] && echo 2 || echo 5)" ]
            fi
        done
    done <<'EOF'
2 heads/main RUN_SHA published
2 heads/main OTHER moved
2 heads/gone RUN_SHA could not read
2 heads/main NONE could not read
2 tags/v1 RUN_SHA published
2 tags/v1 OTHER moved
1 heads/main OTHER published
EOF
}

@test "matrix: a re-run that fails at its checkout writes nothing and says when to start a new run" {
    local attempt failed event played written count change
    local message='^::error::The checkout failed: this job publishes nothing. If the branch or tag of this run moved or was deleted, start a new run.$'
    _matrix_checkout
    _origin
    git -C "$ORIGIN" update-ref refs/heads/master "$RUN_SHA"
    while read -r attempt failed event played count; do
        change="$ON_ORIGIN | .github.run_attempt = \"$attempt\""
        case "$event" in
            pull_request) change+=' | .github.event_name = "pull_request"' ;;
            dry-run) change+=' | .github.event_name = "workflow_dispatch" | .inputs.dry_run = true' ;;
        esac
        : > "$WRITES"
        rm -f "$TEST_TEMP_DIR/play-log"
        FAILED_STEPS="${failed/_/ }" _play "$(run_context "$EXTENSION_FAILED | $change")" build-and-push create-manifest
        [ "$PLAYED" = "${played/,/ }" ]
        written=$([[ "$failed$event" != '[]push' ]] || echo "$PUSHED")
        [ "$(_pushed)" = "$written" ]
        [[ -n "$written" ]] || [ ! -s "$WRITES" ]
        [ "$(grep -c "$message" "$TEST_TEMP_DIR/play-log")" -eq "$count" ]
    done <<'EOF'
2 ["Checkout_repository"] push build-and-push=failure,create-manifest=failure 5
1 ["Checkout_repository"] push build-and-push=failure,create-manifest=failure 0
2 [] push build-and-push=success,create-manifest=success 0
2 ["Checkout_repository"] pull_request build-and-push=failure,create-manifest=skipped 0
2 ["Checkout_repository"] dry-run build-and-push=failure,create-manifest=skipped 0
EOF
    # create-manifest alone, after a build that was green.
    : > "$WRITES"
    rm -f "$TEST_TEMP_DIR/play-log"
    FAILED_STEPS='["Checkout repository"]' _play "$(run_context "$ON_ORIGIN"' | .github.run_attempt = "2"
        | .needs."build-and-push" = {result: "success", outputs: {}}')" create-manifest
    [ "$PLAYED" = 'create-manifest=failure' ]
    [ ! -s "$WRITES" ]
    [ "$(grep -c "$message" "$TEST_TEMP_DIR/play-log")" -eq 3 ]
}

@test "the detection and the plan of the extensions, when they fail at their checkout in a re-run, say when to start a new run" {
    local job attempt change count played
    while read -r attempt count change; do
        for job in detect-containers plan-extension-legs; do
            rm -f "$TEST_TEMP_DIR/play-log"
            played=$(play_job "$job" "$(run_context ".github.run_attempt = \"$attempt\" | $change")" '.fail = ["Checkout repository"]')
            [ "$(jq -c '[.result, .calls]' <<< "$played")" = '["failure",["actions/checkout"]]' ]
            [ "$job $attempt $change $(grep -cx '::error::The checkout failed: this job publishes nothing. If the branch or tag of this run moved or was deleted, start a new run.' \
                "$TEST_TEMP_DIR/play-log")" = "$job $attempt $change $count" ]
        done
    done <<'EOF'
2 1 .
1 0 .
2 0 .github.event_name = "pull_request"
2 0 .github.event_name = "workflow_dispatch" | .inputs.dry_run = true
EOF
}

@test "matrix: a pull request and a dry run that are run again do not read the branch" {
    local change
    _matrix_checkout
    _origin
    for change in '.github.event_name = "pull_request"' '.github.event_name = "workflow_dispatch" | .inputs.dry_run = true'; do
        _play "$(run_context "$change | $ON_ORIGIN | .github += {run_attempt: \"2\", ref: \"refs/pull/1/merge\"}")"
        [ "$PLAYED" = 'build-and-push=success create-manifest=skipped sync-registries=skipped' ]
        [ ! -s "$WRITES" ]
    done
}
