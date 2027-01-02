#!/usr/bin/env bash
# A checkout where the bake jobs of auto-build.yaml run with stand-ins, for the
# tests that follow the images of a run from its plan to its lists and uploads.
#
# The run builds five images: debian:new and debian:old, php:new, wordpress:new
# (built on php:new) and sslh:new. The bake file also has base_dep, a target that
# no image of the plan stands for.
#
# What the stand-ins do is read from files of $STAND_IN:
#   attempts  one line per call of `docker buildx bake`, see bake_attempts
#   bases     one line per external base: <reference> <answer>, see base_answers
#   registry/ what a registry answers for each digest, see registry_image
#   no-sbom   the digests of the images for which syft fails, after it wrote a part
#             of its file
#   other-sbom  the digests of the images for which syft describes another image
#   left/     files that an earlier attempt left in .build-lineage
# An image whose cell is "final" is in the plan only when the final images are asked
# for, and plans has a line for each plan: true when they were.
# An image has a letter: index_digest and image_digest give its digests, and the
# tests read a letter for each digest that has one.
# The bake refuses to build for another platform than the one of the job.
# They log their calls in docker-calls, writes (each push) and syft-calls. The file
# context has the runner archives that the last attempt found in its build context,
# and the file asked the targets it was asked to build.

# registry_image <letter>: puts in the registry an index that holds the linux/amd64
# image of that letter and its build record, as a push makes it.
registry_image() {
    local image index file="$STAND_IN/registry/new"
    printf '{"config":{"digest":"%s"},"layers":[]}' "$1" > "$file"
    image="sha256:$(sha256sum < "$file" | cut -d' ' -f1)"
    mv "$file" "$STAND_IN/registry/$image"
    jq -nc --arg image "$image" '{manifests: [{digest: $image, platform: {os: "linux", architecture: "amd64"}},
        {digest: ("sha256:" + "9" * 64), platform: {os: "unknown", architecture: "unknown"}}]}' > "$file"
    index="sha256:$(sha256sum < "$file" | cut -d' ' -f1)"
    mv "$file" "$STAND_IN/registry/$index"
    jq -nc --arg letter "$1" --arg index "$index" --arg image "$image" '{($letter): {index: $index, image: $image}}'
}

# index_digest <letter> and image_digest <letter>: the digest that the build gives,
# and the digest of the image in it.
index_digest() {
    jq -r --arg letter "$1" '.[$letter].index' "$STAND_IN/digests.json"
}
image_digest() {
    jq -r --arg letter "$1" '.[$letter].image' "$STAND_IN/digests.json"
}

# setup_bake_job: makes the checkout in $TEST_TEMP_DIR/checkout and enters it.
setup_bake_job() {
    local letter
    STAND_IN="$TEST_TEMP_DIR/stand-in"
    ARTIFACTS="$TEST_TEMP_DIR/artifacts"
    FAILED_ACTIONS='[]'
    export STAND_IN
    mkdir -p "$STAND_IN/registry" "$ARTIFACTS" "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/checkout/scripts" \
        "$TEST_TEMP_DIR/checkout/github-runner"
    yq -o=json "$PROJECT_ROOT/.github/workflows/auto-build.yaml" > "$TEST_TEMP_DIR/workflow.json"
    cd "$TEST_TEMP_DIR/checkout" || return 1
    cp -r "$PROJECT_ROOT/helpers" .
    jq -n 'def cell(c; t; base): {container: c, tag: t, target_id: "\(c)_\(t)", version: t, matrix_version: t,
            variant: "", flavor: "", dockerfile: "Dockerfile", build_args: {}, is_default: true, is_latest_version: true,
            base_identity: base};
        def external(r): {kind: "external", ref: "docker.io/library/\(r)"};
        [cell("debian"; "new"; external("debian:13")), cell("debian"; "old"; external("debian:12")),
         cell("php"; "new"; external("php:8")), cell("sslh"; "new"; external("alpine:3")),
         cell("wordpress"; "new"; {kind: "sibling_target", supplier: {container: "php", version: "new", flavor: "",
            textual_ref: "target:php_new", bake_target_id: "php_new"}})]' > "$STAND_IN/cells.json"
    BAKE_BUILDS=$(jq -c 'map({container, tag, version: .tag, is_latest_version: true})' "$STAND_IN/cells.json")
    for letter in a b c d e f; do registry_image "$letter"; done | jq -s add > "$STAND_IN/digests.json"
    : > "$STAND_IN/no-sbom"
    : > "$STAND_IN/other-sbom"
    : > "$STAND_IN/bases"

    cat > scripts/generate-bake-hcl.sh <<'EOF'
#!/usr/bin/env bash
cells=false containers=() final="${BAKE_GENERATE_FINAL_BUILD:-false}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --cells) cells=true ;;
        --include-final-build) final=true ;;
        --scope*|--container-scopes) shift ;;
        --*) ;;
        *) containers+=("$1") ;;
    esac
    shift
done
echo "$final" >> "$STAND_IN/plans"
jq -c --argjson cells "$cells" --argjson final "$final" 'map(select((.container as $c | $ARGS.positional | index($c)) and ($final or .final != true)))
    | if $cells then . else {target: (map({(.target_id): {}}) + [{base_dep: {}}] | add),
        group: {default: {targets: map(.target_id)}}} end' "$STAND_IN/cells.json" --args "${containers[@]}"
EOF
    cat > "$TEST_TEMP_DIR/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STAND_IN/docker-calls"
[[ "$1" != login ]] || exit 0
if [[ "$1 $2 $3 $5" == "buildx imagetools inspect --raw" ]]; then
    cat "$STAND_IN/registry/${4##*@}"
    exit
fi
if [[ "$1 $2 $3" == "buildx imagetools inspect" ]]; then
    ref="${!#}"
    answer=$(sed -n "s|^$ref ||p" "$STAND_IN/bases")
    digest="sha256:$(printf "$(printf %02d "${ref##*:}")%.0s" {1..32})"
    case "${answer:-index}" in
        index | moved)
            [[ "$answer" != moved ]] || digest="sha256:$(printf '77%.0s' {1..32})"
            echo "{\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"digest\":\"$digest\",\"size\":${#ref}}"
            ;;
        no-digest) echo '{"mediaType":"application/vnd.oci.image.index.v1+json"}' ;;
        other-type) echo "{\"mediaType\":\"application/vnd.example.image.index+json\",\"digest\":\"$digest\"}" ;;
        single) echo "{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"$digest\"}" ;;
        fails) echo '{"mediaType":"application/vnd'; exit 1 ;;
    esac
    exit 0
fi
[[ "$1 $2" == "buildx bake" ]] || exit 64
defer=false push=false metadata='' file='' platform=''
while [[ $# -gt 0 ]]; do
    case "$1" in
        --jobs=defer-error) defer=true ;;
        --push) push=true ;;
        --metadata-file) metadata="$2"; shift ;;
        -f) file="$2"; shift ;;
        --set) platform="${2#\*.platform=}"; shift ;;
    esac
    shift
done
[[ "$platform" == "$JOB_PLATFORM" ]] || { echo "ERROR: the images are for '$platform', not for $JOB_PLATFORM" >&2; exit 1; }
jq -e '.target | length > 0' "$file" > /dev/null || exit 64
jq -r '.group.default.targets | sort | join(" ")' "$file" > "$STAND_IN/asked"
(cd github-runner && shopt -s nullglob && for archive in runner*; do echo "$archive: $(< "$archive")"; done) > "$STAND_IN/context"
attempt=$(grep -c '^buildx bake' "$STAND_IN/docker-calls")
line=$(sed -n "${attempt}p" "$STAND_IN/attempts")
# An attempt that the test does not expect, and one that stops early.
[[ -n "$line" && "$line" != stop ]] || exit 1
[[ "$line" != truncated ]] || { printf '{"debian_new":' > "$metadata"; exit 1; }
[[ "$line" != two-documents ]] || { printf '{"debian_new":{}}\n{}\n' > "$metadata"; exit 1; }
# The disk is full when the metadata of this attempt are kept.
rm -f "${metadata%.attempt}.new"
if [[ "$line" == "full "* ]]; then
    line="${line#full }"
    ln -s /dev/full "${metadata%.attempt}.new"
fi
result=0
if [[ " $line " == *"=- "* ]]; then
    result=1
    # Buildx gives the error of one target, whatever the number of those that failed.
    failed="${line%%=-*}"
    echo "ERROR: target ${failed##* }: failed to solve: exit code: 1" >&2
fi
# Without the option, the first failure stops the others: nothing is exported.
[[ "$result" == 0 || "$defer" == true ]] || exit 1
[[ "$push" == false ]] || echo "$line" >> "$STAND_IN/writes"
# An image that is not pushed has no digest.
[[ "$push" == true ]] || { echo '{}' > "$metadata"; exit "$result"; }
jq -Rc --slurpfile digests "$STAND_IN/digests.json" '
    def digest: if endswith("+") then "\($digests[0][.[:1]].index)\n" else $digests[0][.].index // "sha256:\(. * 64)" end;
    split(" ") | map(split("=") | select(.[1] != "-")
        | {(.[0]): {"containerimage.digest": (.[1] | digest), "containerimage.config.digest": "sha256:\(.[1][:1] * 63)0"}})
    | add // {}' <<< "$line" > "$metadata"
exit "$result"
EOF
    cat > "$TEST_TEMP_DIR/bin/syft" <<'EOF'
#!/usr/bin/env bash
[[ " $* " != *" --help "* ]] || exit 0
for argument in "$@"; do
    case "$argument" in
        registry:*) source="${argument#registry:}" ;;
        spdx-json=*) file="${argument#spdx-json=}" ;;
    esac
done
echo "$source" >> "$STAND_IN/syft-calls"
described="${source##*@}"
if grep -qxF "$described" "$STAND_IN/no-sbom"; then
    printf '{"incomplete":' > "$file"
    exit 1
fi
[[ "$described" == sha256:* ]] || described=''
! grep -qxF "$described" "$STAND_IN/other-sbom" || described="sha256:$(printf '%064d' 9)"
jq -n --arg source "$source" --arg described "${described#sha256:}" '{spdxVersion: "SPDX-2.3", SPDXID: "SPDXRef-DOCUMENT", name: $source,
    relationships: [{spdxElementId: "SPDXRef-DOCUMENT", relationshipType: "DESCRIBES", relatedSpdxElement: "SPDXRef-image"}],
    packages: [{SPDXID: "SPDXRef-image", name: "image", checksums: [{algorithm: "SHA256", checksumValue: $described}]}]}' > "$file"
EOF
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$TEST_TEMP_DIR/bin/sleep"
    chmod +x scripts/*.sh "$TEST_TEMP_DIR"/bin/*
    PATH="$TEST_TEMP_DIR/bin:$PATH"
}

# bake_attempts <line>...: what each attempt of the bake does. A line lists
# <target>=<letter of the image>; <letter>+ ends the digest with a line break, an
# upper case letter gives a digest of that letter, which is not valid, and - is a
# target that does not build. "stop", "truncated" and
# "two-documents" are attempts that end early and leave no usable metadata. "full"
# before the list: the disk is full when the metadata of the attempt are kept.
bake_attempts() {
    printf '%s\n' "$@" > "$STAND_IN/attempts"
    rm -f "$STAND_IN/docker-calls" "$STAND_IN/syft-calls" "$STAND_IN/writes" "$STAND_IN/asked"
}

# base_answers <reference> <index|moved|no-digest|single|other-type|fails> ...: an index
# has a digest made of the two digits of the version, 13 for debian:13 and 08 for php:8.
# A base that moved has a digest made of 7.
base_answers() {
    printf 'docker.io/library/%s %s\n' "$@" > "$STAND_IN/bases"
}

# run_job <job> [<jq change to the context of a push>]: runs the job on a new
# machine, with the same checkout, and fails when its condition does not let it start.
# Gives RESULT, its description, and $output, its log.
run_job() {
    local context
    export JOB_PLATFORM="linux/${1##*-}"
    rm -rf .build-lineage .bake-plan .sbom-attest bake-plan.json bake-base-descriptors.json "$TEST_TEMP_DIR/temp"
    mkdir -p "$TEST_TEMP_DIR/temp"
    [[ ! -d "$STAND_IN/left" ]] || cp -r "$STAND_IN/left" .build-lineage
    context=$(jq -cn --arg builds "$BAKE_BUILDS" '{github: {event_name: "push", run_id: "77", run_attempt: "1",
            repository: "me/repo", repository_owner: "me", event: {}}, inputs: {},
        needs: {"detect-containers": {result: "success", outputs: {bake_final_builds: "[\"postgres\"]", container_scopes: "",
                bake_builds: ($builds | fromjson + [{container: "postgres", tag: "18", version: "18", is_latest_version: true}] | tojson)}},
            "select-builds": {result: "success", outputs: {bake_builds: $builds, bake_final_builds: "[]"}},
            "build-extensions": {result: "skipped", outputs: {}}, "merge-extension-manifests": {result: "skipped", outputs: {}},
            "sync-base-images": {result: "success"}, "bake-plan": {result: "success"}}}' | jq -c "${2:-.}")
    RESULT=$(jq -cn --argjson context "$context" --arg artifacts "$ARTIFACTS" --arg temp "$TEST_TEMP_DIR/temp" \
        --argjson fail "$FAILED_ACTIONS" '{context: $context, artifacts: $artifacts, temp: $temp, fail: $fail}' \
        | python3 "$TESTS_DIR/gha_job.py" "$TEST_TEMP_DIR/workflow.json" "$1" 2> "$TEST_TEMP_DIR/log") || {
        cat "$TEST_TEMP_DIR/log"
        return 1
    }
    [[ "$(color)" != skipped ]] || { echo "$1 does not start"; return 1; }
    # shellcheck disable=SC2034  # read by the tests, like the one of bats
    output=$(< "$TEST_TEMP_DIR/log")
}

# color: the result of the last job.
color() {
    jq -r .result <<< "$RESULT"
}

# outcome <step>: what the step gave, or "skipped".
outcome() {
    jq -r --arg step "$1" '.steps[$step] // "skipped"' <<< "$RESULT"
}

# pushed: the list that the last build gives to the tests, as <container>:<tag>=<letter>.
pushed() {
    jq -r --slurpfile digests "$STAND_IN/digests.json" '
        ($digests[0] | with_entries({key: .value.index, value: .key})) as $letters
        | .outputs.pushed_cells | if . == "" then "no list" else fromjson
        | map("\(.container):\(.tag)=\(.digest | $letters[.] // .)") | join(" ") end' <<< "$RESULT"
}

# results <arch>: the images of the results sent by the build, as <container>:<tag>=<result>.
results() {
    jq -rs 'map("\(.container):\(.tag)=\(.result)") | sort | join(" ")' \
        "$ARTIFACTS/build-result-bake-$1-77"/*.json
}

# sent <artifact>: the files of an artifact, or nothing.
sent() {
    [[ -d "$ARTIFACTS/$1" ]] || return 0
    (cd "$ARTIFACTS/$1" && printf '%s\n' *) | paste -sd' '
}

# asked: the targets that the last attempt was asked to build.
asked() {
    cat "$STAND_IN/asked"
}

# attempts_made: how many times the bake was started.
attempts_made() {
    [[ -e "$STAND_IN/docker-calls" ]] || { echo 0; return 0; }
    grep -c '^buildx bake' "$STAND_IN/docker-calls" || true
}

# run_context [<jq change>]: what the jobs of a push to master read, after green
# extension jobs. The detection selected, for bake, openresty:new and postgres:18,
# and for the matrix openresty:old, postgres:17 and the Windows image of github-runner.
# A push has no Linux image in the matrix: these two stand for the lists of a pull
# request, which the same steps read.
run_context() {
    jq -cn 'def cell(c; t; v; latest): {container: c, tag: t, version: t, full_version: t, variant: v, flavor: v,
            build_flavor: "", dockerfile: "Dockerfile", os: "linux", is_default: true, is_latest_version: latest};
        [cell("openresty"; "new"; ""; true), cell("postgres"; "18"; "base"; true)] as $bake
        | [cell("openresty"; "old"; ""; false), cell("postgres"; "17"; "base"; true),
            cell("github-runner"; "3-windows-ltsc2022"; "windows-ltsc2022-base"; true)
            + {os: "windows", version: "3", flavor: "windows-ltsc2022", build_flavor: "base", dockerfile: "Dockerfile.windows", is_default: false}] as $matrix
        | {inputs: {}, secrets: {GITHUB_TOKEN: "token", DOCKERHUB_USERNAME: "me", DOCKERHUB_TOKEN: "token"},
        github: {event_name: "push", ref: "refs/heads/master", repository: "me/repo", repository_owner: "me", actor: "me",
            run_id: "77", run_attempt: "1", event: {}},
        needs: {"detect-containers": {result: "success", outputs: {count: "3", builds_count: "5", containers: "[\"github-runner\",\"openresty\",\"postgres\"]",
                builds: ($bake + $matrix | tojson), bake_builds: ($bake | tojson), matrix_builds: ($matrix | tojson),
                bake_final_builds: "[\"postgres\"]", extension_builds: "[\"postgres\"]", force_extension_builds: "false", container_scopes: "",
                e2e_builds: "[]"}},
            "plan-extension-legs": {result: "success"}, "build-extensions": {result: "success"},
            "merge-extension-manifests": {result: "success", outputs: {published_extension_digests: ""}},
            "sync-base-images": {result: "success"}}}' | jq -c "${1:-.}"
}

# An extension build that failed, as a change to run_context.
# shellcheck disable=SC2034  # read by the tests
EXTENSION_FAILED='.needs."build-extensions".result = "failure"
    | .needs."merge-extension-manifests" = {result: "skipped", outputs: {}}'

# An extension merge that failed, or was cancelled, after it gave its list.
# shellcheck disable=SC2034  # read by the tests
MERGE_FAILED='.needs."merge-extension-manifests" = {result: "failure", outputs: {published_extension_digests: "pgvector"}}'
# shellcheck disable=SC2034  # read by the tests
MERGE_CANCELLED='.needs."merge-extension-manifests" = {result: "cancelled", outputs: {published_extension_digests: "pgvector"}}'

# An extension merge that gave its list, and where it leaves their records.
# shellcheck disable=SC2034  # read by the tests
MERGE_GREEN='.needs."merge-extension-manifests".outputs.published_extension_digests = "pgvector"'
extension_records() {
    mkdir -p "$TEST_TEMP_DIR/play-artifacts/ext-lineage-77"
    touch "$TEST_TEMP_DIR/play-artifacts/ext-lineage-77/ext-pgvector-pg17-versionset.json"
}

# played_workflow: the file of the workflow, as JSON.
played_workflow() {
    local workflow="$TEST_TEMP_DIR/played-workflow.json"
    [[ -s "$workflow" ]] || yq -o=json "$PROJECT_ROOT/.github/workflows/auto-build.yaml" > "$workflow"
    echo "$workflow"
}

# own_needs <job> <context>: the context as this job sees it: on GitHub, a job sees
# only the jobs of its own `needs`.
own_needs() {
    jq -c --slurpfile workflow "$(played_workflow)" --arg job "$1" '([$workflow[0].jobs[$job].needs // []] | flatten) as $needs
        | .needs |= with_entries(select(.key as $key | $needs | index($key)))' <<< "$2"
}

# starts <job> <context>: whether the condition of this job lets it start.
starts() {
    python3 "$TESTS_DIR/gha_expression.py" starts "$(jq -ec --arg job "$1" '.jobs[$job]' "$(played_workflow)")" <<< "$2"
}

# play_job <job> <context> [<jq change to the scenario of gha_job.py>]: runs a job in
# the current directory if its condition holds, and prints its result and outputs.
# $TEST_TEMP_DIR/play-log has the logs of the jobs.
play_job() {
    rm -rf "$TEST_TEMP_DIR/play-temp"
    mkdir -p "$TEST_TEMP_DIR/play-temp"
    jq -cn --argjson context "$2" --arg at "$TEST_TEMP_DIR" \
        '{context: $context, artifacts: "\($at)/play-artifacts", temp: "\($at)/play-temp"}' | jq -c "${3:-.}" \
        | python3 "$TESTS_DIR/gha_job.py" "$(played_workflow)" "$1" 2>> "$TEST_TEMP_DIR/play-log"
}

# with_lists <context>: the context once the job that computes the lists has run.
with_lists() {
    local lists
    lists=$(play_job select-builds "$1") || return 1
    jq -c --argjson lists "$lists" '.needs."select-builds" = ($lists | {result, outputs})' <<< "$1"
}
