#!/usr/bin/env bats

# Workflow wiring is declarative. Inspect it as YAML rather than grepping a
# serialization whose indentation and quoting are not part of the contract.

load "../test_helper"

bats_require_minimum_version 1.5.0

_rotation_read_status() {
    # The quarantine runner has downloaded artifacts but no repository checkout.
    # Run the extracted function from an isolated directory so a repository file
    # cannot accidentally make this test pass.
    eval "$ROTATION_READER_SOURCE"
    read_rotation_status "$1"
}

@test "rotation consumer needs no checkout and accepts only exact producer records" {
    mkdir -p "$BATS_TEST_TMPDIR/rotation-artifacts/status"
    pushd "$BATS_TEST_TMPDIR" >/dev/null || return 1

    run yq -r '.jobs.quarantine.steps[] | select(.id == "attribution") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    [[ "$output" != *'source '* ]]
    [[ "$output" != *'helpers/'* ]]
    [[ "$output" != *'_escape_gha_command'* ]]

    local function_source cleanup_source
    cleanup_source=$(sed -n '/^remove_canonical_file() {/,/^}$/p' <<< "$output") || return 1
    function_source="$cleanup_source"$'\n'"$(sed -n '/^read_rotation_status() {/,/^}$/p' <<< "$output")" || return 1

    run --separate-stderr env ROTATION_READER_SOURCE="$function_source" bash -c "$(declare -f _rotation_read_status); _rotation_read_status build-amd64"
    [ "$status" -eq 0 ]
    [ "$output" = infra ]

    printf 'not-a-state detail\n' > rotation-artifacts/status/build-amd64
    run --separate-stderr env ROTATION_READER_SOURCE="$function_source" bash -c "$(declare -f _rotation_read_status); _rotation_read_status build-amd64"
    [ "$status" -eq 0 ]
    [ "$output" = infra ]

    printf 'build-failed\n\n' > rotation-artifacts/status/build-amd64
    run --separate-stderr env ROTATION_READER_SOURCE="$function_source" bash -c "$(declare -f _rotation_read_status); _rotation_read_status build-amd64"
    [ "$status" -eq 0 ]
    [ "$output" = infra ]

    printf 'build\0failed\n' > rotation-artifacts/status/build-amd64
    run --separate-stderr env ROTATION_READER_SOURCE="$function_source" bash -c "$(declare -f _rotation_read_status); _rotation_read_status build-amd64"
    [ "$status" -eq 0 ]
    [ "$output" = infra ]

    printf 'build-failed\n' > rotation-artifacts/status/build-amd64
    run --separate-stderr env ROTATION_READER_SOURCE="$function_source" bash -c "$(declare -f _rotation_read_status); _rotation_read_status build-amd64"
    [ "$status" -eq 0 ]
    [ "$output" = build-failed ]

    printf 'success\n' > rotation-artifacts/status/build-amd64
    run --separate-stderr env ROTATION_READER_SOURCE="$function_source" bash -c '
        set -e
        rm() { return 1; }
        eval "$ROTATION_READER_SOURCE"
        read_rotation_status build-amd64 > state
        [ "$(<state)" = success ]
    '
    [ "$status" -eq 0 ]

    popd >/dev/null || return 1
}

@test "rotation uploads use visible paths and fail empty matches" {
    local path policy count=0

    run yq -r '
      .jobs[] | .steps[]?
      | select((.uses // "") | test("^actions/upload-artifact@[0-9a-f]{40}$"))
      | [.with.path, .with."if-no-files-found"] | @tsv
    ' "$PROJECT_ROOT/.github/workflows/rotation.yaml"

    [ "$status" -eq 0 ]
    while IFS=$'\t' read -r path policy; do
        [[ "/$path/" != */.*/* ]]
        [ "$policy" = error ]
        count=$((count + 1))
    done <<< "$output"
    # Two upload steps, each run for every architecture: frozen digest and build attribution.
    [ "$count" -eq 2 ]
}

@test "rotation e2e suites identify the exact full build cell" {
    local job expected

    expected="\${{ format('{0}-full-alpine', needs.select.outputs.major) }}"$'\t'"\${{ needs.select.outputs.major }}"$'\tfull\tfull'
    for job in test-amd64 test-arm64; do
        run yq -r ".jobs.\"$job\".steps[] | select(.id == \"e2e\") | [.env.E2E_BUILD_TAG, .env.E2E_BUILD_VERSION, .env.E2E_BUILD_VARIANT, .env.E2E_BUILD_FLAVOR] | @tsv" \
            "$PROJECT_ROOT/.github/workflows/rotation.yaml"

        [ "$status" -eq 0 ]
        [ "$output" = "$expected" ]
    done
}

@test "rotation test jobs rethrow each tolerated candidate failure" {
    local job build_condition build_run suite_condition suite_run

    # These names intentionally couple the guard to the steps it rethrows. That
    # is cheaper and clearer than adding workflow-only ids for test addressing.
    for job in test-amd64 test-arm64; do
        run yq -r ".jobs.\"$job\".steps[] | select(.name == \"Fail candidate image build result\") | .if" \
            "$PROJECT_ROOT/.github/workflows/rotation.yaml"
        [ "$status" -eq 0 ]
        build_condition="$output"
        [ "$build_condition" = "steps.build-e2e-image.outcome == 'failure'" ]

        run yq -r ".jobs.\"$job\".steps[] | select(.name == \"Fail candidate image build result\") | .run" \
            "$PROJECT_ROOT/.github/workflows/rotation.yaml"
        [ "$status" -eq 0 ]
        build_run="$output"
        [ "$build_run" = "exit 1" ]

        run yq -r ".jobs.\"$job\".steps[] | select(.name == \"Fail e2e suite result\") | .if" \
            "$PROJECT_ROOT/.github/workflows/rotation.yaml"
        [ "$status" -eq 0 ]
        suite_condition="$output"
        [ "$suite_condition" = "steps.e2e.outcome == 'failure'" ]

        run yq -r ".jobs.\"$job\".steps[] | select(.name == \"Fail e2e suite result\") | .run" \
            "$PROJECT_ROOT/.github/workflows/rotation.yaml"
        [ "$status" -eq 0 ]
        suite_run="$output"
        [ "$suite_run" = "exit 1" ]
    done
}

@test "rotation cleanup failure makes a build-failed producer infra without hiding its failure exit" {
    local bin_dir="$BATS_TEST_TMPDIR/cleanup-failure-bin"
    local status_file="$BATS_TEST_TMPDIR/cleanup-failure-status"
    mkdir -p "$bin_dir"
    cat > "$bin_dir/rm" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -rf ]]; then
    exit 75
fi
exec /bin/rm "$@"
EOF
    chmod +x "$bin_dir/rm"

    run env PATH="$bin_dir:$PATH" TMPDIR="$BATS_TEST_TMPDIR" ROTATION_STATUS_FILE="$status_file" \
        bash -c '
            source "$1"
            _ROTATION_BUILD_STATUS=build-failed
            _RESOLVER_CACHE_DIR="$2/resolver-cache"
            _BUILT_THIS_RUN_DIR="$2/built-this-run"
            _rotation_build_exit 1
        ' _ "$PROJECT_ROOT/scripts/build-extensions.sh" "$BATS_TEST_TMPDIR"

    [ "$status" -ne 0 ]
    [ "$(<"$status_file")" = infra ]
}

@test "rotation status rename cannot place a record inside a raced target directory" {
    local status_file="$BATS_TEST_TMPDIR/build-status"

    run env TMPDIR="$BATS_TEST_TMPDIR" ROTATION_STATUS_FILE="$status_file" \
        bash -c '
            source "$1"
            mv() {
                mkdir "$ROTATION_STATUS_FILE"
                command mv "$@"
            }
            if _write_rotation_status infra; then
                exit 1
            fi
            [[ -d "$ROTATION_STATUS_FILE" ]]
            [[ -z "$(find "$ROTATION_STATUS_FILE" -mindepth 1 -print -quit)" ]]
        ' _ "$PROJECT_ROOT/scripts/build-extensions.sh"

    [ "$status" -eq 0 ]
}

@test "rotation status artifacts keep build producer state files" {
    local names build_path attribution issue_body

    run yq -r '
      .jobs[] | .steps[]?
      | select((.uses // "") | test("^actions/upload-artifact@[0-9a-f]{40}$"))
      | select(.with.name | test("^rotation-status-"))
      | .with.name
    ' "$PROJECT_ROOT/.github/workflows/rotation.yaml"

    [ "$status" -eq 0 ]
    names="$output"
    [ "$(printf '%s\n' "$names" | sort -u | wc -l)" -eq 1 ]
    [[ "$names" == *'rotation-status-build-${{ matrix.arch }}'* ]]

    run yq -r '.jobs.build.steps[] | select(.name == "Upload build attribution") | .with.path' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    [ "$output" = 'rotation-artifacts/build-${{ matrix.arch }}' ]

    run yq -r '.jobs.quarantine.steps[] | select(.id == "attribution") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    attribution="$output"
    [[ "$attribution" == *'status_names=(build-amd64 build-arm64)'* ]]
    [[ "$attribution" == *'treating it as infra'* ]]
    [[ "$attribution" == *'remove_canonical_file "$canonical_file"'* ]]
    [[ "$attribution" == *'if ! rm -f -- "$canonical_file"; then'* ]]
    [[ "$attribution" != *'_escape_gha_command'* ]]
    [[ "$attribution" == *'"${states[build-amd64]}" == build-failed && "${states[build-arm64]}" == build-failed'* ]]
    [[ "$attribution" == *"A test failure cannot quarantine"* ]]
    [[ "$attribution" == *'state_lines+=("${status_name}=${states[$status_name]}")'* ]]

    run yq -r '.jobs.quarantine.steps[] | select(.name == "Quarantine failing extension pair") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    issue_body="$output"
    [[ "$issue_body" == *"Producer states:"* ]]
    [[ "$issue_body" == *'for producer_state in "${producer_states[@]}"; do'* ]]
}

@test "one build-failed leg does not warrant quarantine" {
    local attribution decision_source

    run yq -r '.jobs.quarantine.steps[] | select(.id == "attribution") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    attribution="$output"
    decision_source=$(sed -n '/^quarantine_evidence_warrants_action() {/,/^}$/p' <<< "$attribution") || return 1

    run env ROTATION_DECISION_SOURCE="$decision_source" bash -c '
        declare -A states=([build-amd64]=build-failed [build-arm64]=infra)
        eval "$ROTATION_DECISION_SOURCE"
        quarantine_evidence_warrants_action
        [[ "$create" == false && ${#reasons[@]} -eq 0 ]]
    '
    [ "$status" -eq 0 ]
}

@test "build-container accepts only literal boolean push values" {
    local validation

    run yq -r '.runs.steps[] | select(.name == "Validate push input") | .env.PUSH' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"

    [ "$status" -eq 0 ]
    [ "$output" = '${{ inputs.push }}' ]

    run yq -r '.runs.steps[] | select(.name == "Validate push input") | .run' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    validation="$output"
    [[ "$validation" == *$'case "$PUSH" in\n  true|false) ;;'* ]]
    [[ "$validation" == *'_escape_gha_command "$PUSH"'* ]]
    [[ "$validation" == *'Invalid push input'* ]]
}

@test "build-container requires latest-version classification for Windows publishing" {
    local validation_if latest_version_input validation push_validation_index validation_index first_expensive_index

    run yq -r '.runs.steps[] | select(.name == "Validate Windows publishing latest-version input") | .if' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    validation_if="$output"
    [[ "$validation_if" == *"runner.os"* ]]
    [[ "$validation_if" == *"Windows"* ]]
    [[ "$validation_if" == *"inputs.push"* ]]
    [[ "$validation_if" == *"true"* ]]
    [[ "$validation_if" == *"github.event_name"* ]]
    [ "$validation_if" = "runner.os == 'Windows' && inputs.push == 'true' && github.event_name != 'pull_request'" ]

    run yq -r '.runs.steps[] | select(.name == "Validate Windows publishing latest-version input") | .env.IS_LATEST_VERSION' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    latest_version_input="$output"
    [ "$latest_version_input" = '${{ inputs.is_latest_version }}' ]

    run yq -r '.runs.steps[] | select(.name == "Validate Windows publishing latest-version input") | .run' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    validation="$output"
    [[ "$validation" == *$'case "$IS_LATEST_VERSION" in\n  true|false) ;;'* ]]
    [[ "$validation" == *'Invalid is_latest_version input'* ]]

    run yq -r '.runs.steps | to_entries | map(select(.value.name == "Validate push input")) | .[0].key' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    push_validation_index="$output"

    run yq -r '.runs.steps | to_entries | map(select(.value.name == "Validate Windows publishing latest-version input")) | .[0].key' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    validation_index="$output"

    run yq -r '.runs.steps | to_entries | map(select(.value.name | test("Login|Buildx|Build container"))) | .[0].key' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    first_expensive_index="$output"

    [ "$validation_index" -gt "$push_validation_index" ]
    [ "$validation_index" -lt "$first_expensive_index" ]
}

@test "build-container validates Windows rolling alias routing before the build" {
    local routing_if routing_env routing_run check_build_index routing_index build_index

    run yq -r '.runs.steps[] | select(.name == "Validate Windows rolling alias routing") | .if' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    routing_if="$output"
    [[ "$routing_if" == *"runner.os"* ]]
    [[ "$routing_if" == *"Windows"* ]]
    [[ "$routing_if" == *"inputs.push"* ]]
    [[ "$routing_if" == *"github.event_name"* ]]
    [[ "$routing_if" == *"needs_build"* ]]
    [[ "$routing_if" == *"is_latest_version"* ]]

    run yq -r '.runs.steps[] | select(.name == "Validate Windows rolling alias routing") | [.env.CURRENT_TAG, .env.FLAVOR, .env.IS_DEFAULT, .env.VARIANT, .env.BUILD_FLAVOR] | @tsv' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    routing_env="$output"
    [ "$routing_env" = $'${{ steps.check-build.outputs.current_tag }}\t${{ steps.check-build.outputs.flavor }}\t${{ steps.check-build.outputs.is_default }}\t${{ inputs.variant }}\t${{ inputs.build_flavor }}' ]

    run yq -r '.runs.steps[] | select(.name == "Validate Windows rolling alias routing") | .run' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    routing_run="$output"
    [[ "$routing_run" == *"list-cell-rolling-tag-suffixes.sh"* ]]
    [[ "$routing_run" == *'"windows-action"'* ]]

    run yq -r '.runs.steps | to_entries | map(select(.value.name == "Check if build is needed and get version")) | .[0].key' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    check_build_index="$output"

    run yq -r '.runs.steps | to_entries | map(select(.value.name == "Validate Windows rolling alias routing")) | .[0].key' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    routing_index="$output"

    run yq -r '.runs.steps | to_entries | map(select(.value.name == "Build container")) | .[0].key' \
        "$PROJECT_ROOT/.github/actions/build-container/action.yaml"
    [ "$status" -eq 0 ]
    build_index="$output"

    [ "$routing_index" -gt "$check_build_index" ]
    [ "$routing_index" -lt "$build_index" ]
}

@test "rotation schedules three daily runs with enough room for a long run" {
    run yq -r '.on.schedule | length' "$PROJECT_ROOT/.github/workflows/rotation.yaml"

    [ "$status" -eq 0 ]
    [ "$output" -eq 3 ]

    run yq -r '.on.schedule[].cron' "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    [ "$output" = $'17 1 * * *\n17 9 * * *\n17 17 * * *' ]
}

@test "rotation cleanup runs only after successful promotion" {
    local cleanup_if cleanup_run final_run_line packages_declaration

    run yq -r '.jobs."cleanup-staging".if' "$PROJECT_ROOT/.github/workflows/rotation.yaml"

    [ "$status" -eq 0 ]
    cleanup_if=$(tr -s '[:space:]' ' ' <<<"$output" | sed 's/^ //; s/ $//')
    [ "$cleanup_if" = "always() && needs.select.outputs.selected == 'true' && needs.promote.result == 'success'" ]

    run yq -r '.jobs | has("retain-staging-after-promotion-failure")' "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    [ "$output" = false ]

    run yq -r '.jobs."cleanup-staging".steps[] | select(.name == "Delete staging packages") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    cleanup_run="$output"
    final_run_line=$(sed -E '/^[[:space:]]*($|#)/d' <<<"$cleanup_run" | tail -n 1)
    [ "$final_run_line" = 'exit "$failed"' ]

    packages_declaration=$(awk '
        /^[[:space:]]*packages=\(/ { in_packages = 1 }
        in_packages { print }
        in_packages && /\)[[:space:]]*$/ { exit }
    ' <<<"$cleanup_run")
    [ "$packages_declaration" = 'packages=("ext-${EXTENSION}-staging")' ]

    run yq -r '.jobs."cleanup-staging".steps[] | select(.name == "Delete staging packages") | ."continue-on-error" // false' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    [ "$output" = false ]
}

@test "rotation validates a dispatch pair and rechecks blocks before compiling" {
    local select_run recheck_index compile_index

    run yq -r '.on.workflow_dispatch.inputs | has("version")' "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    [ "$output" = false ]

    run yq -r '.jobs.select.steps[] | select(.id == "select") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    select_run="$output"
    [[ "$select_run" == *'.extensions[strenv(DISPATCH_EXTENSION)].version'* ]]
    [[ "$select_run" == *'[[ "$DISPATCH_EXTENSION" =~ ^[a-z0-9]+([._-][a-z0-9]+)*$ ]]'* ]]
    [[ "$select_run" == *'[[ "$DISPATCH_MAJOR" =~ ^[0-9]+$ ]]'* ]]
    [[ "$select_run" == *".pg_versions[]"* ]]
    [[ "$select_run" == *'get_flavor_extensions postgres/extensions/config.yaml full "$DISPATCH_MAJOR"'* ]]
    [[ "$select_run" == *"printf 'selected=true\\n'"* ]]

    run yq -r '.jobs.build.steps | to_entries[] | select(.value.name == "Recheck rotation block before compiling") | .key' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    recheck_index="$output"
    run yq -r '.jobs.build.steps | to_entries[] | select(.value.id == "compile") | .key' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    compile_index="$output"
    [ "$compile_index" -eq $((recheck_index + 1)) ]
}

@test "select canonical-index read cannot distinguish an absent tag from an unreadable registry without GHCR login" {
    local install_index login_index read_index login_if login_username login_password dockerhub_username dockerhub_token

    run yq -r '.jobs.select.steps | to_entries[] | select(.value.name == "Install skopeo for canonical index read") | .key' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    install_index="$output"

    run yq -r '.jobs.select.steps | to_entries[] | select(.value.uses == "./.github/actions/docker-login") | .key' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    login_index="$output"
    [ -n "$login_index" ]

    run yq -r '.jobs.select.steps | to_entries[] | select(.value.name == "Read pre-test canonical index") | .key' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    read_index="$output"

    [ "$install_index" -lt "$login_index" ]
    [ "$login_index" -lt "$read_index" ]

    run yq -r '.jobs.select.steps[] | select(.uses == "./.github/actions/docker-login") | .if' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    login_if="$output"
    [ "$login_if" = "steps.select.outputs.selected == 'true'" ]

    run yq -r '.jobs.select.steps[] | select(.uses == "./.github/actions/docker-login") | .with.ghcr_username' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    login_username="$output"
    [ "$login_username" = '${{ github.actor }}' ]

    run yq -r '.jobs.select.steps[] | select(.uses == "./.github/actions/docker-login") | .with.ghcr_password' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    login_password="$output"
    [ "$login_password" = '${{ secrets.GITHUB_TOKEN }}' ]

    run yq -r '.jobs.select.steps[] | select(.uses == "./.github/actions/docker-login") | .with | has("dockerhub_username")' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    dockerhub_username="$output"
    [ "$dockerhub_username" = false ]

    run yq -r '.jobs.select.steps[] | select(.uses == "./.github/actions/docker-login") | .with | has("dockerhub_token")' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml"
    [ "$status" -eq 0 ]
    dockerhub_token="$output"
    [ "$dockerhub_token" = false ]
}

@test "rotation test-job push comments do not claim a post-build push" {
    local comment

    for job in test-amd64 test-arm64; do
        run yq -r ".jobs.\"$job\".steps[] | select(.id == \"build-e2e-image\") | .with | to_entries[] | select(.key == \"push\") | (.key | headComment)" \
            "$PROJECT_ROOT/.github/workflows/rotation.yaml"

        [ "$status" -eq 0 ]
        [[ "$output" != *'post-build push'* ]]
    done
}

# Checks declared permissions and static env values only; it does not model fork pull-request token downgrades or values written to $GITHUB_ENV by earlier steps.
# Exact false is the accepted policy value, although the script also skips export for other non-true strings.
_uncached_export_violations() {
    local workflows_dir=$1 workflow callers_in_workflow job step_index
    local job_has_permissions job_permission_type job_permission_value job_packages
    local workflow_has_permissions workflow_permission_type workflow_permission_value workflow_packages
    local permission_type permission_value permission_packages packages
    local cache_export cache_tag cache_fields scope callers=0

    [ -d "$workflows_dir" ] || return 1

    while IFS= read -r -d '' workflow; do
        callers_in_workflow=$(yq -r '
          .jobs | to_entries[]
          | .key as $job
          | .value.steps | to_entries[]?
          | select(.value.uses == "./.github/actions/build-container")
          | [$job, .key] | @tsv
        ' "$workflow") || return 1
        [[ -n "$callers_in_workflow" ]] || continue

        while IFS=$'\t' read -r job step_index; do
            [[ -n "$job" && -n "$step_index" ]] || continue
            callers=$((callers + 1))

            cache_fields=$(env JOB_NAME="$job" yq -r '
              . as $workflow
              | .jobs | to_entries[]
              | select(.key == strenv(JOB_NAME))
              | .value as $job
              | [
                  ($job | has("permissions")),
                  ($job.permissions | type),
                  (($job.permissions | select(type == "!!str") | tostring) // "null"),
                  (($job.permissions | select(type == "!!map") | .packages | tostring) // "null"),
                  ($workflow | has("permissions")),
                  ($workflow.permissions | type),
                  (($workflow.permissions | select(type == "!!str") | tostring) // "null"),
                  (($workflow.permissions | select(type == "!!map") | .packages | tostring) // "null")
                ] | @tsv
            ' "$workflow") || return 1
            IFS=$'\t' read -r job_has_permissions job_permission_type job_permission_value job_packages \
                workflow_has_permissions workflow_permission_type workflow_permission_value workflow_packages <<< "$cache_fields"

            if [ "$job_has_permissions" = true ]; then
                permission_type="$job_permission_type"
                permission_value="$job_permission_value"
                permission_packages="$job_packages"
            elif [ "$workflow_has_permissions" = true ]; then
                permission_type="$workflow_permission_type"
                permission_value="$workflow_permission_value"
                permission_packages="$workflow_packages"
            else
                permission_type='!!null'
                permission_value=null
                permission_packages=null
            fi

            case "$permission_type:$permission_value" in
                '!!map:'*) packages="$permission_packages" ;;
                '!!str:write-all') packages=write ;;
                '!!str:read-all') packages=read ;;
                *) packages=unknown ;;
            esac
            [ "$packages" = null ] && packages=none

            cache_export=unset
            cache_tag='!!null'
            for scope in step job workflow; do
                case "$scope" in
                    step)
                        cache_fields=$(env JOB_NAME="$job" STEP_INDEX="$step_index" yq -r '
                          .jobs | to_entries[]
                          | select(.key == strenv(JOB_NAME))
                          | .value.steps[(strenv(STEP_INDEX) | tonumber)].env
                          | to_entries[]?
                          | select(.key == "BUILD_CACHE_EXPORT")
                          | [(.value | tostring), (.value | tag)] | @tsv
                        ' "$workflow") || return 1
                        ;;
                    job)
                        cache_fields=$(env JOB_NAME="$job" yq -r '
                          .jobs | to_entries[]
                          | select(.key == strenv(JOB_NAME))
                          | .value.env
                          | to_entries[]?
                          | select(.key == "BUILD_CACHE_EXPORT")
                          | [(.value | tostring), (.value | tag)] | @tsv
                        ' "$workflow") || return 1
                        ;;
                    workflow)
                        cache_fields=$(yq -r '
                          .env
                          | to_entries[]?
                          | select(.key == "BUILD_CACHE_EXPORT")
                          | [(.value | tostring), (.value | tag)] | @tsv
                        ' "$workflow") || return 1
                        ;;
                esac
                if [[ -n "$cache_fields" ]]; then
                    IFS=$'\t' read -r cache_export cache_tag <<< "$cache_fields"
                    break
                fi
            done

            if [[ "$packages" != write && ( "$cache_export" != false || ( "$cache_tag" != '!!str' && "$cache_tag" != '!!bool' ) ) ]]; then
                printf '%s %s packages=%s BUILD_CACHE_EXPORT=%s tag=%s\n' \
                    "$(basename "$workflow")" "$job" "$packages" "$cache_export" "$cache_tag"
            fi
        done <<< "$callers_in_workflow"
    done < <(find "$workflows_dir" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0)

    [ "$callers" -gt 0 ]
}

@test "read-only build-container callers never export the registry cache" {
    run _uncached_export_violations "$PROJECT_ROOT/.github/workflows"

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "cache-export guard resolves declared permission forms" {
    local case_spec case_name workflow_permissions job_permissions job_env step_env expected
    local case_dir workflow
    local -a cases=(
        'job-write-all||permissions: write-all|||ok'
        'workflow-write-all|permissions: write-all||||ok'
        'job-read-all-overrides-workflow|permissions: {packages: write}|permissions: read-all|||workflow.yaml build packages=read BUILD_CACHE_EXPORT=unset tag=!!null'
        "job-read-all-false||permissions: read-all|env: {BUILD_CACHE_EXPORT: 'false'}||ok"
        'job-empty-map||permissions: {}|||workflow.yaml build packages=none BUILD_CACHE_EXPORT=unset tag=!!null'
        'job-map-without-packages|permissions: {packages: write}|permissions: {contents: read}|||workflow.yaml build packages=none BUILD_CACHE_EXPORT=unset tag=!!null'
        'job-packages-write||permissions: {packages: write}|||ok'
        'job-expression||permissions: "${{ inputs.perm }}"|||workflow.yaml build packages=unknown BUILD_CACHE_EXPORT=unset tag=!!null'
        'neither|||||workflow.yaml build packages=unknown BUILD_CACHE_EXPORT=unset tag=!!null'
        'job-packages-read-step-false||permissions: {packages: read}||env: {BUILD_CACHE_EXPORT: false}|ok'
    )

    for case_spec in "${cases[@]}"; do
        IFS='|' read -r case_name workflow_permissions job_permissions job_env step_env expected <<< "$case_spec"
        case_dir="$BATS_TEST_TMPDIR/$case_name"
        mkdir -p "$case_dir"
        workflow="$case_dir/workflow.yaml"
        printf '%s\n' \
            "$workflow_permissions" \
            'jobs:' \
            '  build:' \
            "    $job_permissions" \
            "    $job_env" \
            '    steps:' \
            '      - uses: ./.github/actions/build-container' \
            "        $step_env" > "$workflow"

        run _uncached_export_violations "$case_dir"
        [ "$status" -eq 0 ]
        if [ "$expected" = ok ]; then
            [ -z "$output" ]
        else
            [ "$output" = "$expected" ]
        fi
    done

    case_dir="$BATS_TEST_TMPDIR/no-build-container"
    mkdir -p "$case_dir"
    printf '%s\n' \
        'jobs:' \
        '  lint:' \
        '    steps:' \
        '      - run: true' > "$case_dir/workflow.yaml"
    run _uncached_export_violations "$case_dir"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "rotation dispatch refuses a major without a full variant and accepts one that has it" {
    local work="$BATS_TEST_TMPDIR/dispatch"
    mkdir -p "$work/postgres/extensions"
    cp -r "$PROJECT_ROOT/helpers" "$work/helpers"
    cp "$PROJECT_ROOT/postgres/extensions/config.yaml" "$work/postgres/extensions/config.yaml"
    yq -i '.pg_versions = ["18", "17"] | .extensions.pgvector.version = "0.8.6"' "$work/postgres/extensions/config.yaml"
    printf 'versions:\n  - tag: "18"\n    variants: [{name: full}]\n  - tag: "17"\n    variants: [{name: vector}]\n' \
        > "$work/postgres/variants.yaml"
    yq -r '.jobs.select.steps[] | select(.id == "select") | .run' \
        "$PROJECT_ROOT/.github/workflows/rotation.yaml" > "$work/step.sh"

    run env DISPATCH_EXTENSION=pgvector DISPATCH_MAJOR=17 GITHUB_OUTPUT="$work/out17" \
        bash -c 'cd "$1" && bash step.sh' _ "$work"
    [ "$status" -eq 1 ]
    [[ "$output" == *"PostgreSQL 17 has no full variant"* ]]
    [ ! -s "$work/out17" ]

    run env DISPATCH_EXTENSION=pgvector DISPATCH_MAJOR=18 GITHUB_OUTPUT="$work/out18" \
        bash -c 'cd "$1" && bash step.sh' _ "$work"
    [ "$status" -eq 0 ]
    [ "$(cat "$work/out18")" = $'selected=true\nextension=pgvector\nmajor=18\nversion=0.8.6' ]

    printf 'versions: [\n' > "$work/postgres/variants.yaml"
    run env DISPATCH_EXTENSION=pgvector DISPATCH_MAJOR=18 GITHUB_OUTPUT="$work/outbad" \
        bash -c 'cd "$1" && bash step.sh' _ "$work"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not read the variants of PostgreSQL 18"* ]]
    [ ! -s "$work/outbad" ]
}
