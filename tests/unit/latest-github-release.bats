#!/usr/bin/env bats

# helpers/latest-github-release: the bearer token reaches curl only through a
# --config file, never in argv.

setup() {
    TEST_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    PROJECT_ROOT="$(cd "$TEST_DIR/../.." && pwd)"
    TEST_TEMP_DIR="$(mktemp -d)"
    HELPER="${PROJECT_ROOT}/helpers/latest-github-release"
    export GITHUB_API_URL="https://github.example/api/v3"
    export FAKE_CURL_ARGV_LOG="${TEST_TEMP_DIR}/argv.log"
    export FAKE_CURL_CONFIG_LOG="${TEST_TEMP_DIR}/config.log"
    unset GITHUB_TOKEN

    mkdir -p "${TEST_TEMP_DIR}/bin"
    cat > "${TEST_TEMP_DIR}/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_CURL_ARGV_LOG"
prev=""
for arg in "$@"; do
    if [[ "$prev" == "--config" ]]; then
        cat "$arg" >> "$FAKE_CURL_CONFIG_LOG"
    fi
    prev="$arg"
done
printf '{"tag_name":"v1.2.3","prerelease":false,"draft":false}\n'
EOF
    chmod +x "${TEST_TEMP_DIR}/bin/curl"
}

teardown() {
    rm -rf "$TEST_TEMP_DIR"
    unset GITHUB_API_URL GITHUB_TOKEN FAKE_CURL_ARGV_LOG FAKE_CURL_CONFIG_LOG
}

@test "token is sent through a curl config file, not argv" {
    run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" GITHUB_TOKEN="ghs_secretvalue" \
        "$HELPER" owner/repo --strip-v

    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "1.2.3" ]
    ! grep -q 'ghs_secretvalue' "$FAKE_CURL_ARGV_LOG"
    grep -q -- '--config' "$FAKE_CURL_ARGV_LOG"
    [ "$(cat "$FAKE_CURL_CONFIG_LOG")" = 'header = "Authorization: Bearer ghs_secretvalue"' ]
}

@test "without a token no config file is passed" {
    run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" "$HELPER" owner/repo --strip-v

    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "1.2.3" ]
    ! grep -q -- '--config' "$FAKE_CURL_ARGV_LOG"
    [ ! -e "$FAKE_CURL_CONFIG_LOG" ]
}

@test "a token that would break the config syntax is refused before curl runs" {
    run env PATH="${TEST_TEMP_DIR}/bin:${PATH}" GITHUB_TOKEN='bad"token' \
        "$HELPER" owner/repo --strip-v

    [ "$status" -ne 0 ]
    [ ! -e "$FAKE_CURL_CONFIG_LOG" ]
    ! grep -q 'bad"token' "$FAKE_CURL_ARGV_LOG" 2>/dev/null
}
