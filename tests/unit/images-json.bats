#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

# Tests for the machine-readable image list published with the dashboard.
# The scripts run as the workflow runs them; only curl and gh are replaced.

setup() {
    REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    FIXTURES="$REPO_ROOT/tests/fixtures/images-json"
    WORK="$BATS_TEST_TMPDIR"
    export STUB_ROOT="$WORK/web"
    export GHCR_CACHE_DIR="$WORK/cache"
    mkdir -p "$WORK/bin" "$STUB_ROOT"
    ln -s "$FIXTURES/curl-stub.sh" "$WORK/bin/curl"
    printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/gh"
    chmod +x "$WORK/bin/gh"
    export PATH="$WORK/bin:$PATH"

    LIST="$WORK/containers.yml"
    OUT="$WORK/images.json"
    cp "$FIXTURES/containers.yml" "$LIST"
}

# put <image> <manifests|blobs> <tag, or "" to store by digest> <body>
# Prints the digest of the stored body.
put() {
    local dir="$STUB_ROOT/ghcr.io/v2/oorabona/$1/$2" digest
    digest="sha256:$(printf '%s' "$4" | sha256sum | cut -d' ' -f1)"
    mkdir -p "$dir"
    printf '%s' "$4" > "$dir/${3:-$digest}"
    printf '%s' "$digest"
}

# index_entry <image> <os> <architecture> <layers JSON>
index_entry() {
    local digest
    digest=$(put "$1" manifests "" "{\"config\":{\"size\":7},\"layers\":$4}")
    printf '{"digest":"%s","platform":{"os":"%s","architecture":"%s"}}' "$digest" "$2" "$3"
}

# put_index <image> <tag> <entry>...
put_index() {
    local image="$1" tag="$2" IFS=,
    shift 2
    put "$image" manifests "$tag" "{\"manifests\":[$*]}" >/dev/null
}

# put_plain <image> <tag> <os> <architecture>
put_plain() {
    local config
    config=$(put "$1" blobs "" "{\"os\":\"$3\",\"architecture\":\"$4\"}")
    put "$1" manifests "$2" "{\"config\":{\"size\":9,\"digest\":\"$config\"},\"layers\":[{\"size\":40},{\"size\":2}]}" >/dev/null
}

# A registry that answers for every tag of the fixture list.
full_registry() {
    put_index tor 1.2-alpine-monitoring "$(index_entry tor linux amd64 '[{"size":300}]')"
    put_index tor 1.2-alpine "$(index_entry tor linux amd64 '[{"size":100},{"size":23}]')" \
        "$(index_entry tor linux arm64 '[{"size":200}]')"
    put_index tor 1.1-alpine "$(index_entry tor linux amd64 '[{"size":90}]')"
    put_index runner 2.0-windows "$(index_entry runner windows amd64 '[{"size":6}]')" \
        "$(index_entry runner unknown unknown '[{"size":1}]')"
    put_index runner 2.0 "$(index_entry runner linux amd64 '[{"size":5}]')"
    put_plain debian trixie linux arm64
}

# same_json <actual> <expected>: equal values, whatever the order of the keys.
same_json() {
    echo "actual: $1"
    jq -ne --argjson actual "$1" --argjson expected "$2" '$actual == $expected' >/dev/null
}

# The whole list for full_registry, without its date.
COMPLETE=$(cat <<'JSON'
{"format":1,"images":[
 {"name":"tor","description":"Sert \"PHP\" & <Composer>, élégamment",
  "registry":"ghcr.io/oorabona/tor","defaultTag":"1.2-alpine-monitoring","tags":[
  {"tag":"1.2-alpine-monitoring","version":"1.2","platforms":[
   {"os":"linux","architecture":"amd64","bytes":300}]},
  {"tag":"1.2-alpine","version":"1.2","platforms":[
   {"os":"linux","architecture":"amd64","bytes":123},{"os":"linux","architecture":"arm64","bytes":200}]},
  {"tag":"1.1-alpine","version":"1.1","platforms":[
   {"os":"linux","architecture":"amd64","bytes":90}]}]},
 {"name":"runner","description":"Runs jobs",
  "registry":"ghcr.io/oorabona/runner","defaultTag":"2.0-windows","tags":[
  {"tag":"2.0-windows","version":"2.0","platforms":[
   {"os":"windows","architecture":"amd64","bytes":6}]},
  {"tag":"2.0","version":"2.0","platforms":[
   {"os":"linux","architecture":"amd64","bytes":5}]}]},
 {"name":"debian","description":"Plain Debian",
  "registry":"ghcr.io/oorabona/debian","defaultTag":"trixie","tags":[
  {"tag":"trixie","version":"trixie","platforms":[
   {"os":"linux","architecture":"arm64","bytes":42}]}]}]}
JSON
)

generate() {
    run "$REPO_ROOT/scripts/generate-images-json.sh" "$LIST" "$OUT"
}

platforms() {
    run bash -c 'source "$1/helpers/registry-utils.sh"; ghcr_get_platforms "$2" "$3"' _ \
        "$REPO_ROOT" "$1" "$2"
}

@test "writes every image and tag" {
    full_registry
    local before after
    before=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    generate
    after=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    [ "$status" -eq 0 ]

    jq -e --arg before "$before" --arg after "$after" '$before <= .date and .date <= $after' "$OUT"
    same_json "$(jq 'del(.date)' "$OUT")" "$COMPLETE"
}

@test "reads each platform and configuration once" {
    # Objects addressed by digest are shared with the sizes of the dashboard.
    full_registry
    run bash -c 'source "$1/helpers/registry-utils.sh"
        ghcr_get_manifest_sizes oorabona/tor 1.2-alpine' _ "$REPO_ROOT"
    [ "$status" -eq 0 ]
    generate
    [ "$status" -eq 0 ]
    generate
    [ "$status" -eq 0 ]
    grep -q '/blobs/sha256:' "$STUB_ROOT/calls"
    [ -z "$(grep '/sha256:' "$STUB_ROOT/calls" | sort | uniq -d)" ]
}

@test "ignores attestations" {
    put_index runner 2.0 "$(index_entry runner linux amd64 '[{"size":5}]')" \
        "$(index_entry runner windows amd64 '[{"size":6}]')" \
        "$(index_entry runner unknown unknown '[{"size":1}]')"
    platforms oorabona/runner 2.0
    [ "$status" -eq 0 ]
    same_json "$output" '[{"os":"linux","architecture":"amd64","bytes":5},{"os":"windows","architecture":"amd64","bytes":6}]'
}

@test "reads a single-platform tag" {
    put_plain debian trixie linux arm64
    platforms oorabona/debian trixie
    [ "$status" -eq 0 ]
    same_json "$output" '[{"os":"linux","architecture":"arm64","bytes":42}]'
    put_plain debian windows windows amd64
    platforms oorabona/debian windows
    [ "$status" -eq 0 ]
    same_json "$output" '[{"os":"windows","architecture":"amd64","bytes":42}]'
}

@test "prints nothing when a single-platform tag has no complete answer" {
    local config manifests="$STUB_ROOT/ghcr.io/v2/oorabona/debian/manifests"
    for config in '{"architecture":"arm64"}' '{"os":"linux"}' unreadable no-manifest; do
        rm -rf "$GHCR_CACHE_DIR"
        put_plain debian trixie linux arm64
        case "$config" in
            unreadable)
                echo 503 > "$STUB_ROOT/ghcr.io/v2/oorabona/debian/blobs/$(jq -r .config.digest "$manifests/trixie").status" ;;
            no-manifest) echo 503 > "$manifests/trixie.status" ;;
            *) put debian manifests trixie \
                "{\"config\":{\"digest\":\"$(put debian blobs "" "$config")\"},\"layers\":[{\"size\":42}]}" >/dev/null ;;
        esac
        run --separate-stderr bash -c 'source "$1/helpers/registry-utils.sh"
            ghcr_get_platforms oorabona/debian trixie' _ "$REPO_ROOT"
        echo "[$config] -> $status: $output"
        [ "$status" -eq 1 ]
        [ -z "$output" ]
        rm -f "$STUB_ROOT"/ghcr.io/v2/oorabona/debian/*/*.status
    done
}

@test "refuses a partial list" {
    full_registry
    echo 503 > "$STUB_ROOT/ghcr.io/v2/oorabona/tor/manifests/1.2-alpine-monitoring.status"
    printf 'previous' > "$OUT"
    generate
    [ "$status" -eq 1 ]
    [[ "$output" == *"oorabona/tor:1.2-alpine-monitoring"* ]]
    [ "$(cat "$OUT")" = previous ]
    [ -z "$(find "$WORK" -maxdepth 1 -name 'images.json.*')" ]
}

@test "refuses a list when one platform of a tag cannot be read" {
    full_registry
    digest=$(jq -r '.manifests[1].digest' "$STUB_ROOT/ghcr.io/v2/oorabona/tor/manifests/1.2-alpine")
    echo 503 > "$STUB_ROOT/ghcr.io/v2/oorabona/tor/manifests/$digest.status"
    printf 'previous' > "$OUT"
    generate
    [ "$status" -eq 1 ]
    [ "$(cat "$OUT")" = previous ]
}

@test "prints nothing when a tag has no complete answer" {
    local good entries
    good=$(index_entry runner linux amd64 '[{"size":5}]')
    for entries in "$(index_entry runner unknown unknown '[{"size":1}]')" "" \
        "$good,$(jq -c 'del(.platform.os)' <<<"$good")" \
        "$good,$(jq -c 'del(.platform.architecture)' <<<"$good")" \
        "$good,{\"digest\":\"sha256:$(printf '0%.0s' {1..64})\",\"platform\":{\"os\":\"linux\",\"architecture\":\"arm64\"}}"; do
        rm -rf "$GHCR_CACHE_DIR"
        put_index runner 2.0 "$entries"
        run --separate-stderr bash -c 'source "$1/helpers/registry-utils.sh"
            ghcr_get_platforms oorabona/runner 2.0' _ "$REPO_ROOT"
        echo "[$entries] -> $status: $output"
        [ "$status" -eq 1 ]
        [ -z "$output" ]
    done
}

@test "tells an unknown size from an empty image" {
    put_index runner 2.0 "$(index_entry runner linux amd64 '[{"size":300},{}]')" \
        "$(index_entry runner linux arm64 '[{}]')" \
        "$(index_entry runner windows amd64 null)" \
        "$(index_entry runner linux riscv64 '[]')"
    platforms oorabona/runner 2.0
    [ "$status" -eq 0 ]
    same_json "$output" '[{"os":"linux","architecture":"amd64","bytes":null},
        {"os":"linux","architecture":"arm64","bytes":null},
        {"os":"windows","architecture":"amd64","bytes":null},
        {"os":"linux","architecture":"riscv64","bytes":0}]'
}

@test "accepts an unknown size" {
    full_registry
    put_index tor 1.1-alpine "$(index_entry tor linux amd64 '[{"size":300},{}]')"
    generate
    [ "$status" -eq 0 ]
    same_json "$(jq '.images[0].tags[2].platforms' "$OUT")" '[{"os":"linux","architecture":"amd64","bytes":null}]'
}

@test "refuses an invalid list" {
    full_registry
    local change reason
    while IFS='@' read -r change reason; do
        cp "$FIXTURES/containers.yml" "$LIST"
        yq -i "$change" "$LIST"
        printf 'previous' > "$OUT"
        generate
        echo "$change -> $status: $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"$reason"* ]]
        [ "$(cat "$OUT")" = previous ]
    done <<'CASES'
. = []@no image
.[1].name = "tor"@image tor appears twice
.[0].versions[0].variants[1].tag = "1.1-alpine"@tor:1.1-alpine appears twice
.[0].versions[0].variants[1].tag = null@tor has an empty value
.[0].versions[0].tag = null@tor has an empty value
.[0].description = ""@tor has an empty value
.[1].name = null@has an empty value
.[1].github_username = null@runner has no registry owner
.[0].versions[0].variants = [] | .[0].current_version = "9.9"@default tag 9.9 is not a tag of tor
CASES
}

# --- publication ------------------------------------------------------------

# A complete list, as a former run published it.
PREVIOUS='{"format":1,"date":"2026-12-20T07:00:00Z","images":[{"name":"old","description":"Old one",
 "registry":"ghcr.io/oorabona/old","defaultTag":"1","tags":[{"tag":"1","version":"1","platforms":[
  {"os":"linux","architecture":"amd64","bytes":7}]}]}]}'
ONLINE=oorabona.github.io/docker-containers/images.json

# publish_with_online <body>: the site already serves <body> as its list.
publish_with_online() {
    mkdir -p "$STUB_ROOT/$(dirname "$ONLINE")"
    printf '%s' "$1" > "$STUB_ROOT/$ONLINE"
    publish
}

publish() {
    run "$REPO_ROOT/scripts/publish-images-json.sh" "$LIST" "$OUT"
}

@test "publishes the new list when it is complete" {
    full_registry
    publish_with_online "$PREVIOUS"
    [ "$status" -eq 0 ]
    [[ "$output" != *"::warning::"* ]]
    same_json "$(jq 'del(.date)' "$OUT")" "$COMPLETE"
}

@test "keeps the published file when the build fails" {
    full_registry
    echo 503 > "$STUB_ROOT/ghcr.io/v2/oorabona/runner/manifests/2.0.status"
    # The second name shows whether the output is replaced or written in place.
    printf 'local' > "$OUT"
    ln "$OUT" "$WORK/held"
    publish_with_online "$PREVIOUS"
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::"* ]]
    same_json "$(cat "$OUT")" "$PREVIOUS"
    [ "$(cat "$WORK/held")" = local ]
    [ -z "$(find "$WORK" -maxdepth 1 -name 'images.json.*')" ]
}

@test "publishes nothing at first failure" {
    publish
    [ "$status" -eq 0 ]
    [ ! -e "$OUT" ]
    [ "$(grep -c '^::warning::' <<<"$output")" -eq 1 ]
}

@test "refuses an invalid online file" {
    local body
    for body in '<!DOCTYPE html><title>Not found</title>' '{"format":1,"images":[]}' '{"format":2,"images":[{}]}'; do
        publish_with_online "$body"
        echo "$body -> $output"
        [ "$status" -eq 0 ]
        [ ! -e "$OUT" ]
        [ "$(grep -c '^::warning::' <<<"$output")" -eq 1 ]
    done
}
