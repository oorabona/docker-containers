#!/usr/bin/env bats

# Integration smoke tests of what the site is made from.
#
# The build record (issue #530): _prepare_build_args → _resolve_base_image →
# _emit_build_lineage. Covers:
#   - Monolithic fixture (sslh-style): build_args substitution via _BUILD_ARGS_RESOLVED
#   - Template fixture (web-shell-style): post-template-generation FROM is authoritative
#   - Mutation guard: disabling A1 substitution pass causes base_image_ref to leak ${...}
#
# The site: generate-dashboard.sh runs as a program against stand-ins of GHCR,
# GitHub and the online site (fixtures/site-services).

load "../test_helper"
load "../fixtures/site-services/site"

PROJECT_ROOT_REAL="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
FIXTURE_MONO="$PROJECT_ROOT_REAL/tests/fixtures/dashboard-530/monolithic"
FIXTURE_TPL="$PROJECT_ROOT_REAL/tests/fixtures/dashboard-530/template"

setup() {
    setup_temp_dir
    export ORIG_DIR="$PWD"

    # Build-container.sh is sourced into a separate workspace below.
    # Keep global TEST_TEMP_DIR for assertions.
}

teardown() {
    cd "$ORIG_DIR" || true
    teardown_temp_dir
}

# ---------------------------------------------------------------------------
# Helper: source build-container.sh and its deps into current shell.
# Must be called from a directory that will serve as PROJECT_ROOT for that test.
# ---------------------------------------------------------------------------
source_build_container() {
    # Source order mirrors scripts/build-container.sh dependencies
    source "$PROJECT_ROOT_REAL/helpers/logging.sh"
    source "$PROJECT_ROOT_REAL/helpers/build-args-utils.sh"
    source "$PROJECT_ROOT_REAL/helpers/variant-utils.sh"
    source "$PROJECT_ROOT_REAL/helpers/template-utils.sh"

    pushd "$PROJECT_ROOT_REAL/scripts" > /dev/null 2>&1
    # shellcheck source=/dev/null
    source "./build-container.sh"
    popd > /dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Smoke 1 — Monolithic fixture (Fix A1 end-to-end)
# Pipeline: _prepare_build_args → _resolve_base_image → _emit_build_lineage
# Assert: base_image_ref concrete, lineage_schema_version=2
# ---------------------------------------------------------------------------
@test "Monolithic fixture produces concrete base_image_ref (Fix A1)" {
    local work="$TEST_TEMP_DIR/mono"
    mkdir -p "$work"
    cp "$FIXTURE_MONO/config.yaml"   "$work/"
    cp "$FIXTURE_MONO/Dockerfile"    "$work/"
    cp "$FIXTURE_MONO/variants.yaml" "$work/"
    mkdir -p "$work/.build-lineage"

    # Source build-container.sh context from work dir
    cd "$work" || return 1
    source_build_container
    export PROJECT_ROOT="$work"

    # Mock docker (no real Docker needed)
    docker() { echo ""; }
    export -f docker

    # Run the substitution pipeline (version first, then flavor — matches production signature)
    _prepare_build_args "v2.3.1" ""
    _resolve_base_image "$work/Dockerfile" "v2.3.1" "label_args"

    # Emit lineage
    _emit_build_lineage \
        "mono-fixture" "v2.3.1" "v2.3.1-alpine" "" \
        "$work/Dockerfile" "linux/amd64" "" \
        "example/mono-fixture" "ghcr.io/test/mono-fixture"

    local lineage_file="$work/.build-lineage/mono-fixture-v2.3.1-alpine.json"
    [ -f "$lineage_file" ]

    local base_image_ref
    base_image_ref=$(jq -r '.base_image_ref' "$lineage_file")
    # Must be concrete (no ${...} placeholder)
    [[ "$base_image_ref" == "alpine:3.21" ]]
}

@test "Monolithic fixture lineage_schema_version equals 2" {
    local work="$TEST_TEMP_DIR/mono2"
    mkdir -p "$work"
    cp "$FIXTURE_MONO/config.yaml"   "$work/"
    cp "$FIXTURE_MONO/Dockerfile"    "$work/"
    cp "$FIXTURE_MONO/variants.yaml" "$work/"
    mkdir -p "$work/.build-lineage"

    cd "$work" || return 1
    source_build_container
    export PROJECT_ROOT="$work"

    docker() { echo ""; }
    export -f docker

    _prepare_build_args "v2.3.1" ""
    _resolve_base_image "$work/Dockerfile" "v2.3.1" "label_args"
    _emit_build_lineage \
        "mono-fixture" "v2.3.1" "v2.3.1-alpine" "" \
        "$work/Dockerfile" "linux/amd64" "" \
        "example/mono-fixture" "ghcr.io/test/mono-fixture"

    local lineage_file="$work/.build-lineage/mono-fixture-v2.3.1-alpine.json"
    local schema_ver
    schema_ver=$(jq -r '.lineage_schema_version' "$lineage_file")
    [[ "$schema_ver" == "2" ]]
}

# ---------------------------------------------------------------------------
# Smoke 3 — Template fixture (Fix A2 end-to-end)
# Pipeline: template generation → _resolve_base_image with from_generated=1
# Assert: base_image_ref = "alpine:3.21" (from generated Dockerfile, not config)
# ---------------------------------------------------------------------------
@test "Template fixture (alpine) produces alpine:3.21 (Fix A2)" {
    local work="$TEST_TEMP_DIR/tpl"
    mkdir -p "$work"
    cp "$FIXTURE_TPL/config.yaml"          "$work/"
    cp "$FIXTURE_TPL/Dockerfile.template"  "$work/"
    cp "$FIXTURE_TPL/variants.yaml"        "$work/"
    cp "$FIXTURE_TPL/generate-dockerfile.sh" "$work/"
    chmod +x "$work/generate-dockerfile.sh"
    mkdir -p "$work/.build-lineage"

    cd "$work" || return 1
    source_build_container
    export PROJECT_ROOT="$work"

    docker() { echo ""; }
    export -f docker

    # Simulate what build_container does: generate the per-flavor Dockerfile
    local generated_df="$work/Dockerfile.alpine"
    bash "$work/generate-dockerfile.sh" "$work/Dockerfile.template" "alpine" > "$generated_df"
    [ -f "$generated_df" ]

    # Verify the generated Dockerfile has the correct FROM line
    [[ "$(head -1 "$generated_df")" == "FROM alpine:3.21" ]]

    # Prepare build args (populates _BUILD_ARGS_RESOLVED)
    _prepare_build_args "1.0" ""

    # Resolve base image POST-template-generation (Fix A2): use generated Dockerfile
    _resolve_base_image "$generated_df" "1.0" "label_args" "1"

    # Emit lineage
    _emit_build_lineage \
        "tpl-fixture" "1.0" "1.0-alpine" "alpine" \
        "$generated_df" "linux/amd64" "" \
        "example/tpl-fixture" "ghcr.io/test/tpl-fixture"

    local lineage_file="$work/.build-lineage/tpl-fixture-1.0-alpine.json"
    [ -f "$lineage_file" ]

    local base_image_ref
    base_image_ref=$(jq -r '.base_image_ref' "$lineage_file")
    # Must be alpine:3.21 (from generated Dockerfile), NOT the debian template default
    [[ "$base_image_ref" == "alpine:3.21" ]]
}

@test "Template fixture (debian) produces concrete debian base_image_ref" {
    local work="$TEST_TEMP_DIR/tpl-deb"
    mkdir -p "$work"
    cp "$FIXTURE_TPL/config.yaml"          "$work/"
    cp "$FIXTURE_TPL/Dockerfile.template"  "$work/"
    cp "$FIXTURE_TPL/variants.yaml"        "$work/"
    cp "$FIXTURE_TPL/generate-dockerfile.sh" "$work/"
    chmod +x "$work/generate-dockerfile.sh"
    mkdir -p "$work/.build-lineage"

    cd "$work" || return 1
    source_build_container
    export PROJECT_ROOT="$work"

    docker() { echo ""; }
    export -f docker

    # Generate debian-flavor Dockerfile
    local generated_df="$work/Dockerfile.debian"
    bash "$work/generate-dockerfile.sh" "$work/Dockerfile.template" "debian" > "$generated_df"

    _prepare_build_args "1.0" ""
    _resolve_base_image "$generated_df" "1.0" "label_args" "1"

    _emit_build_lineage \
        "tpl-fixture" "1.0" "1.0" "debian" \
        "$generated_df" "linux/amd64" "" \
        "example/tpl-fixture" "ghcr.io/test/tpl-fixture"

    local lineage_file="$work/.build-lineage/tpl-fixture-1.0.json"
    [ -f "$lineage_file" ]

    local base_image_ref
    base_image_ref=$(jq -r '.base_image_ref' "$lineage_file")
    # Must be concrete (no ${...} leak) and must mention debian
    [[ "$base_image_ref" != *'${'* ]]
    [[ "$base_image_ref" == *"debian"* ]]
}

# ---------------------------------------------------------------------------
# Mutation guard: disabling A1 substitution pass causes ${...} to survive
# ---------------------------------------------------------------------------
@test "Mutation guard — disabling A1 substitution pass leaks placeholder" {
    local work="$TEST_TEMP_DIR/mut"
    mkdir -p "$work"
    cp "$FIXTURE_MONO/config.yaml"   "$work/"
    cp "$FIXTURE_MONO/Dockerfile"    "$work/"
    cp "$FIXTURE_MONO/variants.yaml" "$work/"
    mkdir -p "$work/.build-lineage"

    cd "$work" || return 1
    source_build_container
    export PROJECT_ROOT="$work"

    docker() { echo ""; }
    export -f docker

    _prepare_build_args "v2.3.1" ""

    # Simulate pre-fix behavior: clear _BUILD_ARGS_RESOLVED before resolving
    # (this mimics the state before Fix A1 was applied)
    declare -gA _BUILD_ARGS_RESOLVED=()

    _resolve_base_image "$work/Dockerfile" "v2.3.1" "label_args"

    # Without _BUILD_ARGS_RESOLVED, _BASE_IMAGE_REF still has ${...} placeholders
    # because the Dockerfile ARG lines have no defaults (ARG OS_IMAGE_BASE, not ARG OS_IMAGE_BASE=alpine)
    # The mutation guard: _BASE_IMAGE_REF must still contain ${ when A1 is disabled
    [[ "$_BASE_IMAGE_REF" == *'${'* ]]
}

# ---------------------------------------------------------------------------
# Finding #3 (gate r5 copilot HIGH): Template-container lineage regression
# Pre-fix: generated Dockerfile has ARG REMOTE_CR (no default) → ${REMOTE_CR}
# survives all substitution passes → dashboard shows "unknown".
# Post-fix: a concrete REMOTE_CR resolves the placeholder. The default is the
# public GHCR mirror namespace (ghcr.io/oorabona), per the egress-mitigation
# decision (#648): even local/standalone builds resolve bases through the
# mirror rather than Docker Hub. So _BASE_IMAGE_REF = "ghcr.io/oorabona/library/alpine:3.21".
# ---------------------------------------------------------------------------
@test "Template container resolves \${REMOTE_CR} to the GHCR mirror default (no placeholder leak)" {
    # Simulates web-shell alpine variant local build (no REMOTE_CR in env).
    # The generated Dockerfile declares ARG REMOTE_CR=ghcr.io/oorabona (matching the
    # real web-shell/Dockerfile) and _prepare_build_args defaults REMOTE_CR to the
    # same mirror namespace, so _resolve_base_image substitutes a concrete value.

    local work="$TEST_TEMP_DIR/tpl-remote-cr"
    mkdir -p "$work"
    mkdir -p "$work/.build-lineage"

    # Create a minimal generated Dockerfile as the real web-shell generator would,
    # with the mirror default (ARG REMOTE_CR=ghcr.io/oorabona, per web-shell/Dockerfile).
    cat > "$work/Dockerfile.generated" <<'DOCKERFILE'
ARG REMOTE_CR=ghcr.io/oorabona
ARG ALPINE_TAG=3.21
FROM ${REMOTE_CR}/library/alpine:${ALPINE_TAG}
RUN echo test
DOCKERFILE

    # No config.yaml base_image — this path passes from_generated=1 as 4th arg
    # (config.yaml is absent, so the FROM line in the generated file is authoritative)

    cd "$work" || return 1
    source_build_container
    export PROJECT_ROOT="$work"

    docker() { echo ""; }
    export -f docker

    # Do NOT set CUSTOM_BUILD_ARGS (simulates local build without CI-injected REMOTE_CR)
    unset CUSTOM_BUILD_ARGS
    unset _BUILD_ARGS_RESOLVED

    # No config.yaml in this fixture — _prepare_build_args must handle missing config gracefully
    touch "$work/config.yaml"
    _prepare_build_args "3.21" "" 2>/dev/null || true

    local label_args=""
    _resolve_base_image "$work/Dockerfile.generated" "3.21" "label_args" "1" 2>/dev/null || true

    # REMOTE_CR resolves to the GHCR mirror default → ghcr.io/oorabona/library/alpine:3.21
    [[ "$_BASE_IMAGE_REF" == "ghcr.io/oorabona/library/alpine:3.21" ]] || {
        echo "FAIL: expected 'ghcr.io/oorabona/library/alpine:3.21', got: '$_BASE_IMAGE_REF'"
        echo "  (pre-fix: ARG REMOTE_CR has no default → \${REMOTE_CR} unresolved → dashboard shows unknown)"
        return 1
    }
    # Must not contain any leaked placeholder
    [[ "$_BASE_IMAGE_REF" != *'${'* ]] || {
        echo "FAIL: placeholder leaked in _BASE_IMAGE_REF: '$_BASE_IMAGE_REF'"
        return 1
    }
}

# ===========================================================================
# The site describes the image that GHCR serves
# ===========================================================================

COMMIT_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
COMMIT_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
BASE_DIGEST="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

# One container, alpha, with one version and no variant.
site_alpha() {
    site_setup
    site_container alpha 1.0 'versions:' '  - tag: "1.0"'
}
ALPHA='.versions[0].variants[0]'

@test "site: a tag is read once, and everything shown comes from that read" {
    site_alpha
    local first second first_record second_record first_index
    first=$(put_image 2026-12-01T10:00:00Z linux amd64 '{}' 2621440)
    second=$(put_image 2026-12-02T10:00:00Z)
    first_record=$(put_record "$first" "$COMMIT_A" '{"PLUGIN":"1.1"}')
    second_record=$(put_record "$second" "$COMMIT_B" '{"PLUGIN":"2.2"}')
    # As our builds push it: a record for each platform, here with arm64 first.
    local arm
    arm=$(put_image 2026-12-01T10:00:00Z linux arm64)
    first_index=$(put_index "linux/arm64=$arm" "linux/amd64=$first" \
        "record:$arm=$(put_record "$arm" "$COMMIT_B" '{"PLUGIN":"3.3"}')" "record:$first=$first_record")
    # A build left files for this tag in the repository.
    mkdir -p "$SITE/.build-lineage"
    echo '{"packages":[{"SPDXID":"SPDXRef-old","name":"left-by-a-build"}]}' > "$SITE/.build-lineage/alpha-1.0.sbom.json"
    printf '{"container":"alpha","tag":"1.0","build_digest":"%s","commit":"%s"}\n' "$BASE_DIGEST" "$COMMIT_B" > "$SITE/.build-lineage/alpha-1.0.json"
    # The tag moves to another image right after the first read.
    serve alpha 1.0 "$first_index" "$(put_index "linux/amd64=$second" "record:$second=$second_record")"
    sign "$first" 11 2026-12-01T11:00:00Z "$first" musl@1.0@apk
    sign "$second" 22 2026-12-02T11:00:00Z "$second" musl@2.0@apk zlib@1@apk

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(grep -c '/alpha/manifests/1.0$' "$SERVICES/requests")" -eq 1 ]
    [ "$(site_value alpha "$ALPHA.multi_arch_index_digest")" = "sha256:$first_index" ]
    [ "$(site_value alpha "$ALPHA.multi_arch_platforms | tojson")" = '["amd64","arm64"]' ]
    [ "$(site_value alpha "$ALPHA.size_amd64")" = "4.0MB" ]
    [ "$(site_value alpha "$ALPHA.size_arm64")" = "3.0MB" ]
    [ "$(site_value alpha "$ALPHA.image_digest")" = "sha256:$first" ]
    [ "$(site_value alpha "$ALPHA.last_build_iso")" = "2026-12-01T10:00:00Z" ]
    [ "$(site_value alpha "$ALPHA.build_commit")" = "$COMMIT_A" ]
    [ "$(site_value alpha "$ALPHA.build_args | tojson")" = '[{"name":"PLUGIN","value":"1.1"}]' ]
    [ "$(site_value alpha "$ALPHA.sbom_summary | tojson")" = '{"apk":1,"total":1}' ]
    [ "$(site_value alpha "$ALPHA.sbom_packages | tojson")" = '{"apk":[{"n":"musl","v":"1.0"}]}' ]
    [ "$(site_value alpha "$ALPHA.attestation_url")" = "https://github.com/oorabona/docker-containers/attestations/11" ]
    [ "$(site_value alpha "$ALPHA.verify_command")" = "gh attestation verify oci://ghcr.io/oorabona/alpha@sha256:$first --repo oorabona/docker-containers --predicate-type https://spdx.dev/Document/v2.3" ]
    [ "$(site_history alpha:1.0 '.[0].digest')" = "sha256:$first" ]
}

@test "site: a build record is neither a platform nor a size" {
    site_alpha
    local amd64 arm64 record
    amd64=$(put_image 2026-12-01T10:00:00Z)
    arm64=$(put_image 2026-12-01T10:00:00Z linux arm64)
    record=$(put_record "$amd64" "$COMMIT_A")
    serve alpha 1.0 "$(put_index "record:$amd64=$record" "linux/arm64=$arm64" "linux/amd64=$amd64")"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.multi_arch_platforms | tojson")" = '["amd64","arm64"]' ]
    [ "$(site_value alpha "$ALPHA.size_amd64")" = "3.0MB" ]
    [ "$(site_value alpha "$ALPHA.size_arm64")" = "3.0MB" ]
    [ "$(site_value alpha "$ALPHA.image_platform")" = "linux/amd64" ]
    [ "$(site_value alpha "$ALPHA.manifest_digest_arm64")" = "sha256:$arm64" ]
    # Without a signed document, the build details stay.
    [ "$(site_value alpha "$ALPHA | [.last_build_iso, .build_commit, has(\"sbom_summary\")] | tojson")" = "[\"2026-12-01T10:00:00Z\",\"$COMMIT_A\",false]" ]
}

@test "site: an index made again around the same image keeps what belongs to the image" {
    site_alpha
    local image record index
    image=$(put_image 2026-12-01T10:00:00Z linux amd64 "{\"org.opencontainers.image.base.digest\":\"$BASE_DIGEST\"}")
    record=$(put_record "$image" "$COMMIT_A" '{"PLUGIN":"1.1"}')
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk
    serve alpha 1.0 "$(put_index "linux/amd64=$image" "record:$image=$record")"
    run site_generate
    [ "$status" -eq 0 ]
    [ "$(site_value alpha "$ALPHA.base_images | tojson")" = "[{\"ref\":\"ghcr.io/oorabona/library/alpine:3.21\",\"digest\":\"$BASE_DIGEST\"}]" ]
    [ "$(site_value alpha "$ALPHA.base_image_digest")" = null ]
    site_deploy

    # The same image, without its record: what the record alone said is unknown.
    index=$(put_index "linux/amd64=$image")
    serve alpha 1.0 "$index"
    run site_generate
    [ "$status" -eq 0 ]
    [ "$(site_value alpha "$ALPHA.multi_arch_index_digest")" = "sha256:$index" ]
    [ "$(site_value alpha "$ALPHA.image_digest")" = "sha256:$image" ]
    [ "$(site_value alpha "$ALPHA.last_build_iso")" = "2026-12-01T10:00:00Z" ]
    [ "$(site_value alpha "$ALPHA.sbom_summary.total")" = 1 ]
    [ "$(site_value alpha "$ALPHA.sbom_packages | tojson")" = '{"apk":[{"n":"musl","v":"1.0"}]}' ]
    [ "$(site_value alpha "$ALPHA.attestation_url")" = "https://github.com/oorabona/docker-containers/attestations/11" ]
    [ "$(site_value alpha "$ALPHA | has(\"build_commit\") or has(\"build_args\") or has(\"base_images\")")" = false ]
    [ "$(site_value alpha "$ALPHA.base_image_digest")" = "$BASE_DIGEST" ]
    [ "$(site_history alpha:1.0 length)" = 1 ]
}

@test "site: a tag that names an image directly is described from its configuration" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z windows)
    serve alpha 1.0 "$image"
    sign "$image" 11 2026-12-01T11:00:00Z "$image" shell@7@nuget

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.image_platform")" = "windows/amd64" ]
    [ "$(site_value alpha "$ALPHA.last_build_iso")" = "2026-12-01T10:00:00Z" ]
    [ "$(site_value alpha "$ALPHA.image_digest")" = "sha256:$image" ]
    [ "$(site_value alpha "$ALPHA.size_amd64")" = "3.0MB" ]
    [ "$(site_value alpha "$ALPHA | has(\"multi_arch_index_digest\")")" = false ]
    [ "$(site_value alpha "$ALPHA.publication_observation.index_digest")" = "sha256:$image" ]
    [ "$(site_value alpha "$ALPHA.sbom_summary.nuget")" = 1 ]
}

@test "site: an arm64-only tag has sizes and digests, and no details" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z linux arm64)
    serve alpha 1.0 "$(put_index "linux/arm64=$image")"
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.published")" = true ]
    [ "$(site_value alpha "$ALPHA.size_arm64")" = "3.0MB" ]
    [ "$(site_value alpha "$ALPHA.manifest_digest_arm64")" = "sha256:$image" ]
    [ "$(site_value alpha "$ALPHA | [has(\"image_digest\"), has(\"sbom_summary\"), has(\"verify_command\"), has(\"build_history\")] | any")" = false ]
}

@test "site: a build record about another image is not used" {
    site_alpha
    local image other record
    image=$(put_image 2026-12-01T10:00:00Z linux amd64 "{\"org.opencontainers.image.base.digest\":\"$BASE_DIGEST\"}")
    other=$(put_image 2026-12-02T10:00:00Z)
    record=$(put_record "$other" "$COMMIT_B" '{"PLUGIN":"2.2"}')
    serve alpha 1.0 "$(put_index "linux/amd64=$image" "record:$image=$record")"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA | has(\"build_commit\") or has(\"build_args\") or has(\"base_images\")")" = false ]
    [ "$(site_value alpha "$ALPHA.base_image_digest")" = "$BASE_DIGEST" ]
    [ "$(site_value alpha "$ALPHA.last_build_iso")" = "2026-12-01T10:00:00Z" ]
}

@test "site: the document signed first is used, among those that describe the image" {
    site_alpha
    local image other
    image=$(put_image 2026-12-01T10:00:00Z)
    other=$(put_image 2026-12-02T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    # The first one signed is about another image; the right one is neither the
    # first nor the last of those that the command gives.
    sign "$image" 10 2026-12-01T09:00:00Z "$other" wrong@1@apk
    sign "$image" 33 2026-12-03T11:00:00Z "$image" musl@1.0@apk again@1@apk
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk
    sign "$image" 22 2026-12-02T11:00:00Z "$image" musl@1.0@apk other@1@apk
    # GitHub lists one more, that the command refuses.
    list_document "$image" 5

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.attestation_id")" = 11 ]
    [ "$(site_value alpha "$ALPHA.attestation_url")" = "https://github.com/oorabona/docker-containers/attestations/11" ]
    [ "$(site_value alpha "$ALPHA.sbom_packages | tojson")" = '{"apk":[{"n":"musl","v":"1.0"}]}' ]
}

@test "site: documents that all describe another image give no packages, and a warning" {
    site_alpha
    local image other
    image=$(put_image 2026-12-01T10:00:00Z)
    other=$(put_image 2026-12-02T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    sign "$image" 10 2026-12-01T09:00:00Z "$other" "image@1@oci" wrong@1@apk

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [[ "$output" == *"::warning::"*"oorabona/alpha@sha256:$image"* ]]
    [ "$(site_value alpha "$ALPHA | has(\"sbom_summary\") or has(\"verify_command\") or has(\"attestation_url\")")" = false ]
    [ "$(site_history alpha:1.0 '.[0].packages')" = null ]
}

@test "site: an image without a document has no packages and no command" {
    site_alpha
    serve alpha 1.0 "$(put_index "linux/amd64=$(put_image 2026-12-01T10:00:00Z)")"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.published")" = true ]
    [ "$(site_value alpha "$ALPHA | has(\"sbom_summary\") or has(\"verify_command\") or has(\"attestation_url\")")" = false ]
    [ "$(site_value alpha "$ALPHA.last_build_iso")" = 2026-12-01T10:00:00Z ]
}

@test "site: a document that lists only the image gives zero packages, a known number" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    sign "$image" 11 2026-12-01T11:00:00Z "$image"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.sbom_summary | tojson")" = '{"total":0}' ]
    [ "$(site_value alpha "$ALPHA.sbom_packages | tojson")" = '{}' ]
    [ "$(site_value alpha "$ALPHA.build_history[0].packages")" = 0 ]
    [ "$(site_history alpha:1.0 '.[0].packages')" = 0 ]
}

@test "site: the number and the list hold the same packages, one without a type included" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk "it's <b>@2@npm" untyped@3 bare

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha "$ALPHA.sbom_summary | tojson")" = '{"apk":1,"npm":1,"other":2,"total":4}' ]
    [ "$(site_value alpha "$ALPHA.sbom_packages | tojson")" = '{"apk":[{"n":"musl","v":"1.0"}],"npm":[{"n":"it'"'"'s <b>","v":"2"}],"other":[{"n":"untyped","v":"3"},{"n":"bare","v":""}]}' ]
}

@test "site: the arguments shown are those of the build record, not those of the repository" {
    site_alpha
    printf 'build_args:\n  PLUGIN: "9.9"\n' > "$SITE/alpha/config.yaml"
    local image record
    image=$(put_image 2026-12-01T10:00:00Z)
    record=$(put_record "$image" "$COMMIT_A" '{"PLUGIN":"1.1"}')
    serve alpha 1.0 "$(put_index "linux/amd64=$image" "record:$image=$record")"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(site_value alpha "$ALPHA.build_args | tojson")" = '[{"name":"PLUGIN","value":"1.1"}]' ]

    # Without a record they are unknown.
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    run site_generate
    [ "$status" -eq 0 ]
    [ "$(site_value alpha "$ALPHA | has(\"build_args\")")" = false ]
}

@test "site: a container without variants shows the same facts on the container itself" {
    site_setup
    site_container beta 2.0
    local image record index latest
    image=$(put_image 2026-12-01T10:00:00Z)
    latest=$(put_image 2026-12-02T10:00:00Z)
    record=$(put_record "$image" "$COMMIT_A" '{"PLUGIN":"1.1"}')
    index=$(put_index "linux/amd64=$image" "record:$image=$record")
    serve beta 2.0 "$index"
    serve beta latest "$(put_index "linux/amd64=$latest" "linux/arm64=$(put_image 2026-12-02T10:00:00Z linux arm64)")"
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value beta .has_variants)" = false ]
    [ "$(site_value beta .ghcr_image)" = "ghcr.io/oorabona/beta:2.0" ]
    [ "$(site_value beta .image_digest)" = "sha256:$image" ]
    [ "$(site_value beta .build_commit)" = "$COMMIT_A" ]
    [ "$(site_value beta .sbom_summary.total)" = 1 ]
    [ "$(site_value beta '.build_history | length')" = 1 ]
    [ "$(site_value beta .publication_observation.index_digest)" = "sha256:$index" ]
    # Those of the address shown beside them, never those of latest.
    [ "$(site_value beta '.multi_arch_platforms | tojson')" = '["amd64"]' ]
    [ "$(site_value beta .size_arm64)" = "" ]
    run grep -c '/beta/manifests/latest' "$SERVICES/requests"
    [ "$output" -eq 0 ]
}

@test "site: with variants, the figures of the container are those of its address" {
    site_setup
    site_container gamma 3.0-alpine 'versions:' '  - tag: "3.0-alpine"' '    variants:' '      - name: base' '        suffix: ""' '        default: true' '      - name: full' '        suffix: "-full"'
    local base full
    base=$(put_image 2026-12-01T10:00:00Z)
    full=$(put_image 2026-12-02T10:00:00Z linux arm64)
    serve gamma 3.0-alpine "$(put_index "linux/amd64=$base")"
    # "latest" names another image, of 4 MB.
    serve gamma latest "$(put_index "linux/amd64=$(put_image 2026-12-03T10:00:00Z linux amd64 '{}' 2621440)")"
    serve gamma 3.0-alpine-full "$(put_index "linux/arm64=$full")"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value gamma .ghcr_image)" = "ghcr.io/oorabona/gamma:3.0-alpine" ]
    [ "$(site_value gamma .size_amd64)" = "3.0MB" ]
    [ "$(site_value gamma .size_arm64)" = "" ]
    [ "$(site_value gamma '.versions[0].variants | map([.name, .tag, (.multi_arch_platforms | join("+"))]) | tojson')" \
        = '[["base","3.0-alpine","amd64"],["full","3.0-alpine-full","arm64"]]' ]
}

@test "site: the container gives the evidence of its current version, not of the first variant" {
    site_setup
    site_container delta 3.1-alpine 'versions:' '  - tag: "3"' '    variants:' '      - name: base' '        suffix: "-base"' '      - name: main' '        suffix: "-alpine"'
    jq -n '{Tags: ["3.1-alpine"]}' > "$SERVICES/versions/delta"
    local first current index
    first=$(put_image 2026-12-01T10:00:00Z linux arm64)
    current=$(put_image 2026-12-02T10:00:00Z)
    index=$(put_index "linux/amd64=$current")
    serve delta 3-base "$(put_index "linux/arm64=$first")"
    serve delta 3-alpine "$index"
    serve delta 3.1-alpine "$index"
    sign "$current" 21 2026-12-02T11:00:00Z "$current" musl@1.0@apk
    # Each tag has its own scan: 3 findings for the one that the page gives.
    mkdir -p "$SITE/.trivy-scan-history"
    local tag high
    for tag in 3-alpine:5 3.1-alpine:3; do
        high=${tag#*:}
        jq -n --argjson high "$high" '{last_scan: "2026-12-02T12:00:00Z", status: "dirty", alert_count: $high,
            counts: {critical: 0, high: $high, medium: 0, low: 0, info: 0}}' \
            > "$SITE/.trivy-scan-history/delta-${tag%:*}-linux-amd64.json"
    done

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(site_value delta .attestation_id)" = 21 ]
    [ "$(site_value delta '.multi_arch_platforms | tojson')" = '["amd64"]' ]
    [ "$(site_value delta .trivy_summary.counts.high)" = 3 ]
    [ "$(site_value delta '.versions[0].variants[1].trivy_summary.counts.high')" = 5 ]
    # Another declared tag names the same image: it is the variant selected.
    [ "$(site_value delta .shown_variant_tag)" = 3-alpine ]

    # No declared tag names it.
    serve delta 3-alpine "$(put_index "linux/amd64=$(put_image 2026-12-03T10:00:00Z)")"
    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(site_value delta .shown_variant_tag)" = null ]
    [ "$(site_value delta .trivy_summary.counts.high)" = 3 ]
    [ "$(site_value delta .attestation_id)" = 21 ]
}

@test "site: a declared tag that GHCR does not have is not published, and has no details" {
    site_setup
    site_container alpha 1.0 'versions:' '  - tag: "1.0"' '  - tag: "0.9"'
    serve alpha 1.0 "$(put_index "linux/amd64=$(put_image 2026-12-01T10:00:00Z)")"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha '.versions[1].variants[0] | del(.trivy_summary) | tojson')" \
        = '{"name":"","tag":"0.9","description":"","is_default":false,"variant_deps":[],"published":false}' ]
    [ "$(site_value alpha .build_status)" = warning ]
    [ "$(site_history 'alpha:0.9' .)" = null ]
}

@test "site: a listed version whose index is absent is not shown as published" {
    site_alpha

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    [ "$(site_value alpha .current_version_confirmed)" = false ]
    [ "$(site_value alpha .ghcr_image)" = "" ]
    [ "$(site_value alpha "$ALPHA.published")" = false ]
}

# A failure is red, names what failed, and leaves no site to deploy.
assert_red() { # <text that the log must hold>
    run site_generate
    [ "$status" -ne 0 ] || { echo "the generation is green"; return 1; }
    [[ "$output" == *"$1"* ]] || { echo "$output"; return 1; }
    [ ! -e "$SITE/docs/site/image-history.json" ] || { echo "a history is left to deploy"; return 1; }
    rm -f "$SERVICES"/broken/*
}

@test "site: what a service fails to give is red and names the tag" {
    site_alpha
    local image manifest_config record record_blob index
    image=$(put_image 2026-12-01T10:00:00Z)
    manifest_config=$(jq -r '.config.digest | ltrimstr("sha256:")' "$SERVICES/objects/$image")
    record=$(put_record "$image" "$COMMIT_A")
    record_blob=$(jq -r '.layers[0].digest | ltrimstr("sha256:")' "$SERVICES/objects/$record")
    index=$(put_index "linux/amd64=$image" "record:$image=$record")
    serve alpha 1.0 "$index"
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk

    local object how
    for object in 1.0 "$image" "$manifest_config" "$record" "$record_blob"; do
        for how in silent truncated absent; do
            # Absence of the tag is an answer; absence of a named object is not.
            [[ "$object/$how" != 1.0/absent ]] || continue
            echo "$how" > "$SERVICES/broken/$object"
            assert_red "alpha:1.0" || { echo "object $object $how"; return 1; }
        done
    done
    for how in silent truncated; do
        echo "$how" > "$SERVICES/broken/gh-$image"
        assert_red "alpha:1.0" || { echo "document $how"; return 1; }
    done
    touch "$SERVICES/broken/list-$image"
    assert_red "alpha:1.0"
    run site_generate
    [ "$status" -eq 0 ]
}

@test "site: a listed document that the command refuses is red" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    list_document "$image" 12
    assert_red "alpha:1.0"
    touch "$SERVICES/broken/list-$image"
    assert_red "alpha:1.0"

    # Nor is one that the command accepts and that the list does not name.
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk
    rm "$SERVICES/listed/$image"
    list_document "$image" 12
    assert_red "alpha:1.0"
}

@test "site: a listed document without a usable address, or with an unread page, is not an absence" {
    site_alpha
    local image address
    image=$(put_image 2026-12-01T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    for address in 'del(.[0].bundle_url)' '.[0].bundle_url = null' '.[0].bundle_url = "https://storage.example/other"'; do
        rm -f "$SERVICES/listed/$image"
        list_document "$image" 12
        jq -c "$address" "$SERVICES/listed/$image" > "$SERVICES/changed"
        mv "$SERVICES/changed" "$SERVICES/listed/$image"
        assert_red "alpha:1.0" || { echo "$address"; return 1; }
    done

    # The second page is a 404, after a page that gave a document.
    rm "$SERVICES/listed/$image"
    list_document "$image" 12
    echo next-page > "$SERVICES/broken/list-$image"
    assert_red "alpha:1.0"
}

@test "site: variants that cannot be read are red, and no tag disappears" {
    site_alpha
    serve alpha 1.0 "$(put_index "linux/amd64=$(put_image 2026-12-01T10:00:00Z)")"
    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(site_value alpha "$ALPHA.tag")" = 1.0 ]
    rm "$SITE/docs/site/image-history.json"

    local declaration
    for declaration in 'versions: [' 'versions: abc' 'versions: {tag: "1.0"}' 'versions: [abc]' \
        'versions: [{tag: "1.0", variants: abc}]' 'versions: [{tag: "1.0", variants: [abc]}]'; do
        printf '%s\n' "$declaration" > "$SITE/alpha/variants.yaml"
        assert_red "alpha/variants.yaml" || { echo "$declaration"; return 1; }
    done
}

# read_tags <tag>...: what read_published_tags answers under bash -c, when every
# reader ends before it is waited for. The reader of the tag "bad" fails.
read_tags() {
    bash -c 'cd "$1" && source helpers/published-image.sh && shift
        _ghcr_ensure_cachedir() { :; }
        _update_image_history() { :; }
        _read_published_image() { [[ "$2" != bad ]]; }
        mkdir() { command mkdir "$@" && sleep 0.2; }
        read_published_tags "$TEST_TEMP_DIR/read" /dev/null alpha "$@"' _ "$PROJECT_ROOT" "$@"
}

@test "site: a reader that has ended keeps its status" {
    run read_tags 1.0 1.1 1.2
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run read_tags bad 1.1 1.2
    [ "$status" -eq 1 ]
    run read_tags 1.0 1.1 bad
    [ "$status" -eq 1 ]
    # More tags than readers at a time
    run read_tags 1 2 3 4 5 6 7 8 9 10
    [ "$status" -eq 0 ]
    run read_tags bad 2 3 4 5 6 7 8 9 10
    [ "$status" -eq 1 ]
}

@test "site: a short failure is read again" {
    site_alpha
    local image index record object
    image=$(put_image 2026-12-01T10:00:00Z)
    record=$(put_record "$image" "$COMMIT_A")
    index=$(put_index "linux/amd64=$image" "record:$image=$record")
    # An answer whose body does not match its digest, then the right one.
    printf '{}' > "$SERVICES/objects/$(printf '%064d' 0)"
    serve alpha 1.0 "$(printf '%064d' 0)" "$index"

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(site_value alpha "$ALPHA.multi_arch_index_digest")" = "sha256:$index" ]

    # The image, its configuration, its record and the document of the record.
    for object in "$image" "$(jq -r '.config.digest | ltrimstr("sha256:")' "$SERVICES/objects/$image")" \
        "$record" "$(jq -r '.layers[0].digest | ltrimstr("sha256:")' "$SERVICES/objects/$record")"; do
        echo silent-once > "$SERVICES/broken/$object"
        run site_generate
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ ! -e "$SERVICES/broken/$object" ]
        [ "$(site_value alpha "$ALPHA.build_commit")" = "$COMMIT_A" ]
    done
}

@test "site: signed addresses and tokens stay out of the log" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    sign "$image" 11 2026-12-01T11:00:00Z "$image" musl@1.0@apk

    run site_generate
    [ "$status" -eq 0 ]
    [[ "$output" != *SECRET* && "$output" != *pull-token* ]]
    run grep -rl "SECRET\|pull-token\|storage.example" "$SITE/docs"
    [ -z "$output" ]
}

@test "site: a repository that GHCR refuses is new only when the history shows it" {
    site_alpha
    rm "$SERVICES/versions/alpha"
    local refusal
    for refusal in denied unknown; do
        echo "$refusal" > "$SERVICES/refused/alpha"
        # No history says which containers are known.
        rm -f "$SERVICES/history"
        assert_red "alpha" || { echo "$refusal, no history"; return 1; }

        # The history knows this one.
        printf '{"format":1,"tags":{"alpha:1.0":[{"digest":"%s","created":null,"packages":1,"changes":null}]}}' "$BASE_DIGEST" > "$SERVICES/history"
        assert_red "alpha" || { echo "$refusal, known"; return 1; }

        # The history knows others only.
        sed -i 's/alpha:1.0/other:1.0/' "$SERVICES/history"
        run site_generate
        [ "$status" -eq 0 ] || { echo "$refusal: $output"; return 1; }
        [ "$(site_value alpha .status_text)" = "Never published" ]
        [ "$(site_value alpha "$ALPHA.published")" = false ]
        [ "$(site_history other:1.0 length)" = 1 ]
        rm "$SITE/docs/site/image-history.json"
    done
}

@test "site: a list of versions that cannot be read is red" {
    site_alpha
    rm "$SERVICES/versions/alpha"
    assert_red "alpha"

    # Answers given with exit status 0
    local answer
    for answer in '' '{"Tags":[' '{"Tags":["1.0"' '{}'; do
        printf '%s' "$answer" > "$SERVICES/versions/alpha"
        assert_red "alpha" || { echo "answer: $answer"; return 1; }
    done
}

# ===========================================================================
# The history of a tag
# ===========================================================================

# next_image <number> [package]...: alpha:1.0 serves another image, whose signed
# document lists these packages; without any package it has no document.
next_image() {
    local number="$1" image
    shift
    image=$(put_image "2026-12-$(printf '%02d' "$number")T10:00:00Z")
    (( $# == 0 )) || sign "$image" "$number" "2026-12-$(printf '%02d' "$number")T11:00:00Z" "$image" "$@"
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    printf 'sha256:%s\n' "$image"
}

generate_and_deploy() {
    site_generate > "$TEST_TEMP_DIR/log" 2>&1 || { cat "$TEST_TEMP_DIR/log"; return 1; }
    site_deploy
}

changes_of() { # <row>
    site_history alpha:1.0 ".[$1].changes | if . == null then \"unknown\" else \"+\(.summary.added) -\(.summary.removed) ~\(.summary.updated)\" end"
}

@test "history: a row is added when the image changes, and keeps its changes" {
    site_alpha
    local first second
    # The newer versions that the package repositories know
    export _DEPENDENCY_FRESHNESS_FIXTURE="$TEST_TEMP_DIR/newer.json"
    echo '{"latest":{"npm":{"leftpad":{"latest":"2.0.0"}}}}' > "$_DEPENDENCY_FRESHNESS_FIXTURE"
    # "unversioned" is in both documents, without a version.
    first=$(next_image 1 musl@1.0@apk zlib@1@apk nameless unversioned)
    generate_and_deploy
    [ "$(site_history alpha:1.0 'map([.digest, .created, .packages]) | tojson')" = "[[\"$first\",\"2026-12-01T10:00:00Z\",4]]" ]
    [ "$(changes_of 0)" = unknown ]
    [ "$(site_value alpha "$ALPHA | has(\"changelog\")")" = false ]

    second=$(next_image 2 musl@1.1@apk curl@8@apk leftpad@1.0.0@npm unnamed unversioned)
    generate_and_deploy
    [ "$(site_history alpha:1.0 'map([.digest, .created, .packages]) | tojson')" \
        = "[[\"$second\",\"2026-12-02T10:00:00Z\",5],[\"$first\",\"2026-12-01T10:00:00Z\",4]]" ]
    [ "$(changes_of 0)" = "+3 -2 ~1" ]
    [ "$(site_value alpha "$ALPHA.changelog.changes[] | select(.name == \"leftpad\") | [.version, .latest, .freshness] | tojson")" \
        = '["1.0.0","2.0.0","update-available"]' ]
    # The newer versions are asked to the image just read, not to what its tag names.
    run grep "^create " "$SERVICES/docker-requests"
    [ "$(sort -u <<< "$output")" = "create --platform linux/amd64 ghcr.io/oorabona/alpha@$second" ]
    [ "$(site_value alpha "$ALPHA.changelog.changes | map(.name) | sort | tojson")" = '["curl","leftpad","musl","nameless","unnamed","zlib"]' ]
    [ "$(site_value alpha "$ALPHA.build_history | map(.packages) | tojson")" = "[5,4]" ]

    # No change: the same rows, and the changes are not computed again.
    : > "$SERVICES/gh-requests"
    echo '{"latest":{"npm":{"leftpad":{"latest":"3.0.0"}}}}' > "$_DEPENDENCY_FRESHNESS_FIXTURE"
    cp "$SERVICES/history" "$TEST_TEMP_DIR/history-before"
    generate_and_deploy
    cmp "$SITE/docs/site/image-history.json" "$TEST_TEMP_DIR/history-before"
    [ "$(site_history alpha:1.0 length)" = 2 ]
    [ "$(changes_of 0)" = "+3 -2 ~1" ]
    run grep -c "attestation verify.*${first#sha256:}" "$SERVICES/gh-requests"
    [ "$output" -eq 0 ]

    # Nor when another document of the same image is the one used.
    sign "${second#sha256:}" 9 2026-12-02T09:00:00Z "${second#sha256:}" musl@1.1@apk
    generate_and_deploy
    [ "$(site_value alpha "$ALPHA.attestation_id")" = 9 ]
    [ "$(changes_of 0)" = "+3 -2 ~1" ]
}

@test "history: rows that cannot be listed are an error" {
    [ "$EUID" -ne 0 ] || skip "root reads every directory"
    mkdir -p "$TEST_TEMP_DIR/read/alpha/1.0" "$TEST_TEMP_DIR/read/beta/1.0"
    echo '[]' | tee "$TEST_TEMP_DIR/read/alpha/1.0/rows.json" > "$TEST_TEMP_DIR/read/beta/1.0/rows.json"
    echo '{"format":1,"tags":{}}' > "$TEST_TEMP_DIR/online.json"
    chmod 000 "$TEST_TEMP_DIR/read/beta"
    run bash -c 'cd "$1" && source helpers/published-image.sh && write_image_history "$2/read" "$2/online.json" "$2/new.json"' \
        _ "$PROJECT_ROOT" "$TEST_TEMP_DIR"
    chmod 700 "$TEST_TEMP_DIR/read/beta"
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_TEMP_DIR/new.json" ]
    run bash -c 'cd "$1" && source helpers/published-image.sh && sort() { return 1; }
        write_image_history "$2/read" "$2/online.json" "$2/new.json"' _ "$PROJECT_ROOT" "$TEST_TEMP_DIR"
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_TEMP_DIR/new.json" ]
}

@test "history: the marks of two tags of one image ask each thing once at a time" {
    site_setup
    site_container alpha 1.0 'versions:' '  - tag: "1.0"' '  - tag: "1"'
    local number image
    echo 'https://dl-cdn.alpinelinux.org/alpine/v3.21/main' > "$SERVICES/repositories"
    printf 'P:musl\nV:1.2\n\n' > "$TEST_TEMP_DIR/APKINDEX"
    tar -czf "$SERVICES/APKINDEX.tar.gz" -C "$TEST_TEMP_DIR" APKINDEX
    for number in 1 2; do
        image=$(next_image "$number" "musl@1.$((number - 1))@apk")
        cp "$SERVICES/tags/alpha/1.0" "$SERVICES/tags/alpha/1"
        generate_and_deploy
    done

    [ "$(site_value alpha '[.versions[].variants[0].changelog.changes[0] | [.to, .latest, .freshness]] | tojson')" \
        = '[["1.1","1.2","update-available"],["1.1","1.2","update-available"]]' ]
    # One tag does not remove the image that the other one reads.
    run grep -oE "^(create|cp|image rm)" "$SERVICES/docker-requests"
    [ "$output" = "$(printf '%s\n' create cp "image rm" create cp "image rm")" ]
    grep -qx "image rm ghcr.io/oorabona/alpha@$image" "$SERVICES/docker-requests"
    # The index of the package repository is downloaded once for the site.
    [ "$(grep -c "^https://dl-cdn.alpinelinux.org/alpine/v3.21/main/x86_64/APKINDEX.tar.gz$" "$SERVICES/requests")" -eq 1 ]
}

@test "history: a change of the arm64 image alone adds no row" {
    site_alpha
    local amd64 record
    amd64=$(put_image 2026-12-01T10:00:00Z)
    record="record:$amd64=$(put_record "$amd64" "$COMMIT_A")"
    sign "$amd64" 11 2026-12-01T11:00:00Z "$amd64" musl@1.0@apk
    serve alpha 1.0 "$(put_index "linux/amd64=$amd64" "linux/arm64=$(put_image 2026-12-01T10:00:00Z linux arm64)" "$record")"
    generate_and_deploy
    serve alpha 1.0 "$(put_index "linux/amd64=$amd64" "linux/arm64=$(put_image 2026-12-02T10:00:00Z linux arm64)" "$record")"
    generate_and_deploy
    [ "$(site_history alpha:1.0 length)" = 1 ]
    # The details of the amd64 image stay.
    [ "$(site_value alpha "$ALPHA | [.image_digest, .last_build_iso, .build_commit, .sbom_summary.total, .attestation_id] | tojson")" \
        = "[\"sha256:$amd64\",\"2026-12-01T10:00:00Z\",\"$COMMIT_A\",1,\"11\"]" ]
}

@test "history: going back to an earlier image adds a row" {
    site_alpha
    local first second
    first=$(next_image 1 musl@1.0@apk)
    generate_and_deploy
    second=$(next_image 2 musl@1.1@apk)
    generate_and_deploy
    serve alpha 1.0 "$(put_index "linux/amd64=${first#sha256:}")"
    generate_and_deploy
    [ "$(site_history alpha:1.0 'map(.digest) | tojson')" = "[\"$first\",\"$second\",\"$first\"]" ]
    [ "$(changes_of 0)" = "+0 -0 ~1" ]
    [ "$(site_history alpha:1.0 '.[0].changes.changes[0] | [.from, .to] | tojson')" = '["1.1","1.0"]' ]
}

@test "history: a missing document leaves the changes unknown, never zero" {
    site_alpha
    next_image 1 musl@1.0@apk
    generate_and_deploy
    next_image 2
    generate_and_deploy
    [ "$(site_history alpha:1.0 '.[0].packages')" = null ]
    [ "$(changes_of 0)" = unknown ]
    next_image 3 musl@1.0@apk
    generate_and_deploy
    [ "$(changes_of 0)" = unknown ]
    [ "$(site_history alpha:1.0 'map(.packages) | tojson')" = "[1,null,1]" ]
    [ "$(site_value alpha "$ALPHA.build_history | map([.packages, .changes]) | tojson")" = "[[1,null],[null,null],[1,null]]" ]
}

@test "history: a document signed later completes the last row" {
    site_alpha
    local second
    next_image 1 musl@1.0@apk
    generate_and_deploy
    second=$(next_image 2)
    generate_and_deploy
    sign "${second#sha256:}" 99 2026-12-03T11:00:00Z "${second#sha256:}" musl@1.1@apk zlib@1@apk
    generate_and_deploy
    [ "$(site_history alpha:1.0 length)" = 2 ]
    [ "$(site_history alpha:1.0 '.[0].packages')" = 2 ]
    [ "$(changes_of 0)" = "+1 -0 ~1" ]
    [ "$(site_history alpha:1.0 '.[1].packages')" = 1 ]

    # The document that arrives late is the one of the previous image.
    local third
    third=$(next_image 3)
    generate_and_deploy
    next_image 4 musl@1.1@apk
    generate_and_deploy
    [ "$(changes_of 0)" = unknown ]
    sign "${third#sha256:}" 98 2026-12-05T11:00:00Z "${third#sha256:}" musl@1.1@apk zlib@1@apk
    generate_and_deploy
    [ "$(changes_of 0)" = "+0 -1 ~0" ]
    # The row of that previous image does not change.
    [ "$(site_history alpha:1.0 '.[1] | [.packages, .changes] | tojson')" = "[null,null]" ]
}

@test "history: the image itself is not one of its changes" {
    site_alpha
    # The package that stands for the image has the number of the image as version.
    next_image 1 musl@1.0@apk
    generate_and_deploy
    next_image 2 musl@1.0@apk
    generate_and_deploy
    [ "$(changes_of 0)" = "+0 -0 ~0" ]
}

@test "history: each tag compares with its own previous image" {
    site_setup
    site_container alpha 1.0 'versions:' '  - tag: "1.0"' '  - tag: "2.0"'
    local one two three
    one=$(put_image 2026-12-01T10:00:00Z)
    two=$(put_image 2026-12-02T10:00:00Z)
    three=$(put_image 2026-12-03T10:00:00Z)
    sign "$one" 1 2026-12-01T11:00:00Z "$one" musl@1.0@apk
    sign "$two" 2 2026-12-02T11:00:00Z "$two" musl@1.0@apk zlib@1@apk curl@8@apk
    sign "$three" 3 2026-12-03T11:00:00Z "$three" musl@1.0@apk zlib@1@apk
    serve alpha 1.0 "$(put_index "linux/amd64=$one")"
    serve alpha 2.0 "$(put_index "linux/amd64=$two")"
    generate_and_deploy
    serve alpha 1.0 "$(put_index "linux/amd64=$three")"
    serve alpha 2.0 "$(put_index "linux/amd64=$three")"
    generate_and_deploy
    [ "$(site_history alpha:1.0 '.[0].changes.summary | [.added, .removed] | tojson')" = "[1,0]" ]
    [ "$(site_history alpha:2.0 '.[0].changes.summary | [.added, .removed] | tojson')" = "[0,1]" ]

    # A tag declared later starts its own history.
    echo '  - tag: "3.0"' >> "$SITE/alpha/variants.yaml"
    serve alpha 3.0 "$(put_index "linux/amd64=$three")"
    generate_and_deploy
    [ "$(site_history alpha:3.0 'map([.digest, .changes]) | tojson')" = "[[\"sha256:$three\",null]]" ]
    [ "$(site_history alpha:1.0 length)" = 2 ]
}

@test "history: the last ten images are kept" {
    site_alpha
    local number
    for number in 1 2 3 4 5 6 7 8 9 10; do
        printf '{"digest":"sha256:%064d","created":"2026-11-%02dT10:00:00Z","packages":%d,"changes":null}\n' "$number" "$number" "$number"
    done | jq -sc '{format: 1, tags: {"alpha:1.0": reverse, "retired:0.1": [.[0]]}}' > "$SERVICES/history"
    next_image 1
    generate_and_deploy
    [ "$(site_history alpha:1.0 'map(.packages) | tojson')" = "[null,10,9,8,7,6,5,4,3,2]" ]
    # A tag that the site no longer shows keeps its rows.
    [ "$(site_history retired:0.1 '.[0].packages')" = 1 ]
}

@test "history: a red generation changes nothing, and the next one catches up" {
    site_alpha
    local first second
    first=$(next_image 1 musl@1.0@apk)
    generate_and_deploy
    second=$(next_image 2 musl@1.1@apk)
    rm "$SITE/docs/site/image-history.json"
    # The document of the earlier image cannot be read.
    echo silent > "$SERVICES/broken/gh-${first#sha256:}"
    assert_red "alpha:1.0"
    generate_and_deploy
    [ "$(site_history alpha:1.0 'map(.digest) | tojson')" = "[\"$second\",\"$first\"]" ]
    [ "$(changes_of 0)" = "+0 -0 ~1" ]
}

@test "history: an image seen only by a generation that another replaced is missing, and nothing else changes" {
    site_alpha
    local first third
    first=$(next_image 1 musl@1.0@apk)
    generate_and_deploy
    # This one sees the second image, and is replaced before it is deployed.
    next_image 2 musl@1.1@apk zlib@1@apk
    site_generate > "$TEST_TEMP_DIR/log" 2>&1
    third=$(next_image 3 musl@1.2@apk)
    generate_and_deploy
    [ "$(site_history alpha:1.0 'map(.digest) | tojson')" = "[\"$third\",\"$first\"]" ]
    [ "$(changes_of 0)" = "+0 -0 ~1" ]
    [ "$(site_history alpha:1.0 '.[0].changes.changes[0] | [.from, .to] | tojson')" = '["1.0","1.2"]' ]
}

@test "history: an online answer that is not the history is red" {
    site_alpha
    serve alpha 1.0 "$(put_index "linux/amd64=$(put_image 2026-12-01T10:00:00Z)")"
    local answer
    for answer in '<html>down</html>' '' '{}' '{"format":2,"tags":{}}' \
        '{"format":1,"tags":{"alpha:1.0":[]}}' \
        '{"format":1,"tags":{"../x:1":[{"digest":"'"$BASE_DIGEST"'","created":null,"packages":1,"changes":null}]}}' \
        '{"format":1,"tags":{"alpha:1.0":[{"digest":"x; id","created":null,"packages":1,"changes":null}]}}'; do
        printf '%s' "$answer" > "$SERVICES/history"
        assert_red "image history" || { echo "answer: $answer"; return 1; }
    done
    rm "$SERVICES/history"
    echo silent > "$SERVICES/broken/history"
    assert_red "image history"
}

@test "site: a document of several megabytes goes through the generator" {
    site_alpha
    local image
    image=$(put_image 2026-12-01T10:00:00Z)
    serve alpha 1.0 "$(put_index "linux/amd64=$image")"
    sign "$image" 11 2026-12-01T11:00:00Z "$image"
    jq -c '.[0].verificationResult.statement.predicate.packages += [range(20000) | {
        SPDXID: "SPDXRef-p\(.)", name: "package-number-\(.)", versionInfo: "1.\(.)",
        externalRefs: [{referenceCategory: "PACKAGE-MANAGER", referenceType: "purl",
                        referenceLocator: "pkg:nuget/package-number-\(.)@1.\(.)"}]}]' \
        "$SERVICES/accepted/$image" > "$SERVICES/accepted/large"
    mv "$SERVICES/accepted/large" "$SERVICES/accepted/$image"
    [ "$(wc -c < "$SERVICES/accepted/$image")" -gt 4000000 ]

    run site_generate
    [ "$status" -eq 0 ] || { echo "$output" | tail; return 1; }
    [ "$(site_value alpha "$ALPHA.sbom_summary.total")" = 20000 ]
    [ "$(site_value alpha "$ALPHA.sbom_packages.nuget | length")" = 20000 ]
}

# ===========================================================================
# When the site is made and published
# ===========================================================================

# site_job_runs <build | deploy> <event> <jq change to the context>
site_job_runs() {
    local condition context
    condition=$(JOB="$1" yq -r '.jobs[strenv(JOB)].if' "$PROJECT_ROOT/.github/workflows/update-dashboard.yaml")
    context=$(jq -nc --arg event "$2" '{status: "success", github: {event_name: $event, ref: "refs/heads/master",
        event: {workflow_run: {conclusion: "success", event: "push", head_branch: "master"}}}}' | jq -c "$3")
    (cd "$PROJECT_ROOT" && python3 tests/gha_expression.py if "$condition" <<< "$context")
}

@test "the site is made and published after a green or a red build on master, and no other" {
    local job conclusion event
    # The build is the workflow whose end is listened to.
    [ "$(yq -o json -I 0 '.on.workflow_run.workflows' "$PROJECT_ROOT/.github/workflows/update-dashboard.yaml")" \
        = "$(yq -o json -I 0 '[.name]' "$PROJECT_ROOT/.github/workflows/auto-build.yaml")" ]
    for job in build deploy; do
        for conclusion in success failure; do
            [ "$(site_job_runs "$job" workflow_run ".github.event.workflow_run.conclusion = \"$conclusion\"")" = true ] \
                || { echo "$job does not run after $conclusion"; return 1; }
            [ "$(site_job_runs "$job" workflow_run ".github.event.workflow_run |= (.conclusion = \"$conclusion\" | .event = \"pull_request\")")" = false ]
            [ "$(site_job_runs "$job" workflow_run ".github.event.workflow_run |= (.conclusion = \"$conclusion\" | .head_branch = \"fix/x\")")" = false ]
        done
        for conclusion in cancelled skipped timed_out; do
            [ "$(site_job_runs "$job" workflow_run ".github.event.workflow_run.conclusion = \"$conclusion\"")" = false ]
        done
        [ "$(site_job_runs "$job" push .)" = true ]
        [ "$(site_job_runs "$job" schedule .)" = true ]
    done
    # A site that could not be made is never published.
    [ "$(yq -r '.jobs.deploy.needs' "$PROJECT_ROOT/.github/workflows/update-dashboard.yaml")" = build ]
    for event in workflow_run push schedule workflow_dispatch; do
        [ "$(site_job_runs deploy "$event" '.status = "failure"')" = false ] || { echo "deploy runs after a red $event"; return 1; }
    done
}

@test "the statistics jobs still wait for a green build" {
    local job event
    for job in collect-stats-snapshot commit-stats-snapshot; do
        [ "$(site_job_runs "$job" workflow_run '.needs."collect-stats-snapshot".result = "success"')" = true ]
        [ "$(site_job_runs "$job" workflow_run '.needs."collect-stats-snapshot".result = "success" | .github.event.workflow_run.conclusion = "failure"')" = false ]
        [ "$(site_job_runs "$job" workflow_run '.needs."collect-stats-snapshot".result = "success" | .github.event.workflow_run.event = "pull_request"')" = false ]
    done
    # Nothing is committed when the collection failed.
    for event in workflow_run push schedule workflow_dispatch; do
        [ "$(site_job_runs commit-stats-snapshot "$event" '.needs."collect-stats-snapshot".result = "failure" | .status = "failure"')" = false ] \
            || { echo "the snapshot is committed after a red $event"; return 1; }
    done
}
