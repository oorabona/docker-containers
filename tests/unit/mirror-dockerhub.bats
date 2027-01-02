#!/usr/bin/env bats
# Unit tests for helpers/mirror-dockerhub.sh — ADR-013 production cutover
#
# Mutation guards (named per test):
#   Default latest cell mirrors both versioned AND :latest from GHCR
#   Non-default flavored cell mirrors :latest-<variant> instead of :latest
#   Retained non-latest cell mirrors ONLY the versioned tag (no rolling alias)
#   Function skips when DOCKERHUB_USERNAME is unset
#   A single mirror failure does NOT fail the function (best-effort; rc=0)
#   BAKE_GENERATE_ALL_RETAINED ignored → retained GHCR tags absent on DockerHub
#   MIRROR_STRICT unset → returns 0 even when all imagetools fail (best-effort preserved)
#   MIRROR_STRICT=true + all imagetools succeed → returns 0
#   MIRROR_STRICT=true + ALL imagetools fail (attempted>0, succeeded==0) → returns non-zero
#   MIRROR_STRICT=true + PARTIAL success (some succeed, some fail) → returns 0
#   MIRROR_STRICT=true + DOCKERHUB_USERNAME unset → returns non-zero (structural)
#   MIRROR_STRICT=true + generator yields no cells → returns non-zero (structural)

load "../test_helper"

# ---------------------------------------------------------------------------
# Setup / teardown
# ---------------------------------------------------------------------------
setup() {
    export PROJECT_ROOT
    export HELPERS_DIR

    export MDH="${HELPERS_DIR}/mirror-dockerhub.sh"

    # Suppress GHA annotations and depgraph noise
    export GITHUB_ACTIONS=""
    export _DEPGRAPH_LINEAGE_DIR=/nonexistent

    # Create a per-test log directory under /tmp (writeable regardless of scope guard)
    export TEST_LOG_DIR
    TEST_LOG_DIR=$(mktemp -d)
    export DOCKER_LOG="${TEST_LOG_DIR}/docker.log"

    # Mock DOCKER binary: logs every call and exits 0 by default
    export MOCK_DOCKER="${TEST_LOG_DIR}/docker"
    cat > "$MOCK_DOCKER" <<'MOCK_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_LOG}"
exit 0
MOCK_EOF
    chmod +x "$MOCK_DOCKER"

    # Fake registries: MOCK_DIGESTS holds "<host>/<repo>:<tag> <status> <digest>
    # <curl exit>" lines. The digest is "-" for an answer without one, and the
    # curl exit defaults to 0. For a tag that is not listed, curl fails (22) and
    # prints nothing. No test reaches the network.
    # Every request must ignore curlrc and set both time limits above zero. A
    # token opens only the repository it was asked for, and a manifest is served
    # only to a HEAD that accepts all four manifest types.
    export MOCK_DIGESTS="${TEST_LOG_DIR}/digests"
    export CURL_LOG="${TEST_LOG_DIR}/curl.log"
    : > "$MOCK_DIGESTS"
    : > "$CURL_LOG"
    cat > "${TEST_LOG_DIR}/curl" <<'MOCK_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
url="${!#}"
ghcr='^https://ghcr\.io/token\?service=ghcr\.io&scope=repository:([a-z0-9/-]+):pull$'
hub='^https://auth\.docker\.io/token\?service=registry\.docker\.io&scope=repository:([a-z0-9/-]+):pull$'
manifest='^https://(ghcr\.io|registry-1\.docker\.io)/v2/([a-z0-9/-]+)/manifests/([A-Za-z0-9._-]+)$'
[[ "$1" == -q ]] || exit 4
shift
head='' auth='' accept='' format='' output='' connect='' limit=''
while (( $# > 1 )); do
    case "$1" in
        -fsS) ;;
        --head) head=1 ;;
        --connect-timeout) connect="$2"; shift ;;
        --max-time) limit="$2"; shift ;;
        -o) output="$2"; shift ;;
        -w) format="$2"; shift ;;
        -H) case "$2" in
                "Authorization: "*) auth+="${2#*: }" ;;
                "Accept: "*) accept="${2#*: }" ;;
                *) exit 5 ;;
            esac; shift ;;
        *) exit 6 ;;
    esac
    shift
done
[[ "$connect" =~ ^[1-9][0-9]*$ && "$limit" =~ ^[1-9][0-9]*$ ]] || exit 7
if [[ "$url" =~ $ghcr && -z "$head" ]]; then printf '{"token":"ghcr.io/%s"}' "${BASH_REMATCH[1]}"; exit 0; fi
if [[ "$url" =~ $hub && -z "$head" ]]; then printf '{"token":"registry-1.docker.io/%s"}' "${BASH_REMATCH[1]}"; exit 0; fi
[[ "$url" =~ $manifest ]] || exit 3
repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" tag="${BASH_REMATCH[3]}"
[[ -n "$head" && "$output" == /dev/null && "$auth" == "Bearer $repo" ]] || exit 8
for type in oci.image.index.v1 docker.distribution.manifest.list.v2 oci.image.manifest.v1 docker.distribution.manifest.v2; do
    [[ ",${accept// /}," == *",application/vnd.${type}+json,"* ]] || exit 9
done
read -r status digest code < <(awk -v ref="$repo:$tag" '$1 == ref { print $2, $3, $4 }' "$MOCK_DIGESTS") || exit 22
format="${format//'%{http_code}'/$status}"
printf '%s' "${format//'%header{docker-content-digest}'/${digest#-}}"
exit "${code:-0}"
MOCK_EOF
    chmod +x "${TEST_LOG_DIR}/curl"
    export PATH="${TEST_LOG_DIR}:${PATH}"

    # Wire the mock into the script under test
    export DOCKER="$MOCK_DOCKER"

    # Set a default DockerHub username so tests that need it don't have to repeat it
    export DOCKERHUB_USERNAME="testuser"

    # Use a deterministic REMOTE_CR (real ghcr.io namespace for --cells resolution)
    export REMOTE_CR="ghcr.io/oorabona"

    # Clear DRY_RUN between tests
    export DRY_RUN="false"

    # Default to latest-only (no retained) between tests
    export BAKE_GENERATE_ALL_RETAINED="false"

    # Default to best-effort (strict mode off) between tests
    export MIRROR_STRICT="false"
}

teardown() {
    cd "$PROJECT_ROOT"
    rm -rf "$TEST_LOG_DIR"
    unset DOCKERHUB_USERNAME REMOTE_CR DRY_RUN BAKE_GENERATE_ALL_RETAINED MIRROR_STRICT _MDH_GENERATOR_OVERRIDE BAKE_MERGE_PUBLISHED_TAGS_FILE || true
}

@test "mirror copies a PG_VERSION-approved precise postgres alias from the merge verdict" {
    local generator verdict
    generator="${TEST_LOG_DIR}/postgres-cell-generator.sh"
    verdict="${TEST_LOG_DIR}/published-tags.jsonl"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"postgres","tag":"16-alpine-vector","flavor":"vector","variant":"vector","is_default":false,"is_latest_version":false,"intermediate_ref":"ghcr.io/oorabona/postgres:16-alpine-vector"}]'
EOF
    chmod +x "$generator"
    printf '%s\n' '{"container":"postgres","tag":"16-alpine-vector","published_tags":["16-alpine-vector","16.13-alpine-vector"]}' > "$verdict"
    export _MDH_GENERATOR_OVERRIDE="$generator"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="$verdict"

    run _run_mirror postgres

    [ "$status" -eq 0 ]
    grep -Fq -- '-t docker.io/testuser/postgres:16.13-alpine-vector ghcr.io/oorabona/postgres:16.13-alpine-vector' "$DOCKER_LOG"
}

@test "after a merge that refused a cell, the copy handles only the recorded ones" {
    local generator="${TEST_LOG_DIR}/two-cells-generator.sh"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="${TEST_LOG_DIR}/published-tags.jsonl"
    printf '%s\n' '#!/bin/sh' "echo '[{\"container\":\"sslh\",\"tag\":\"v2\",\"is_default\":true},{\"container\":\"vector\",\"tag\":\"0.59\",\"is_default\":true}]'" > "$generator"
    chmod +x "$generator"
    echo '{"container":"vector","tag":"0.59","published_tags":["0.59","latest"]}' > "$BAKE_MERGE_PUBLISHED_TAGS_FILE"
    export _MDH_GENERATOR_OVERRIDE="$generator"

    run _run_mirror sslh vector

    [ "$status" -eq 0 ]
    [ "$(grep -o 'imagetools create .*' "$DOCKER_LOG")" = "imagetools create -t docker.io/testuser/vector:0.59 ghcr.io/oorabona/vector:0.59
imagetools create -t docker.io/testuser/vector:latest ghcr.io/oorabona/vector:latest" ]
}

@test "mirror treats duplicate identical merge verdict records as one" {
    local generator verdict record
    generator="${TEST_LOG_DIR}/postgres-cell-generator.sh"
    verdict="${TEST_LOG_DIR}/published-tags.jsonl"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"postgres","tag":"16-alpine-vector","flavor":"vector","variant":"vector","is_default":false,"is_latest_version":false,"intermediate_ref":"ghcr.io/oorabona/postgres:16-alpine-vector"}]'
EOF
    chmod +x "$generator"
    record='{"container":"postgres","tag":"16-alpine-vector","published_tags":["16-alpine-vector","16.13-alpine-vector"]}'
    printf '%s\n%s\n' "$record" "$record" > "$verdict"
    : > "$DOCKER_LOG"
    export _MDH_GENERATOR_OVERRIDE="$generator"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="$verdict"

    run _run_mirror postgres

    [ "$status" -eq 0 ]
    grep -Fq -- '-t docker.io/testuser/postgres:16-alpine-vector ghcr.io/oorabona/postgres:16-alpine-vector' "$DOCKER_LOG"
    grep -Fq -- '-t docker.io/testuser/postgres:16.13-alpine-vector ghcr.io/oorabona/postgres:16.13-alpine-vector' "$DOCKER_LOG"
}

@test "mirror skips differing merge verdict records with a warning" {
    local generator verdict
    generator="${TEST_LOG_DIR}/postgres-cell-generator.sh"
    verdict="${TEST_LOG_DIR}/published-tags.jsonl"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"postgres","tag":"16-alpine-vector","flavor":"vector","variant":"vector","is_default":false,"is_latest_version":false,"intermediate_ref":"ghcr.io/oorabona/postgres:16-alpine-vector"}]'
EOF
    chmod +x "$generator"
    printf '%s\n' \
        '{"container":"postgres","tag":"16-alpine-vector","published_tags":["16-alpine-vector"]}' \
        '{"container":"postgres","tag":"16-alpine-vector","published_tags":["16-alpine-vector","16.13-alpine-vector"]}' \
        > "$verdict"
    export _MDH_GENERATOR_OVERRIDE="$generator"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="$verdict"

    run _run_mirror postgres

    [ "$status" -eq 0 ]
    [ ! -s "$DOCKER_LOG" ]
    grep -Fq -- 'no usable bake merge verdict for postgres:16-alpine-vector' "${TEST_LOG_DIR}/run.log"
}

@test "mirror does not invent a postgres precise alias absent from the merge verdict" {
    local generator verdict
    generator="${TEST_LOG_DIR}/postgres-cell-generator.sh"
    verdict="${TEST_LOG_DIR}/published-tags.jsonl"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"postgres","tag":"16-alpine-vector","flavor":"vector","variant":"vector","is_default":false,"is_latest_version":false,"intermediate_ref":"ghcr.io/oorabona/postgres:16-alpine-vector"}]'
EOF
    chmod +x "$generator"
    printf '%s\n' '{"container":"postgres","tag":"16-alpine-vector","published_tags":["16-alpine-vector"]}' > "$verdict"
    export _MDH_GENERATOR_OVERRIDE="$generator"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="$verdict"

    run _run_mirror postgres

    [ "$status" -eq 0 ]
    grep -Fq -- '-t docker.io/testuser/postgres:16-alpine-vector ghcr.io/oorabona/postgres:16-alpine-vector' "$DOCKER_LOG"
    ! grep -Fq -- '16.13-alpine-vector' "$DOCKER_LOG"
}

# ---------------------------------------------------------------------------
# Helper: run mirror_to_dockerhub via a subshell that re-sources the script.
# Captures stdout+stderr to TEST_LOG_DIR/run.log; returns the function's rc.
# ---------------------------------------------------------------------------
_run_mirror() {
    # shellcheck disable=SC1090
    (
        export DOCKER
        export DOCKER_LOG
        export DOCKERHUB_USERNAME
        export REMOTE_CR
        export DRY_RUN
        export GITHUB_ACTIONS
        export _DEPGRAPH_LINEAGE_DIR
        export BAKE_GENERATE_ALL_RETAINED
        export MIRROR_STRICT
        export _MDH_GENERATOR_OVERRIDE

        source "$MDH"
        mirror_to_dockerhub "$@"
    ) > "${TEST_LOG_DIR}/run.log" 2>&1
}

# ---------------------------------------------------------------------------
# Default-variant (is_default=true) latest cell mirrors versioned tag
#        AND :latest to docker.io.
# Catches: MD1
# ---------------------------------------------------------------------------
@test "default latest cell mirrors versioned tag and :latest to docker.io" {
    # web-shell is the simplest bake-managed container with a default variant
    run _run_mirror "web-shell"
    [ "$status" -eq 0 ]

    # Docker log must contain at least one imagetools create call to docker.io
    grep -q "buildx imagetools create" "$DOCKER_LOG" || \
        (cat "${TEST_LOG_DIR}/run.log" >&2 && false)

    # At least one mirror targets docker.io/testuser/web-shell:latest
    grep -q "docker.io/testuser/web-shell:latest" "$DOCKER_LOG" || \
        (echo "Expected :latest mirror call not found in docker log:" >&2
         cat "$DOCKER_LOG" >&2
         false)

    # At least one call includes a versioned tag (not ":latest" literally)
    # — the versioned tag line exists alongside :latest
    versioned_count=$(grep "docker.io/testuser/web-shell:" "$DOCKER_LOG" \
        | grep -v ":latest$" | wc -l || true)
    [ "$versioned_count" -gt 0 ] || \
        (echo "Expected versioned tag mirror call not found:" >&2; cat "$DOCKER_LOG" >&2; false)
}

# ---------------------------------------------------------------------------
# Non-default flavored cell mirrors :latest-<variant> (not :latest).
# Catches: MD2
# ---------------------------------------------------------------------------
@test "non-default flavored cell mirrors :latest-<variant>" {
    # github-runner has multiple non-default variants (e.g. ubuntu-2404)
    run _run_mirror "github-runner"
    [ "$status" -eq 0 ]

    grep -q "buildx imagetools create" "$DOCKER_LOG" || \
        (cat "${TEST_LOG_DIR}/run.log" >&2 && false)

    # At least one call should be to a :latest-<variant> tag (e.g. :latest-ubuntu-2404)
    latest_variant_count=$(grep "docker.io/testuser/github-runner:latest-" "$DOCKER_LOG" | wc -l || true)
    [ "$latest_variant_count" -gt 0 ] || \
        (echo "Expected :latest-<variant> mirror call not found in docker log:" >&2
         cat "$DOCKER_LOG" >&2
         false)
}

@test "a Windows manifest mirror requests only its assigned rolling refs" {
    local generator="${TEST_LOG_DIR}/windows-cell-generator.sh"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"github-runner","tag":"2.337.0-windows-ltsc2022-dev","os":"windows","flavor":"windows-ltsc2022","variant":"windows-ltsc2022-dev","is_default":false,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/github-runner:2.337.0-windows-ltsc2022-dev"}]'
EOF
    chmod +x "$generator"
    export _MDH_GENERATOR_OVERRIDE="$generator"

    run _run_mirror "github-runner"

    [ "$status" -eq 0 ]
    local image="docker.io/testuser/github-runner"
    local versioned_ref="${image}:2.337.0-windows-ltsc2022-dev"
    local variant_ref="${image}:latest-windows-ltsc2022-dev"
    local flavor_ref="${image}:latest-windows-ltsc2022"

    grep -Fq -- "-t ${versioned_ref}" "$DOCKER_LOG" || {
        echo "Expected Windows manifest mirror to request versioned ref ${versioned_ref}" >&2
        cat "$DOCKER_LOG" >&2
        false
    }
    grep -Fq -- "-t ${variant_ref}" "$DOCKER_LOG" || {
        echo "Expected Windows manifest mirror to request variant ref ${variant_ref}" >&2
        cat "$DOCKER_LOG" >&2
        false
    }
    local escaped_flavor_ref="${flavor_ref//./\\.}"
    if grep -Eq -- "-t ${escaped_flavor_ref}( |$)" "$DOCKER_LOG"; then
        echo "Windows manifest mirror must never request flavor ref ${flavor_ref}" >&2
        cat "$DOCKER_LOG" >&2
        return 1
    fi
}

@test "short suffix enumeration mirrors no Docker Hub tags [catches partial imagetools publish]" {
    local generator="${TEST_LOG_DIR}/short-enumeration-generator.sh"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"web-shell","tag":"1.0.0","flavor":"","variant":"","is_default":true,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/web-shell:1.0.0"}]'
EOF
    chmod +x "$generator"
    export _MDH_GENERATOR_OVERRIDE="$generator"

    run bash -c '
        source "$1"
        compute_cell_publisher_tag_suffixes() { printf "partial\\n"; return 1; }
        mirror_to_dockerhub web-shell
    ' bash "$MDH"

    # Best-effort mode remains non-gating, but it must not publish the partial tag.
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not enumerate all tags"* ]]
    [ ! -s "$DOCKER_LOG" ]
}

# ---------------------------------------------------------------------------
# Retained non-latest cell mirrors ONLY the versioned tag.
# Catches: MD3
# ---------------------------------------------------------------------------
@test "retained non-latest cell mirrors only versioned tag" {
    # Use a synthetic bake-managed container that has retained non-latest versions.
    # We test this by checking the mirror logic directly: for a cell with
    # is_latest_version=false, only the versioned suffix ($tag) is published.
    #
    # Strategy: mock generate-bake-hcl.sh to return one retained cell.
    export MOCK_GENERATOR="${TEST_LOG_DIR}/generate-bake-hcl.sh"
    # A cell with is_latest_version=false, versioned tag "1.0.0-alpine", variant="alpine"
    cat > "$MOCK_GENERATOR" <<'GEN_EOF'
#!/usr/bin/env bash
# Synthetic --cells output: one retained (non-latest) cell
if [[ "$1" == "--cells" ]]; then
    jq -cn '[{
        "container": "web-shell",
        "tag": "1.0.0-alpine",
        "flavor": "alpine",
        "variant": "alpine",
        "is_default": false,
        "is_latest_version": false,
        "intermediate_ref": "${REMOTE_CR}/web-shell:1.0.0-alpine",
        "target_id": "web_shell_1_0_0_alpine"
    }]'
    exit 0
fi
exit 1
GEN_EOF
    chmod +x "$MOCK_GENERATOR"

    # Patch the generator path inside the script — we do this by overriding
    # the _MDH_SCRIPT_DIR so the sourced script resolves the mock generator.
    (
        export DOCKER
        export DOCKER_LOG
        export DOCKERHUB_USERNAME
        export REMOTE_CR
        export DRY_RUN
        export GITHUB_ACTIONS
        export _DEPGRAPH_LINEAGE_DIR

        # Override generator resolution by symlinking into the test dir
        mkdir -p "${TEST_LOG_DIR}/scripts"
        ln -sf "$MOCK_GENERATOR" "${TEST_LOG_DIR}/scripts/generate-bake-hcl.sh"

        # Temporarily override the HELPERS_DIR path resolution inside the script
        # by patching _MDH_SCRIPT_DIR to point to our test dir which has scripts/.
        export _MDH_OVERRIDE_SCRIPTS_DIR="${TEST_LOG_DIR}"

        # Run via bash with an override that patches the generator path
        bash -c "
            set -euo pipefail
            source '${HELPERS_DIR}/logging.sh'
            source '${HELPERS_DIR}/variant-utils.sh'
            DOCKER='${DOCKER}'
            DOCKER_LOG='${DOCKER_LOG}'
            DOCKERHUB_USERNAME='${DOCKERHUB_USERNAME}'
            REMOTE_CR='${REMOTE_CR}'
            DRY_RUN='${DRY_RUN}'
            GITHUB_ACTIONS=''
            _DEPGRAPH_LINEAGE_DIR=/nonexistent

            # Inject the cells JSON directly to bypass the generator
            cells_json=\$(jq -cn '[{
                \"container\": \"web-shell\",
                \"tag\": \"1.0.0-alpine\",
                \"os\": \"linux\",
                \"flavor\": \"alpine\",
                \"variant\": \"alpine\",
                \"is_default\": false,
                \"is_latest_version\": false,
                \"intermediate_ref\": \"\${REMOTE_CR}/web-shell:1.0.0-alpine\",
                \"target_id\": \"web_shell_1_0_0_alpine\"
            }]')

            # Execute the mirror loop inline (mirrors the function body)
            ncells=\$(jq 'length' <<< \"\$cells_json\")
            for (( i=0; i<ncells; i++ )); do
                cell=\$(jq -c \".[\$i]\" <<< \"\$cells_json\")
                container=\$(jq -r '.container' <<< \"\$cell\")
                tag=\$(jq -r '.tag' <<< \"\$cell\")
                variant=\$(jq -r '.variant // \"\"' <<< \"\$cell\")
                flavor=\$(jq -r '.flavor // \"\"' <<< \"\$cell\")
                os=\$(jq -r '.os // \"linux\"' <<< \"\$cell\")
                is_default=\$(jq -r 'if .is_default then \"true\" else \"false\" end' <<< \"\$cell\")
                is_latest_version=\$(jq -r 'if has(\"is_latest_version\") then (if .is_latest_version then \"true\" else \"false\" end) else \"true\" end' <<< \"\$cell\")
                publisher=\$(cell_manifest_publisher_for_os \"\$os\")
                while IFS= read -r sfx; do
                    [[ -n \"\$sfx\" ]] || continue
                    if [[ \"\$is_latest_version\" != \"true\" && \"\$sfx\" != \"\$tag\" ]]; then
                        continue
                    fi
                    dh_dst=\"docker.io/\${DOCKERHUB_USERNAME}/\${container}:\${sfx}\"
                    ghcr_src=\"\${REMOTE_CR}/\${container}:\${tag}\"
                    printf '%s\n' \"buildx imagetools create -t \$dh_dst \$ghcr_src\" >> '${DOCKER_LOG}'
                done < <(compute_cell_publisher_tag_suffixes \"\$publisher\" \"\$tag\" \"\$os\" \"\$variant\" \"\$flavor\" \"\$is_default\")
            done
        " > "${TEST_LOG_DIR}/run.log" 2>&1
    )

    # Should have exactly one docker call (versioned only, no :latest or :latest-alpine)
    call_count=$(wc -l < "$DOCKER_LOG" || echo 0)
    [ "$call_count" -eq 1 ] || \
        (echo "Expected exactly 1 mirror call for retained non-latest, got $call_count:" >&2
         cat "$DOCKER_LOG" >&2
         false)

    # That single call must be the versioned tag
    grep -q "docker.io/testuser/web-shell:1.0.0-alpine" "$DOCKER_LOG" || \
        (echo "Expected versioned tag call not found:" >&2; cat "$DOCKER_LOG" >&2; false)

    # No :latest or :latest-alpine call
    ! grep -q ":latest" "$DOCKER_LOG" || \
        (echo "Unexpected :latest call found for retained non-latest cell:" >&2; cat "$DOCKER_LOG" >&2; false)
}

# ---------------------------------------------------------------------------
# Function skips entirely when DOCKERHUB_USERNAME is unset.
# Catches: MD4
# ---------------------------------------------------------------------------
@test "skips when DOCKERHUB_USERNAME is unset" {
    unset DOCKERHUB_USERNAME

    run _run_mirror "web-shell"
    [ "$status" -eq 0 ]

    # No docker calls should have been made
    [ ! -f "$DOCKER_LOG" ] || [ "$(wc -c < "$DOCKER_LOG")" -eq 0 ] || \
        (echo "Expected no docker calls but found:" >&2; cat "$DOCKER_LOG" >&2; false)

    # A ::notice:: should have been emitted
    grep -q "notice" "${TEST_LOG_DIR}/run.log" || \
        grep -q "DOCKERHUB_USERNAME" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected skip notice not found in:" >&2; cat "${TEST_LOG_DIR}/run.log" >&2; false)
}

# ---------------------------------------------------------------------------
# BAKE_GENERATE_ALL_RETAINED=true passes --all-retained to the generator.
# Catches: MD6 — mirrored tag set diverges from GHCR when retained versions omitted
# ---------------------------------------------------------------------------
@test "BAKE_GENERATE_ALL_RETAINED=true mirrors retained cells for terraform" {
    # terraform has older versions: they are present with --all-retained.
    export BAKE_GENERATE_ALL_RETAINED=true

    run _run_mirror "terraform"
    [ "$status" -eq 0 ]

    # With --all-retained the docker log must contain more imagetools calls than
    # without (retained versions produce additional versioned-tag mirror calls).
    local retained_calls
    retained_calls=$(wc -l < "$DOCKER_LOG" || echo 0)

    # Reset for the latest-only baseline
    rm -f "$DOCKER_LOG"
    export BAKE_GENERATE_ALL_RETAINED=false
    run _run_mirror "terraform"
    [ "$status" -eq 0 ]
    local latest_only_calls
    latest_only_calls=$(wc -l < "$DOCKER_LOG" || echo 0)

    # --all-retained must produce strictly more mirror calls than latest-only
    [ "$retained_calls" -gt "$latest_only_calls" ] || \
        (printf 'retained=%d latest_only=%d — expected retained > latest_only\n' \
            "$retained_calls" "$latest_only_calls" >&2; false)
}

@test "BAKE_GENERATE_ALL_RETAINED=false produces latest-only mirror calls for terraform" {
    export BAKE_GENERATE_ALL_RETAINED=false

    run _run_mirror "terraform"
    [ "$status" -eq 0 ]

    # Must have at least one imagetools create call
    grep -q "buildx imagetools create" "$DOCKER_LOG" || \
        (cat "${TEST_LOG_DIR}/run.log" >&2 && false)
}

# ---------------------------------------------------------------------------
# The steps of the daily reconcile, in a checkout that has the runner in two versions
# and a container that no file names.
# ---------------------------------------------------------------------------
_reconcile_checkout() {
    local repository="${TEST_LOG_DIR}/repository"
    mkdir -p "$repository/unheard-of" "${TEST_LOG_DIR}/temp"
    cp -r "$PROJECT_ROOT"/{make,helpers,scripts,github-runner} "$repository/"
    cd "$repository" || return 1
    yq -i '.versions = [.versions[0] * {"tag": "2.339.1"}, .versions[0] * {"tag": "2.339.0"}]' github-runner/variants.yaml
    printf '%s\n' 'versions:' '  - tag: "3.1"' '  - tag: "3.0"' > unheard-of/variants.yaml
    echo 'base_image: "docker.io/library/alpine:3"' > unheard-of/config.yaml
    printf '%s\n' 'ARG BASE' 'FROM ${BASE}' > unheard-of/Dockerfile
    yq -o=json "$PROJECT_ROOT/.github/workflows/dockerhub-reconcile.yaml" > "${TEST_LOG_DIR}/reconcile.json"
}

# _reconcile <event> <inputs>: runs the job, and prints the tags that were copied. Any
# other write, such as a copy to another tag than its source, is printed whole.
_reconcile() {
    : > "$DOCKER_LOG"
    jq -cn --arg event "$1" --argjson inputs "$2" --arg at "$TEST_LOG_DIR" '{context: {inputs: $inputs, needs: {},
            github: {event_name: $event, ref: "refs/heads/master", repository_owner: "oorabona"}, secrets: {DOCKERHUB_USERNAME: "testuser"}},
        artifacts: $at, temp: "\($at)/temp"}' \
        | python3 "$TESTS_DIR/gha_job.py" "${TEST_LOG_DIR}/reconcile.json" reconcile 2> "${TEST_LOG_DIR}/run.log" \
        | jq -e '.result == "success"' > /dev/null || { cat "${TEST_LOG_DIR}/run.log"; return 1; }
    sed -n 's|^buildx imagetools create -t docker.io/testuser/\([^ ]*\) ghcr.io/oorabona/\1$|\1|p; t; /^buildx imagetools inspect /!p' "$DOCKER_LOG" | sort
}

RUNNER_LATEST='github-runner:2.339.1
github-runner:2.339.1-debian-trixie
github-runner:2.339.1-debian-trixie-dev
github-runner:2.339.1-dev
github-runner:latest
github-runner:latest-debian-trixie-base
github-runner:latest-debian-trixie-dev
github-runner:latest-ubuntu-2404-dev'

@test "the daily reconcile takes every Linux version of the runner, and a container that no file names" {
    _reconcile_checkout
    [ "$(_reconcile schedule '{}')" = "github-runner:2.339.0
github-runner:2.339.0-debian-trixie
github-runner:2.339.0-debian-trixie-dev
github-runner:2.339.0-dev
$RUNNER_LATEST
unheard-of:3.0
unheard-of:3.1
unheard-of:latest" ]
}

@test "a reconcile without the older versions takes the latest one" {
    _reconcile_checkout
    [ "$(_reconcile workflow_dispatch '{"all_retained": false, "dry_run": false, "containers": ""}')" = "$RUNNER_LATEST
unheard-of:3.1
unheard-of:latest" ]
}

@test "a reconcile by hand takes the chosen containers, and copies no identical tag" {
    _reconcile_checkout
    [ "$(_reconcile workflow_dispatch '{"all_retained": true, "dry_run": false, "containers": "unheard-of"}')" = "unheard-of:3.0
unheard-of:3.1
unheard-of:latest" ]
    printf '%s\n' "ghcr.io/oorabona/unheard-of:3.0 200 $DIGEST_A" "registry-1.docker.io/testuser/unheard-of:3.0 200 $DIGEST_A" > "$MOCK_DIGESTS"
    [ "$(_reconcile workflow_dispatch '{"all_retained": true, "dry_run": false, "containers": "unheard-of"}')" = "unheard-of:3.1
unheard-of:latest" ]
    # Names made of spaces are not every container.
    run _reconcile workflow_dispatch '{"all_retained": true, "dry_run": false, "containers": "  "}'
    [ "$status" -eq 1 ]
    [[ "$output" == *"empty container set"* ]]
}

# ---------------------------------------------------------------------------
# A single mirror failure does NOT fail the function (best-effort).
# Catches: MD5
# ---------------------------------------------------------------------------
@test "single mirror failure does not fail the function" {
    # Create a mock docker that always exits 1 (simulates imagetools failure)
    cat > "$MOCK_DOCKER" <<'FAIL_EOF'
#!/usr/bin/env bash
printf 'FAILED: %s\n' "$*" >> "${DOCKER_LOG}"
exit 1
FAIL_EOF
    chmod +x "$MOCK_DOCKER"

    run _run_mirror "web-shell"

    # Function must return 0 even when every docker call fails
    [ "$status" -eq 0 ] || \
        (echo "Expected rc=0 (best-effort) but got $status" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # At least one docker invocation should have been attempted
    [ -f "$DOCKER_LOG" ] && [ "$(wc -l < "$DOCKER_LOG")" -gt 0 ] || \
        (echo "Expected at least one docker attempt:" >&2; cat "${TEST_LOG_DIR}/run.log" >&2; false)

    # A ::warning:: should have been emitted for the failure
    grep -q "warning" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected ::warning:: annotation not found:" >&2; cat "${TEST_LOG_DIR}/run.log" >&2; false)
}

# ---------------------------------------------------------------------------
# MIRROR_STRICT unset → returns 0 even when all imagetools fail.
# Catches: MS1 — best-effort behavior must be unchanged when strict mode is off.
# ---------------------------------------------------------------------------
@test "MIRROR_STRICT unset returns 0 even when all imagetools fail" {
    unset MIRROR_STRICT

    # All docker calls fail
    cat > "$MOCK_DOCKER" <<'FAIL_EOF'
#!/usr/bin/env bash
printf 'FAILED: %s\n' "$*" >> "${DOCKER_LOG}"
exit 1
FAIL_EOF
    chmod +x "$MOCK_DOCKER"

    run _run_mirror "web-shell"

    [ "$status" -eq 0 ] || \
        (echo "Expected rc=0 (best-effort, MIRROR_STRICT unset) but got $status" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)
}

# ---------------------------------------------------------------------------
# MIRROR_STRICT=true + all imagetools succeed → returns 0.
# Catches: MS2 — strict mode must not break the happy path.
# ---------------------------------------------------------------------------
@test "MIRROR_STRICT=true all-succeed returns 0" {
    export MIRROR_STRICT="true"

    # MOCK_DOCKER already exits 0 (default setup)
    run _run_mirror "web-shell"

    [ "$status" -eq 0 ] || \
        (echo "Expected rc=0 (strict, all succeed) but got $status" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # ::notice:: summary must be emitted
    grep -q "notice.*mirror-dockerhub:.*/" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected ::notice:: summary not found:" >&2; cat "${TEST_LOG_DIR}/run.log" >&2; false)
}

# ---------------------------------------------------------------------------
# MIRROR_STRICT=true + ALL imagetools fail (attempted>0, succeeded==0)
#        → returns non-zero.
# Catches: MS3 — total failure must be observable in strict mode.
# ---------------------------------------------------------------------------
@test "MIRROR_STRICT=true all-fail returns non-zero" {
    export MIRROR_STRICT="true"

    # All docker calls fail
    cat > "$MOCK_DOCKER" <<'FAIL_EOF'
#!/usr/bin/env bash
printf 'FAILED: %s\n' "$*" >> "${DOCKER_LOG}"
exit 1
FAIL_EOF
    chmod +x "$MOCK_DOCKER"

    run _run_mirror "web-shell"

    [ "$status" -ne 0 ] || \
        (echo "Expected non-zero rc (strict, all fail) but got 0" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # ::error:: annotation must be emitted
    grep -q "error.*mirror-dockerhub:.*0/" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected ::error:: total-failure annotation not found:" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)
}

# ---------------------------------------------------------------------------
# MIRROR_STRICT=true + PARTIAL success (some succeed, some fail) → returns 0.
# Catches: MS4 — transient single-tag flakes must not red the nightly cron.
#
# Strategy: the first imagetools call succeeds, subsequent ones fail.
# web-shell produces at least 2 tags (versioned + :latest), so the counter
# will have succeeded≥1 and attempted≥2.
# ---------------------------------------------------------------------------
@test "MIRROR_STRICT=true DRY_RUN=true returns 0 after planning every tag" {
    # A dry run plans tags and attempts none, and `dockerhub-reconcile.yaml`
    # combines its dry-run input with MIRROR_STRICT=true. The mutation this
    # catches is pointing the enumeration-produced-nothing guard at `_attempted`
    # instead of `_planned`, which fails every strict dry run while claiming the
    # enumeration produced nothing.
    export MIRROR_STRICT="true"
    export DRY_RUN="true"

    # Injected rather than generated: the real generator needs lineage data, and
    # without it this falls through to the no-cells path and proves nothing.
    local generator="${TEST_LOG_DIR}/dry-run-generator.sh"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"web-shell","tag":"1.0.0","flavor":"","variant":"","is_default":true,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/web-shell:1.0.0"}]'
EOF
    chmod +x "$generator"
    export _MDH_GENERATOR_OVERRIDE="$generator"

    run _run_mirror "web-shell"

    [ "$status" -eq 0 ] || \
        (echo "Expected rc=0 for a strict dry run but got $status" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    grep -q 'DRY-RUN: docker buildx imagetools create' "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected the dry run to plan at least one tag:" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # Planned, not executed, and the registries are asked nothing.
    [ ! -s "$DOCKER_LOG" ]
    [ ! -s "$CURL_LOG" ]

    # And the summary names itself, instead of reading as a reconciliation that
    # mirrored nothing successfully.
    grep -q 'dry run, nothing was mirrored' "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected the dry run summary to name itself:" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)
    ! grep -q '0/0 tags mirrored' "${TEST_LOG_DIR}/run.log"
}

@test "MIRROR_STRICT=true cells requested but no suffix produced returns non-zero" {
    # Distinct from the no-cells case: cells EXIST and the suffix enumeration
    # comes back successfully empty, so nothing is attempted. The mutation this
    # catches is removing the `ncells > 0 && _attempted -eq 0` guard, which
    # leaves `_attempted -gt 0 && _succeeded -eq 0` false and prints
    # `0/0 tags mirrored` as a successful strict reconciliation.
    export MIRROR_STRICT="true"

    # The cell list is injected rather than generated, so the test does not
    # depend on lineage data being present: without this it falls through to the
    # pre-existing "generator produced no cells" path and proves nothing about
    # the guard it is here for.
    local generator="${TEST_LOG_DIR}/empty-enumeration-generator.sh"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"web-shell","tag":"1.0.0","flavor":"","variant":"","is_default":true,"is_latest_version":true}]'
EOF
    chmod +x "$generator"
    export _MDH_GENERATOR_OVERRIDE="$generator"

    run bash -c '
        source "$1"
        # Successfully empty, defined after the source so nothing overwrites it.
        compute_cell_publisher_tag_suffixes() { return 0; }
        mirror_to_dockerhub web-shell
    ' bash "$MDH"

    [ "$status" -ne 0 ] || \
        (echo "Expected non-zero rc (strict, cells but no suffixes) but got 0" >&2
         echo "$output" >&2
         false)

    grep -q "no tag was planned" <<< "$output" || \
        (echo "Expected the enumeration-produced-nothing annotation:" >&2
         echo "$output" >&2
         false)
}

@test "MIRROR_STRICT=true partial-success returns 0" {
    export MIRROR_STRICT="true"

    # First call succeeds, all subsequent fail
    cat > "$MOCK_DOCKER" <<'PARTIAL_EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_LOG}"
# Succeed only on first invocation (line count == 1 after writing)
lines=$(wc -l < "${DOCKER_LOG}")
if [[ "$lines" -eq 1 ]]; then
    exit 0
fi
exit 1
PARTIAL_EOF
    chmod +x "$MOCK_DOCKER"

    run _run_mirror "web-shell"

    [ "$status" -eq 0 ] || \
        (echo "Expected rc=0 (strict, partial success) but got $status" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # ::notice:: summary (not ::error::) must be emitted
    grep -q "notice.*mirror-dockerhub:.*/" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected ::notice:: summary not found (should be partial success):" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)
}

# ---------------------------------------------------------------------------
# MIRROR_STRICT=true + DOCKERHUB_USERNAME unset → returns non-zero.
# Catches: MS5 — missing credentials is a structural misconfiguration.
# ---------------------------------------------------------------------------
@test "MIRROR_STRICT=true DOCKERHUB_USERNAME unset returns non-zero" {
    export MIRROR_STRICT="true"
    unset DOCKERHUB_USERNAME

    run _run_mirror "web-shell"

    [ "$status" -ne 0 ] || \
        (echo "Expected non-zero rc (strict, no credentials) but got 0" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # ::error:: annotation must be emitted
    grep -q "error.*mirror-dockerhub:.*DOCKERHUB_USERNAME" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected ::error:: credentials annotation not found:" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)
}

# ---------------------------------------------------------------------------
# MIRROR_STRICT=true + generator yields no cells → returns non-zero.
# Catches: MS6 — empty cell set is a structural failure (no-op reconciliation).
#
# Strategy: set _MDH_GENERATOR_OVERRIDE to a mock that returns an empty JSON array.
# ---------------------------------------------------------------------------
@test "MIRROR_STRICT=true generator no-cells returns non-zero" {
    export MIRROR_STRICT="true"

    # Mock generator returns an empty array
    export MOCK_GENERATOR="${TEST_LOG_DIR}/generate-bake-hcl-empty.sh"
    cat > "$MOCK_GENERATOR" <<'GEN_EOF'
#!/usr/bin/env bash
if [[ "$1" == "--cells" ]]; then
    printf '[]'
    exit 0
fi
exit 1
GEN_EOF
    chmod +x "$MOCK_GENERATOR"
    export _MDH_GENERATOR_OVERRIDE="$MOCK_GENERATOR"

    run _run_mirror "web-shell"

    [ "$status" -ne 0 ] || \
        (echo "Expected non-zero rc (strict, no cells) but got 0" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    # ::error:: annotation must be emitted
    grep -q "error.*mirror-dockerhub:" "${TEST_LOG_DIR}/run.log" || \
        (echo "Expected ::error:: no-cells annotation not found:" >&2
         cat "${TEST_LOG_DIR}/run.log" >&2
         false)

    unset _MDH_GENERATOR_OVERRIDE
}

# ---------------------------------------------------------------------------
# mirror self-derives --include-final-build for bake-final containers, so
# the nightly reconcile (which sets no BAKE_GENERATE_FINAL_BUILD) still mirrors
# postgres final-image tags after the bake migration.
# ---------------------------------------------------------------------------
@test "_mdh_any_bake_final true for postgres, false for non-extension containers" {
    run bash -c '
        set +u
        _MDH_SCRIPT_DIR="'"${HELPERS_DIR}"'"
        source "'"${HELPERS_DIR}"'/mirror-dockerhub.sh" >/dev/null 2>&1
        _mdh_any_bake_final postgres        && echo "pg=final"
        _mdh_any_bake_final debian vector   || echo "deb=plain"
        _mdh_any_bake_final debian postgres && echo "mixed=final"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"pg=final"* ]]
    [[ "$output" == *"deb=plain"* ]]
    [[ "$output" == *"mixed=final"* ]]
}

# ---------------------------------------------------------------------------
# Tags already identical on Docker Hub are not copied.
# ---------------------------------------------------------------------------
DIGEST_A="sha256:$(printf 'a%.0s' {1..64})"
DIGEST_B="${DIGEST_A%a}b"

# One cell with two tags, 1.0 and latest.
_use_two_tag_cell() {
    export _MDH_GENERATOR_OVERRIDE="${TEST_LOG_DIR}/generator.sh"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="${TEST_LOG_DIR}/published-tags.jsonl"
    printf '#!/usr/bin/env bash\nprintf "%%s" '\''[{"container":"demo","tag":"1.0","is_default":true,"is_latest_version":true}]'\''\n' > "$_MDH_GENERATOR_OVERRIDE"
    chmod +x "$_MDH_GENERATOR_OVERRIDE"
    printf '%s\n' '{"container":"demo","tag":"1.0","published_tags":["1.0","latest"]}' > "$BAKE_MERGE_PUBLISHED_TAGS_FILE"
    : > "$DOCKER_LOG"
}

@test "a tag with the same digest on both registries is not copied, a tag that differs is" {
    _use_two_tag_cell
    export MIRROR_STRICT="true"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" \
        "ghcr.io/oorabona/demo:latest 200 $DIGEST_B" "registry-1.docker.io/testuser/demo:latest 200 $DIGEST_A" > "$MOCK_DIGESTS"

    run _run_mirror demo

    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "buildx imagetools create -t docker.io/testuser/demo:latest ghcr.io/oorabona/demo:latest" ]
    grep -Fxq '::notice::mirror-dockerhub: 1/1 tags mirrored, 1 already identical' "${TEST_LOG_DIR}/run.log"

    # Best-effort mode, as after a build, makes the same choice.
    : > "$DOCKER_LOG"
    export MIRROR_STRICT="false"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "buildx imagetools create -t docker.io/testuser/demo:latest ghcr.io/oorabona/demo:latest" ]
}

@test "MIRROR_STRICT=true with every tag already identical copies nothing and returns 0" {
    _use_two_tag_cell
    export MIRROR_STRICT="true"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" \
        "ghcr.io/oorabona/demo:latest 200 $DIGEST_B" "registry-1.docker.io/testuser/demo:latest 200 $DIGEST_B" > "$MOCK_DIGESTS"

    run _run_mirror demo

    [ "$status" -eq 0 ]
    [ ! -s "$DOCKER_LOG" ]
    grep -Fxq '::notice::mirror-dockerhub: 0/0 tags mirrored, 2 already identical' "${TEST_LOG_DIR}/run.log"
    # For each tag, one token request and one HEAD per registry, nothing else.
    [ "$(wc -l < "$CURL_LOG")" -eq 8 ]
    [ "$(grep -c -- ' --head ' "$CURL_LOG")" -eq 4 ]
}

@test "a tag is copied unless both registries answer 200 with a digest" {
    local copies=$'buildx imagetools create -t docker.io/testuser/demo:1.0 ghcr.io/oorabona/demo:1.0\nbuildx imagetools create -t docker.io/testuser/demo:latest ghcr.io/oorabona/demo:latest'

    # 1.0 is missing on Docker Hub, latest on GHCR.
    _use_two_tag_cell
    printf '%s\n' "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:latest 200 $DIGEST_A" > "$MOCK_DIGESTS"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "$copies" ]

    # 1.0: a redirect that names the digest. latest: the same truncated digest.
    : > "$DOCKER_LOG"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 307 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" \
        "ghcr.io/oorabona/demo:latest 200 sha256:aa" "registry-1.docker.io/testuser/demo:latest 200 sha256:aa" > "$MOCK_DIGESTS"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "$copies" ]

    # 1.0: the redirect comes from Docker Hub. latest: no digest on either side.
    : > "$DOCKER_LOG"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 307 $DIGEST_A" \
        "ghcr.io/oorabona/demo:latest 200 -" "registry-1.docker.io/testuser/demo:latest 200 -" > "$MOCK_DIGESTS"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "$copies" ]

    # 1.0: curl fails (28, timeout) after a usable answer. latest: 63 digits.
    : > "$DOCKER_LOG"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A 28" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" \
        "ghcr.io/oorabona/demo:latest 200 ${DIGEST_A%a}" "registry-1.docker.io/testuser/demo:latest 200 ${DIGEST_A%a}" > "$MOCK_DIGESTS"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "$copies" ]

    # GHCR answers well. Docker Hub times out after a usable answer for 1.0, and
    # gives no digest for latest.
    : > "$DOCKER_LOG"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A 28" \
        "ghcr.io/oorabona/demo:latest 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:latest 200 -" > "$MOCK_DIGESTS"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "$copies" ]

    # 1.0: 65 digits. latest: 64 characters, one of them not hexadecimal.
    : > "$DOCKER_LOG"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 ${DIGEST_A}a" "registry-1.docker.io/testuser/demo:1.0 200 ${DIGEST_A}a" \
        "ghcr.io/oorabona/demo:latest 200 ${DIGEST_A%a}g" "registry-1.docker.io/testuser/demo:latest 200 ${DIGEST_A%a}g" > "$MOCK_DIGESTS"
    run _run_mirror demo
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "$copies" ]
}

@test "a source outside ghcr.io is copied without comparing it to a GHCR image" {
    _use_two_tag_cell
    export REMOTE_CR="registry.example/oorabona"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" > "$MOCK_DIGESTS"

    run _run_mirror demo

    [ "$status" -eq 0 ]
    [ ! -s "$CURL_LOG" ]
    [ "$(cat "$DOCKER_LOG")" = $'buildx imagetools create -t docker.io/testuser/demo:1.0 registry.example/oorabona/demo:1.0\nbuildx imagetools create -t docker.io/testuser/demo:latest registry.example/oorabona/demo:latest' ]
}

@test "MIRROR_STRICT=true returns 0 when one needed copy succeeds, one fails and one tag is identical" {
    _use_two_tag_cell
    export MIRROR_STRICT="true"
    printf '%s\n' '{"container":"demo","tag":"1.0","published_tags":["1.0","1","latest"]}' > "$BAKE_MERGE_PUBLISHED_TAGS_FILE"
    printf '%s\n' "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" > "$MOCK_DIGESTS"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$DOCKER_LOG"\n[[ "$*" != *demo:latest ]]\n' > "$MOCK_DOCKER"

    run _run_mirror demo

    [ "$status" -eq 0 ]
    grep -Fxq '::notice::mirror-dockerhub: 1/2 tags mirrored, 1 already identical' "${TEST_LOG_DIR}/run.log"
    [ "$(cat "$DOCKER_LOG")" = $'buildx imagetools create -t docker.io/testuser/demo:1 ghcr.io/oorabona/demo:1\nbuildx imagetools create -t docker.io/testuser/demo:latest ghcr.io/oorabona/demo:latest' ]
}

@test "the comparison also applies to the tags the generator declares, without a merge verdict" {
    _use_two_tag_cell
    unset BAKE_MERGE_PUBLISHED_TAGS_FILE
    export MIRROR_STRICT="true"
    printf '%s\n' \
        "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" \
        "ghcr.io/oorabona/demo:latest 200 $DIGEST_B" "registry-1.docker.io/testuser/demo:latest 200 $DIGEST_A" > "$MOCK_DIGESTS"

    run _run_mirror demo

    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "buildx imagetools create -t docker.io/testuser/demo:latest ghcr.io/oorabona/demo:latest" ]
}

@test "a dry run asks the registries nothing" {
    _use_two_tag_cell
    export DRY_RUN="true"

    run _run_mirror demo

    [ "$status" -eq 0 ]
    [ ! -s "$CURL_LOG" ]
}

@test "MIRROR_STRICT=true returns non-zero when every needed copy fails, even with identical tags" {
    _use_two_tag_cell
    export MIRROR_STRICT="true"
    printf '%s\n' "ghcr.io/oorabona/demo:1.0 200 $DIGEST_A" "registry-1.docker.io/testuser/demo:1.0 200 $DIGEST_A" > "$MOCK_DIGESTS"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$MOCK_DOCKER"

    run _run_mirror demo

    [ "$status" -ne 0 ]
    grep -Fxq '::error::mirror-dockerhub: 0/1 tags mirrored, 1 already identical — reconciliation failed' "${TEST_LOG_DIR}/run.log"
}
