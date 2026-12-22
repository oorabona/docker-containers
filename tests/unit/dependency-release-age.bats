#!/usr/bin/env bats

# The 14-day wait before a dependency bump, driven through the check the monitor
# runs. Only the network is replaced: dated answers and an advisory service, at a
# fixed instant.

load "../test_helper"

NOW="2026-12-22T12:00:00Z"

setup() {
    setup_temp_dir
    ROOT="$TEST_TEMP_DIR/project"
    WEB="$TEST_TEMP_DIR/web"
    mkdir -p "$ROOT/scripts" "$ROOT/demo" "$WEB" "$TEST_TEMP_DIR/bin"
    cp -r "$PROJECT_ROOT/helpers" "$ROOT/helpers"
    cp "$PROJECT_ROOT/scripts/check-dependency-versions.sh" "$ROOT/scripts/"

    # Serves $WEB/<url without scheme and query, / as _>, or $WEB/osv_<subject>
    # for an advisory query. "HTTP <code>" as content answers that status; a
    # missing file is a 404. Advisory queries without a file have no advisory.
    cat > "$TEST_TEMP_DIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}" format="" data="" out=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -w|--write-out) format="$2"; shift ;;
        -o|--output) out="$2"; shift ;;
        --data) data="$2"; shift ;;
    esac
    shift
done
name="${url#https://}"; name="${name%%\?*}"; name="${name//\//_}"
if [[ -n "$data" ]]; then
    name="osv_$(jq -r '.commit // "\(.package.ecosystem)_\(.package.name)_\(.version)"' <<< "$data")"
    [[ -f "$WEB/$name" ]] || { printf '{}\n200'; exit 0; }
fi
code=200 body=""
if [[ -f "$WEB/$name" ]]; then body=$(<"$WEB/$name"); else code=404; fi
if [[ "$body" == "HTTP "* ]]; then code="${body#HTTP }"; body=""; fi
[[ "$out" == /dev/null ]] || printf '%s' "$body"
if [[ -n "$format" ]]; then printf "${format//%\{http_code\}/$code}"; fi
[[ ! -f "$WEB/$name.cut" ]] || exit 28
[[ "$code" -lt 400 ]] || exit 22
STUB
    printf '#!/bin/sh\nexit 1\n' > "$TEST_TEMP_DIR/bin/gh"
    cp "$TEST_TEMP_DIR/bin/gh" "$TEST_TEMP_DIR/bin/git"
    chmod +x "$TEST_TEMP_DIR/bin/"{curl,gh,git}
    export WEB PATH="$TEST_TEMP_DIR/bin:$PATH"
    RELEASE_AGE_NOW=$(jq -rn --arg t "$NOW" '$t | fromdateiso8601')
    export RELEASE_AGE_NOW
    unset GITHUB_TOKEN GITHUB_API_URL
}

teardown() {
    teardown_temp_dir
}

# dep <pinned version> <yaml of the source>
dep() {
    V="$1" S="$2" yq -n '.build_args.DEMO_VERSION = strenv(V)
        | .dependency_sources.DEMO_VERSION = (strenv(S) | from_yaml)
        | .dependency_sources.DEMO_VERSION.lifecycle = "tracked"' > "$ROOT/demo/config.yaml"
}

github() { dep "$1" "{type: github-release, repo: acme/demo${2:+, $2}}"; }
tags() { dep "$1" '{type: github-tag, repo: acme/demo, tag_filter: "^demo-[0-9.]+$", version_extract: "([0-9.]+)$"}'; }
gem() { dep "$1" '{type: rubygems, gem: demo}'; }
pypi() { dep "$1" '{type: pypi, package: demo}'; }

serve() { cat > "$WEB/$1"; }
GH="api.github.com_repos_acme_demo"

# releases <tag> <date> [<tag> <date>...]
releases() {
    printf '%s\t%s\n' "$@" | jq -Rn '[inputs | split("\t")
        | {tag_name: .[0], published_at: .[1], prerelease: false, draft: false}]' | serve "${GH}_releases"
}

# commit <tag> <40-hex sha> [date]
commit() {
    jq -n --arg s "$2" --arg d "${3:-2026-01-01T00:00:00Z}" \
        '{sha: $s, commit: {committer: {date: $d}}}' | serve "${GH}_commits_$1"
}

A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# advisories <commit, or ecosystem_name_version> <id...>
advisories() {
    local subject="$1"
    shift
    printf '%s\n' "$@" | jq -Rn '{vulns: [inputs | {id: .}]}' | serve "osv_$subject"
}

check() {
    RESULT="$("$ROOT/scripts/check-dependency-versions.sh" demo --json 2>/dev/null)"
    jq -e '.[0] | .container == "demo" and ([.updates, .held, .errors] | all(type == "array"))' <<< "$RESULT" > /dev/null
    UPDATES="$(jq -r '.[0].updates[] | "\(.current)>\(.latest)"' <<< "$RESULT")"
    HELD="$(jq -r '.[0].held[] | "\(.latest) \(.available_on)"' <<< "$RESULT")"
    ERRORS="$(jq -r '.[0].errors[]' <<< "$RESULT")"
}

# expect <updates> <held> <substring of the only error, or empty for none>
expect() {
    printf 'updates=[%s] held=[%s] errors=[%s]\n' "$UPDATES" "$HELD" "$ERRORS"
    [ "$UPDATES" = "$1" ] || return 1
    [ "$HELD" = "$2" ] || return 1
    if [[ -z "$3" ]]; then
        [ -z "$ERRORS" ]
    else
        [[ "$ERRORS" == "DEMO_VERSION: "*"$3"* ]]
    fi
}

@test "a release exactly 14 days old is proposed" {
    github 1.0.0
    releases v1.1.0 2026-12-08T12:00:00Z v1.0.0 2026-01-01T00:00:00Z
    commit v1.0.0 $A
    commit v1.1.0 $B
    check
    expect "1.0.0>1.1.0" "" ""
}

@test "a release one second younger waits" {
    github 1.0.0
    releases v1.1.0 2026-12-08T12:00:01Z v1.0.0 2026-01-01T00:00:00Z
    commit v1.0.0 $A
    commit v1.1.0 $B
    check
    expect "" "1.1.0 2026-12-22" ""
}

@test "a release a fraction of a second younger waits" {
    pypi 1.0
    echo '{"releases":{"1.1":[{"yanked":false,"upload_time_iso_8601":"2026-12-08T12:00:00.123456Z"}]}}' \
        | serve pypi.org_pypi_demo_json
    check
    expect "" "1.1 2026-12-22" ""
}

@test "the aged release is proposed with its own link and asset check while the newest waits" {
    github 1.6 'artifact_urls: ["https://dl.example/demo-${VERSION}.zip"]'
    releases jq-1.8 2026-12-20T00:00:00Z jq-1.7 2026-11-01T00:00:00Z jq-1.6 2026-01-01T00:00:00Z
    commit jq-1.6 $A
    commit jq-1.8 $B
    echo asset | serve "dl.example_demo-1.7.zip"
    check
    expect "1.6>1.7" "1.8 2027-01-03" ""
    [ "$(jq -r '.[0].updates[0].source_url' <<< "$RESULT")" = "https://github.com/acme/demo/releases/tag/jq-1.7" ]
    echo "HTTP 404" | serve "dl.example_demo-1.7.zip"
    check
    expect "" "1.8 2027-01-03" ""
}

@test "a young release that clears an advisory is proposed even when an aged one exists" {
    github 1.6
    releases jq-1.8 2026-12-20T00:00:00Z jq-1.7 2026-11-01T00:00:00Z jq-1.6 2026-01-01T00:00:00Z
    commit jq-1.6 $A
    commit jq-1.7 cccccccccccccccccccccccccccccccccccccccc
    commit jq-1.8 $B
    advisories $A OSV-1 OSV-2 OSV-3
    advisories $B OSV-2
    check
    expect "1.6>1.8" "" ""
    [ "$(jq -c '.[0].updates[0].advisories' <<< "$RESULT")" = '["OSV-1","OSV-3"]' ]

    # Without an aged release, and with a pinned version that left the list.
    releases jq-1.8 2026-12-20T00:00:00Z
    check
    expect "1.6>1.8" "" ""
}

@test "a young release that keeps the advisory waits" {
    github 1.6
    releases jq-1.8 2026-12-20T00:00:00Z jq-1.6 2026-01-01T00:00:00Z
    commit jq-1.6 $A
    commit jq-1.8 $B
    advisories $A OSV-1
    advisories $B OSV-1
    check
    expect "" "1.8 2027-01-03" ""
}

@test "an older or equal version is never proposed" {
    echo '[{"number":"4.1.2","prerelease":false,"created_at":"2026-01-01T00:00:00.000Z"}]' \
        | serve rubygems.org_api_v1_versions_demo.json
    local pin
    for pin in 4.1.2 4.1.10; do
        gem "$pin"
        check
        expect "" "" ""
        dep "$pin" '{type: rubygems, gem: demo, main_software: true}'
        check
        expect "" "" ""
    done
}

@test "a version older than the pinned one is not a fallback for a young one" {
    gem 4.1.2
    echo '[{"number":"4.1.3","prerelease":false,"created_at":"2026-12-20T00:00:00.000Z"},
           {"number":"4.1.1","prerelease":false,"created_at":"2026-01-01T00:00:00.000Z"}]' \
        | serve rubygems.org_api_v1_versions_demo.json
    check
    expect "" "4.1.3 2027-01-03" ""
}

@test "the main software of an image does not wait, but still needs its assets" {
    releases v1.1.0 2026-12-20T00:00:00Z v1.0.0 2026-01-01T00:00:00Z
    commit v1.0.0 $A
    commit v1.1.0 $B
    github 1.0.0
    check
    expect "" "1.1.0 2027-01-03" ""
    github 1.0.0 'main_software: true'
    check
    expect "1.0.0>1.1.0" "" ""
    github 1.0.0 'main_software: true, artifact_urls: ["https://dl.example/demo-${VERSION}.zip"]'
    check
    expect "" "" ""
}

@test "jekyll and ttyd are declared main software, bundler is not" {
    local gem
    for gem in bundler webrick jekyll jekyll-feed jekyll-seo-tag jekyll-sitemap; do
        echo '[{"number":"99.0.0","prerelease":false,"created_at":"2026-12-20T00:00:00.000Z"}]' \
            | serve "rubygems.org_api_v1_versions_${gem}.json"
    done
    cp "$PROJECT_ROOT/jekyll/config.yaml" "$ROOT/demo/config.yaml"
    check
    [ "$(jq -c '[.[0].updates[].name]' <<< "$RESULT")" = '["JEKYLL_VERSION"]' ]
    [ "$(jq -c '.[0].held | map(.name) | index("BUNDLER_VERSION") != null' <<< "$RESULT")" = true ]

    echo '[{"tag_name":"99.0.0","prerelease":false,"draft":false,"published_at":"2026-12-20T00:00:00Z"}]' \
        | serve api.github.com_repos_tsl0922_ttyd_releases
    echo asset | serve github.com_tsl0922_ttyd_releases_download_99.0.0_ttyd.x86_64
    echo asset | serve github.com_tsl0922_ttyd_releases_download_99.0.0_ttyd.aarch64
    cp "$PROJECT_ROOT/web-shell/config.yaml" "$ROOT/demo/config.yaml"
    check
    [ "$(jq -c '[.[0].updates[].name]' <<< "$RESULT")" = '["TTYD_VERSION"]' ]
}

@test "GitHub releases: drafts and pre-releases are skipped, the higher aged version wins over a later one" {
    github 1.0.0
    serve "${GH}_releases" <<'JSON'
[{"tag_name":"v3.0.0","prerelease":true,"draft":false,"published_at":"2026-01-05T00:00:00Z"},
 {"tag_name":"v2.9.0","prerelease":false,"draft":true,"published_at":"2026-01-05T00:00:00Z"},
 {"tag_name":"v1.1.9","prerelease":false,"draft":false,"published_at":"2026-12-01T00:00:00Z"},
 {"tag_name":"v1.10.0","prerelease":false,"draft":false,"published_at":"2026-11-01T00:00:00Z"}]
JSON
    check
    expect "1.0.0>1.10.0" "" ""

    # A repository with a pre-release only: its tag must not bring it back.
    echo '[{"tag_name":"v3.0.0","prerelease":true,"draft":false,"published_at":"2026-01-05T00:00:00Z"}]' | serve "${GH}_releases"
    echo '[{"name":"v3.0.0"},{"name":"v1.0.0"}]' | serve "${GH}_tags"
    commit v3.0.0 $B
    check
    expect "" "" ""
}

@test "GitHub tags: the release date counts, the commit date only without a release" {
    tags 1.0
    echo '[{"name":"other-9.9"},{"name":"demo-1.2"},{"name":"demo-1.1"},{"name":"demo-1.0"}]' | serve "${GH}_tags"
    commit demo-1.0 $A
    commit demo-1.1 $A 2026-11-01T00:00:00Z
    commit demo-1.2 $B 2026-01-02T00:00:00Z
    echo '{"published_at":"2026-12-20T00:00:00Z"}' | serve "${GH}_releases_tags_demo-1.2"
    check
    expect "1.0>1.1" "1.2 2027-01-03" ""
    [ "$(jq -r '.[0].updates[0].source_url' <<< "$RESULT")" = "https://github.com/acme/demo/tree/demo-1.1" ]
    echo '{"published_at":"2026-01-01T00:00:00Z","prerelease":true}' | serve "${GH}_releases_tags_demo-1.2"
    check
    expect "1.0>1.1" "" ""
}

@test "a repository that publishes only tags is dated by its commits" {
    github 1.0.0
    echo '[]' | serve "${GH}_releases"
    echo '[{"name":"v1.2.0"},{"name":"v1.1.0"},{"name":"v1.0.0"}]' | serve "${GH}_tags"
    commit v1.0.0 $A
    commit v1.2.0 $B 2026-12-20T00:00:00Z
    commit v1.1.0 $B 2026-11-01T00:00:00Z
    check
    expect "1.0.0>1.1.0" "1.2.0 2027-01-03" ""
}

@test "PyPI: yanked versions and pre-releases are skipped, the last file dates a version" {
    pypi 1.0
    serve pypi.org_pypi_demo_json <<'JSON'
{"info":{"version":"1.5"},"releases":{
 "1.6a1":[{"yanked":false,"upload_time_iso_8601":"2026-01-01T00:00:00.123456Z"}],
 "1.5":[{"yanked":true,"upload_time_iso_8601":"2026-01-01T00:00:00.123456Z"}],
 "1.4":[{"yanked":false,"upload_time_iso_8601":"2026-11-01T00:00:00.123456Z"},{"yanked":false,"upload_time_iso_8601":"2026-12-20T00:00:00.123456Z"}],
 "1.3.post1":[{"yanked":false,"upload_time_iso_8601":"2026-11-01T00:00:00.123456Z"},{"yanked":true,"upload_time_iso_8601":"2026-12-20T00:00:00.123456Z"}],
 "1.0":[{"yanked":false,"upload_time_iso_8601":"2026-01-01T00:00:00.123456Z"}]}}
JSON
    check
    expect "1.0>1.3.post1" "1.4 2027-01-03" ""
    advisories PyPI_demo_1.0 PYSEC-1 PYSEC-2
    advisories PyPI_demo_1.4 PYSEC-2
    check
    expect "1.0>1.4" "" ""
    [ "$(jq -c '.[0].updates[0].advisories' <<< "$RESULT")" = '["PYSEC-1"]' ]
}

@test "PyPI: a version with one undated file has no date" {
    pypi 1.0
    serve pypi.org_pypi_demo_json <<'JSON'
{"releases":{
 "1.2":[{"yanked":false,"upload_time_iso_8601":"2026-01-01T00:00:00Z"},{"yanked":false}],
 "1.1":[{"yanked":false,"upload_time_iso_8601":"2026-01-01T00:00:00Z"}]}}
JSON
    check
    expect "1.0>1.1" "1.2 null" "release date of 1.2 is unknown"
    [ "$(jq '.[0].held[0].available_on' <<< "$RESULT" | jq -r type)" = null ]
}

@test "a missing date is reported even below the proposed version" {
    pypi 1.0
    echo '{"releases":{"1.2":[{"yanked":false,"upload_time_iso_8601":"2026-01-01T00:00:00Z"}],"1.1":[{"yanked":false}]}}' \
        | serve pypi.org_pypi_demo_json
    check
    expect "1.0>1.2" "" "release date of 1.1 is unknown"
}

@test "RubyGems: pre-releases are skipped, and an advisory of the pinned gem lifts the wait" {
    gem 4.1.1
    serve rubygems.org_api_v1_versions_demo.json <<'JSON'
[{"number":"4.2.0.beta1","prerelease":true,"created_at":"2026-01-01T00:00:00.000Z"},
 {"number":"4.1.3","prerelease":false,"created_at":"2026-12-22T04:00:00.000Z"},
 {"number":"4.1.2","prerelease":false,"created_at":"2026-12-01T00:00:00.000Z"}]
JSON
    check
    expect "4.1.1>4.1.2" "4.1.3 2027-01-05" ""
    advisories RubyGems_demo_4.1.1 GHSA-1
    check
    expect "4.1.1>4.1.3" "" ""
    advisories RubyGems_demo_4.1.3 GHSA-1
    check
    expect "4.1.1>4.1.2" "4.1.3 2027-01-05" ""
}

@test "an advisory answer that fails or is incomplete keeps the version waiting and is reported" {
    github 1.0
    releases v1.1 2026-12-20T00:00:00Z v1.0 2026-01-01T00:00:00Z
    commit v1.0 $A
    commit v1.1 $B
    local answer
    for answer in "HTTP 503" '{"vulns":[{"id":"OSV-1"}],"next_page_token":"x"}'; do
        echo "$answer" | serve "osv_$A"
        check
        expect "" "1.1 2027-01-03" "advisories of 1.0 could not be read"
    done

    advisories $A OSV-1
    for answer in "HTTP 503" '{"next_page_token":"x"}' '{"code":3,"message":"unavailable"}' '{"vulns":false}' '{"vulns":[{}]}' ""; do
        echo "$answer" | serve "osv_$B"
        check
        expect "" "1.1 2027-01-03" "advisories of 1.1 could not be read"
    done

    # A complete-looking answer from a transfer that was cut.
    echo '{}' | serve "osv_$B"
    touch "$WEB/osv_$B.cut"
    check
    expect "" "1.1 2027-01-03" "advisories of 1.1 could not be read"
    mv "$WEB/osv_$B.cut" "$WEB/unused"

    # The commit of the newest version cannot be found.
    echo "HTTP 404" | serve "${GH}_commits_v1.1"
    check
    expect "" "1.1 2027-01-03" "advisories of 1.1 could not be read"

    # An aged release stays proposed.
    releases v1.1 2026-12-20T00:00:00Z v1.0.5 2026-11-01T00:00:00Z v1.0 2026-01-01T00:00:00Z
    check
    expect "1.0>1.0.5" "1.1 2027-01-03" "advisories of 1.1 could not be read"
}

@test "a tag whose release cannot be read has no date, even with an old commit" {
    tags 1.0
    echo '[{"name":"demo-1.2"},{"name":"demo-1.1"},{"name":"demo-1.0"}]' | serve "${GH}_tags"
    commit demo-1.2 $B
    commit demo-1.1 $A
    echo "HTTP 503" | serve "${GH}_releases_tags_demo-1.2"
    check
    expect "1.0>1.1" "1.2 null" "release date of 1.2 is unknown"
}

@test "an unreadable release list proposes nothing and never falls back to the tags" {
    github 1.0.0
    echo '[{"name":"v1.1.0"}]' | serve "${GH}_tags"
    commit v1.1.0 $B
    local answer
    for answer in "HTTP 503" '{"message":"unexpected"}' '[{"tag_name"' '[{"tag_name":"v1.1.0"}]' ""; do
        echo "$answer" | serve "${GH}_releases"
        check
        expect "" "" "GitHub API error"
    done
}

@test "an unreadable tag, PyPI or RubyGems list is reported and proposes nothing" {
    tags 1.0
    echo "HTTP 503" | serve "${GH}_tags"
    check
    expect "" "" "GitHub tag API error"
    pypi 1.0
    echo "HTTP 503" | serve pypi.org_pypi_demo_json
    check
    expect "" "" "PyPI API error"
    gem 1.0
    echo "HTTP 503" | serve rubygems.org_api_v1_versions_demo.json
    check
    expect "" "" "RubyGems API error"
}

@test "a tag source whose pattern extracts no version is an error, never a waiting version" {
    dep 1.0 '{type: github-tag, repo: acme/demo, tag_filter: "^demo-[0-9.]+$", version_extract: "^(demo-[0-9.]+)$"}'
    echo '[{"name":"demo-2.0"}]' | serve "${GH}_tags"
    commit demo-2.0 $B
    check
    expect "" "" "GitHub"
}

@test "the summary lists a waiting version with its day and never says up to date" {
    github 1.0
    releases v1.1 2026-12-20T00:00:00Z v1.0 2026-01-01T00:00:00Z
    commit v1.0 $A
    commit v1.1 $B
    run "$ROOT/scripts/check-dependency-versions.sh" demo --summary
    [ "$status" -eq 0 ]
    [[ "$output" == *"Container: demo"*"DEMO_VERSION: 1.1 waits until 2027-01-03"* ]]
    [[ "$output" == *"No update proposed, 1 waiting to be 14 days old."* ]]
    [[ "${output,,}" != *"up to date"* ]]

    github 1.1
    run "$ROOT/scripts/check-dependency-versions.sh" demo --summary
    [[ "$output" == *"No update proposed, 0 waiting to be 14 days old."* ]]
    [[ "${output,,}" != *"up to date"* ]]

    # Next to a proposal, and with an unknown date.
    github 1.0
    releases v1.2 "" v1.1 2026-11-01T00:00:00Z v1.0 2026-01-01T00:00:00Z
    run "$ROOT/scripts/check-dependency-versions.sh" demo --summary
    [[ "$output" == *"DEMO_VERSION: 1.0 → 1.1 (minor)"*"DEMO_VERSION: 1.2 waits until its release date is known"* ]]
}

@test "the action summary lists proposed and waiting versions apart" {
    github 1.0
    releases v1.2 2026-12-20T00:00:00Z v1.1 2026-11-01T00:00:00Z v1.0 2026-01-01T00:00:00Z
    commit v1.0 $A
    commit v1.2 $B
    yq -r '.runs.steps[] | select(.id == "check-deps") | .run' \
        "$PROJECT_ROOT/.github/actions/check-dependency-versions/action.yaml" > "$ROOT/step.sh"
    cd "$ROOT"
    export REQUESTED_CONTAINER=demo GITHUB_OUTPUT="$ROOT/out" GITHUB_STEP_SUMMARY="$ROOT/summary"
    bash ./step.sh
    grep -qF '| Container | Dependency | Current | Proposed | Change |' summary
    grep -qF '| demo | DEMO_VERSION | 1.0 | 1.1 | minor |' summary
    grep -qF '| demo | DEMO_VERSION | 1.0 | 1.2 | 2027-01-03 |' summary

    : > summary
    : > out
    releases v1.2 2026-12-20T00:00:00Z v1.0 2026-01-01T00:00:00Z
    bash ./step.sh
    grep -qF '| demo | DEMO_VERSION | 1.0 | 1.2 | 2027-01-03 |' summary
    grep -qxF 'dep_update_count=0' out
    grep -qxF 'containers_with_dep_updates=[]' out

    releases v1.2 "" v1.0 2026-01-01T00:00:00Z
    bash ./step.sh
    grep -qF '| demo | DEMO_VERSION | 1.0 | 1.2 | release date unknown |' summary
}
