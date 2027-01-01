#!/usr/bin/env bats

# Execute the steps of the build workflow that write, sign and keep what
# describes an image, against local fixtures: the strict bake-lineage writer (which
# reads no registry state), the SBOM and its signature, and the merge of records.

load "../test_helper"

setup() {
    WORKFLOW="$PROJECT_ROOT/.github/workflows/auto-build.yaml"
    setup_temp_dir
    STEP_BODY=$(yq -r '.jobs."bake-build-amd64".steps[] | select(.id == "write-bake-lineage") | .run' "$WORKFLOW")
    CACHE_MERGE_BODY=$(yq -r '.jobs."cache-lineage".steps[] | select(.id == "merge") | .run' "$WORKFLOW")
    [ -n "$STEP_BODY" ]
    [ -n "$CACHE_MERGE_BODY" ]
    ln -s "$PROJECT_ROOT/helpers" "$TEST_TEMP_DIR/helpers"
    mkdir -p "$TEST_TEMP_DIR/bin"
    PLAN="$TEST_TEMP_DIR/bake-plan.json"
    DESCRIPTORS="$TEST_TEMP_DIR/bake-base-descriptors.json"
    METADATA="$TEST_TEMP_DIR/bake-metadata-amd64.json"
    source "$PROJECT_ROOT/helpers/base-image-utils.sh"
}

teardown() {
    teardown_temp_dir
}

digest() {
    local char=$1
    printf 'sha256:'
    printf "%064d" 0 | tr '0' "$char"
}

cell() {
    local container=$1 tag=$2 target_id=$3 base_identity=$4
    local build_args=${5:-'{"NPROC":"${NPROC}"}'}
    local is_default=${6-true}
    local is_latest_version=${7-true}
    jq -cn \
        --arg container "$container" \
        --arg tag "$tag" \
        --arg target_id "$target_id" \
        --argjson base_identity "$base_identity" \
        --argjson build_args "$build_args" \
        --arg is_default "$is_default" \
        --arg is_latest_version "$is_latest_version" \
        '{container:$container, tag:$tag, target_id:$target_id, version:$tag,
          flavor:"", dockerfile:"Dockerfile", build_args:$build_args, base_identity:$base_identity}
        + (if $is_default == "" then {} else {is_default:($is_default | fromjson)} end)
        + (if $is_latest_version == "" then {} else {is_latest_version:($is_latest_version | fromjson)} end)'
}

write_inputs() {
    local plan=$1 descriptors=$2 metadata=$3
    printf '%s\n' "$plan" > "$PLAN"
    printf '%s\n' "$descriptors" > "$DESCRIPTORS"
    printf '%s\n' "$metadata" > "$METADATA"
}

run_writer() {
    run env \
        BAKE_PLAN_FILE="$PLAN" \
        BAKE_BASE_DESCRIPTORS_FILE="$DESCRIPTORS" \
        BAKE_METADATA_FILE="$METADATA" \
        REMOTE_CR="ghcr.io/example" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$STEP_BODY"
}

run_writer_without_nproc() {
    run env -u NPROC \
        BAKE_PLAN_FILE="$PLAN" \
        BAKE_BASE_DESCRIPTORS_FILE="$DESCRIPTORS" \
        BAKE_METADATA_FILE="$METADATA" \
        REMOTE_CR="ghcr.io/example" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$STEP_BODY"
}

record_path() {
    printf '%s/.build-lineage/%s-%s.json' "$TEST_TEMP_DIR" "$1" "$2"
}

assert_boolean_field() {
    local record=$1 field=$2 expected=$3
    jq -e \
        --arg field "$field" \
        --argjson expected "$expected" \
        '(.[$field] == $expected) and (.[$field] | type == "boolean")' \
        <<< "$record" >/dev/null
}

lineage_record() {
    local container=$1 tag=$2 build_digest=$3
    jq -cn --arg container "$container" --arg tag "$tag" --arg build_digest "$build_digest" \
        '{lineage_schema_version:3,container:$container,version:$tag,tag:$tag,
          flavor:"",dockerfile:"Dockerfile",platform:"linux/amd64",runtime:"docker",
          build_digest:$build_digest,built_at:"2026-09-24T00:00:00Z",
          duration_seconds:1,github_actions:true,images:{dockerhub:"docker.io/example/image",ghcr:"ghcr.io/example/image"},
          build_args:{},base_image_kind:"not_evaluated"}'
}

# ---------------------------------------------------------------------------
# The signature of an image's package list. The steps of the workflow run against
# a registry on disk ($REGISTRY: a file per digest or per tag) and a syft that
# writes a document for the image it is given.
# ---------------------------------------------------------------------------

install_registry_tools() {
    export REGISTRY="$TEST_TEMP_DIR/registry"
    mkdir -p "$REGISTRY"
    cat > "$TEST_TEMP_DIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$REGISTRY/requests"
case "$1" in
    tag) exit 0 ;;
    push) echo "${2##*:}: digest: sha256:$(sha256sum < "$REGISTRY/${2##*/}" | cut -d' ' -f1) size: 528"; exit ;;
esac
[[ "$1 $2 $3 $5" == "buildx imagetools inspect --raw" ]] || exit 1
name="${4##*/}"
cat "$REGISTRY/${name#*@}" 2>/dev/null
STUB
    cat > "$TEST_TEMP_DIR/bin/syft" <<'STUB'
#!/usr/bin/env bash
image="" output=""
for argument in "$@"; do
    case "$argument" in
        --help) exit 0 ;;
        spdx-json=*) output="${argument#spdx-json=}" ;;
        *@sha256:*) image="${argument##*@sha256:}" ;;
    esac
done
case "$(cat "$REGISTRY/syft-$image" 2>/dev/null)" in
    fails) printf '{"incomplete":' > "$output"; exit 1 ;;
    other) described=$(printf '%064d' 9) ;;
    *) described="$image" ;;
esac
jq -n --arg described "$described" --arg image "$image" '{spdxVersion: "SPDX-2.3", SPDXID: "SPDXRef-DOCUMENT",
    relationships: [{spdxElementId: "SPDXRef-DOCUMENT", relationshipType: "DESCRIBES", relatedSpdxElement: "SPDXRef-root"}],
    packages: [{SPDXID: "SPDXRef-root", name: "image", checksums: [{algorithm: "SHA256", checksumValue: $described}]},
               {SPDXID: "SPDXRef-inner", name: "inner", checksums: [{algorithm: "SHA256", checksumValue: $image}]}]}' > "$output"
STUB
    printf '#!/usr/bin/env bash\n' > "$TEST_TEMP_DIR/bin/sleep"
    chmod +x "$TEST_TEMP_DIR"/bin/*
}

# push_image <os> <label>: an image, and the index that the build pushed around it
# with its build record. Prints "<index digest> <image digest>".
push_image() {
    local image index
    printf '{"config":{"digest":"%s"},"layers":[]}' "$2" > "$REGISTRY/new"
    image="sha256:$(sha256sum < "$REGISTRY/new" | cut -d' ' -f1)"
    mv "$REGISTRY/new" "$REGISTRY/$image"
    jq -nc --arg image "$image" --arg os "$1" '{manifests: [
        {digest: $image, platform: {os: $os, architecture: "amd64"}},
        {digest: ("sha256:" + "e" * 64), platform: {os: "unknown", architecture: "unknown"}}]}' > "$REGISTRY/new"
    index="sha256:$(sha256sum < "$REGISTRY/new" | cut -d' ' -f1)"
    mv "$REGISTRY/new" "$REGISTRY/$index"
    printf '%s %s\n' "$index" "$image"
}

step_field() { # <job> <step id or name> <field>
    STEP="$2" yq -r ".jobs.\"$1\".steps[] | select(.id == strenv(STEP) or .name == strenv(STEP)) | $3" "$WORKFLOW"
}

# run_step_body <script> [NAME=value]...
run_step_body() {
    local body=$1
    shift
    : > "$TEST_TEMP_DIR/github-output"
    run env PATH="$TEST_TEMP_DIR/bin:$PATH" GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output" "$@" \
        bash -c 'cd "$1" && bash -e -c "$2"' _ "$TEST_TEMP_DIR" "$body"
    if [ "$status" -eq 0 ]; then echo success; else echo failure; fi > "$TEST_TEMP_DIR/outcome"
}

# What the expressions of a job read when each of its steps has succeeded, for
# the image app:1.
job_context() { # <job> <jq change>
    yq -o json ".jobs.\"$1\".steps" "$WORKFLOW" | jq -c '{status: "success", job: {status: "success"},
        github: {event_name: "push", repository_owner: "example", run_id: "77"},
        matrix: {build: {container: "app", tag: "1", variant: "base", os: "linux"}, arch: "amd64"},
        runner: {temp: env.TEST_TEMP_DIR},
        steps: (map(select(.id) | {(.id): {outcome: "success", outputs: {}}}) | add)}' | jq -c "$2"
}

# run_job_step <job> <step id or name> [jq change to the context]: run a step with
# the values that the workflow gives it, if its condition holds. CONTEXT is then
# what the next steps read.
run_job_step() {
    local name value inputs
    local -a values=()
    CONTEXT=$(job_context "$1" "${3:-.}")
    [ "$(holds "$(step_field "$1" "$2" '.if // ""')" "$CONTEXT")" = true ] || { echo "the step $2 is skipped"; return 1; }
    inputs=$(step_field "$1" "$2" '.env // {} | to_entries | .[] | [.key, .value] | @tsv') || return 1
    while IFS=$'\t' read -r name value; do
        [ -n "$name" ] || continue
        value=$(rendered "$value" "$CONTEXT") || { echo "the input $name of $2 cannot be read"; return 1; }
        values+=("$name=$value")
    done <<< "$inputs"
    run_step_body "$(step_field "$1" "$2" .run)" "${values[@]}"
    CONTEXT=$(context_after "$2" "$CONTEXT")
}

# The context once the step <id> has run.
context_after() { # <id> <context before>
    jq -Rsc --arg step "$1" --arg outcome "$(< "$TEST_TEMP_DIR/outcome")" --argjson context "$2" '
        (split("\n") | map(select(contains("=")) | capture("^(?<key>[^=]+)=(?<value>.*)$")) | from_entries) as $outputs
        | $context | .steps[$step] = {outcome: $outcome, outputs: $outputs}' "$TEST_TEMP_DIR/github-output"
}

holds() { # <condition> <context>
    python3 "$PROJECT_ROOT/tests/gha_expression.py" if "$1" <<< "$2"
}

rendered() { # <text> <context>
    jq -nc --arg text "$1" --argjson context "$2" '{text: $text, context: $context}' \
        | python3 "$PROJECT_ROOT/tests/gha_expression.py" render
}

# What the signing action receives, "<name>@<digest> <document>", once the step
# before it has run, or nothing when it is skipped. What the evaluator refuses is
# neither: it is said, so that a test that expects nothing fails.
given_to_signing_action() { # <job> <name of the signing step>
    case "$(holds "$(step_field "$1" "$2" .if)" "$CONTEXT")" in
        true) rendered "$(step_field "$1" "$2" '.with | ."subject-name" + "@" + ."subject-digest" + " " + ."sbom-path"')" "$CONTEXT" \
            || echo "the inputs of $2 cannot be read" ;;
        false) ;;
        *) echo "the condition of $2 cannot be read" ;;
    esac
}

described_by() { # <document>
    jq -r '.packages[] | select(.SPDXID == "SPDXRef-root") | "sha256:" + .checksums[0].checksumValue' "$TEST_TEMP_DIR/$1"
}

@test "bake: each package list is made for the image that this build pushed, one failure aside" {
    install_registry_tools
    local good bad other moved
    good=$(push_image linux good)
    bad=$(push_image linux bad)
    other=$(push_image linux other)
    moved=$(push_image linux moved)
    echo fails > "$REGISTRY/syft-${bad#* sha256:}"
    echo other > "$REGISTRY/syft-${other#* sha256:}"
    # The tags of the intermediate images name another image by now.
    cp "$REGISTRY/${moved% *}" "$REGISTRY/good:1-amd64"
    mkdir -p "$TEST_TEMP_DIR/.bake-plan" "$TEST_TEMP_DIR/.build-lineage"
    printf '[%s,%s,%s,%s]\n' \
        '{"container":"good","tag":"1","target_id":"t-good","intermediate_ref":"${REMOTE_CR}/good:1"}' \
        '{"container":"bad","tag":"2","target_id":"t-bad","intermediate_ref":"${REMOTE_CR}/bad:2"}' \
        '{"container":"other","tag":"3","target_id":"t-other","intermediate_ref":"${REMOTE_CR}/other:3"}' \
        '{"container":"absent","tag":"4","target_id":"t-absent","intermediate_ref":"${REMOTE_CR}/absent:4"}' > "$TEST_TEMP_DIR/.bake-plan/bake-plan.json"
    jq -n --arg good "${good% *}" --arg bad "${bad% *}" --arg other "${other% *}" '{
        "t-good": {"containerimage.digest": $good}, "t-bad": {"containerimage.digest": $bad},
        "t-other": {"containerimage.digest": $other}}' > "$METADATA"
    echo '{}' > "$TEST_TEMP_DIR/.build-lineage/absent-4.sbom.json"

    run_job_step bake-build-amd64 bake-sbom
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cd "$TEST_TEMP_DIR/.build-lineage" && ls)" = "good-1.sbom.json" ]
    [ "$(described_by .build-lineage/good-1.sbom.json)" = "${good#* }" ]
    local image
    for image in bad:2 other:3 absent:4; do
        [[ "$output" == *"::warning::No SBOM for $image"* ]] || { echo "$output"; return 1; }
    done
    run grep -c "good:1-amd64" "$REGISTRY/requests"
    [ "$output" -eq 0 ]

    # The lists made are kept under the name that the signing job asks for.
    local upload="Upload bake SBOM artifact"
    [ "$(holds "$(step_field bake-build-amd64 "$upload" .if)" "$CONTEXT")" = true ]
    [ "$(step_field bake-build-amd64 "$upload" .with.path)" = ".build-lineage/*.sbom.json" ]
    [ "$(rendered "$(step_field bake-build-amd64 "$upload" .with.name)" "$CONTEXT")" = bake-sboms-77 ]
    [ "$(rendered "$(step_field bake-attest download-sbom .with.name)" "$CONTEXT")" = bake-sboms-77 ]

    # That job runs even when the build of another image, or the merge, failed.
    [ "$(holds "$(yq -r '.jobs."bake-attest".if' "$WORKFLOW")" '{"github": {"event_name": "push"}, "status": "failure", "needs": {
        "detect-containers": {"result": "success", "outputs": {"bake_builds": "[{}]"}},
        "bake-build-amd64": {"result": "failure"}, "bake-merge": {"result": "failure"}}}')" = true ]
}

# sign_bake <container> <tag> [<container> <tag> <index digest>]...: the signing job
# of an image, after an amd64 build that pushed these ones. The arm64 build pushed
# the same tags with other digests.
sign_bake() {
    local image arch cells needs='{}'
    image=$(jq -nc '{container: $ARGS.positional[0], tag: $ARGS.positional[1]}' --args "$1" "$2")
    shift 2
    for arch in amd64 arm64; do
        cells=$(jq -nc --arg arch "$arch" '[$ARGS.positional as $given | range(0; $given | length; 3)
            | {container: $given[.], tag: $given[. + 1],
               digest: (if $arch == "amd64" then $given[. + 2] else "sha256:" + "d" * 64 end)}] | tojson' --args "$@")
        needs=$(jq -c --arg job "bake-build-$arch" --arg cells "$(rendered \
            "$(JOB="bake-build-$arch" yq -r '.jobs[strenv(JOB)].outputs.pushed_cells' "$WORKFLOW")" \
            "$(jq -c '{steps: {"build-results": {outputs: {pushed_cells: .}}}}' <<< "$cells")")" \
            '.[$job].outputs.pushed_cells = $cells' <<< "$needs")
    done
    run_job_step bake-attest attest-setup ".matrix.build = $image | .needs = $needs"
}

# document_for <file> <sha256:digest described> [sha256:digest of an inner package]
document_for() {
    mkdir -p "$(dirname "$1")"
    jq -n --arg described "${2#sha256:}" --arg inner "${3:-}" '{SPDXID: "SPDXRef-DOCUMENT",
        relationships: [{spdxElementId: "SPDXRef-DOCUMENT", relationshipType: "DESCRIBES", relatedSpdxElement: "SPDXRef-root"}],
        packages: [{SPDXID: "SPDXRef-root", checksums: [{algorithm: "SHA256", checksumValue: $described}]},
                   {SPDXID: "SPDXRef-inner", checksums: [{algorithm: "SHA256", checksumValue: ($inner | ltrimstr("sha256:"))}]}]}' > "$1"
}

@test "bake: the subject signed is the image, not the index around it" {
    install_registry_tools
    local pushed moved
    pushed=$(push_image linux app)
    moved=$(push_image linux moved)
    cp "$REGISTRY/${moved% *}" "$REGISTRY/app:1-amd64"
    document_for "$TEST_TEMP_DIR/.sbom-attest/app-1.sbom.json" "${pushed#* }"

    sign_bake app 1 app 1 "${pushed% *}"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" = "ghcr.io/example/app@${pushed#* } .sbom-attest/app-1.sbom.json" ]
}

@test "bake: a package list of another image is never signed, and the log names the image" {
    install_registry_tools
    local pushed earlier
    pushed=$(push_image linux app)
    earlier=$(push_image linux earlier)
    local document="$TEST_TEMP_DIR/.sbom-attest/app-1.sbom.json"

    # Left by an earlier attempt of the run.
    document_for "$document" "${earlier#* }"
    sign_bake app 1 app 1 "${pushed% *}"
    [ "$status" -eq 0 ]
    [ -z "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" ]
    [[ "$output" == *"::warning::"*"app:1"* ]]

    # Only a package inside it has the digest of the image.
    document_for "$document" "${earlier#* }" "${pushed#* }"
    sign_bake app 1 app 1 "${pushed% *}"
    [ -z "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" ]

    # The right document, but this build pushed no such image.
    document_for "$document" "${pushed#* }"
    sign_bake app 1
    [ "$status" -eq 0 ]
    [ -z "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" ]
    [[ "$output" == *"::warning::"*"app:1"* ]]

    rm "$document"
    sign_bake app 1 app 1 "${pushed% *}"
    [ "$status" -eq 0 ]
    [ -z "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" ]
    [[ "$output" == *"::warning::"*"app:1"* ]]
}

@test "bake: an image without a package list does not prevent the signature of the next one" {
    install_registry_tools
    local first pushed
    first=$(push_image linux first)
    pushed=$(push_image linux app)
    document_for "$TEST_TEMP_DIR/.sbom-attest/app-1.sbom.json" "${pushed#* }"

    sign_bake first 1 first 1 "${first% *}" app 1 "${pushed% *}"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -z "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" ]
    [[ "$output" == *"::warning::"*"first:1"* ]]
    sign_bake app 1 first 1 "${first% *}" app 1 "${pushed% *}"
    [ "$(given_to_signing_action bake-attest "Attest SBOM (bake)")" = "ghcr.io/example/app@${pushed#* } .sbom-attest/app-1.sbom.json" ]
    # The failure of one job of the matrix does not cancel the others.
    [ "$(yq -r '.jobs."bake-attest".strategy."fail-fast"' "$WORKFLOW")" = false ]
}

@test "matrix: the image that the job left at its tag is described and signed" {
    install_registry_tools
    mkdir -p "$TEST_TEMP_DIR/.build-lineage"
    local pushed loaded='.steps.build.outputs.image_loaded = "true"'
    pushed=$(push_image linux app)
    [ "$(holds "$(step_field build-and-push install-syft .if)" "$(job_context build-and-push "$loaded")")" = true ]

    # Flattened to a manifest, or still an index when the flattening failed.
    local served
    for served in "${pushed#* }" "${pushed% *}"; do
        cp "$REGISTRY/$served" "$REGISTRY/app:1-amd64"
        run_job_step build-and-push sbom "$loaded"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ "$(given_to_signing_action build-and-push "Attest SBOM")" = "ghcr.io/example/app@${pushed#* } .build-lineage/app-1.sbom.json" ]
        [ "$(described_by .build-lineage/app-1.sbom.json)" = "${pushed#* }" ]
    done

    local how
    for how in fails other; do
        echo "$how" > "$REGISTRY/syft-${pushed#* sha256:}"
        run_job_step build-and-push sbom "$loaded"
        [ -z "$(given_to_signing_action build-and-push "Attest SBOM")" ]
        [[ "$output" == *"example/app@${pushed#* }"* ]] || { echo "$how: $output"; return 1; }
    done
}

@test "windows: the image that the build job pushed is described and signed, not its tag" {
    install_registry_tools
    mkdir -p "$TEST_TEMP_DIR/.windows-build-result" "$TEST_TEMP_DIR/.build-lineage"
    local pushed moved result="$TEST_TEMP_DIR/.windows-build-result/build-result-app-1-amd64.json"
    pushed=$(push_image windows app)
    moved=$(push_image windows moved)

    # The build job pushes the image, and keeps the digest that the push gave.
    local action="$PROJECT_ROOT/.github/actions/build-container/action.yaml" context emit="Emit build-result artifact"
    cp "$REGISTRY/${pushed#* }" "$REGISTRY/app:1-amd64"
    run_step_body "$(yq -r '.runs.steps[] | select(.id == "push-ghcr") | .run' "$action")" \
        IMAGE_NAME=example/app CURRENT_TAG=1 PLATFORM_SUFFIX=amd64
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    context=$(context_after push-ghcr '{}')
    run_job_step build-and-push "$emit" \
        ".steps.build.outputs.pushed_digest = \"$(rendered "$(yq -r '.outputs.pushed_digest.value' "$action")" "$context")\""
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    context=$CONTEXT
    [ "$(rendered "$(step_field build-and-push upload_build_result .with.name)" "$context")" = build-result-app-1-amd64 ]
    [ "$(rendered "$(step_field create-manifest windows-build-result .with.name)" "$context")" = build-result-app-1-amd64 ]
    mv "$TEST_TEMP_DIR/$(rendered "$(step_field build-and-push upload_build_result .with.path)" "$context")" \
        "$TEST_TEMP_DIR/$(step_field create-manifest windows-build-result .with.path)"

    cp "$REGISTRY/${moved#* }" "$REGISTRY/app:1-amd64"
    local windows='.matrix.build.os = "windows"'
    [ "$(holds "$(step_field create-manifest install-syft-windows .if)" "$(job_context create-manifest "$windows")")" = true ]
    run_job_step create-manifest sbom-windows "$windows"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(given_to_signing_action create-manifest "Attest SBOM (Windows)")" = "ghcr.io/example/app@${pushed#* } .build-lineage/app-1.sbom.json" ]
    [ "$(described_by .build-lineage/app-1.sbom.json)" = "${pushed#* }" ]

    # No list, or the list of another image that holds a package with this digest.
    local how
    for how in fails other; do
        echo "$how" > "$REGISTRY/syft-${pushed#* sha256:}"
        run_job_step create-manifest sbom-windows "$windows"
        [ -z "$(given_to_signing_action create-manifest "Attest SBOM (Windows)")" ] || { echo "$how is signed"; return 1; }
        [[ "$output" == *"example/app@${pushed#* }"* ]] || { echo "$how: $output"; return 1; }
    done

    echo '{"container":"app","tag":"1"}' > "$result"
    run_job_step create-manifest sbom-windows "$windows"
    [ -z "$(given_to_signing_action create-manifest "Attest SBOM (Windows)")" ]
    [[ "$output" == *"::warning::"*"app:1"* ]]
}

# after_failure <job> <step id or name> <jq change to the context>: play the steps
# of the job in order, each one succeeding except that one, and print the colour of
# the job with the steps that run after the failure.
after_failure() {
    local context failing name id runs outcome ran="" found=""
    context=$(job_context "$1" "$3 | .steps[].outcome = null")
    failing=$(step_field "$1" "$2" .name)
    while IFS=$'\t' read -r name id; do
        runs=$(holds "$(step_field "$1" "$name" '.if // ""')" "$context") \
            || { echo "the condition of $name cannot be read"; return 1; }
        outcome=success
        if [ "$runs" = false ]; then
            outcome=skipped
        elif [ "$name" = "$failing" ]; then
            outcome=failure
            [ "$(step_field "$1" "$2" '."continue-on-error"')" = true ] || context=$(jq -c '.status = "failure"' <<< "$context")
            found=yes
        elif [ -n "$found" ]; then
            ran+=", $name"
        fi
        [ -z "$id" ] || context=$(jq -c --arg step "$id" --arg outcome "$outcome" '.steps[$step].outcome = $outcome' <<< "$context")
    done < <(JOB="$1" yq -r '.jobs[strenv(JOB)].steps[] | [.name, .id // ""] | @tsv' "$WORKFLOW")
    [ -n "$found" ] || { echo "the step $2 does not run"; return 1; }
    printf '%s: %s\n' "$(jq -r .status <<< "$context")" "${ran#, }"
}

@test "after a package list or a signature that fails, the job is green and no step reads that failure" {
    local after="success: Emit build-result artifact (manifest), Upload build-result artifact (manifest)"
    # A Linux image that the build job loaded, a Windows one, and one of the bake.
    local linux='.steps.build.outputs.image_loaded = "true" | .steps.sbom.outputs.digest = "sha256:1"'
    local windows='.matrix.build.os = "windows" | .steps."sbom-windows".outputs.digest = "sha256:1"'
    local bake='.steps."attest-setup".outputs.has_digest = "true"'
    [ "$(after_failure build-and-push sbom "$linux")" = "success: " ]
    [ "$(after_failure build-and-push "Attest SBOM" "$linux")" = "success: " ]
    [ "$(after_failure create-manifest sbom-windows "$windows")" = "$after" ]
    [ "$(after_failure create-manifest "Attest SBOM (Windows)" "$windows")" = "$after" ]
    [ "$(after_failure bake-build-amd64 bake-sbom .)" = "success: Upload build lineage (bake amd64)" ]
    [ "$(after_failure bake-attest "Attest SBOM (bake)" "$bake")" = "success: " ]
    # There is no other signature.
    [ "$(yq -o json '[.jobs[].steps[] | select(.uses == "actions/attest-sbom@*") | .name]' "$WORKFLOW" | jq -c .)" \
        = '["Attest SBOM","Attest SBOM (Windows)","Attest SBOM (bake)"]' ]
}

# ---------------------------------------------------------------------------
# The records that the monitor reads
# ---------------------------------------------------------------------------

# Place the artifacts of the run where the download steps of the job put them.
# actions/download-artifact extracts into a directory named after the artifact,
# except when merge-multiple is set or when only one artifact matches.
download_run_artifacts() {
    local pattern path merge_multiple artifact destination
    local -a matches
    shopt -s extglob
    while IFS=$'\t' read -r pattern path merge_multiple; do
        matches=()
        for artifact in "$RUN_ARTIFACTS"/*; do
            # shellcheck disable=SC2053 # the pattern is a glob
            [[ "${artifact##*/}" == $pattern ]] && matches+=("$artifact")
        done
        for artifact in "${matches[@]}"; do
            destination="$TEST_TEMP_DIR/${path%/}"
            if [[ "$merge_multiple" != true ]] && (( ${#matches[@]} > 1 )); then
                destination+="/${artifact##*/}"
            fi
            mkdir -p "$destination"
            cp "$artifact"/* "$destination/"
        done
    done < <(yq -r '.jobs."cache-lineage".steps[] | select(.uses == "actions/download-artifact@*")
        | [.with.pattern, .with.path, .with."merge-multiple"] | @tsv' "$WORKFLOW")
}

@test "cache lineage checks the receipts of a bake artifact that is the only one of its run" {
    RUN_ARTIFACTS="$TEST_TEMP_DIR/run-artifacts"
    mkdir -p "$TEST_TEMP_DIR/.build-lineage" "$RUN_ARTIFACTS/build-lineage-bake-amd64-7" "$RUN_ARTIFACTS/bake-merge-receipts-7"
    local tag
    for tag in 1 2; do
        lineage_record app "$tag" "$(digest a)" > "$TEST_TEMP_DIR/.build-lineage/app-$tag.json"
        lineage_record app "$tag" "$(digest b)" > "$RUN_ARTIFACTS/build-lineage-bake-amd64-7/app-$tag.json"
    done
    echo '{"container":"app","tag":"1"}' > "$RUN_ARTIFACTS/bake-merge-receipts-7/app-1.json"
    download_run_artifacts

    run env BAKE_MERGE_RESULT=failure GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output" \
        bash -c 'cd "$1" && bash -e -c "$2"' _ "$TEST_TEMP_DIR" "$CACHE_MERGE_BODY"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(jq -r .build_digest "$TEST_TEMP_DIR/.build-lineage/app-1.json")" = "$(digest b)" ]
    [ "$(jq -r .build_digest "$TEST_TEMP_DIR/.build-lineage/app-2.json")" = "$(digest a)" ]
}

@test "cache lineage takes the records of matrix and bake builds of one run" {
    RUN_ARTIFACTS="$TEST_TEMP_DIR/run-artifacts"
    mkdir -p "$TEST_TEMP_DIR/.build-lineage" "$RUN_ARTIFACTS/build-lineage-bake-amd64-7" "$RUN_ARTIFACTS/build-lineage-web-3-amd64"
    lineage_record app 1 "$(digest b)" > "$RUN_ARTIFACTS/build-lineage-bake-amd64-7/app-1.json"
    lineage_record web 3 "$(digest c)" > "$RUN_ARTIFACTS/build-lineage-web-3-amd64/web-3.json"
    download_run_artifacts

    run env BAKE_MERGE_RESULT=success GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output" \
        bash -c 'cd "$1" && bash -e -c "$2"' _ "$TEST_TEMP_DIR" "$CACHE_MERGE_BODY"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(jq -r .build_digest "$TEST_TEMP_DIR/.build-lineage/app-1.json")" = "$(digest b)" ]
    [ "$(jq -r .build_digest "$TEST_TEMP_DIR/.build-lineage/web-3.json")" = "$(digest c)" ]
}

@test "cache lineage promotes only bake records authorized by receipts after a partial merge" {
    local old_first old_second new_first new_second
    old_first=$(digest a)
    old_second=$(digest b)
    new_first=$(digest c)
    new_second=$(digest d)
    mkdir -p "$TEST_TEMP_DIR/.build-lineage" \
        "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test" \
        "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test"
    lineage_record first 1 "$old_first" > "$TEST_TEMP_DIR/.build-lineage/first-1.json"
    lineage_record second 2 "$old_second" > "$TEST_TEMP_DIR/.build-lineage/second-2.json"
    lineage_record first 1 "$new_first" > "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test/first-1.json"
    lineage_record second 2 "$new_second" > "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test/second-2.json"
    printf '{"container":"first","tag":"1"}\n' > "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test/first.json"

    run env BAKE_MERGE_RESULT=failure GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$CACHE_MERGE_BODY"

    [ "$status" -eq 0 ] || return 1
    [ "$(jq -r '.build_digest' "$TEST_TEMP_DIR/.build-lineage/first-1.json")" = "$new_first" ] || return 1
    [ "$(jq -r '.build_digest' "$TEST_TEMP_DIR/.build-lineage/second-2.json")" = "$old_second" ] || return 1
}

@test "cache lineage uses collision-free receipt keys and ignores malformed receipts" {
    local old_first old_second new_first new_second
    old_first=$(digest a)
    old_second=$(digest b)
    new_first=$(digest c)
    new_second=$(digest d)
    mkdir -p "$TEST_TEMP_DIR/.build-lineage" \
        "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test" \
        "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test"
    lineage_record 'a-b' c "$old_first" > "$TEST_TEMP_DIR/.build-lineage/a-b-c.json"
    lineage_record a 'b-c' "$old_second" > "$TEST_TEMP_DIR/.build-lineage/a-b-c-second.json"
    lineage_record 'a-b' c "$new_first" > "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test/a-b-c.json"
    lineage_record a 'b-c' "$new_second" > "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test/a-b-c-second.json"
    printf '{"container":"a-b","tag":"c"}\n' > "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test/first.json"
    printf '{"container":"a","tag":"b-c"}\n' > "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test/second.json"
    printf '{"container":"a-b","tag":false}\n' > "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test/malformed.json"

    run env BAKE_MERGE_RESULT=failure GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$CACHE_MERGE_BODY"

    [ "$status" -eq 0 ] || return 1
    [ "$(jq -r '.build_digest' "$TEST_TEMP_DIR/.build-lineage/a-b-c.json")" = "$new_first" ] || return 1
    [ "$(jq -r '.build_digest' "$TEST_TEMP_DIR/.build-lineage/a-b-c-second.json")" = "$new_second" ] || return 1
    [[ "$output" == *'Ignoring malformed bake merge receipt'* ]] || return 1
}

@test "cache lineage lets a malformed receipt authorize no bake record" {
    local old_digest new_digest
    old_digest=$(digest a)
    new_digest=$(digest b)
    mkdir -p "$TEST_TEMP_DIR/.build-lineage" \
        "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test" \
        "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test"
    lineage_record first 1 "$old_digest" > "$TEST_TEMP_DIR/.build-lineage/first-1.json"
    lineage_record first 1 "$new_digest" > "$TEST_TEMP_DIR/.build-lineage-artifacts/build-lineage-bake-amd64-test/first-1.json"
    printf '{"container":"first","tag":false}\n' > "$TEST_TEMP_DIR/.bake-merge-receipts-artifacts/bake-merge-receipts-test/malformed.json"

    run env BAKE_MERGE_RESULT=failure GITHUB_OUTPUT="$TEST_TEMP_DIR/github-output" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$CACHE_MERGE_BODY"

    [ "$status" -eq 0 ] || return 1
    [ "$(jq -r '.build_digest' "$TEST_TEMP_DIR/.build-lineage/first-1.json")" = "$old_digest" ] || return 1
    [[ "$output" == *'Ignoring malformed bake merge receipt'* ]] || return 1
}

@test "external index descriptor writes a valid schema-v3 record" {
    local build_digest base_digest base_identity plan metadata descriptors record
    build_digest=$(digest a)
    base_digest=$(digest b)
    base_identity='{"kind":"external","ref":"docker.io/library/alpine:3.21"}'
    plan="[$(cell app 1.0 app_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{app_1:{"containerimage.digest":$digest}}')
    descriptors=$(jq -cn --arg digest "$base_digest" '{"docker.io/library/alpine:3.21":{digest:$digest,mediaType:"application/vnd.oci.image.index.v1+json"}}')
    write_inputs "$plan" "$descriptors" "$metadata"

    run_writer
    [ "$status" -eq 0 ]
    record=$(cat "$(record_path app 1.0)")
    lineage_complete_record_valid "$record"
    [ "$(jq -r '.lineage_schema_version' <<< "$record")" = 3 ]
    [ "$(jq -r '.base_image_digest' <<< "$record")" = "$base_digest" ]
}

@test "writer preserves false planned booleans" {
    local build_digest base_identity plan metadata record case_name target_id
    local -a case_names is_default_values is_latest_version_values
    build_digest=$(digest a)
    base_identity='{"kind":"not_evaluated"}'
    case_names=(both-false both-true default-true-latest-false default-false-latest-true)
    is_default_values=(false true true false)
    is_latest_version_values=(false true false true)
    plan='['
    metadata='{}'
    for i in "${!case_names[@]}"; do
        case_name=${case_names[$i]}
        target_id="${case_name//-/_}_1"
        plan+="$(cell "$case_name" 1 "$target_id" "$base_identity" '{"NPROC":"${NPROC}"}' "${is_default_values[$i]}" "${is_latest_version_values[$i]}"),"
        metadata=$(jq -c --arg target_id "$target_id" --arg digest "$build_digest" \
            '. + {($target_id): {"containerimage.digest": $digest}}' <<< "$metadata")
    done
    plan=${plan%,}
    plan+=']'
    write_inputs "$plan" '{}' "$metadata"

    run_writer
    [ "$status" -eq 0 ]
    for i in "${!case_names[@]}"; do
        record=$(cat "$(record_path "${case_names[$i]}" 1)")
        assert_boolean_field "$record" is_default "${is_default_values[$i]}"
        assert_boolean_field "$record" is_latest_version "${is_latest_version_values[$i]}"
    done
}

@test "writer rejects absent and non-boolean planned boolean fields" {
    local build_digest base_identity plan metadata case_name target_id
    local -a case_names is_default_values is_latest_version_values
    build_digest=$(digest a)
    base_identity='{"kind":"not_evaluated"}'
    case_names=(absent-default string-default number-default null-default absent-latest string-latest number-latest null-latest)
    is_default_values=('' '"false"' 0 null true true true true)
    is_latest_version_values=(true true true true '' '"false"' 0 null)
    plan='['
    metadata='{}'
    for i in "${!case_names[@]}"; do
        case_name=${case_names[$i]}
        target_id="${case_name//-/_}_1"
        plan+="$(cell "$case_name" 1 "$target_id" "$base_identity" '{"NPROC":"${NPROC}"}' "${is_default_values[$i]}" "${is_latest_version_values[$i]}"),"
        metadata=$(jq -c --arg target_id "$target_id" --arg digest "$build_digest" \
            '. + {($target_id): {"containerimage.digest": $digest}}' <<< "$metadata")
    done
    plan+="$(cell valid 1 valid_1 "$base_identity")"
    plan+=']'
    metadata=$(jq -c --arg digest "$build_digest" \
        '. + {valid_1: {"containerimage.digest": $digest}}' <<< "$metadata")
    write_inputs "$plan" '{}' "$metadata"

    run_writer
    [ "$status" -eq 1 ]
    for case_name in "${case_names[@]}"; do
        [[ "$output" == *"${case_name}:1: malformed planned build fields"* ]]
        [ ! -e "$(record_path "$case_name" 1)" ]
    done
    [ -e "$(record_path valid 1)" ]
}

@test "bake NPROC reference records its declared default when writer environment unsets NPROC" {
    local build_digest base_identity plan metadata descriptors
    build_digest=$(digest a)
    base_identity='{"kind":"external","ref":"docker.io/library/alpine:3.21"}'
    plan="[$(cell app 1.0 app_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{app_1:{"containerimage.digest":$digest}}')
    descriptors=$(jq -cn --arg digest "$(digest b)" '{"docker.io/library/alpine:3.21":{digest:$digest,mediaType:"application/vnd.oci.image.index.v1+json"}}')
    write_inputs "$plan" "$descriptors" "$metadata"

    run_writer_without_nproc
    [ "$status" -eq 0 ]
    [ "$(jq -r '.build_args.NPROC' "$(record_path app 1.0)")" = 1 ]

    NPROC= run_writer
    [ "$status" -eq 0 ]
    [ "$(jq -r '.build_args.NPROC' "$(record_path app 1.0)")" = 1 ]
}

@test "writer resolves a bake NPROC reference from its environment" {
    local build_digest base_identity plan metadata descriptors
    build_digest=$(digest a)
    base_identity='{"kind":"external","ref":"docker.io/library/alpine:3.21"}'
    plan="[$(cell app 1.0 app_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{app_1:{"containerimage.digest":$digest}}')
    descriptors=$(jq -cn --arg digest "$(digest b)" '{"docker.io/library/alpine:3.21":{digest:$digest,mediaType:"application/vnd.oci.image.index.v1+json"}}')
    write_inputs "$plan" "$descriptors" "$metadata"

    NPROC=8 run_writer
    [ "$status" -eq 0 ]
    [ "$(jq -r '.build_args.NPROC' "$(record_path app 1.0)")" = 8 ]
}

@test "writer leaves embedded and unrelated bake variable references unchanged" {
    local build_digest base_identity plan metadata descriptors no_nproc_args number_args embedded_args other_args
    build_digest=$(digest a)
    base_identity='{"kind":"external","ref":"docker.io/library/alpine:3.21"}'
    no_nproc_args='{}'
    number_args='{"NPROC":4}'
    embedded_args='{"NPROC":"prefix-${NPROC}-suffix"}'
    other_args='{"OTHER":"${OTHER}"}'
    plan="[$(cell no-nproc 1 no_nproc_1 "$base_identity" "$no_nproc_args"),$(cell number 1 number_1 "$base_identity" "$number_args"),$(cell embedded 1 embedded_1 "$base_identity" "$embedded_args"),$(cell other 1 other_1 "$base_identity" "$other_args") ]"
    metadata=$(jq -cn --arg digest "$build_digest" '{no_nproc_1:{"containerimage.digest":$digest},number_1:{"containerimage.digest":$digest},embedded_1:{"containerimage.digest":$digest},other_1:{"containerimage.digest":$digest}}')
    descriptors=$(jq -cn --arg digest "$(digest b)" '{"docker.io/library/alpine:3.21":{digest:$digest,mediaType:"application/vnd.oci.image.index.v1+json"}}')
    write_inputs "$plan" "$descriptors" "$metadata"

    run_writer_without_nproc
    [ "$status" -eq 0 ]
    [ "$(jq -c '.build_args' "$(record_path no-nproc 1)")" = '{}' ]
    [ "$(jq -r '.build_args.NPROC' "$(record_path number 1)")" = 4 ]
    [ "$(jq -r '.build_args.NPROC' "$(record_path embedded 1)")" = 'prefix-${NPROC}-suffix' ]
    [ "$(jq -r '.build_args.OTHER' "$(record_path other 1)")" = '${OTHER}' ]
}

@test "sibling, unresolved, and not_evaluated cells write their markers" {
    local build_digest sibling unresolved not_evaluated plan metadata record
    build_digest=$(digest a)
    sibling='{"kind":"sibling_target","supplier":{"container":"base","version":"1","flavor":"","textual_ref":"target:base","bake_target_id":"base_1"}}'
    unresolved='{"kind":"unresolved","ref":"docker.io/library/missing:1"}'
    not_evaluated='{"kind":"not_evaluated"}'
    plan="[$(cell sibling 1 sibling_1 "$sibling"),$(cell unresolved 1 unresolved_1 "$unresolved"),$(cell pending 1 pending_1 "$not_evaluated")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{sibling_1:{"containerimage.digest":$digest},unresolved_1:{"containerimage.digest":$digest},pending_1:{"containerimage.digest":$digest}}')
    write_inputs "$plan" '{}' "$metadata"

    run_writer
    [ "$status" -eq 0 ]
    record=$(cat "$(record_path sibling 1)")
    [ "$(jq -r '.base_image_kind' <<< "$record")" = sibling_target ]
    [ "$(jq -r '.base_image_sibling.platform' <<< "$record")" = linux/amd64 ]
    [ "$(jq -r '[.base_image_sibling | keys[]] | sort | join(",")' <<< "$record")" = 'bake_target_id,container,flavor,platform,textual_ref,version' ]
    [ "$(jq -r '.base_image_kind' "$(record_path unresolved 1)")" = unresolved_external_base ]
    [ "$(jq -r '.base_image_kind' "$(record_path pending 1)")" = not_evaluated ]
    [ "$(jq 'has("base_image_ref") or has("base_image_digest")' "$(record_path unresolved 1)")" = false ]
    [ "$(jq 'has("base_image_ref") or has("base_image_digest")' "$(record_path pending 1)")" = false ]
}

@test "missing and single-manifest external descriptors fail the writer" {
    local build_digest base_identity plan metadata descriptors
    build_digest=$(digest a)
    base_identity='{"kind":"external","ref":"docker.io/library/alpine:3.21"}'
    plan="[$(cell missing 1 missing_1 '{"kind":"external","ref":"docker.io/library/busybox:1"}'),$(cell single 1 single_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{missing_1:{"containerimage.digest":$digest},single_1:{"containerimage.digest":$digest}}')
    descriptors=$(jq -cn --arg digest "$(digest b)" '{"docker.io/library/alpine:3.21":{digest:$digest,mediaType:"application/vnd.oci.image.manifest.v1+json"}}')
    write_inputs "$plan" "$descriptors" "$metadata"

    run_writer
    [ "$status" -eq 1 ]
    [[ "$output" == *'missing:1'* && "$output" == *'single:1'* ]]
    [ ! -e "$(record_path missing 1)" ]
    [ ! -e "$(record_path single 1)" ]
}

@test "bake-plan rejects failed and non-index concrete external probes" {
    local probe_step bin_dir plan
    probe_step=$(yq -r '.jobs."bake-plan".steps[] | select(.name == "Inspect planned external base indexes") | .run' "$WORKFLOW")
    [ -n "$probe_step" ]
    bin_dir="$TEST_TEMP_DIR/bin"
    mkdir -p "$bin_dir"
    printf '%s\n' '#!/bin/sh' 'case "$MOCK_DOCKER_MODE" in' \
        '  fail) exit 1 ;;' \
        '  single) printf "%s\\n" "{\\\"digest\\\":\\\"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\\",\\\"mediaType\\\":\\\"application/vnd.oci.image.manifest.v1+json\\\"}" ;;' \
        'esac' > "$bin_dir/docker"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$bin_dir/sleep"
    chmod +x "$bin_dir/docker" "$bin_dir/sleep"
    plan='[{"base_identity":{"kind":"external","ref":"docker.io/library/alpine:3.21"}}]'
    printf '%s\n' "$plan" > "$TEST_TEMP_DIR/bake-plan.json"

    run env PATH="$bin_dir:$PATH" MOCK_DOCKER_MODE=fail DRY_RUN=false IS_PR=false \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$probe_step"
    [ "$status" -eq 1 ]
    [[ "$output" == *'Could not inspect planned external base index docker.io/library/alpine:3.21'* ]]

    run env PATH="$bin_dir:$PATH" MOCK_DOCKER_MODE=single DRY_RUN=false IS_PR=false \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$probe_step"
    [ "$status" -eq 1 ]
    [[ "$output" == *'returned no usable index descriptor'* ]]
}

@test "bake-plan compute writes the fixture generator cells array" {
    local compute_step fixture_cells
    compute_step=$(yq -r '.jobs."bake-plan".steps[] | select(.name == "Compute bake lineage plan") | .run' "$WORKFLOW")
    [ -n "$compute_step" ]
    mkdir -p "$TEST_TEMP_DIR/scripts"
    printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' \
        '[[ "${FIXTURE_GENERATOR_MODE:-success}" != fail ]]' \
        'printf "%s\\n" "$FIXTURE_CELLS"' > "$TEST_TEMP_DIR/scripts/generate-bake-hcl.sh"
    chmod +x "$TEST_TEMP_DIR/scripts/generate-bake-hcl.sh"
    fixture_cells=$(jq -cn '[range(0; 24) | {container:("fixture-" + tostring)}]')

    run env BAKE_CONTAINERS=fixture BAKE_RETAINED_CONTAINERS= BAKE_FINAL_BUILDS='[]' \
        FIXTURE_CELLS="$fixture_cells" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$compute_step"
    [ "$status" -eq 0 ]
    [ "$(jq -r 'type' "$TEST_TEMP_DIR/bake-plan.json")" = array ]
    [ "$(jq -r 'length' "$TEST_TEMP_DIR/bake-plan.json")" -eq 24 ]
    [[ "$output" == *'::notice::Bake lineage plan contains 24 cells'* ]]

    run env BAKE_CONTAINERS=fixture BAKE_RETAINED_CONTAINERS= BAKE_FINAL_BUILDS='[]' \
        FIXTURE_GENERATOR_MODE=fail FIXTURE_CELLS="$fixture_cells" \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$compute_step"
    [ "$status" -ne 0 ]
}

@test "bake-plan inspection rejects invalid plans and accepts no external cells" {
    local inspect_step plan
    inspect_step=$(yq -r '.jobs."bake-plan".steps[] | select(.name == "Inspect planned external base indexes") | .run' "$WORKFLOW")
    [ -n "$inspect_step" ]

    for plan in true '{}' '' '[true]'; do
        printf '%s\n' "$plan" > "$TEST_TEMP_DIR/bake-plan.json"
        run env DRY_RUN=false IS_PR=false \
            bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$inspect_step"
        [ "$status" -eq 1 ]
        [[ "$output" == *'bake-plan.json'* ]]
    done

    printf '%s\n' '[{"base_identity":{"kind":"not_evaluated"}}]' > "$TEST_TEMP_DIR/bake-plan.json"
    run env DRY_RUN=false IS_PR=false \
        bash -c 'cd "$1" && bash -c "$2"' _ "$TEST_TEMP_DIR" "$inspect_step"
    [ "$status" -eq 0 ]
    [ "$(jq -c . "$TEST_TEMP_DIR/bake-base-descriptors.json")" = '{}' ]
}

@test "missing, malformed, short, nonhex, and uppercase metadata digests fail named cells but write valid cells" {
    local build_digest base_identity plan metadata
    build_digest=$(digest a)
    base_identity='{"kind":"not_evaluated"}'
    plan="[$(cell absent 1 absent_1 "$base_identity"),$(cell malformed 1 malformed_1 "$base_identity"),$(cell short 1 short_1 "$base_identity"),$(cell nonhex 1 nonhex_1 "$base_identity"),$(cell uppercase 1 uppercase_1 "$base_identity"),$(cell valid 1 valid_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{malformed_1:{"containerimage.digest":"not-a-digest"},short_1:{"containerimage.digest":"sha256:111"},nonhex_1:{"containerimage.digest":"sha256:gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg"},uppercase_1:{"containerimage.digest":"sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},valid_1:{"containerimage.digest":$digest}}')
    write_inputs "$plan" '{}' "$metadata"

    run_writer
    [ "$status" -eq 1 ]
    [[ "$output" == *'absent:1'* && "$output" == *'malformed:1'* && "$output" == *'short:1'* && "$output" == *'nonhex:1'* && "$output" == *'uppercase:1'* ]]
    [ -f "$(record_path valid 1)" ]
    [ ! -e "$(record_path absent 1)" ]
    [ ! -e "$(record_path malformed 1)" ]
    [ ! -e "$(record_path short 1)" ]
    [ ! -e "$(record_path nonhex 1)" ]
    [ ! -e "$(record_path uppercase 1)" ]
}

@test "valid image_id is retained while absent and malformed ids are omitted" {
    local build_digest image_id base_identity plan metadata
    build_digest=$(digest a)
    image_id=$(digest c)
    base_identity='{"kind":"not_evaluated"}'
    plan="[$(cell present 1 present_1 "$base_identity"),$(cell absent 1 absent_1 "$base_identity"),$(cell malformed 1 malformed_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" --arg image_id "$image_id" '{present_1:{"containerimage.digest":$digest,"containerimage.config.digest":$image_id},absent_1:{"containerimage.digest":$digest},malformed_1:{"containerimage.digest":$digest,"containerimage.config.digest":"bad"}}')
    write_inputs "$plan" '{}' "$metadata"

    run_writer
    [ "$status" -eq 0 ]
    [ "$(jq -r '.image_id' "$(record_path present 1)")" = "$image_id" ]
    [ "$(jq 'has("image_id")' "$(record_path absent 1)")" = false ]
    [ "$(jq 'has("image_id")' "$(record_path malformed 1)")" = false ]
}

@test "unreadable plan descriptor and metadata inputs each fail naming the file" {
    local build_digest base_identity plan metadata missing
    build_digest=$(digest a)
    base_identity='{"kind":"not_evaluated"}'
    plan="[$(cell app 1 app_1 "$base_identity")]"
    metadata=$(jq -cn --arg digest "$build_digest" '{app_1:{"containerimage.digest":$digest}}')
    write_inputs "$plan" '{}' "$metadata"

    missing="$TEST_TEMP_DIR/missing-plan.json"
    PLAN="$missing"
    run_writer
    [ "$status" -eq 1 ]
    [[ "$output" == *"$missing"* ]]

    PLAN="$TEST_TEMP_DIR/bake-plan.json"
    DESCRIPTORS="$TEST_TEMP_DIR/missing-descriptors.json"
    missing="$DESCRIPTORS"
    run_writer
    [ "$status" -eq 1 ]
    [[ "$output" == *"$missing"* ]]

    DESCRIPTORS="$TEST_TEMP_DIR/bake-base-descriptors.json"
    METADATA="$TEST_TEMP_DIR/missing-metadata.json"
    missing="$METADATA"
    run_writer
    [ "$status" -eq 1 ]
    [[ "$output" == *"$missing"* ]]
}

@test "workflow wiring keeps the plan and strict writer contract" {
    [ "$(yq -r '.jobs."bake-plan".needs | join(",")' "$WORKFLOW")" = 'detect-containers,build-extensions,merge-extension-manifests,sync-base-images' ]
    [ "$(yq -r '.jobs."bake-plan".permissions.packages' "$WORKFLOW")" = read ]
    [ "$(yq -r '.jobs."bake-build-amd64".needs | join(",")' "$WORKFLOW")" = 'detect-containers,build-extensions,merge-extension-manifests,sync-base-images,bake-plan' ]
    [[ "$(yq -r '.jobs."bake-build-amd64".if' "$WORKFLOW")" == *'needs.bake-plan.result == '\''success'\'''* ]]
    [ "$(yq -r '.jobs."bake-build-arm64".needs | join(",")' "$WORKFLOW")" = 'detect-containers,build-extensions,merge-extension-manifests,sync-base-images,bake-plan' ]
    [[ "$(yq -r '.jobs."bake-build-arm64".if' "$WORKFLOW")" == *'needs.bake-plan.result == '\''success'\'''* ]]
    [ "$(yq -r '.jobs."bake-build-amd64".steps[] | select(.id == "write-bake-lineage") | has("continue-on-error")' "$WORKFLOW")" = false ]
    [ "$(yq -r '.jobs."bake-build-amd64".steps[] | select(.id == "bake-sbom") | ."continue-on-error"' "$WORKFLOW")" = true ]
    [[ "$(yq -r '.jobs."bake-build-amd64".steps[] | select(.id == "upload_build_lineage_bake_amd64") | .if' "$WORKFLOW")" == *'steps.write-bake-lineage.outcome == '\''success'\'''* ]]
    inspect_body=$(yq -r '.jobs."bake-plan".steps[] | select(.name == "Inspect planned external base indexes") | .run' "$WORKFLOW")
    [[ "$inspect_body" == *'retry_with_backoff 2 10 timeout -k 5 30'* && "$inspect_body" == *'DRY_RUN:-false'* && "$inspect_body" == *'IS_PR'* ]]
    [ "$(yq -r '.jobs."bake-plan".steps[] | select(.name == "Upload bake lineage plan") | .with.name' "$WORKFLOW")" = 'bake-plan-${{ github.run_id }}' ]
    [ "$(yq -r '.jobs."cache-lineage".steps[] | select(.id == "merge") | .env.BAKE_MERGE_RESULT' "$WORKFLOW")" = '${{ needs.bake-merge.result }}' ]
    [ "$(yq -r '.jobs."bake-merge".steps[] | select(.name == "Upload bake merge receipts") | .if' "$WORKFLOW")" = 'always()' ]
    [ "$(yq -r '.jobs."bake-merge".steps[] | select(.name == "Upload bake merge receipts") | .with.name' "$WORKFLOW")" = 'bake-merge-receipts-${{ github.run_id }}' ]
    [ "$(yq -r '.jobs."cache-lineage".steps[] | select(.name == "Download bake merge receipts") | .with.pattern' "$WORKFLOW")" = 'bake-merge-receipts-*' ]
    cache_merge_body=$(yq -r '.jobs."cache-lineage".steps[] | select(.id == "merge") | .run' "$WORKFLOW")
    [[ "$cache_merge_body" == *'build-lineage-bake-'* && "$cache_merge_body" == *'BAKE_MERGE_RESULT" != "success"'* && "$cache_merge_body" == *'receipt_matches_lineage'* && "$cache_merge_body" == *'lineage_complete_record_valid'* ]]
}
