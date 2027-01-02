#!/usr/bin/env bats

# A run on master that builds extensions publishes PostgreSQL with the recipe of its commit
# for the configured version of each extension that it covers, or not at all. The other runs
# read no recipe. The runs are those of tests/extension_run.bash: the jobs of
# auto-build.yaml play against a registry that keeps labels and digests. Each test starts
# after a green first push.

load "../test_helper"
load "../gh_issues"
load "../extension_run"

setup_file() {
    setup_extension_world "$BATS_FILE_TMPDIR/world"
}

setup() {
    cp -r "$BATS_FILE_TMPDIR/world" "$BATS_TEST_TMPDIR/world"
    enter_extension_world "$BATS_TEST_TMPDIR/world"
}

teardown() {
    cd "$PROJECT_ROOT" || return 1
}

# A new start, for a test that has several cases.
_start_again() {
    cd "$PROJECT_ROOT" || return 1
    rm -rf "$BATS_TEST_TMPDIR/world"
    setup
}

# _from <text>: what `received` gives when every image was built from it.
_from() {
    printf "pg18 amd64: $1\npg18 arm64: $1\npg17 amd64: $1\npg17 arm64: $1\n"
}

HYPOPG=$'hypopg:pg17-1.0.0-amd64\nhypopg:pg17-1.0.0-arm64\nhypopg:pg18-1.0.0-amd64\nhypopg:pg18-1.0.0-arm64'
PGVECTOR=$'pgvector:pg17-2.0.0-amd64\npgvector:pg17-2.0.0-arm64\npgvector:pg17-2.1.0-amd64\npgvector:pg17-2.1.0-arm64\npgvector:pg18-2.0.0-amd64\npgvector:pg18-2.0.0-arm64\npgvector:pg18-2.1.0-amd64\npgvector:pg18-2.1.0-arm64'
# What `lists` gives when PostgreSQL is held back: alone, and beside sslh.
HELD_BACK='success [] [] []'
ONLY_SSLH='success ["sslh"] [] []'
# A file of PostgreSQL that is not in an extension, and one of another container.
POSTGRES=postgres/Dockerfile.template
OTHER=sslh/Dockerfile

@test "a recipe whose build failed is built by the next push, which changes nothing of PostgreSQL, and only once" {
    recipe hypopg second
    echo 'hypopg:pg17.*arm64' > "$WORLD/no-build"
    push_commit
    run_workflow
    [ "$(extension_results)" = 'success failure skipped' ]
    [ "$(lists)" = "$HELD_BACK" ]

    : > "$WORLD/no-build"
    push_commit "$OTHER"
    run_workflow
    [ "$(built)" = "$HYPOPG" ]
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]

    push_commit "$POSTGRES"
    run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = '' ]
    [ "$(listed)" = postgres ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]
}

@test "a new source repository whose build failed is built by the next push" {
    yq -i '.extensions.hypopg.repo = "other/hypopg"' postgres/extensions/config.yaml
    echo 'hypopg:pg17.*arm64' > "$WORLD/no-build"
    push_commit
    run_workflow
    [ "$(lists)" = "$HELD_BACK" ]

    : > "$WORLD/no-build"
    push_commit "$OTHER"
    run_workflow
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe first other/hypopg')" ]
}

@test "PostgreSQL receives a new recipe when the checkpoint cannot be read, and when make changes too" {
    recipe hypopg second
    push_commit
    echo '[]' > "$GH_STORE/runs.json"
    run_workflow
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]

    _start_again
    recipe hypopg second
    push_commit make
    run_workflow
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]
}

@test "PostgreSQL receives a new recipe after a run cancelled between two architectures, and after a merge that stopped between two versions" {
    recipe hypopg second
    push_commit
    CANCELLED_AFTER=build-extensions run_workflow
    push_commit "$OTHER"
    run_workflow
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]

    _start_again
    recipe hypopg second
    echo 'hypopg:pg17' > "$WORLD/no-index"
    push_commit
    run_workflow
    [ "$(extension_results)" = 'success success failure' ]
    [ "$(lists)" = "$HELD_BACK" ]
    : > "$WORLD/no-index"
    push_commit "$OTHER"
    run_workflow
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]
}

@test "a recipe put back after a cancelled run is the one that PostgreSQL receives" {
    recipe hypopg second
    push_commit
    CANCELLED_AFTER=merge-extension-manifests run_workflow
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]
    recipe hypopg first
    push_commit "$POSTGRES"
    run_workflow
    [ "$(listed)" = postgres ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]
}

@test "an earlier recipe on one architecture of one version is built again with its index, and the other extensions are reused" {
    earlier hypopg 17 amd64
    index hypopg 17
    # The older version that pgvector keeps is not read.
    OF_VERSION=2.0.0 earlier pgvector 17 amd64 arm64
    OF_VERSION=2.0.0 index pgvector 17
    push_commit "$POSTGRES"
    run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(legs)" = $'amd64, pg17\namd64, pg18\narm64, pg17\narm64, pg18' ]
    [ "$(built)" = "$HYPOPG" ]
    [ "$(written)" = $'hypopg:pg17-1.0.0\nhypopg:pg17-1.0.0-amd64\nhypopg:pg17-1.0.0-arm64\nhypopg:pg18-1.0.0\nhypopg:pg18-1.0.0-amd64\nhypopg:pg18-1.0.0-arm64' ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]
    [ "$(received pgvector 2.0.0)" = $'pg18 amd64: # recipe first pgvector/pgvector\npg18 arm64: # recipe first pgvector/pgvector\npg17 amd64: # recipe earlier \npg17 arm64: # recipe earlier ' ]
}

@test "a push that changes one extension also builds and merges the one that has an earlier recipe" {
    # A third extension, whose images are good.
    yq -i '.extensions.pg_ivm.version = "3.0.0" | .extensions.pg_ivm.repo = "sraoss/pg_ivm"' postgres/extensions/config.yaml
    push_commit
    run_workflow
    [ "$(received pg_ivm | wc -l)" -eq 4 ]
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    recipe pgvector second
    push_commit
    run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = "$HYPOPG"$'\n'"$PGVECTOR" ]
    [ "$(written | grep -v -e amd64 -e arm64)" = $'hypopg:pg17-1.0.0\nhypopg:pg18-1.0.0\npgvector:pg17-2.0.0\npgvector:pg17-2.1.0\npgvector:pg18-2.0.0\npgvector:pg18-2.1.0' ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]
    [ "$(received pgvector)" = "$(_from '# recipe second pgvector/pgvector')" ]
    [ "$(received pgvector 2.0.0)" = "$(_from '# recipe second pgvector/pgvector')" ]
    [[ "$(labels pgvector)" =~ ^[0-9a-f]{16}$ ]]
    [ "$(labels pgvector 2.0.0)" = "$(labels pgvector)" ]
    # The push already has pgvector built again: its labels are read after the merge only.
    [ "$(read_labels before)" = $'hypopg:pg17-1.0.0\nhypopg:pg18-1.0.0\npg_ivm:pg17-3.0.0\npg_ivm:pg18-3.0.0' ]
}

@test "beside an extension that has an earlier recipe, a missing older version of another one is built" {
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    rm "$WORLD"/registry/tags/ghcr.io_me_ext-pgvector:pg18-2.0.0*
    push_commit "$POSTGRES"
    run_workflow
    [ "$(built)" = "$HYPOPG"$'\npgvector:pg18-2.0.0-amd64\npgvector:pg18-2.0.0-arm64' ]
    [ "$(listed)" = postgres ]
    [ "$(received pgvector)" = "$(_from '# recipe first pgvector/pgvector')" ]
    [ "$(received pgvector 2.0.0)" = "$(_from '# recipe first pgvector/pgvector')" ]
}

@test "while a declared extension has no Dockerfile, PostgreSQL is not published and the other container is" {
    rm postgres/extensions/build/hypopg.Dockerfile
    push_commit "$OTHER"
    run_workflow
    [ "$(extension_results)" = 'success failure skipped' ]
    [ "$(lists)" = "$ONLY_SSLH" ]

    push_commit "$OTHER"
    run_workflow
    [ "$(extension_results)" = 'success success failure' ]
    said merge-extension-manifests '::error::PostgreSQL is held back: cannot read the recipe of hypopg'
    [ "$(lists)" = "$ONLY_SSLH" ]
}

@test "a build without a readable source repository stops, and labels no image" {
    yq -i 'del(.extensions.hypopg.repo)' postgres/extensions/config.yaml
    push_commit
    run_workflow
    [ "$(extension_results)" = 'success failure skipped' ]
    [ "$(built | grep hypopg)" = '' ]
}

@test "an earlier recipe written for one architecture before the merge holds PostgreSQL back, and the next push repairs it" {
    push_commit "$POSTGRES"
    IN_BETWEEN='earlier hypopg 18 arm64; index hypopg 18' run_workflow
    [ "$(extension_results)" = 'success success failure' ]
    said merge-extension-manifests '::error::PostgreSQL is held back: not built from the recipe of this commit: ghcr.io/me/ext-hypopg:pg18-1.0.0'
    if said merge-extension-manifests 'PostgreSQL is held back: cannot read'; then return 1; fi
    [ "$(lists)" = "$HELD_BACK" ]

    push_commit "$OTHER"
    run_workflow
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]

    # The same for an extension that the push changes.
    recipe hypopg second
    push_commit
    IN_BETWEEN='earlier hypopg 18 arm64' run_workflow
    [ "$(step merge-extension-manifests 'Merge per-arch manifests and write versionset artifacts')" = success ]
    [ "$(extension_results)" = 'success success failure' ]
    said merge-extension-manifests '::error::PostgreSQL is held back: not built from the recipe of this commit: ghcr.io/me/ext-hypopg:pg18-1.0.0'
    [ "$(lists)" = "$HELD_BACK" ]
}

@test "an earlier recipe written under the name of one architecture only changes nothing, and does not come back when the index is missing" {
    earlier hypopg 18 amd64
    push_commit "$POSTGRES"
    run_workflow
    [ "$(built)" = '' ]
    [ "$(listed)" = postgres ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]

    rm "$WORLD/registry/tags/ghcr.io_me_ext-hypopg:pg18-1.0.0"
    push_commit "$POSTGRES"
    run_workflow
    [ "$(built)" = "$HYPOPG" ]
    [ "$(listed)" = postgres ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]
}

@test "an older run whose jobs are all run again builds and writes no extension, even with rebuild=force" {
    local first forced rebuild
    recipe hypopg second
    push_commit "$OTHER"
    run_workflow
    first="$RUN"
    # These build every extension: no label is read before.
    for rebuild in all force; do
        EVENT=workflow_dispatch INPUTS="{\"rebuild\":\"$rebuild\"}" CANCELLED_AFTER=plan-extension-legs run_workflow
        [ "$rebuild ${RESULT[plan-extension-legs]} $(read_labels before)" = "$rebuild success " ]
    done
    forced="$RUN"
    recipe hypopg third
    push_commit
    run_workflow
    [ "$(received hypopg)" = "$(_from '# recipe third HypoPG/hypopg')" ]

    git checkout -q HEAD~1
    AGAIN="$first" run_workflow
    [ "$(extension_results)" = 'failure skipped skipped' ]
    said plan-extension-legs 'Start a new run.'
    [ "$(legs)$(built)$(written)" = '' ]
    [ "$(lists)" = "$ONLY_SSLH" ]

    EVENT=workflow_dispatch INPUTS='{"rebuild":"force"}' AGAIN="$forced" run_workflow
    [ "$(extension_results)" = 'failure skipped skipped' ]
    said plan-extension-legs 'Start a new run.'
    [ "$(legs)$(built)$(written)" = '' ]
    [ "$(lists)" = "$ONLY_SSLH" ]
}

@test "a second attempt after a move of the branch or tag is refused, except for a pull request and a dry run" {
    local event inputs ref expected reads
    push_commit "$POSTGRES"
    push_commit "$POSTGRES"
    git push -q origin HEAD:refs/heads/side HEAD:refs/tags/v1
    git checkout -q HEAD~1
    while read -r event inputs ref expected reads; do
        rm -f "$WORLD/git-calls"
        GIT_TRACE="$WORLD/git-calls" EVENT="$event" INPUTS="$inputs" REF="$ref" AGAIN=200 CANCELLED_AFTER=plan-extension-legs run_workflow
        [ "$event $inputs $ref ${RESULT[plan-extension-legs]}" = "$event $inputs $ref $expected" ]
        # Of a push, the detection also reads the tag of the checkpoint.
        [ "$event $inputs $ref $(grep -c 'run_command:.*upload-pack' "$WORLD/git-calls")" = "$event $inputs $ref $reads" ]
    done <<'CASES'
push {} refs/heads/master failure 2
workflow_dispatch {"rebuild":"force"} refs/heads/master failure 1
workflow_dispatch {"rebuild":"sync"} refs/heads/master failure 1
workflow_dispatch {"container":"postgres"} refs/heads/side failure 1
workflow_dispatch {"container":"postgres"} refs/tags/v1 failure 1
pull_request {} refs/pull/7/merge success 0
workflow_dispatch {"container":"postgres","dry_run":true} refs/heads/master success 0
CASES
}

@test "a second attempt is refused when its branch cannot be read, and a first one does not read it" {
    push_commit "$POSTGRES"
    mv "$WORLD/remote.git" "$WORLD/away.git"
    # Git starts upload-pack for each reading of the remote repository. The detection has
    # one, for the tag of the checkpoint.
    GIT_TRACE="$WORLD/git-calls" CANCELLED_AFTER=plan-extension-legs run_workflow
    [ "${RESULT[plan-extension-legs]}" = success ]
    [ "$(grep -c 'run_command:.*upload-pack' "$WORLD/git-calls")" -eq 1 ]
    rm "$WORLD/git-calls"
    GIT_TRACE="$WORLD/git-calls" AGAIN="$RUN" CANCELLED_AFTER=plan-extension-legs run_workflow
    [ "${RESULT[plan-extension-legs]}" = failure ]
    [ "$(grep -c 'run_command:.*upload-pack' "$WORLD/git-calls")" -gt 1 ]
    said plan-extension-legs 'could not read the commit of refs/heads/master'
}

@test "the latest run, with all its jobs run again, builds the recipe that failed and publishes" {
    recipe hypopg second
    echo 'hypopg:pg17.*arm64' > "$WORLD/no-build"
    push_commit
    run_workflow
    [ "$(lists)" = "$HELD_BACK" ]
    : > "$WORLD/no-build"
    AGAIN="$RUN" run_workflow
    [ "$(built)" = "$HYPOPG" ]
    [ "$(listed)" = postgres ]
    [ "$(received hypopg)" = "$(_from '# recipe second HypoPG/hypopg')" ]
}

@test "the check after the merge is made with rebuild=force, with rebuild=all and with a limit, and refuses an answer without an image" {
    local inputs
    for inputs in '{"container":"postgres","scope_extensions":"hypopg"}' '{"container":"postgres","rebuild":"all"}' \
        '{"container":"postgres","rebuild":"force"}'; do
        EVENT=workflow_dispatch INPUTS="$inputs" IN_BETWEEN='earlier hypopg 18 arm64; index hypopg 18' run_workflow
        [ "$inputs $(extension_results)" = "$inputs success success failure" ]
        said merge-extension-manifests '::error::PostgreSQL is held back: not built from the recipe of this commit: ghcr.io/me/ext-hypopg:pg18-1.0.0'
        [ "$inputs ${RESULT[select-builds]} $(listed)" = "$inputs success " ]
    done

    # docker succeeds, and its answer has no image.
    push_commit "$POSTGRES"
    IN_BETWEEN='echo "{}" > "$WORLD/answer"' run_workflow
    [ "$(extension_results)" = 'success success failure' ]
    said merge-extension-manifests '::error::PostgreSQL is held back: cannot read ghcr.io/me/ext-pgvector:pg18-2.1.0 ghcr.io/me/ext-hypopg:pg18-1.0.0'
    [ "$(lists)" = "$HELD_BACK" ]
}

@test "one index that the registry does not give holds PostgreSQL back, even when the merge does not use it" {
    echo 'hypopg:pg18' > "$WORLD/no-answer"
    recipe pgvector second
    push_commit
    run_workflow
    [ "$(extension_results)" = 'success success failure' ]
    [ "$(step merge-extension-manifests 'Merge per-arch manifests and write versionset artifacts')" = success ]
    said merge-extension-manifests '::error::PostgreSQL is held back: cannot read ghcr.io/me/ext-hypopg:pg18-1.0.0'
    if said merge-extension-manifests 'PostgreSQL is held back: not built'; then return 1; fi
    [ "$(lists)" = "$HELD_BACK" ]
}

@test "an index that the registry does not give before the builds is a warning, and the earlier recipe is built" {
    echo 'pgvector:pg18' > "$WORLD/no-answer"
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    push_commit "$POSTGRES"
    # After the merge, one reading fails and the next one is given.
    IN_BETWEEN=': > "$WORLD/no-answer"; echo pgvector > "$WORLD/no-answer-once"' run_workflow
    said plan-extension-legs '::warning::The recipe of these extensions is not checked before the builds: cannot read ghcr.io/me/ext-pgvector:pg18-2.1.0'
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = "$HYPOPG" ]
    [ "$(received hypopg)" = "$(_from '# recipe first HypoPG/hypopg')" ]
}

@test "a registry that stops answering, or that refuses the sign-in, leaves the plan green and is in its log" {
    # Each reading has a limit, here passed at once: 30 of them end within 4 minutes.
    printf '%s\n' '#!/bin/sh' 'case "$*" in *" imagetools inspect "*) ;; *) exec /usr/bin/timeout "$@" ;; esac' \
        'echo "$3" >> "$WORLD/limits"' 'shift 3' 'exec /usr/bin/timeout 0.2 "$@"' > "$WORLD/bin/timeout"
    chmod +x "$WORLD/bin/timeout"
    echo ext- > "$WORLD/slow"
    push_commit "$POSTGRES"
    CANCELLED_AFTER=plan-extension-legs run_workflow
    [ "$(cat "$WORLD/limits")" = $'8\n8\n8\n8' ]
    [ "${RESULT[plan-extension-legs]}" = success ]
    [ "$(jq -r .majors <<< "${OUTPUTS[plan-extension-legs]}")" = '["17","18"]' ]
    said plan-extension-legs '::warning::The recipe of these extensions is not checked before the builds: cannot read ghcr.io/me/ext-pgvector:pg18-2.1.0 ghcr.io/me/ext-hypopg:pg18-1.0.0 ghcr.io/me/ext-pgvector:pg17-2.1.0 ghcr.io/me/ext-hypopg:pg17-1.0.0'

    rm "$WORLD/bin/timeout"
    : > "$WORLD/slow"
    touch "$WORLD/no-login"
    CANCELLED_AFTER=plan-extension-legs run_workflow
    [ "${RESULT[plan-extension-legs]}" = success ]
    [ "$(step plan-extension-legs 'Log in to container registries')" = failure ]
    said plan-extension-legs 'denied: denied'
    if said plan-extension-legs s3cret; then return 1; fi
}

# _plan [<extension>]: the first check alone, for PostgreSQL 18, in a manual run limited to
# this extension when there is one. Gives $output and STALE.
_plan() {
    local event=push
    [[ $# -eq 0 ]] || event=workflow_dispatch
    : > "$WORLD/step-output"
    run env VERSIONS_MAP=postgres:18 CONTAINER_SCOPES='' SCOPE_VERSIONS='' SCOPE_EXTENSIONS="${1:-}" FORCE_EXTENSION_BUILDS=false \
        REBUILD=none GITHUB_EVENT_NAME="$event" GITHUB_REPOSITORY_OWNER=me GITHUB_OUTPUT="$WORLD/step-output" scripts/extension-recipes.sh plan
    [ "$status" -eq 0 ]
    STALE=$(sed -n 's/^stale_extensions=//p' "$WORLD/step-output")
}

@test "only an answer that ends with the image and 'not found' is a missing image" {
    local refusal
    echo hypopg > "$WORLD/no-answer"
    echo 'ERROR: ghcr.io/me/ext-hypopg:pg18-1.0.0: not found' > "$WORLD/refusal"
    _plan
    [ "$STALE" = hypopg ]

    for refusal in 'ERROR: ghcr.io/me/ext-hypopg:pg18-1.0.0: not found in the packages of this account: denied' \
        $'ERROR: ghcr.io/me/ext-hypopg:pg18-1.0.0: not found\n::error::the registry is closed' \
        'ERROR: docker-credential-helper: not found' \
        'ERROR: failed to authorize: 403 Forbidden' ''; do
        echo "$refusal" > "$WORLD/refusal"
        _plan
        [ "$refusal: $STALE" = "$refusal: " ]
        [[ "$output" == *'::warning::'*'cannot read ghcr.io/me/ext-hypopg:pg18-1.0.0'* ]]
        # A line of the answer is no command of the runner.
        [[ "$output" != *$'\n::error::'* ]]
    done
}

@test "an index has the recipe when its two architectures have it, whatever else it holds" {
    local recipe image other answer
    recipe=$(docker buildx imagetools inspect --format '{{json .Image}}' ghcr.io/me/ext-hypopg:pg18-1.0.0 \
        | jq -r '."linux/amd64".config.Labels["io.github.oorabona.extension.recipe"]')
    [[ "$recipe" =~ ^[0-9a-f]{16}$ ]]
    image="{\"config\":{\"Labels\":{\"io.github.oorabona.extension.recipe\":\"$recipe\"}}}"
    other='{"config":{"Labels":{"io.github.oorabona.extension.recipe":"0123456789abcdef"}}}'
    # pgvector has another recipe: it is in the list as soon as the answer can be read.
    while IFS='|' read -r expected answer; do
        echo "$answer" > "$WORLD/answer"
        _plan
        [ "$answer: $STALE" = "$answer: $expected" ]
    done <<CASES
pgvector|{"linux/amd64":$image,"linux/arm64":$image}
pgvector|{"linux/amd64":$image,"linux/arm64":$image,"linux/arm/v7":$other,"unknown/unknown":{}}
hypopg,pgvector|{"linux/amd64":$image,"linux/arm64":$other}
hypopg,pgvector|{"linux/amd64":$image}
hypopg,pgvector|{"linux/amd64":$image,"linux/arm64":{"config":{}}}
hypopg,pgvector|{"linux/amd64":$image,"linux/arm64":{}}
hypopg,pgvector|{"linux/amd64":{"config":{}},"linux/arm64":{"config":{}}}
hypopg,pgvector|$image
|{}
|null
|{"linux/amd64":$image,"linux/arm64":{"conf
|{}{"linux/amd64":$image,"linux/arm64":$image}
|
CASES

    # What docker says beside a good answer does not change it.
    rm "$WORLD/answer"
    echo 'WARNING: the configuration file cannot be read' > "$WORLD/notice"
    earlier pgvector 18 arm64
    index pgvector 18
    _plan
    [ "$STALE" = pgvector ]
    [[ "$output" != *'cannot read'* ]]
}

@test "an image built on a workstation has the label of the published one" {
    local published
    published=$(docker buildx imagetools inspect --format '{{json .Image}}' ghcr.io/me/ext-hypopg:pg18-1.0.0 \
        | jq -r '."linux/amd64".config.Labels["io.github.oorabona.extension.recipe"]')
    [[ "$published" =~ ^[0-9a-f]{16}$ ]]
    GITHUB_REPOSITORY_OWNER=me scripts/build-extensions.sh postgres --major-version 18 --extension hypopg --local-only
    [ "$(jq -r '.labels["io.github.oorabona.extension.recipe"]' "$WORLD/local/ghcr.io_me_ext-hypopg:pg18-1.0.0")" = "$published" ]
}

@test "an extension is not read for a PostgreSQL version that it does not support" {
    earlier hypopg 18 amd64 arm64
    index hypopg 18
    _plan hypopg
    [ "$STALE" = hypopg ]
    yq -i '.extensions.hypopg.max_pg_version = 17' postgres/extensions/config.yaml
    _plan hypopg
    [ "$STALE" = '' ]
    _plan
    [ "$STALE" = '' ]
}

@test "a pull request, a dry run, a sync and a run on another branch read no recipe and build what they are asked to" {
    local event inputs ref
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    recipe pgvector second
    push_commit
    git push -q origin HEAD:refs/heads/side

    EVENT=pull_request REF=refs/pull/7/merge run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = "$(sed 's/$/-pr7/' <<< "$PGVECTOR")" ]
    [ "$(read_labels)" = '' ]

    # The detection asks for pgvector. Its images of the same version exist.
    REF=refs/heads/main run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = "$PGVECTOR" ]
    [ "$(read_labels)" = '' ]

    # The image that a dry run finds missing is not written.
    mv "$WORLD/registry/tags/ghcr.io_me_ext-hypopg:pg18-1.0.0-arm64" "$WORLD/away"
    EVENT=workflow_dispatch INPUTS='{"container":"postgres","dry_run":true}' run_workflow
    [ "${RESULT[plan-extension-legs]} ${RESULT[build-extensions]}" = 'success success' ]
    said build-extensions-arm64-18 'docker push ghcr.io/me/ext-hypopg:pg18-1.0.0-arm64'
    [ "$(built)$(written)$(read_labels)" = '' ]
    mv "$WORLD/away" "$WORLD/registry/tags/ghcr.io_me_ext-hypopg:pg18-1.0.0-arm64"

    while read -r event inputs ref; do
        EVENT="$event" INPUTS="$inputs" REF="$ref" run_workflow
        [ "$inputs ${RESULT[plan-extension-legs]} ${RESULT[build-extensions]}" = "$inputs success success" ]
        [ "$inputs $(built)$(read_labels)" = "$inputs " ]
    done <<'CASES'
workflow_dispatch {"container":"postgres","rebuild":"sync"} refs/heads/master
workflow_dispatch {"container":"postgres"} refs/heads/side
CASES
}

@test "without the extension jobs, no recipe is read" {
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    push_commit "$POSTGRES"
    EVENT=workflow_dispatch INPUTS='{"container":"postgres","skip_extensions":true}' run_workflow
    [ "$(extension_results)" = 'skipped skipped skipped' ]
    [ "$(listed)" = postgres ]
    [ "$(read_labels)" = '' ]

    # The weekly run of system updates.
    EVENT=workflow_dispatch INPUTS='{"rebuild":"all","build_all_retained":true,"skip_extensions":true,"scope":"linux"}' run_workflow
    [ "$(extension_results)" = 'skipped skipped skipped' ]
    [ "$(listed)" = $'postgres\nsslh' ]
    [ "$(read_labels)" = '' ]

    run_workflow
    push_commit "$OTHER"
    run_workflow
    [ "$(extension_results)" = 'skipped skipped skipped' ]
    [ "$(listed)" = sslh ]
    [ "$(read_labels)" = '' ]
}

@test "a run limited to one extension, by its input or by its map, reads and builds this one only" {
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    earlier pgvector 17 amd64 arm64
    index pgvector 17
    EVENT=workflow_dispatch INPUTS='{"container":"postgres","scope_extensions":"hypopg"}' run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = "$HYPOPG" ]
    [ "$(read_labels)" = $'hypopg:pg17-1.0.0\nhypopg:pg18-1.0.0' ]
    [ "$(listed)" = postgres ]

    # pgvector still has its earlier recipe, and hypopg has one again.
    earlier hypopg 17 amd64 arm64
    index hypopg 17
    EVENT=workflow_dispatch INPUTS='{"container_scopes":"{\"postgres\":{\"extensions\":\"hypopg\"}}"}' run_workflow
    [ "$(extension_results)" = 'success success success' ]
    [ "$(built)" = "$HYPOPG" ]
    [ "$(read_labels)" = $'hypopg:pg17-1.0.0\nhypopg:pg18-1.0.0' ]
    [ "$(listed)" = postgres ]
}

@test "a run limited to one PostgreSQL version reads and builds this one only, also with the flavor base" {
    local inputs
    earlier hypopg 18 amd64 arm64
    index hypopg 18
    for inputs in '{"container":"postgres","scope_versions":"17","scope_flavors":"base"}' \
        '{"container_scopes":"{\"postgres\":{\"versions\":\"17\"}}","scope_versions":"18"}'; do
        EVENT=workflow_dispatch INPUTS="$inputs" run_workflow
        [ "$inputs $(extension_results)" = "$inputs success success success" ]
        [ "$(built)" = '' ]
        [ "$(read_labels)" = $'hypopg:pg17-1.0.0\npgvector:pg17-2.1.0' ]
        [ "$(listed)" = postgres ]
    done

    earlier hypopg 17 amd64 arm64
    index hypopg 17
    EVENT=workflow_dispatch INPUTS='{"container":"postgres","scope_versions":"17","scope_flavors":"base"}' \
        IN_BETWEEN='earlier hypopg 17 amd64; index hypopg 17' run_workflow
    [ "$(extension_results)" = 'success success failure' ]
    said merge-extension-manifests '::error::PostgreSQL is held back: not built from the recipe of this commit: ghcr.io/me/ext-hypopg:pg17-1.0.0'
    # The image of the earlier recipe is the second one of its name.
    [ "$(built | uniq)" = $'hypopg:pg17-1.0.0-amd64\nhypopg:pg17-1.0.0-arm64' ]
    [ "$(lists)" = "$HELD_BACK" ]
}
