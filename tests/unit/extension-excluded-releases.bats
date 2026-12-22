#!/usr/bin/env bats

# `excluded_releases` in postgres/extensions/config.yaml, driven through the
# dependency check the monitor runs. Only the GitHub API is replaced.

load "../test_helper"

setup() {
    setup_temp_dir
    ROOT="$TEST_TEMP_DIR/project"
    API="$TEST_TEMP_DIR/api"
    mkdir -p "$ROOT/scripts" "$ROOT/postgres/extensions" "$API" "$TEST_TEMP_DIR/bin"
    cp -r "$PROJECT_ROOT/helpers" "$ROOT/helpers"
    cp "$PROJECT_ROOT/scripts/check-dependency-versions.sh" "$ROOT/scripts/"

    # Serves $API/{releases,tags}; a missing file is an HTTP 404. Every commit
    # is old and no advisory is known.
    cat > "$TEST_TEMP_DIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
file="${url##*/}"
file="$API/${file%%\?*}"
code=200
if [[ "$url" == */commits/* ]]; then
    echo '{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}'
elif [[ "$url" == *osv.dev* ]]; then
    echo '{}'
elif [[ -f "$file" ]]; then
    cat "$file"
else
    code=404
fi
# A caller that asks for the status reads it on the last line.
[[ "$*" != *http_code* ]] || printf '\n%s' "$code"
STUB
    printf '#!/bin/sh\nexit 1\n' > "$TEST_TEMP_DIR/bin/gh"
    chmod +x "$TEST_TEMP_DIR/bin/curl" "$TEST_TEMP_DIR/bin/gh"
    # Every release below is more than 14 days old, unless a test moves the clock.
    clock 2027-01-22T00:00:00Z
    export API PATH="$TEST_TEMP_DIR/bin:$PATH"
    unset GITHUB_TOKEN
}

teardown() {
    teardown_temp_dir
}

# clock <instant of the run>
clock() {
    RELEASE_AGE_NOW=$(jq -rn --arg t "$1" '$t | fromdateiso8601')
    export RELEASE_AGE_NOW
}

# config <version> [excluded_releases]
config() {
    V="$1" yq -n '.extensions.demo = {"version": strenv(V), "repo": "acme/demo"}' \
        > "$ROOT/postgres/extensions/config.yaml"
    if [[ -n "${2:-}" ]]; then
        X="$2" yq -i '.extensions.demo.excluded_releases = strenv(X)' "$ROOT/postgres/extensions/config.yaml"
    fi
}

# check: sets UPDATES ("current>latest" lines), HELD (version and day) and ERRORS (count)
check() {
    local out
    out="$("$ROOT/scripts/check-dependency-versions.sh" postgres --json 2>/dev/null)"
    UPDATES="$(jq -r '.[0].updates[] | "\(.current)>\(.latest)"' <<< "$out")"
    HELD="$(jq -r '.[0].held[] | "\(.latest) \(.available_on)"' <<< "$out")"
    ERRORS="$(jq -r '[.. | objects | .errors? // empty | .[]] | length' <<< "$out")"
}

# 13.6.0 is a maintenance release published after 14.4.1.
serve_releases() {
    cat > "$API/releases" <<'JSON'
[{"tag_name":"v15.0.0","prerelease":false,"draft":false,"published_at":"2026-12-16T00:00:00Z"},
 {"tag_name":"v13.6.0","prerelease":false,"draft":false,"published_at":"2026-12-04T20:20:28Z"},
 {"tag_name":"v14.4.1","prerelease":false,"draft":false,"published_at":"2026-12-04T20:17:17Z"},
 {"tag_name":"v14.3.0","prerelease":false,"draft":false,"published_at":"2026-10-23T00:00:00Z"},
 {"tag_name":"v13.5.0","prerelease":false,"draft":false,"published_at":"2026-05-01T00:00:00Z"}]
JSON
}

@test "an excluded major is skipped for the highest release left, not the last published" {
    serve_releases
    config 14.3.0 '^(1[5-9]|[2-9][0-9])\.'
    check
    [ "$UPDATES" = "14.3.0>14.4.1" ]
    [ "$ERRORS" = 0 ]
}

@test "a young extension release waits and the highest aged one is offered, not the last published" {
    serve_releases
    config 13.5.0
    clock 2026-12-28T00:00:00Z
    check
    [ "$UPDATES" = "13.5.0>14.4.1" ]
    [ "$HELD" = "15.0.0 2026-12-30" ]
    [ "$ERRORS" = 0 ]
}

@test "an excluded release is not listed as waiting" {
    serve_releases
    config 14.3.0 '^(1[5-9]|[2-9][0-9])\.'
    clock 2026-12-28T00:00:00Z
    check
    [ "$UPDATES" = "14.3.0>14.4.1" ]
    [ "$HELD" = "" ]
}

@test "no update is offered when only the excluded release is newer" {
    serve_releases
    config 14.4.1 '^(1[5-9]|[2-9][0-9])\.'
    check
    [ "$UPDATES" = "" ]
    [ "$ERRORS" = 0 ]
}

@test "an extension without excluded_releases still gets the latest release" {
    serve_releases
    config 14.4.1
    check
    [ "$UPDATES" = "14.4.1>15.0.0" ]
}

@test "in a tags-only repository the excluded version is skipped" {
    echo '[]' > "$API/releases"
    echo '[{"name":"v1.0.0"},{"name":"v0.8.7"},{"name":"v0.8.6"}]' > "$API/tags"
    config 0.8.7 '^1\.0\.0$'
    check
    [ "$UPDATES" = "" ]
    [ "$ERRORS" = 0 ]
}

@test "the release after an excluded one is offered" {
    echo '[]' > "$API/releases"
    echo '[{"name":"v1.0.1"},{"name":"v1.0.0"},{"name":"v0.8.7"}]' > "$API/tags"
    config 0.8.7 '^1\.0\.0$'
    check
    [ "$UPDATES" = "0.8.7>1.0.1" ]
}

@test "an unreadable release list names the extension" {
    echo '{"message":"unexpected"}' > "$API/releases"
    config 14.4.1
    local out
    out="$("$ROOT/scripts/check-dependency-versions.sh" postgres --json 2>/dev/null)"
    [ "$(jq -c '.[0] | [.updates, .held, .errors]' <<< "$out")" = '[[],[],["demo: failed to fetch latest version"]]' ]
}

@test "an invalid regex is reported and never lets a release through" {
    serve_releases
    config 14.4.1 '^(15'
    check
    [ "$UPDATES" = "" ]
    [ "$ERRORS" = 1 ]
}
