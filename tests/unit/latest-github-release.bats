#!/usr/bin/env bats

# helpers/latest-github-release: the bearer token reaches curl as a config read
# on stdin, never in curl's argv, on every API endpoint the helper falls back to.

bats_require_minimum_version 1.5.0

setup() {
    TEST_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    PROJECT_ROOT="$(cd "$TEST_DIR/../.." && pwd)"
    TEST_TEMP_DIR="$(mktemp -d)"
    HELPER="${PROJECT_ROOT}/helpers/latest-github-release"
    export GITHUB_API_URL="https://github.example/api/v3"
    export FAKE_CURL_ARGV_LOG="${TEST_TEMP_DIR}/argv.log"
    export FAKE_CURL_CONFIG_LOG="${TEST_TEMP_DIR}/config.log"
    # Endpoints that answer like a failed HTTP request (curl -f exit 22).
    export FAKE_CURL_FAIL=""
    unset GITHUB_TOKEN LATEST_GH_RELEASE_ERR_FILE

    mkdir -p "${TEST_TEMP_DIR}/bin"
    cat > "${TEST_TEMP_DIR}/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_CURL_ARGV_LOG"
url="${*: -1}"
prev=""
for arg in "$@"; do
    if [[ "$prev" == "--config" ]]; then
        [[ "$arg" == "-" ]] || { echo "config not read from stdin: $arg" >&2; exit 99; }
        printf '%s %s\n' "$(cat)" "$url" >> "$FAKE_CURL_CONFIG_LOG"
    fi
    prev="$arg"
done
case "$url" in
    */releases/latest) endpoint=latest ;;
    */releases\?*) endpoint=releases ;;
    */tags\?*) endpoint=tags ;;
    *) echo "unexpected url $url" >&2; exit 98 ;;
esac
if [[ " $FAKE_CURL_FAIL " == *" $endpoint "* ]]; then
    echo "curl: (22) The requested URL returned error: 403" >&2
    exit 22
fi
case "$endpoint" in
    latest) printf '{"tag_name":"v1.2.3","prerelease":false,"draft":false}\n' ;;
    releases) printf '[{"tag_name":"v1.2.2","prerelease":false,"draft":false,"published_at":"2026-01-01T00:00:00Z"}]\n' ;;
    tags) printf '[{"name":"v1.2.1"}]\n' ;;
esac
EOF
    chmod +x "${TEST_TEMP_DIR}/bin/curl"
}

teardown() {
    rm -rf "$TEST_TEMP_DIR"
    unset GITHUB_API_URL GITHUB_TOKEN FAKE_CURL_ARGV_LOG FAKE_CURL_CONFIG_LOG FAKE_CURL_FAIL LATEST_GH_RELEASE_ERR_FILE
}

run_helper() {
    run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" "$HELPER" owner/repo --strip-v
}

refute_token_in_argv() {
    [ -s "$FAKE_CURL_ARGV_LOG" ]
    if grep -Fq "$1" "$FAKE_CURL_ARGV_LOG"; then
        echo "token found in curl argv" >&2
        return 1
    fi
}

@test "token is sent as a stdin config on /releases/latest, not in argv" {
    export GITHUB_TOKEN="ghs_secretvalue"
    run --separate-stderr env PATH="${TEST_TEMP_DIR}/bin:${PATH}" "$HELPER" owner/repo --strip-v

    [ "$status" -eq 0 ]
    [ "$output" = "1.2.3" ]
    refute_token_in_argv ghs_secretvalue
    [ "$(cat "$FAKE_CURL_CONFIG_LOG")" = 'header = "Authorization: Bearer ghs_secretvalue" https://github.example/api/v3/repos/owner/repo/releases/latest' ]
}

@test "token is sent on the releases-list and tags fallbacks too" {
    export GITHUB_TOKEN="ghs_secretvalue"
    export FAKE_CURL_FAIL="latest releases"
    run_helper

    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "1.2.1" ]
    refute_token_in_argv ghs_secretvalue
    [ "$(wc -l < "$FAKE_CURL_ARGV_LOG")" -eq 3 ]
    [ "$(cat "$FAKE_CURL_CONFIG_LOG")" = 'header = "Authorization: Bearer ghs_secretvalue" https://github.example/api/v3/repos/owner/repo/releases/latest
header = "Authorization: Bearer ghs_secretvalue" https://github.example/api/v3/repos/owner/repo/releases?per_page=50
header = "Authorization: Bearer ghs_secretvalue" https://github.example/api/v3/repos/owner/repo/tags?per_page=100' ]
}

@test "without a token, or with an empty one, no config is passed" {
    local token_env
    for token_env in "" "GITHUB_TOKEN="; do
        rm -f "$FAKE_CURL_ARGV_LOG"
        # shellcheck disable=SC2086 # empty token_env must expand to nothing
        run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" $token_env "$HELPER" owner/repo --strip-v

        [ "$status" -eq 0 ]
        [ "${lines[-1]}" = "1.2.3" ]
        [ -s "$FAKE_CURL_ARGV_LOG" ]
        if grep -q -- '--config' "$FAKE_CURL_ARGV_LOG"; then
            echo "unexpected --config without a token (${token_env:-unset})" >&2
            return 1
        fi
        [ ! -e "$FAKE_CURL_CONFIG_LOG" ]
    done
}

@test "tokens that would break the config syntax are refused once, before any curl call" {
    local token
    for token in 'bad"token' 'bad\token' $'bad\ntoken' $'bad\ttoken' $'bad\rtoken'; do
        rm -f "$FAKE_CURL_ARGV_LOG"
        run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" GITHUB_TOKEN="$token" "$HELPER" owner/repo --strip-v

        [ "$status" -eq 1 ]
        [ "$(grep -c 'GITHUB_TOKEN must not contain' <<< "$output")" -eq 1 ]
        [ ! -e "$FAKE_CURL_ARGV_LOG" ]
    done
}

@test "curl errors are appended to LATEST_GH_RELEASE_ERR_FILE, with or without a token" {
    export FAKE_CURL_FAIL="latest releases tags"
    export LATEST_GH_RELEASE_ERR_FILE="${TEST_TEMP_DIR}/err.log"
    local token
    for token in "ghs_secretvalue" ""; do
        printf 'earlier line\n' > "$LATEST_GH_RELEASE_ERR_FILE"
        run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" GITHUB_TOKEN="$token" "$HELPER" owner/repo --strip-v

        [ "$status" -eq 1 ]
        [ "$(cat "$LATEST_GH_RELEASE_ERR_FILE")" = 'earlier line
curl: (22) The requested URL returned error: 403
curl: (22) The requested URL returned error: 403
curl: (22) The requested URL returned error: 403' ]
    done
}
