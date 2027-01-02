#!/usr/bin/env bats
# Unit tests for scripts/bake-merge-manifests.sh — ADR-013 R3 slice
#
# Mutation guards:
#   Emit only versioned ref (omit :latest) → default variant misses rolling tag
#   Include single-arch fallback path → strict guard violated
#   Pass only -amd64 or only -arm64 → merge source always lists both arches
#   Cell set diverges from generator bake mode → parity assertion fails
#   Publish :latest for non-latest retained cell → retained version clobbers :latest (F2)
#   Emit a docker.io ref → GHCR-only contract violated (egress-containment ADR-013)
#   Route rolling alias by flavor → github-runner debian-trixie-base and -dev collide (FIX F)
#   Skip duplicate-ref guard → silent manifest corruption on variant.yaml mistakes (FIX F guard)
#   Suppress DRY-RUN stdout → documented dry-run contract unmet (FIX H)
#   Allow --all-retained flag in containers input → multi-version bake with single-version artifact (FIX I)

load "../test_helper"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Create a mock docker script that records every write to a log file.
# DOCKER_LOG is set to the log file path. A tag has the digest written in
# $REGISTRY/<reference with / as _>, or one computed from the reference; a file
# that is there but empty is a tag that cannot be read.
_setup_docker_mock() {
    export DOCKER_LOG="${TEST_TEMP_DIR}/docker-calls.log"
    touch "$DOCKER_LOG"
    cat > "${TEST_TEMP_DIR}/bin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1 $2 $3 $4 $5" == "buildx imagetools inspect --format {{json .Manifest}}" ]]; then
    file="${REGISTRY}/${6//\//_}"
    if [[ -f "$file" ]]; then
        [[ -s "$file" ]] || { echo "unauthorized" >&2; exit 1; }
        jq -cn --rawfile digest "$file" '{digest: $digest}'
    else
        printf '{"digest":"sha256:%s"}\n' "$(printf '%s' "$6" | sha256sum | cut -d' ' -f1)"
    fi
    exit 0
fi
# The version declared by an image, by its whole reference; a moving tag has none.
if [[ "$1 $2 $3 $4 $5" == "buildx imagetools inspect --format {{json .Image}}" ]]; then
    version=$(cat "${REGISTRY}/version-${6//\//_}") || exit 1
    printf '{"config":{"Env":["PG_VERSION=%s"]}}\n' "$version"
    exit 0
fi
# Append the full invocation to the log file (one space-joined line)
printf '%s\n' "$*" >> "${DOCKER_LOG}"
exit 0
MOCK
    printf '%s\n' '#!/bin/sh' 'exit 0' > "${TEST_TEMP_DIR}/bin/sleep"
    chmod +x "${TEST_TEMP_DIR}/bin/docker" "${TEST_TEMP_DIR}/bin/sleep"
    export REGISTRY="${TEST_TEMP_DIR}/registry"
    mkdir -p "$REGISTRY"
    export DOCKER="${TEST_TEMP_DIR}/bin/docker"
    export PATH="${TEST_TEMP_DIR}/bin:$PATH"
}

setup() {
    export PROJECT_ROOT
    export HELPERS_DIR
    export _DEPGRAPH_LINEAGE_DIR=/nonexistent
    export GITHUB_ACTIONS=""
    setup_temp_dir
    mkdir -p "${TEST_TEMP_DIR}/bin"
    _setup_docker_mock
    unset BAKE_MERGE_PUBLISHED_TAGS_FILE BAKE_MERGE_RECEIPT_DIR BAKE_TESTED_AMD64 BAKE_TESTED_ARM64 DRY_RUN
    unset GITHUB_RUN_ATTEMPT GITHUB_REF GITHUB_SHA GITHUB_SERVER_URL GITHUB_REPOSITORY
}

# _digest_of <reference>: the digest the mock gives to a tag that has no file.
_digest_of() {
    printf 'sha256:%s' "$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)"
}

# _pass <container>:<tag>...: both lists of tested images, with the present
# digests of the two architecture tags.
_pass() {
    local arch cell entries
    for arch in amd64 arm64; do
        entries=()
        for cell in "$@"; do
            entries+=("$(_entry "$cell" "$(_digest_of "ghcr.io/oorabona/${cell}-${arch}")")")
        done
        export "BAKE_TESTED_${arch^^}=$(printf '%s\n' "${entries[@]}" | jq -cs .)"
    done
}

# _entry <container>:<tag> <digest>
_entry() {
    jq -cn --arg container "${1%%:*}" --arg tag "${1#*:}" --arg digest "$2" \
        '{container: $container, tag: $tag, version: "1", variant: "", flavor: "", digest: $digest}'
}

teardown() {
    teardown_temp_dir
}

# Run the merge script with the mock DOCKER
_run_merge() {
    local cells
    cells=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" --cells "$@" 2>/dev/null \
        | jq -r '.[] | "\(.container):\(.tag)"')
    # shellcheck disable=SC2086 # one word per cell
    _pass $cells
    run bash "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh" "$@"
}

receipt_path_for_pair() {
    local container="$1" tag="$2" digest
    digest=$(printf '%s\0%s' "$container" "$tag" | sha256sum)
    digest="${digest%%[[:space:]]*}"
    printf 'bake-merge-%s.json' "$digest"
}

_set_postgres_inspect_mock() {
    local image="ghcr.io/oorabona/postgres:16-alpine-vector"
    printf '%s\n' "$1" > "${REGISTRY}/version-ghcr.io_oorabona_postgres@$(_digest_of "${image}-amd64")"
    printf '%s\n' "$2" > "${REGISTRY}/version-ghcr.io_oorabona_postgres@$(_digest_of "${image}-arm64")"
}

@test "postgres retained bake cell publishes its PG_VERSION-verified precise alias" {
    _set_postgres_inspect_mock "16.13" "16.13"
    export BAKE_MERGE_PUBLISHED_TAGS_FILE="${TEST_TEMP_DIR}/published-tags.jsonl"

    _call_merge_cell "postgres" "16-alpine-vector" "vector" "false" \
        "ghcr.io/oorabona/postgres:16-alpine-vector" "false" "vector" "linux" "16" "16.13-alpine"

    [ "$status" -eq 0 ]
    local create_line
    create_line=$(grep 'imagetools create' "$DOCKER_LOG")
    [[ "$create_line" == *"ghcr.io/oorabona/postgres:16-alpine-vector"* ]]
    [[ "$create_line" == *"ghcr.io/oorabona/postgres:16.13-alpine-vector"* ]]
    [[ "$create_line" != *"ghcr.io/oorabona/postgres:latest"* ]]
    [ "$(jq -r '.published_tags | join(",")' "$BAKE_MERGE_PUBLISHED_TAGS_FILE")" = "16-alpine-vector,16.13-alpine-vector" ]
}

@test "postgres PG_VERSION disagreement warns and skips only the precise alias" {
    _set_postgres_inspect_mock "16.13" "16.14"

    _call_merge_cell "postgres" "16-alpine-vector" "vector" "false" \
        "ghcr.io/oorabona/postgres:16-alpine-vector" "false" "vector" "linux" "16" "16.13-alpine"

    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::Skipping precise Postgres alias"* ]]
    local create_line
    create_line=$(grep 'imagetools create' "$DOCKER_LOG")
    [[ "$create_line" == *"ghcr.io/oorabona/postgres:16-alpine-vector"* ]]
    [[ "$create_line" != *"16.13-alpine-vector"* ]]
}

@test "postgres PG_VERSION must equal FULL_VERSION's numeric part" {
    _set_postgres_inspect_mock "16.13" "16.13"

    _call_merge_cell "postgres" "16-alpine-vector" "vector" "false" \
        "ghcr.io/oorabona/postgres:16-alpine-vector" "false" "vector" "linux" "16" "16.14-alpine"

    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::Skipping precise Postgres alias"* ]]
    local create_line
    create_line=$(grep 'imagetools create' "$DOCKER_LOG")
    [[ "$create_line" == *"ghcr.io/oorabona/postgres:16-alpine-vector"* ]]
    [[ "$create_line" != *"16.14-alpine-vector"* ]]
}

@test "cell without full_version keeps its existing merge refs" {
    _call_merge_cell "postgres" "16-alpine-vector" "vector" "false" \
        "ghcr.io/oorabona/postgres:16-alpine-vector" "false" "vector" "linux" "16" ""

    [ "$status" -eq 0 ]
    local create_line
    create_line=$(grep 'imagetools create' "$DOCKER_LOG")
    [[ "$create_line" == *"ghcr.io/oorabona/postgres:16-alpine-vector"* ]]
    [[ "$create_line" != *"16.13-alpine-vector"* ]]
}

@test "duplicate preflight includes the admitted postgres precise alias" {
    local generator caller
    generator="${TEST_TEMP_DIR}/bin/generate-bake-hcl.sh"
    caller="${TEST_TEMP_DIR}/precise-duplicate-caller.sh"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[
  {"container":"postgres","tag":"16-alpine-vector","flavor":"vector","variant":"vector","is_default":false,"is_latest_version":false,"os":"linux","matrix_version":"16","full_version":"16.13-alpine","intermediate_ref":"ghcr.io/oorabona/postgres:16-alpine-vector"},
  {"container":"postgres","tag":"16.13-alpine-vector","flavor":"vector","variant":"vector","is_default":false,"is_latest_version":false,"os":"linux","matrix_version":"16.13","full_version":"","intermediate_ref":"ghcr.io/oorabona/postgres:16.13-alpine-vector"}
]'
EOF
    cat > "$caller" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"
SCRIPT_DIR="${TEST_TEMP_DIR}/bin"
main postgres
EOF
    chmod +x "$generator" "$caller"

    run bash "$caller"

    [ "$status" -eq 1 ]
    [[ "$output" == *"Duplicate final ref detected"* ]]
    [[ "$output" == *"16.13-alpine-vector"* ]]
    [ ! -s "$DOCKER_LOG" ]
}

# ---------------------------------------------------------------------------
# default variant (is_default=true) → GHCR imagetools create carries
# both the versioned ref AND :latest.
# ---------------------------------------------------------------------------
@test "default variant GHCR merge includes both versioned and :latest refs" {
    _run_merge debian
    [ "$status" -eq 0 ]

    # Must have an imagetools create line for GHCR debian
    local ghcr_create_line
    ghcr_create_line=$(grep "imagetools create" "$DOCKER_LOG" \
        | grep "ghcr.io/oorabona/debian:" | head -1)
    [[ -n "$ghcr_create_line" ]]

    # The line must contain the versioned tag
    [[ "$ghcr_create_line" == *"ghcr.io/oorabona/debian:trixie"* ]]

    # The line must also contain :latest (rolling alias)
    [[ "$ghcr_create_line" == *"ghcr.io/oorabona/debian:latest"* ]]
}

# ---------------------------------------------------------------------------
# non-default flavored variant → GHCR line carries :latest-<flavor>
# NOT bare :latest.
# ---------------------------------------------------------------------------
@test "non-default flavored variant GHCR merge carries :latest-<flavor>, not bare :latest" {
    _run_merge web-shell
    [ "$status" -eq 0 ]

    # Find the alpine variant create line
    local alpine_line
    alpine_line=$(grep "imagetools create" "$DOCKER_LOG" \
        | grep "ghcr.io/oorabona/web-shell:.*alpine" \
        | grep "latest-alpine" | head -1)
    [[ -n "$alpine_line" ]]

    # Must NOT have bare :latest in that line
    [[ "$alpine_line" != *":latest "* ]] && [[ "$alpine_line" != *":latest	"* ]] && \
        [[ "$alpine_line" != *":latest-alpine"*":latest "* ]] || true

    # More precise: the line has :latest-alpine but no ghcr.io/oorabona/web-shell:latest
    # (bare :latest without a suffix)
    local bare_latest_count
    bare_latest_count=$(printf '%s\n' "$alpine_line" | \
        grep -oE 'ghcr\.io/oorabona/web-shell:latest( |$)' | wc -l)
    [ "$bare_latest_count" -eq 0 ]
}

# ---------------------------------------------------------------------------
# STRICT — both arch sources always present in every GHCR create call.
# Assert every "imagetools create" line that has a ghcr.io -t ref also
# passes the digests of both architectures.
# ---------------------------------------------------------------------------
@test "strict — every GHCR imagetools create call lists two sources by digest" {
    _run_merge web-shell github-runner debian
    [ "$status" -eq 0 ]

    # Every imagetools create line that targets GHCR must end with both arch sources
    local line
    [ -s "$DOCKER_LOG" ]
    while IFS= read -r line; do
        [ "$(grep -oE '@sha256:[a-f0-9]{64}' <<< "$line" | wc -l)" -eq 2 ] || return 1
        [ "$(grep -oE '@sha256:[a-f0-9]{64}' <<< "$line" | sort -u | wc -l)" -eq 2 ] || return 1
    done < "$DOCKER_LOG"
}

# ---------------------------------------------------------------------------
# MM2 (no single-arch fallback path): assert there is no imagetools create
# line that lists ONLY -amd64 or ONLY -arm64 as its sole source for a
# rolling/latest-tagged publish (the strict guard).
# ---------------------------------------------------------------------------
@test "every line that publishes latest has two sources" {
    _run_merge debian web-shell
    [ "$status" -eq 0 ]

    # A line is "single-arch rolling" if it has -t *:latest* but only one
    # source digest.
    local line
    local bad=0 seen=0
    while IFS= read -r line; do
        [[ "$line" == *"imagetools create"* ]] || continue
        [[ "$line" == *":latest"* ]] || continue

        seen=$(( seen + 1 ))
        # Both must be present for any :latest rolling publish
        [ "$(grep -oE '@sha256:[a-f0-9]{64}' <<< "$line" | sort -u | wc -l)" -eq 2 ] || bad=$(( bad + 1 ))
    done < "$DOCKER_LOG"

    [ "$bad" -eq 0 ]
    [ "$seen" -gt 0 ]
}

# ---------------------------------------------------------------------------
# GHCR-only — no docker.io ref ever emitted.
# ADR-013 egress-containment: bake intermediates and final manifests are
# GHCR-only. DockerHub publish is handled by the existing auto-build.yaml.
# ---------------------------------------------------------------------------
@test "GHCR-only — no docker.io ref emitted for any container" {
    _run_merge debian web-shell
    [ "$status" -eq 0 ]

    local dh_count
    dh_count=$(grep "docker.io/" "$DOCKER_LOG" 2>/dev/null | wc -l | tr -d ' ')
    [ "$dh_count" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Cell-plan parity — the container/tag set from --cells matches the
# set that the merge script iterates (integration smoke).
# ---------------------------------------------------------------------------
@test "cell plan from --cells matches cells iterated by merge script for web-shell github-runner debian" {
    _run_merge web-shell github-runner debian
    [ "$status" -eq 0 ]

    # Collect cells from --cells mode
    local cells_json
    cells_json=$(bash "${PROJECT_ROOT}/scripts/generate-bake-hcl.sh" \
        --cells web-shell github-runner debian 2>/dev/null)

    local expected_count
    expected_count=$(jq 'length' <<< "$cells_json")

    # Each cell produces exactly one imagetools create call (GHCR-only)
    local actual_ghcr_calls
    actual_ghcr_calls=$(grep "imagetools create" "$DOCKER_LOG" 2>/dev/null | wc -l | tr -d ' ')

    [ "$actual_ghcr_calls" -eq "$expected_count" ]
}

# ---------------------------------------------------------------------------
# Helper: invoke _merge_cell from the merge script directly.
# We create a thin caller script that sources bake-merge-manifests.sh with
# BATS_MERGE_HELPER=1 so the main() guard suppresses execution, then calls
# _merge_cell with the supplied args.
# ---------------------------------------------------------------------------
_call_merge_cell() {
    # Args forwarded to _merge_cell: container tag flavor is_default intermediate_ref is_latest
    # bake-merge-manifests.sh guards main() with BASH_SOURCE[0]==$0, so sourcing it
    # is safe — main will not execute.
    local caller_script="${TEST_TEMP_DIR}/_call_merge_cell.sh"
    cat > "$caller_script" <<'CALLER'
#!/usr/bin/env bash
set -euo pipefail
# Source helpers (bake-merge-manifests.sh also sources them, harmless double-source).
source "${PROJECT_ROOT}/helpers/logging.sh"
source "${PROJECT_ROOT}/helpers/retry.sh"
source "${PROJECT_ROOT}/helpers/variant-utils.sh"
export _DEPGRAPH_LINEAGE_DIR=/nonexistent

# Source the merge script — main() will NOT run (BASH_SOURCE guard).
# shellcheck source=../../scripts/bake-merge-manifests.sh
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"

# Now _merge_cell is defined in scope — call it.
_merge_cell "$@"
CALLER
    chmod +x "$caller_script"
    _pass "$1:$2"
    run bash "$caller_script" "$@"
}

# ---------------------------------------------------------------------------
# F2 / MM7: retained non-latest cell must NOT publish :latest.
# Catches MG7: if the is_latest_version gate is missing, both trixie and
# bookworm would claim :latest, with the last-merged (older) version winning.
# ---------------------------------------------------------------------------
@test "F2 — retained non-latest cell publishes versioned ref only, not :latest" {
    export REMOTE_CR="ghcr.io/oorabona"

    _call_merge_cell "debian" "bookworm" "" "true" \
        "ghcr.io/oorabona/debian:bookworm" "false"
    [ "$status" -eq 0 ]

    # The docker mock log must have a create line with the versioned ref
    local create_line
    create_line=$(grep "imagetools create" "$DOCKER_LOG" | grep "ghcr.io/oorabona/debian:" | head -1)
    [[ -n "$create_line" ]]
    [[ "$create_line" == *"ghcr.io/oorabona/debian:bookworm"* ]]

    # Must NOT contain :latest (no rolling alias for non-latest cell)
    [[ "$create_line" != *"ghcr.io/oorabona/debian:latest"* ]]
}

@test "F2 — latest cell (is_latest_version=true) DOES publish :latest" {
    export REMOTE_CR="ghcr.io/oorabona"

    _call_merge_cell "debian" "trixie" "" "true" \
        "ghcr.io/oorabona/debian:trixie" "true"
    [ "$status" -eq 0 ]

    local create_line
    create_line=$(grep "imagetools create" "$DOCKER_LOG" | grep "ghcr.io/oorabona/debian:" | head -1)
    [[ -n "$create_line" ]]
    # Latest cell must include :latest rolling alias
    [[ "$create_line" == *"ghcr.io/oorabona/debian:latest"* ]]
}

@test "a Windows manifest merge requests only its assigned rolling refs" {
    export REMOTE_CR="ghcr.io/oorabona"

    # This non-default Windows cell deliberately has distinct variant and
    # flavor values.  The complete cell set therefore has three refs, while
    # this manifest publisher owns only the versioned and variant refs.
    local generator="${TEST_TEMP_DIR}/bin/generate-bake-hcl.sh"
    cat > "$generator" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '[{"container":"github-runner","tag":"2.337.0-windows-ltsc2022-dev","os":"windows","flavor":"windows-ltsc2022","variant":"windows-ltsc2022-dev","is_default":false,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/github-runner:2.337.0-windows-ltsc2022-dev"}]'
EOF
    chmod +x "$generator"

    # Source with main() suppressed, then direct the caller-facing main path
    # to the stubbed generator.  The Docker mock makes this a registry-free
    # dry run while preserving each requested -t ref in DOCKER_LOG.
    local caller_script="${TEST_TEMP_DIR}/_windows_manifest_caller.sh"
    cat > "$caller_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"
SCRIPT_DIR="${TEST_TEMP_DIR}/bin"
main github-runner
EOF
    chmod +x "$caller_script"

    _pass github-runner:2.337.0-windows-ltsc2022-dev
    run bash "$caller_script"

    [ "$status" -eq 0 ]
    local image="ghcr.io/oorabona/github-runner"
    local versioned_ref="${image}:2.337.0-windows-ltsc2022-dev"
    local variant_ref="${image}:latest-windows-ltsc2022-dev"
    local flavor_ref="${image}:latest-windows-ltsc2022"

    grep -Fq -- "-t ${versioned_ref}" "$DOCKER_LOG" || {
        echo "Expected Windows manifest merge to request versioned ref ${versioned_ref}" >&2
        cat "$DOCKER_LOG" >&2
        false
    }
    grep -Fq -- "-t ${variant_ref}" "$DOCKER_LOG" || {
        echo "Expected Windows manifest merge to request variant ref ${variant_ref}" >&2
        cat "$DOCKER_LOG" >&2
        false
    }
    local escaped_flavor_ref="${flavor_ref//./\\.}"
    if grep -Eq -- "-t ${escaped_flavor_ref}( |$)" "$DOCKER_LOG"; then
        echo "Windows manifest merge must never request flavor ref ${flavor_ref}" >&2
        cat "$DOCKER_LOG" >&2
        return 1
    fi
}

# ---------------------------------------------------------------------------
# FIX F / MM9: github-runner dry-run merge emits distinct rolling aliases.
# debian-trixie-base and debian-trixie-dev must NOT share latest-debian-trixie.
# ---------------------------------------------------------------------------
@test "FIX F — github-runner merge emits latest-debian-trixie-base AND latest-debian-trixie-dev (distinct, no collision)" {
    export REMOTE_CR="ghcr.io/oorabona"
    _run_merge github-runner
    [ "$status" -eq 0 ]

    local all_create_lines
    all_create_lines=$(grep "imagetools create" "$DOCKER_LOG" || true)

    # Both distinct rolling aliases must appear
    [[ "$all_create_lines" == *"ghcr.io/oorabona/github-runner:latest-debian-trixie-base"* ]]
    [[ "$all_create_lines" == *"ghcr.io/oorabona/github-runner:latest-debian-trixie-dev"* ]]

    # The ambiguous colliding alias must NOT appear (it was the pre-fix behavior)
    local collision_count
    collision_count=$(printf '%s\n' "$all_create_lines" | \
        grep -c 'ghcr\.io/oorabona/github-runner:latest-debian-trixie"' || true)
    [ "$collision_count" -eq 0 ]
}

# ---------------------------------------------------------------------------
# FIX F guard / MM10: duplicate-final-ref guard aborts on collision.
# Provide a mock generate-bake-hcl.sh that outputs a dup-ref cell plan, then
# invoke the real bake-merge-manifests.sh main() via a sourced caller.
# ---------------------------------------------------------------------------
@test "FIX F guard — merge aborts with error when two cells map to the same final ref" {
    export REMOTE_CR="ghcr.io/oorabona"

    # -----------------------------------------------------------------------
    # Mock generate-bake-hcl.sh: always output a two-cell plan where both
    # cells share the same variant → same :latest-alpine final ref.
    # -----------------------------------------------------------------------
    local mock_gen="${TEST_TEMP_DIR}/bin/generate-bake-hcl.sh"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'printf '"'"'[{"container":"debian","tag":"trixie","flavor":"alpine","variant":"alpine","is_default":false,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/debian:trixie"},{"container":"debian","tag":"bookworm","flavor":"alpine","variant":"alpine","is_default":false,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/debian:bookworm"}]\n'"'"'\n'
    } > "$mock_gen"
    chmod +x "$mock_gen"

    # -----------------------------------------------------------------------
    # Caller script: source the real merge script (main() guarded by BASH_SOURCE)
    # then call main() with PATH prepended so generate-bake-hcl.sh resolves to mock.
    # -----------------------------------------------------------------------
    local caller_script="${TEST_TEMP_DIR}/_dup_caller.sh"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'set -euo pipefail\n'
        printf 'source "${PROJECT_ROOT}/helpers/logging.sh"\n'
        printf 'source "${PROJECT_ROOT}/helpers/retry.sh"\n'
        printf 'source "${PROJECT_ROOT}/helpers/variant-utils.sh"\n'
        printf 'export _DEPGRAPH_LINEAGE_DIR=/nonexistent\n'
        printf '# source the merge script (BASH_SOURCE guard suppresses main execution)\n'
        printf 'source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"\n'
        printf '# Override SCRIPT_DIR so the sourced main() finds the mock generator\n'
        printf 'SCRIPT_DIR="${TEST_TEMP_DIR}/bin"\n'
        printf 'main\n'
    } > "$caller_script"
    chmod +x "$caller_script"

    run bash "$caller_script"

    # The guard must fire: exit non-zero
    [ "$status" -ne 0 ]
    # Error message in combined output (bats run captures stdout+stderr)
    [[ "$output" == *"Duplicate final ref"* ]]
}

@test "partial merge failure emits exactly the earlier successful cell receipt" {
    export REMOTE_CR="ghcr.io/oorabona"
    export BAKE_MERGE_RECEIPT_DIR="${TEST_TEMP_DIR}/receipts"
    local mock_gen="${TEST_TEMP_DIR}/bin/generate-bake-hcl.sh"
    printf '%s\n' '#!/usr/bin/env bash' \
        'printf '\''[{"container":"debian","tag":"trixie","flavor":"","variant":"","is_default":true,"is_latest_version":true,"intermediate_ref":"ghcr.io/oorabona/debian:trixie"},{"container":"debian","tag":"bookworm","flavor":"","variant":"","is_default":true,"is_latest_version":false,"intermediate_ref":"ghcr.io/oorabona/debian:bookworm"}]\n'\''' > "$mock_gen"
    chmod +x "$mock_gen"
    sed -i 's/^exit 0$/[[ "$*" != *":bookworm "* ]]/' "${TEST_TEMP_DIR}/bin/docker"
    _pass debian:trixie debian:bookworm

    local caller_script="${TEST_TEMP_DIR}/_partial_merge_caller.sh"
    cat > "$caller_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"
SCRIPT_DIR="${TEST_TEMP_DIR}/bin"
main
EOF
    chmod +x "$caller_script"

    run bash "$caller_script"

    [ "$status" -ne 0 ] || return 1
    [ "$(find "$BAKE_MERGE_RECEIPT_DIR" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')" -eq 1 ] || return 1
    local successful_receipt failed_receipt
    successful_receipt=$(receipt_path_for_pair debian trixie)
    failed_receipt=$(receipt_path_for_pair debian bookworm)
    [ "$(jq -r '.container + ":" + .tag' "$BAKE_MERGE_RECEIPT_DIR/$successful_receipt")" = 'debian:trixie' ] || return 1
    [ ! -e "$BAKE_MERGE_RECEIPT_DIR/$failed_receipt" ] || return 1
}

@test "merge receipts use distinct exact NUL-delimited-pair digests" {
    export BAKE_MERGE_RECEIPT_DIR="${TEST_TEMP_DIR}/receipts"
    local first_receipt second_receipt
    first_receipt=$(receipt_path_for_pair 'a-b' 'c')
    second_receipt=$(receipt_path_for_pair 'a' 'b-c')
    [ "$first_receipt" != "$second_receipt" ] || return 1

    run bash -c 'source "$1"; _emit_merge_receipt "a-b" "c"; _emit_merge_receipt "a" "b-c"' \
        _ "$PROJECT_ROOT/scripts/bake-merge-manifests.sh"

    [ "$status" -eq 0 ] || return 1
    [ -f "$BAKE_MERGE_RECEIPT_DIR/$first_receipt" ] || return 1
    [ -f "$BAKE_MERGE_RECEIPT_DIR/$second_receipt" ] || return 1
    [ "$(jq -r '.container + ":" + .tag' "$BAKE_MERGE_RECEIPT_DIR/$first_receipt")" = 'a-b:c' ] || return 1
    [ "$(jq -r '.container + ":" + .tag' "$BAKE_MERGE_RECEIPT_DIR/$second_receipt")" = 'a:b-c' ] || return 1
}

@test "merge receipt stages and publishes a relative destination under -dir" {
    local receipt_dir="-dir/receipts"

    run env BAKE_MERGE_RECEIPT_DIR="$receipt_dir" bash -c 'source "$2" && cd "$1" && _emit_merge_receipt debian trixie' \
        _ "$TEST_TEMP_DIR" "$PROJECT_ROOT/scripts/bake-merge-manifests.sh"

    [ "$status" -eq 0 ] || return 1
    [ "$(find "$TEST_TEMP_DIR/$receipt_dir" -maxdepth 1 -name 'bake-merge-*.json' | wc -l | tr -d ' ')" -eq 1 ] || return 1
}

@test "short suffix enumeration refuses a cell before any manifest publish [catches partial GHCR publish]" {
    local caller_script="${TEST_TEMP_DIR}/_short_cell_caller.sh"
    cat > "$caller_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"
compute_cell_publisher_tag_suffixes() { printf 'partial\n'; return 1; }
_merge_cell debian trixie '' true ghcr.io/oorabona/debian:trixie true
EOF
    chmod +x "$caller_script"
    _pass debian:trixie

    run bash "$caller_script"

    [ "$status" -ne 0 ]
    [[ "$output" == *"Could not enumerate all GHCR refs"* ]]
    [ ! -s "$DOCKER_LOG" ]
}

@test "short suffix enumeration makes duplicate detection fail rather than report clean [catches incomplete detector]" {
    local mock_gen="${TEST_TEMP_DIR}/bin/generate-bake-hcl.sh"
    printf '%s\n' '#!/usr/bin/env bash' \
        'printf '\''[{"container":"debian","tag":"trixie","flavor":"","variant":"","is_default":true,"intermediate_ref":"ghcr.io/oorabona/debian:trixie"}]\n'\''' > "$mock_gen"
    chmod +x "$mock_gen"

    local caller_script="${TEST_TEMP_DIR}/_short_duplicate_caller.sh"
    cat > "$caller_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"
compute_cell_publisher_tag_suffixes() { printf 'partial\n'; return 1; }
SCRIPT_DIR="${TEST_TEMP_DIR}/bin"
main
EOF
    chmod +x "$caller_script"

    run bash "$caller_script"

    [ "$status" -ne 0 ]
    [[ "$output" == *"Could not enumerate all final refs for duplicate detection"* ]]
    [ ! -s "$DOCKER_LOG" ]
}

@test "empty successful suffix enumeration still triggers the no-GHCR-refs guard" {
    local caller_script="${TEST_TEMP_DIR}/_empty_cell_caller.sh"
    cat > "$caller_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh"
compute_cell_publisher_tag_suffixes() { return 0; }
_merge_cell debian trixie '' true ghcr.io/oorabona/debian:trixie true
EOF
    chmod +x "$caller_script"
    _pass debian:trixie

    run bash "$caller_script"

    [ "$status" -ne 0 ]
    [[ "$output" == *"No GHCR refs computed"* ]]
    [ ! -s "$DOCKER_LOG" ]
}

# ---------------------------------------------------------------------------
# FIX H / MM11: DRY_RUN=true emits command to stdout and does NOT execute.
# Catches MM11: if the dry-run branch is removed, the command is captured
# into err_output and never shown — the documented contract is broken.
# ---------------------------------------------------------------------------
@test "FIX H — DRY_RUN=true emits imagetools create command visibly and exits 0" {
    export REMOTE_CR="ghcr.io/oorabona"
    export DRY_RUN="true"
    export BAKE_MERGE_RECEIPT_DIR="${TEST_TEMP_DIR}/dry-run-receipts"

    # Use _call_merge_cell so we can assert on its stdout
    _call_merge_cell "debian" "trixie" "" "true" \
        "ghcr.io/oorabona/debian:trixie" "true" ""
    [ "$status" -eq 0 ]
    [ ! -e "$BAKE_MERGE_RECEIPT_DIR" ]

    # The DRY-RUN line must be visible on stdout (captured in $output by bats run)
    [[ "$output" == *"DRY-RUN: docker buildx imagetools create"* ]]

    # Must reference both arch source refs
    [[ "$output" == *"ghcr.io/oorabona/debian:trixie-amd64"* ]]
    [[ "$output" == *"ghcr.io/oorabona/debian:trixie-arm64"* ]]

    # The docker mock log must be EMPTY — DRY_RUN returns before the real call
    local mock_calls
    mock_calls=$(wc -l < "$DOCKER_LOG" | tr -d ' ')
    [ "$mock_calls" -eq 0 ]
}

# ---------------------------------------------------------------------------
# FIX I / MM12: containers input validation rejects flag tokens.
# FIX N: guard upgraded to set -f + anchored grep -qE pattern.
# The guard logic is extracted and tested as a bash fragment.
# ---------------------------------------------------------------------------

# Helper: run the FIX N input-validation guard with a given CONTAINERS value.
# Exits 0 when all tokens are valid bare names matching [a-z0-9][a-z0-9._-]*,
# non-zero when any token fails the pattern (e.g. '--all-retained', 'foo*').
_run_containers_guard() {
    local containers_value="$1"
    local guard_script="${TEST_TEMP_DIR}/_containers_guard.sh"
    # Write guard script using a temp variable to avoid quoting hell.
    local escaped_containers
    escaped_containers=$(printf '%q' "$containers_value")
    printf '#!/usr/bin/env bash\nset -euo pipefail\nCONTAINERS=%s\nset -f\nfor _c in ${CONTAINERS}; do\n  if ! printf '"'"'%%s'"'"' "$_c" | grep -qE '"'"'^[a-z0-9][a-z0-9._-]*$'"'"'; then\n    echo "::error::invalid container token ${_c}"; exit 1\n  fi\ndone\nset +f\nprintf '"'"'OK\\n'"'"'\n' \
        "$escaped_containers" > "$guard_script"
    chmod +x "$guard_script"
    run bash "$guard_script"
}

@test "FIX I/N — containers guard rejects --all-retained flag injection" {
    _run_containers_guard "--all-retained github-runner"
    [ "$status" -ne 0 ]
    [[ "$output" == *"invalid container token"* ]]
    [[ "$output" == *"--all-retained"* ]]
}

@test "FIX N — containers guard rejects glob pattern (foo*)" {
    _run_containers_guard "foo*"
    [ "$status" -ne 0 ]
    [[ "$output" == *"invalid container token"* ]]
    [[ "$output" == *"foo"* ]]
}

@test "FIX I/N — containers guard accepts valid bare container names" {
    _run_containers_guard "github-runner debian"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"* ]]
}

# ---------------------------------------------------------------------------
# FIX U: quoted $DOCKER — single-word mock path must still be invoked correctly.
# The real merge path uses "$DOCKER" (quoted); verify the mock receives the
# expected arguments and the merge succeeds (no word-splitting regression).
# ---------------------------------------------------------------------------

@test "FIX U — quoted \$DOCKER invokes mock correctly with expected imagetools args" {
    _run_merge debian
    [ "$status" -eq 0 ]

    # The docker log must have at least one imagetools create invocation
    local create_count
    create_count=$(grep -c "imagetools create" "$DOCKER_LOG" || true)
    [ "$create_count" -gt 0 ]

    # Every logged line must have the buildx subcommand and the create action
    local bad_lines
    bad_lines=$(grep "imagetools" "$DOCKER_LOG" | grep -vc "imagetools create" || true)
    [ "$bad_lines" -eq 0 ]

    # The args must include at least one -t ref and both arch sources
    local log_line
    log_line=$(grep "imagetools create" "$DOCKER_LOG" | head -1)
    [[ "$log_line" == *"-t "* ]]
    [ "$(grep -oE '@sha256:[a-f0-9]{64}' <<< "$log_line" | sort -u | wc -l)" -eq 2 ]
}

# ---------------------------------------------------------------------------
# Only tested digests are published. These tests run the script by its command
# line in a copy of the checkout, whose generator plans the cells given here.
#
# Every architecture tag of the mock registry points to the digests A (amd64) and
# B (arm64) unless a test says otherwise.
# ---------------------------------------------------------------------------
A="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
B="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
C="sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

# _plan <container>:<tag>...: the cells of the run; the tag "1" is the latest version.
_plan() {
    REPO="${TEST_TEMP_DIR}/repo"
    mkdir -p "$REPO/scripts"
    cp -r "${PROJECT_ROOT}/helpers" "$REPO/"
    cp "${PROJECT_ROOT}/scripts/bake-merge-manifests.sh" "$REPO/scripts/"
    printf '%s\n' "$@" | jq -Rc 'split(":") | {container: .[0], tag: .[1], variant: "", flavor: "", os: "linux",
        is_default: true, is_latest_version: (.[1] == "1"), matrix_version: .[1], full_version: "",
        intermediate_ref: "ghcr.io/oorabona/\(.[0]):\(.[1])"}' | jq -sc . > "$REPO/cells.json"
    printf '%s\n' '#!/bin/sh' 'cat "$(dirname "$0")/../cells.json"' > "$REPO/scripts/generate-bake-hcl.sh"
    chmod +x "$REPO/scripts/generate-bake-hcl.sh"
    local cell
    for cell in "$@"; do
        _tag_points_to "$cell-amd64" "$A"
        _tag_points_to "$cell-arm64" "$B"
    done
}

_tag_points_to() {
    printf '%s' "$2" > "${REGISTRY}/ghcr.io_oorabona_$1"
}

# _tested <amd64|arm64> <entry>...
_tested() {
    local name="BAKE_TESTED_${1^^}"
    shift
    export "$name=$(printf '%s\n' "$@" | jq -cs .)"
}

_merge() {
    : > "$DOCKER_LOG"
    run bash "$REPO/scripts/bake-merge-manifests.sh"
}

# The final tags written, one line per cell: "<container>:<tag>,<alias> <sources>"
_published() {
    sed -E 's/^buildx imagetools create//; s/ -t ghcr\.io\/oorabona\// +/g; s/ ghcr\.io\/oorabona\/[^@ ]*@sha256:(.)[a-f0-9]{63}/ \1/g; s/^ \+//; s/ \+/,/g' "$DOCKER_LOG"
}

@test "the final tags are written from the two tested digests" {
    local d
    d=$(_digest_of other)
    _plan app:1 app:2
    _tag_points_to app:2-amd64 "$C"
    _tag_points_to app:2-arm64 "$d"
    _tested amd64 "$(_entry app:1 "$A")" "$(_entry app:2 "$C")"
    _tested arm64 "$(_entry app:1 "$B")" "$(_entry app:2 "$d")"
    _merge
    [ "$status" -eq 0 ]
    [ "$(cat "$DOCKER_LOG")" = "\
buildx imagetools create -t ghcr.io/oorabona/app:1 -t ghcr.io/oorabona/app:latest ghcr.io/oorabona/app@$A ghcr.io/oorabona/app@$B
buildx imagetools create -t ghcr.io/oorabona/app:2 ghcr.io/oorabona/app@$C ghcr.io/oorabona/app@$d" ]
}

@test "the PostgreSQL version is read from the two tested digests" {
    local arm64_version expected
    _plan postgres:18-alpine
    jq -c '.[0].full_version = "18.4-alpine" | .[0].matrix_version = "18"' "$REPO/cells.json" > "$REPO/cells"
    mv "$REPO/cells" "$REPO/cells.json"
    _tested amd64 "$(_entry postgres:18-alpine "$A")"
    _tested arm64 "$(_entry postgres:18-alpine "$B")"
    echo 18.4 > "${REGISTRY}/version-ghcr.io_oorabona_postgres@$A"
    while read -r arm64_version expected; do
        echo "$arm64_version" > "${REGISTRY}/version-ghcr.io_oorabona_postgres@$B"
        _merge
        [ "$status" -eq 0 ]
        [ "$(_published)" = "$expected a b" ]
    done <<'EOF'
18.4 postgres:18-alpine,postgres:18.4-alpine
18.3 postgres:18-alpine
EOF
}

@test "a refused cell does not stop the next ones, and the run fails naming it" {
    _plan first:1 second:1
    _tested amd64 "$(_entry second:1 "$A")"
    _tested arm64 "$(_entry first:1 "$B")" "$(_entry second:1 "$B")"
    _merge
    [ "$status" -eq 1 ]
    [ "$(_published)" = "second:1,second:latest a b" ]
    [ "$(grep -F ' refused: ' <<< "$output")" = "::error::first:1 $(_untested amd64)" ]
}

@test "an image that passed is published when the image it is based on did not pass" {
    _plan parent:1 child:1
    jq -c '.[1].base_identity = {kind: "sibling_target", supplier: {container: "parent", version: "1", flavor: "",
        textual_ref: "target:parent_1", bake_target_id: "parent_1"}}' "$REPO/cells.json" > "$REPO/cells"
    mv "$REPO/cells" "$REPO/cells.json"
    _tested amd64 "$(_entry child:1 "$A")"
    _tested arm64 "$(_entry parent:1 "$B")" "$(_entry child:1 "$B")"
    _merge
    [ "$status" -eq 1 ]
    # The tags of the parent stay where they are.
    [ "$(_published)" = "child:1,child:latest a b" ]
    [ "$(grep -F ' refused: ' <<< "$output")" = "::error::parent:1 $(_untested amd64)" ]
}

# _untested <arch>: what the log says of an image without a usable entry in the list
# of an architecture, whatever the reason: it names the two logs and no cause.
_untested() {
    echo "refused: no usable entry in the list of tested images of $1. See the logs of the jobs \"Bake build ($1)\" and \"Test images ($1)\"."
}

# _refuses <the error>: "bad:1" is refused with it, "good:1" is published.
_refuses() {
    _merge
    [ "$status" -eq 1 ] || return 1
    [ "$(_published)" = "good:1,good:latest a b" ] || return 1
    [ "$(grep -F '::error::bad:1 ' <<< "$output")" = "::error::bad:1 $1" ]
}

@test "a cell without exactly one valid entry on each architecture is refused" {
    local good_a good_b upper
    upper="sha256:$(tr a-f A-F <<< "${A#sha256:}")"
    _plan bad:1 good:1
    good_a=$(_entry good:1 "$A") good_b=$(_entry good:1 "$B")

    # Tested on one architecture only.
    _tested amd64 "$good_a" "$(_entry bad:1 "$A")"
    _tested arm64 "$good_b"
    _refuses "$(_untested arm64)"
    _tested amd64 "$good_a"
    _tested arm64 "$good_b" "$(_entry bad:1 "$B")"
    _refuses "$(_untested amd64)"

    # The tag of another container, or another tag of the container.
    _tested amd64 "$good_a" "$(_entry other:1 "$A")"
    _refuses "$(_untested amd64)"
    _tested amd64 "$good_a" "$(_entry good:2 "$A")" "$(_entry bad:2 "$A")"
    _refuses "$(_untested amd64)"
    _tested amd64 "$good_a" "$(_entry other:1 "$A")" "$(_entry bad:2 "$A")"
    _refuses "$(_untested amd64)"

    # The entry of the right tag is read, not the first of the container.
    _tested amd64 "$(_entry good:2 "$C")" "$good_a" "$(_entry bad:2 "$C")" "$(_entry bad:1 "$A")"
    _tested arm64 "$good_b" "$(_entry bad:1 "$B")"
    _merge
    [ "$status" -eq 0 ]
    [ "$(_published)" = $'bad:1,bad:latest a b\ngood:1,good:latest a b' ]

    # An entry without all its fields.
    local change
    for change in 'del(.version)' '.version = ""' 'del(.variant)' '.flavor = null'; do
        _tested amd64 "$good_a" "$(_entry bad:1 "$A" | jq -c "$change")"
        _refuses "$(_untested amd64)"
    done

    # Several entries: other digests, the same digest, one of them malformed.
    _tested amd64 "$good_a" "$(_entry bad:1 "$A")" "$(_entry bad:1 "$C")"
    _refuses "$(_untested amd64)"
    _tested amd64 "$good_a" "$(_entry bad:1 "$A")" "$(_entry bad:1 "$A")"
    _refuses "$(_untested amd64)"
    _tested amd64 "$good_a" "$(_entry bad:1 "$A")" "$(_entry bad:1 latest)"
    _refuses "$(_untested amd64)"

    # A malformed digest, that the registry gives too.
    local malformed
    for malformed in latest "$upper" "${A}a" "$A"$'\n' ""; do
        _tag_points_to bad:1-amd64 "${malformed:-$A}"
        _tested amd64 "$good_a" "$(_entry bad:1 "$malformed")"
        _refuses "$(_untested amd64)"
    done
}

@test "an absent or unusable list refuses every cell and names the logs to read" {
    local list
    _plan app:1 app:2
    _tested arm64 "$(_entry app:1 "$B")" "$(_entry app:2 "$B")"
    for list in absent '' '{not json' '{}' '"app"' '[][]' '[]'; do
        export BAKE_TESTED_AMD64="$list"
        [[ "$list" != absent ]] || unset BAKE_TESTED_AMD64
        _merge
        [ "$status" -eq 1 ]
        [ ! -s "$DOCKER_LOG" ]
        [ "$(grep -F ' refused: ' <<< "$output")" = "::error::app:1 $(_untested amd64)"$'\n'"::error::app:2 $(_untested amd64)" ]
    done
    _tested amd64 "$(_entry app:1 "$A")" "$(_entry app:2 "$A")"
    _merge
    [ "$status" -eq 0 ]
    [ "$(_published)" = $'app:1,app:latest a b\napp:2 a b' ]
}

@test "a cell whose architecture tag moved since its test, or cannot be read, is refused" {
    local arch ref tested
    _plan bad:1 good:1
    _tested amd64 "$(_entry bad:1 "$A")" "$(_entry good:1 "$A")"
    _tested arm64 "$(_entry bad:1 "$B")" "$(_entry good:1 "$B")"
    for arch in amd64 arm64; do
        _plan bad:1 good:1
        ref="ghcr.io/oorabona/bad:1-$arch"
        [[ "$arch" == amd64 ]] && tested="$A" || tested="$B"
        _tag_points_to "bad:1-$arch" "$C"
        _refuses "refused: a newer build replaced $ref (tested $tested, now $C). Start a new run."
        _tag_points_to "bad:1-$arch" ''
        _refuses "refused: could not read the current digest of $ref. Run the failed jobs again."
        # An answer without a valid digest is not another digest.
        _tag_points_to "bad:1-$arch" 'sha256:abc'
        _refuses "refused: could not read the current digest of $ref. Run the failed jobs again."
    done
}

@test "the receipt and the published tags are written even when the other cannot be" {
    _plan app:1
    _tested amd64 "$(_entry app:1 "$A")"
    _tested arm64 "$(_entry app:1 "$B")"
    : > "$TEST_TEMP_DIR/file"

    export BAKE_MERGE_RECEIPT_DIR="$TEST_TEMP_DIR/file/receipts" BAKE_MERGE_PUBLISHED_TAGS_FILE="$TEST_TEMP_DIR/tags.jsonl"
    _merge
    [ "$status" -eq 1 ]
    [ "$(cat "$BAKE_MERGE_PUBLISHED_TAGS_FILE")" = '{"container":"app","tag":"1","published_tags":["1","latest"]}' ]

    export BAKE_MERGE_RECEIPT_DIR="$TEST_TEMP_DIR/receipts" BAKE_MERGE_PUBLISHED_TAGS_FILE="$TEST_TEMP_DIR/file/tags.jsonl"
    _merge
    [ "$status" -eq 1 ]
    [ "$(jq -r '.container + ":" + .tag' "$BAKE_MERGE_RECEIPT_DIR"/*.json)" = "app:1" ]
}

# A repository served from the disk, with a branch, a tag and an annotated tag on
# the commit of the run.
_origin() {
    export GITHUB_SERVER_URL="file://${TEST_TEMP_DIR}" GITHUB_REPOSITORY="origin.git"
    ORIGIN="${TEST_TEMP_DIR}/origin.git"
    export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
    git init -q --bare "$ORIGIN"
    local tree
    tree=$(git -C "$ORIGIN" mktree < /dev/null)
    GITHUB_SHA=$(git -C "$ORIGIN" commit-tree -m one "$tree")
    OTHER_COMMIT=$(git -C "$ORIGIN" commit-tree -m two "$tree")
    export GITHUB_SHA
    _refs_at "$GITHUB_SHA"
}

_refs_at() {
    git -C "$ORIGIN" update-ref refs/heads/main "$1"
    git -C "$ORIGIN" tag -f light "$1" > /dev/null
    git -C "$ORIGIN" tag -f -a -m annotated annotated "$1" > /dev/null
}

@test "a re-run publishes only while its branch or tag points to its commit" {
    local ref
    _plan app:1
    _tested amd64 "$(_entry app:1 "$A")"
    _tested arm64 "$(_entry app:1 "$B")"
    _origin
    for ref in refs/heads/main refs/tags/light refs/tags/annotated; do
        export GITHUB_REF="$ref" GITHUB_RUN_ATTEMPT=2
        _refs_at "$GITHUB_SHA"
        _merge
        [ "$status" -eq 0 ]
        [ "$(_published)" = "app:1,app:latest a b" ]

        _refs_at "$OTHER_COMMIT"
        _merge
        [ "$status" -eq 1 ]
        [ ! -s "$DOCKER_LOG" ]
        [[ "$output" == *"::error::These versions are not published: $ref moved"*"Start a new run"* ]]

        # A later push does not concern a first attempt.
        GITHUB_RUN_ATTEMPT=1 _merge
        [ "$status" -eq 0 ]
        [ "$(_published)" = "app:1,app:latest a b" ]

        # A dry run writes nothing: its plan is shown wherever the ref points, and
        # without the lists, that it never has.
        BAKE_TESTED_AMD64='' BAKE_TESTED_ARM64='' DRY_RUN=true _merge
        [ "$status" -eq 0 ]
        [ ! -s "$DOCKER_LOG" ]
        [[ "$output" == *"DRY-RUN: docker buildx imagetools create"* ]]
    done
}

@test "a re-run whose branch or tag cannot be read publishes nothing" {
    local ref
    _plan app:1
    _tested amd64 "$(_entry app:1 "$A")"
    _tested arm64 "$(_entry app:1 "$B")"
    _origin
    export GITHUB_RUN_ATTEMPT=2
    for ref in refs/heads/deleted ''; do
        export GITHUB_REF="$ref"
        _merge
        [ "$status" -eq 1 ]
        [ ! -s "$DOCKER_LOG" ]
        [[ "$output" == *"::error::These versions are not published: could not read the commit"*"Start a new run"* ]]
    done
    export GITHUB_REF=refs/heads/main
    _merge
    [ "$status" -eq 0 ]
    GITHUB_REPOSITORY=absent.git _merge
    [ "$status" -eq 1 ]
    [ ! -s "$DOCKER_LOG" ]
}

@test "a dry run prints its plan without the lists of tested images" {
    _plan app:1
    DRY_RUN=true _merge
    [ "$status" -eq 0 ]
    [ ! -s "$DOCKER_LOG" ]
    [[ "$output" == *"DRY-RUN: docker buildx imagetools create -t ghcr.io/oorabona/app:1 -t ghcr.io/oorabona/app:latest ghcr.io/oorabona/app:1-amd64 ghcr.io/oorabona/app:1-arm64"* ]]
}
