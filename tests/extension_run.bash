#!/usr/bin/env bash
# Runs of auto-build.yaml that follow one another on master, for the tests of what
# PostgreSQL is published with. A run plays the jobs of the detection, of the extensions,
# of the lists of images and of the checkpoint, as the workflow writes them. The jobs that
# build and publish the images are not played: they are taken as green when they have one.
#
# The repository has two containers: postgres, with two versions and two extensions, and
# sslh. hypopg has one version, 1.0.0. pgvector has 2.1.0 and keeps 2.0.0.
#
# The registry is a stand-in of docker that keeps the labels and the digests. Of an image
# it also keeps what it was built from: the line "# recipe" of its Dockerfile and its
# source repository. What it does is read from files of $WORLD:
#   no-build   patterns: an image whose name matches one is not built
#   no-index   patterns: an index whose name matches one is not written
#   no-answer  patterns: a reading of labels that matches one fails with the text of the
#              file refusal. no-answer-once: only the first reading. slow: it answers late
#   answer     what every reading of labels gives, when this file is there
#   notice     what every reading of labels also writes to the standard error, when this
#              file is there
#   no-login   the registry refuses the sign-in, when this file is there
# It writes there the files builds, writes and reads: the images built, the names written
# and the images whose labels were read. reads-before has those read by the plan.

# setup_extension_world <folder>: makes the repository and runs a first push, which
# builds everything.
setup_extension_world() {
    export WORLD="$1"
    mkdir -p "$WORLD/registry/tags" "$WORLD/registry/blobs" "$WORLD/local" "$WORLD/bin" "$WORLD/checkout"
    setup_gh_issues "$WORLD/gh"
    _write_registry
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$WORLD/bin/sleep"
    printf '%s\n' '#!/bin/sh' 'echo "manifest unknown" >&2' 'exit 1' > "$WORLD/bin/skopeo"
    chmod +x "$WORLD"/bin/*
    yq -o=json "$PROJECT_ROOT/.github/workflows/auto-build.yaml" > "$WORLD/workflow.json"
    enter_extension_world "$WORLD"

    cp -r "$PROJECT_ROOT"/{.github,helpers,scripts,postgres,sslh,make} .
    yq -i '.versions |= map(select(.tag == "18" or .tag == "17"))' postgres/variants.yaml
    yq -i '.extensions |= pick(["hypopg", "pgvector"]) | .extensions.hypopg.version = "1.0.0"
        | .extensions.pgvector.version = "2.1.0" | .extensions.pgvector.version_set.resolver = "scripts/resolvers/kept.sh"
        | .flavors |= with_entries(.value = ["pgvector", "hypopg"]) | .flavors.base = []' postgres/extensions/config.yaml
    printf '%s\n' '#!/bin/sh' "echo '[\"2.0.0\",\"2.1.0\"]'" > scripts/resolvers/kept.sh
    printf '%s\n' '#!/bin/sh' 'echo "[]"' > scripts/check-version-drift.sh
    # The newest version of sslh is read from here, not from its repository.
    rm helpers/latest-git-tag
    printf '%s\n' '#!/bin/sh' 'echo v2.3.2' > helpers/latest-git-tag
    chmod +x scripts/resolvers/kept.sh helpers/latest-git-tag
    recipe hypopg first
    recipe pgvector first
    truncate -s -1 postgres/extensions/build/hypopg.Dockerfile # no last line break
    git init -q --bare "$WORLD/remote.git"
    git init -q -b master
    git remote add origin "file://$WORLD/remote.git"
    echo 100 > "$WORLD/run"
    push_commit
    run_workflow
    [[ "$(extension_results)" == 'success success success' ]] || { echo "the first push is not green: $(extension_results)"; return 1; }
}

# enter_extension_world <folder>: goes on in this copy of the repository and registry.
enter_extension_world() {
    export WORLD="$1" GH_STORE="$1/gh" GIT_CONFIG_GLOBAL="$1/gitconfig" EXT_BUILD_RETRIES=1 CI=true
    PATH="$WORLD/bin:$GH_STORE/bin:$PATH"
    printf '[user]\nname = t\nemail = t@example.test\n[advice]\ndetachedHead = false\n[url "file://%s/remote.git"]\ninsteadOf = https://x-access-token:s3cret@github.com/me/repo\ninsteadOf = https://github.com/me/repo\n' \
        "$WORLD" > "$GIT_CONFIG_GLOBAL"
    : > "$WORLD/no-build"
    : > "$WORLD/no-index"
    : > "$WORLD/no-answer"
    : > "$WORLD/no-answer-once"
    : > "$WORLD/slow"
    echo 'ERROR: unexpected status from HEAD request: 503 Service Unavailable' > "$WORLD/refusal"
    cd "$WORLD/checkout" || return 1
    [[ ! -d .git ]] || git remote set-url origin "file://$WORLD/remote.git"
}

_write_registry() {
    cat > "$WORLD/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
tags="$WORLD/registry/tags" blobs="$WORLD/registry/blobs"
keep() { # the text of an image or of an index: prints its digest
    local text digest
    text=$(cat)
    digest="sha256:$(printf '%s' "$text" | sha256sum | cut -d' ' -f1)"
    printf '%s' "$text" > "$blobs/$digest"
    echo "$digest"
}
digest_of() {
    if [[ "$1" == *@* ]]; then [[ -f "$blobs/${1#*@}" ]] && echo "${1#*@}"; else cat "$tags/${1//\//_}" 2> /dev/null; fi
}
matches() { [[ -s "$WORLD/$1" ]] && grep -qf "$WORLD/$1" <<< "$2"; }
call="$*" tag='' file='' platform='' repository='' label='' dry=false format='' raw=false others=()
case "$1 $2 $3" in
    "manifest inspect "* | "image inspect "* | "buildx build "*) command="$1 $2"; shift 2 ;;
    "buildx imagetools "*) command="$3"; shift 3 ;;
    *) command="$1"; shift ;;
esac
while [[ $# -gt 0 ]]; do
    case "$1" in
        -t) tag="$2"; shift ;;
        -f) file="$2"; shift ;;
        --platform) platform="$2"; shift ;;
        --build-arg) [[ "$2" != EXT_REPO=* ]] || repository="${2#*=}"; shift ;;
        --label) label="$2"; shift ;;
        --format) format="$2"; shift ;;
        --cache-from | --cache-to | -u) shift ;;
        --dry-run) dry=true ;;
        --raw) raw=true ;;
        -*) ;;
        *) others+=("$1") ;;
    esac
    shift
done
ref="${others[0]}"
case "$command" in
    login)
        cat > /dev/null
        [[ ! -e "$WORLD/no-login" ]] || { echo "Error response from daemon: denied: denied" >&2; exit 1; }
        ;;
    "manifest inspect")
        [[ "$ref" == */library/* ]] || digest_of "$ref" > /dev/null || { echo "manifest unknown" >&2; exit 1; }
        echo '{}'
        ;;
    "image inspect") [[ -f "$WORLD/local/${ref//\//_}" ]] ;;
    "buildx build" | build)
        echo "$tag" >> "$WORLD/builds"
        ! matches no-build "$tag" || { echo "this image is not built: $tag" >&2; exit 1; }
        jq -cn --arg from "$(grep "^# recipe " "$file") $repository" --arg arch "${platform#*/}" --arg label "$label" \
            '{from: $from, arch: $arch, labels: (if $label == "" then {} else {($label | split("=")[0]): ($label | split("=")[1])} end)}' \
            > "$WORLD/local/${tag//\//_}"
        ;;
    tag) cp "$WORLD/local/${ref//\//_}" "$WORLD/local/${others[1]//\//_}" ;;
    push)
        echo "$ref" >> "$WORLD/writes"
        keep < "$WORLD/local/${ref//\//_}" > "$tags/${ref//\//_}"
        ;;
    create)
        manifests=()
        for source in "${others[@]}"; do
            digest=$(digest_of "$source") || { echo "ERROR: $source: not found" >&2; exit 1; }
            manifests+=("$(jq -c --arg digest "$digest" '{digest: $digest, platform: {os: "linux", architecture: .arch}}' "$blobs/$digest")")
        done
        index=$(printf '%s\n' "${manifests[@]}" | jq -cs '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: .}')
        ! matches no-index "$tag" || { echo "this index is not written: $tag" >&2; exit 1; }
        [[ "$dry" == false ]] || { echo "$index"; exit 0; }
        echo "$tag" >> "$WORLD/writes"
        keep <<< "$index" > "$tags/${tag//\//_}"
        ;;
    inspect)
        if [[ "$format" == '{{json .Image}}' ]]; then
            echo "$ref" >> "$WORLD/reads"
            ! matches slow "$ref" || /usr/bin/sleep 3
            if matches no-answer "$ref" || matches no-answer-once "$ref"; then
                : > "$WORLD/no-answer-once"
                cat "$WORLD/refusal" >&2
                exit 1
            fi
            [[ ! -e "$WORLD/notice" ]] || cat "$WORLD/notice" >&2
            [[ ! -e "$WORLD/answer" ]] || { cat "$WORLD/answer"; exit 0; }
        fi
        digest=$(digest_of "$ref") || { echo "ERROR: $ref: not found" >&2; exit 1; }
        [[ "$raw" == false ]] || { cat "$blobs/$digest"; exit 0; }
        [[ -n "$format" ]] || { jq -r '.manifests[]?.platform | "  Platform:    \(.os)/\(.architecture)"' "$blobs/$digest"; exit 0; }
        images='{}'
        for part in $(jq -r '.manifests[]?.digest' "$blobs/$digest"); do
            images=$(jq -c --argjson images "$images" '$images + {("linux/" + .arch): {architecture: .arch, config: {Labels: .labels}}}' "$blobs/$part")
        done
        case "$format" in
            '{{json .Image}}') echo "$images" ;;
            '{{json .Manifest}}') jq -cn --arg digest "$digest" '{digest: $digest}' ;;
            *) jq -cn --arg name "$ref" --arg digest "$digest" --argjson images "$images" '{name: $name, manifest: {digest: $digest}, image: $images}' ;;
        esac
        ;;
    *) echo "unexpected docker call: $call" >&2; exit 64 ;;
esac
DOCKER
}

# recipe <extension> <word>: gives its Dockerfile another line, just above the last one.
recipe() {
    sed -i -e '/^# recipe /d' -e "\$i # recipe $2" "postgres/extensions/build/$1.Dockerfile"
}

# push_commit [<file to change>...]: commits what changed and pushes it to master.
# shellcheck disable=SC2120
push_commit() {
    local file
    for file in "$@"; do echo "# $(git rev-list --count HEAD)" >> "$file"; done
    git add -A
    git commit -q -m 'chore: something'
    git push -q origin HEAD:master
}

# _scenario [<matrix>]: what a job of this run reads, for gha_job.py.
declare -gA RESULT OUTPUTS
_scenario() {
    local needs job
    needs=$(for job in "${!RESULT[@]}"; do
        jq -cn --arg job "$job" --arg result "${RESULT[$job]}" --argjson outputs "${OUTPUTS[$job]}" '{($job): {result: $result, outputs: $outputs}}'
    done | jq -cs 'add // {}')
    jq -cn --argjson needs "$needs" --argjson matrix "${1:-"{}"}" --argjson inputs "$INPUTS" --arg event "$EVENT" \
        --arg ref "$REF" --arg sha "$(git rev-parse HEAD)" --arg before "$(git rev-parse HEAD~1 2> /dev/null)" --arg run "$RUN" --arg attempt "$ATTEMPT" \
        --arg artifacts "$WORLD/runs/$RUN/artifacts" --arg temp "$WORLD/temp" '{artifacts: $artifacts, temp: $temp, inside: ["detect-containers", "docker-login"],
            context: {needs: $needs, matrix: $matrix, inputs: $inputs, secrets: {GITHUB_TOKEN: "s3cret"}, runner: {os: "Linux"},
                github: {token: "s3cret", actor: "me", event_name: $event, ref: $ref, ref_name: ($ref | split("/") | last), sha: $sha,
                    repository: "me/repo", repository_owner: "me", run_id: $run, run_attempt: $attempt, server_url: "https://github.com",
                    event: ({before: $before, after: $sha, inputs: $inputs, head_commit: {message: "chore: something"}}
                        + if $event == "pull_request" then {pull_request: {number: 7, head: {sha: $sha, repo: {full_name: "me/repo"}}, base: {sha: $before}}} else {} end)}}}'
}

# _legs <job>: the matrix of each of its legs, one per line. None when it does not start.
_legs() {
    _scenario | jq -c .context | python3 "$TESTS_DIR/gha_expression.py" legs "$(jq -c --arg job "$1" '.jobs[$job]' "$WORLD/workflow.json")"
}

# _play <job> [<matrix>]: RESULT and OUTPUTS get what it gives. The folder of the run in
# $WORLD/runs gets its log, <job>, and its description, <job>.json.
_play() {
    local played name
    name="$1$(jq -rn --argjson matrix "${2:-"{}"}" '[$matrix.arch, $matrix.pg] | map(strings | "-" + .) | add // ""')"
    rm -rf .build-lineage "$WORLD/temp"
    mkdir "$WORLD/temp"
    played=$(_scenario "${2:-}" \
        | python3 "$TESTS_DIR/gha_job.py" "$WORLD/workflow.json" "$1" 2> "$WORLD/runs/$RUN/$name") || { cat "$WORLD/runs/$RUN/$name"; return 1; }
    echo "$played" > "$WORLD/runs/$RUN/$name.json"
    RESULT[$1]=$(jq -r .result <<< "$played")
    OUTPUTS[$1]=$(jq -c .outputs <<< "$played")
    [[ "${RESULT[$1]}" == skipped ]] || jq -r '"\(.name)\t\(.result)"' <<< "$played" >> "$WORLD/runs/$RUN/jobs"
}

# run_workflow: runs the workflow on the commit of the checkout. Read from the caller:
#   EVENT, REF, INPUTS  push, refs/heads/master and {} unless given
#   AGAIN               the number of an earlier run, whose jobs are all run again
#   CANCELLED_AFTER     the last job that is played: the run is then cancelled. For
#                       build-extensions, only the builds for amd64 are played
#   IN_BETWEEN          a command to run after the builds and before the merge
run_workflow() {
    local EVENT="${EVENT:-push}" REF="${REF:-refs/heads/master}" INPUTS="${INPUTS:-"{}"}" ATTEMPT=1 job images leg legs result=skipped
    RUN=$(($(< "$WORLD/run") + 1))
    if [[ -n "${AGAIN:-}" ]]; then RUN="$AGAIN" ATTEMPT=2; else echo "$RUN" > "$WORLD/run"; fi
    RESULT=() OUTPUTS=()
    rm -rf "$WORLD/runs/$RUN"
    mkdir -p "$WORLD/runs/$RUN/artifacts"
    : > "$WORLD/builds"
    : > "$WORLD/writes"
    : > "$WORLD/reads"
    : > "$WORLD/runs/$RUN/jobs"
    jq -n '[{name: "Publish coverage checkpoint tag", conclusion: "success"}]' > "$GH_STORE/jobs.json"

    _play detect-containers
    RESULT[sync-base-images]=success OUTPUTS[sync-base-images]='{}'
    _play plan-extension-legs
    cp "$WORLD/reads" "$WORLD/reads-before"
    [[ "${CANCELLED_AFTER:-}" != plan-extension-legs ]] || return 0
    legs=$(_legs build-extensions) || return 1
    while read -r leg; do
        [[ -n "$leg" && "${CANCELLED_AFTER:-} $leg" != "build-extensions "*'"arm64"'* ]] || continue
        unset 'RESULT[build-extensions]'
        _play build-extensions "$leg" < /dev/null
        [[ "$result" == failure ]] || result="${RESULT[build-extensions]}"
    done <<< "$legs"
    RESULT[build-extensions]="$result" OUTPUTS[build-extensions]='{}'
    [[ "${CANCELLED_AFTER:-}" != build-extensions ]] || return 0
    eval "${IN_BETWEEN:-}"
    _play merge-extension-manifests
    [[ "${CANCELLED_AFTER:-}" != merge-extension-manifests ]] || return 0
    _play select-builds

    images=skipped
    [[ -z "$(listed)" ]] || images=success
    for job in bake-plan bake-build-amd64 bake-build-arm64 bake-merge; do
        RESULT[$job]="$images" OUTPUTS[$job]='{}'
    done
    rm -rf "$GH_STORE/results"
    mkdir "$GH_STORE/results"
    for job in "$WORLD/runs/$RUN"/artifacts/build-result-*; do [[ ! -d "$job" ]] || cp -r "$job" "$GH_STORE/results/"; done
    for job in $(listed); do
        jq -cn --arg container "$job" '{container: $container, variant: "", tag: "new", arch: "amd64", result: "success"}' > "$GH_STORE/results/$job.json"
    done
    jq -Rn '[inputs | split("\t") | {name: .[0], conclusion: .[1]}]' "$WORLD/runs/$RUN/jobs" > "$GH_STORE/jobs.json"
    _play publish-coverage-checkpoint
    [[ "${RESULT[publish-coverage-checkpoint]}" != success ]] ||
        jq -n --arg sha "$(git rev-parse HEAD)" --argjson run "$RUN" '[{databaseId: $run, headSha: $sha}]' > "$GH_STORE/runs.json"
}

# listed: the containers with an image to build and publish.
listed() {
    jq -r '[.bake_builds, .matrix_builds | strings | select(. != "") | fromjson[].container] | unique[]' <<< "${OUTPUTS[select-builds]}"
}

# lists: how the job of the lists ended, and the containers of each of its three lists:
# bake_builds, matrix_builds and bake_final_builds.
lists() {
    jq -r --arg result "${RESULT[select-builds]}" '[$result, (.bake_builds, .matrix_builds, .bake_final_builds
        | if (. // "") == "" then "no list" else fromjson | map(if type == "object" then .container else . end) | unique | tojson end)] | join(" ")' \
        <<< "${OUTPUTS[select-builds]}"
}

# extension_results: the results of the plan, of the builds and of the merge.
extension_results() {
    echo "${RESULT[plan-extension-legs]} ${RESULT[build-extensions]} ${RESULT[merge-extension-manifests]}"
}

# said <job> <text>: a line of the log of the job in this run has this text. A build of
# extensions is build-extensions-<architecture>-<PostgreSQL version>.
said() {
    grep -qF -- "$2" "$WORLD/runs/$RUN/$1"
}

# step <job> <name>: how this step of the job ended.
step() {
    jq -r --arg name "$2" '.steps[$name]' "$WORLD/runs/$RUN/$1.json"
}

# legs: the builds of extensions that started.
legs() {
    sed -n 's/^Build PostgreSQL Extensions (\(.*\))\t.*/\1/p' "$WORLD/runs/$RUN/jobs" | sort
}

# built, written and read_labels: the images of the run, without the registry.
# "read_labels before" has only those that the plan read.
built() {
    sed 's|^ghcr.io/me/ext-||' "$WORLD/builds" | sort
}
written() {
    sed 's|^ghcr.io/me/ext-||' "$WORLD/writes" | sort
}

read_labels() {
    sed 's|^ghcr.io/me/ext-||' "$WORLD/reads${1:+-$1}" | sort -u
}

# earlier <extension> <PostgreSQL version> <architecture>...: writes an image of an earlier
# recipe under the name of each architecture, as an older run does. OF_VERSION, for
# `index` too, is another version than the configured one.
earlier() {
    local name arch
    name="ghcr.io/me/ext-$1:pg$2-${OF_VERSION:-$(yq ".extensions.$1.version" postgres/extensions/config.yaml)}"
    echo '# recipe earlier' > "$WORLD/earlier"
    for arch in "${@:3}"; do
        docker buildx build --platform "linux/$arch" -f "$WORLD/earlier" -t "$name-$arch" \
            --label io.github.oorabona.extension.recipe=0123456789abcdef .
        docker push "$name-$arch"
    done
}

# index <extension> <PostgreSQL version>: writes the index of its two architectures.
index() {
    local name
    name="ghcr.io/me/ext-$1:pg$2-${OF_VERSION:-$(yq ".extensions.$1.version" postgres/extensions/config.yaml)}"
    docker buildx imagetools create -t "$name" "$name-amd64" "$name-arm64"
}

# _given <extension> <version or nothing> <filter>: what jq gives for each image that the
# merge gives to PostgreSQL, by PostgreSQL version and architecture.
_given() {
    local major digest part version="$2"
    [[ -n "$version" ]] || version=$(yq ".extensions.$1.version" postgres/extensions/config.yaml)
    for major in 18 17; do
        digest=$(jq -r --arg version "$version" '.version_digests[$version]' "$WORLD/runs/$RUN/artifacts/ext-lineage-$RUN/ext-$1-pg$major-versionset.json") || return 1
        for part in $(jq -r '.manifests[].digest' "$WORLD/registry/blobs/$digest"); do
            jq -r --arg major "$major" "$3" "$WORLD/registry/blobs/$part"
        done
    done
}

# received <extension> [<version>]: what these images were built from, one line for each.
received() {
    _given "$1" "${2:-}" '"pg\($major) \(.arch): \(.from)"'
}

# labels <extension> [<version>]: the different labels of these images.
labels() {
    _given "$1" "${2:-}" '.labels["io.github.oorabona.extension.recipe"] // "none"' | sort -u
}
