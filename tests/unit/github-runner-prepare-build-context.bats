#!/usr/bin/env bats

# Unit tests for github-runner/prepare-build-context.sh: the download of the runner
# archive, its retries, and what it leaves in the build context.

load "../test_helper"

setup() {
    setup_temp_dir
    mkdir -p "$TEST_TEMP_DIR/github-runner" "$TEST_TEMP_DIR/helpers" "$TEST_TEMP_DIR/bin"
    cp "$PROJECT_ROOT/github-runner/prepare-build-context.sh" "$TEST_TEMP_DIR/github-runner/"
    cp "$HELPERS_DIR/logging.sh" "$HELPERS_DIR/retry.sh" "$TEST_TEMP_DIR/helpers/"

    # curl stub: fail with exit 22 (HTTP error) for the first $CURL_FAILURES
    # calls that download the runner archive, after writing a part of it, then succeed.
    # The archive holds its URL.
    echo 0 > "$TEST_TEMP_DIR/curl-calls"
    cat > "$TEST_TEMP_DIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    [[ "${args[$i]}" == "-o" ]] && out="${args[$((i + 1))]}"
done
[[ -n "$out" ]] || exit 22
n=$(cat "$CURL_COUNT_FILE")
echo $((n + 1)) > "$CURL_COUNT_FILE"
if (( n < ${CURL_FAILURES:-0} )); then
    printf 'a part' > "$out"
    exit 22
fi
printf 'curl %s' "${args[1]}" > "$out"
STUB
    chmod +x "$TEST_TEMP_DIR/bin/curl"

    export CURL_COUNT_FILE="$TEST_TEMP_DIR/curl-calls"
    export PATH="$TEST_TEMP_DIR/bin:$PATH"
    export RUNNER_FETCH_DELAY=0
    unset GITHUB_TOKEN
}

teardown() {
    teardown_temp_dir
}

@test "prepare-build-context: retries a transient download failure then succeeds" {
    export CURL_FAILURES=2
    run bash "$TEST_TEMP_DIR/github-runner/prepare-build-context.sh" 9.9.9 amd64 windows
    [ "$status" -eq 0 ]
    [ "$(cat "$CURL_COUNT_FILE")" -eq 3 ]
    [ -s "$TEST_TEMP_DIR/github-runner/runner.zip" ]
}

@test "prepare-build-context: fails after exhausting the download attempts" {
    export CURL_FAILURES=99
    export RUNNER_FETCH_ATTEMPTS=3
    run bash "$TEST_TEMP_DIR/github-runner/prepare-build-context.sh" 9.9.9 amd64 windows
    [ "$status" -ne 0 ]
    [ "$(cat "$CURL_COUNT_FILE")" -eq 3 ]
}

# _prepare <argument>...: runs the script, without a second attempt.
_prepare() {
    RUNNER_FETCH_ATTEMPTS=1 run bash "$TEST_TEMP_DIR/github-runner/prepare-build-context.sh" "$@"
}

# _archives: what the build context holds besides the script, as <file>: <content>.
_archives() {
    (cd "$TEST_TEMP_DIR/github-runner" && shopt -s nullglob && for file in runner*; do echo "$file: $(< "$file")"; done)
}

RELEASES=https://github.com/actions/runner/releases/download

@test "prepare-build-context: each Linux version has its own archive, for the architecture asked" {
    _prepare 2.339.1 amd64 linux
    [ "$status" -eq 0 ]
    _prepare 2.339.0 amd64 linux
    [ "$status" -eq 0 ]
    [ "$(_archives)" = "runner-2.339.0.tar.gz: curl $RELEASES/v2.339.0/actions-runner-linux-x64-2.339.0.tar.gz
runner-2.339.1.tar.gz: curl $RELEASES/v2.339.1/actions-runner-linux-x64-2.339.1.tar.gz" ]

    # An archive already there, here the one of the other architecture, is replaced.
    _prepare 2.339.0 arm64 linux
    [ "$status" -eq 0 ]
    [ "$(_archives)" = "runner-2.339.0.tar.gz: curl $RELEASES/v2.339.0/actions-runner-linux-arm64-2.339.0.tar.gz
runner-2.339.1.tar.gz: curl $RELEASES/v2.339.1/actions-runner-linux-x64-2.339.1.tar.gz" ]
}

@test "prepare-build-context: a failed download leaves its version without archive, and the others as they are" {
    echo "an older one" > "$TEST_TEMP_DIR/github-runner/runner-2.339.0.tar.gz"
    echo "ready" > "$TEST_TEMP_DIR/github-runner/runner-2.339.1.tar.gz"
    CURL_FAILURES=99 _prepare 2.339.0 amd64 linux
    [ "$status" -eq 1 ]
    [[ "$output" == *"Runner agent 2.339.0 was not downloaded"* ]]
    [ "$(_archives)" = "runner-2.339.1.tar.gz: ready" ]
}

@test "prepare-build-context: gh downloads when there is a token, and its failure names the version and hides the token" {
    cat > "$TEST_TEMP_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
[[ "$GH_RESULT" == empty ]] && exit 0
while [[ $# -gt 0 ]]; do
    case "$1" in --pattern) file="$2" ;; --dir) directory="$2" ;; esac
    shift
done
printf 'gh %s' "$file" > "$directory/$file"
exit "$GH_RESULT"
STUB
    chmod +x "$TEST_TEMP_DIR/bin/gh"
    export GH_LOG="$TEST_TEMP_DIR/gh.log" GITHUB_TOKEN=not-a-real-token
    export GH_RESULT=0
    _prepare 2.339.0 arm64 linux
    [ "$status" -eq 0 ]
    [ "$(_archives)" = "runner-2.339.0.tar.gz: gh actions-runner-linux-arm64-2.339.0.tar.gz" ]
    [[ "$(cat "$GH_LOG")" == "release download v2.339.0 --repo actions/runner --pattern actions-runner-linux-arm64-2.339.0.tar.gz --dir "* ]]

    # A failure after a part of the file, and a success that gives no file.
    for GH_RESULT in 1 empty; do
        echo "an older one" > "$TEST_TEMP_DIR/github-runner/runner-2.339.0.tar.gz"
        _prepare 2.339.0 arm64 linux
        [ "$status" -eq 1 ]
        [[ "$output" == *"Runner agent 2.339.0 was not downloaded"* ]]
        [[ "$output" != *not-a-real-token* ]]
        [ "$(_archives)" = '' ]
    done
    [ "$(cat "$CURL_COUNT_FILE")" -eq 0 ]
}

@test "prepare-build-context: without gh, curl downloads, and its failure names the version and hides the token" {
    # A PATH with the tools of the script, and no gh.
    local tool tools="$TEST_TEMP_DIR/tools"
    mkdir "$tools"
    cp "$TEST_TEMP_DIR/bin/curl" "$tools/"
    for tool in bash cat date dirname env mktemp mv rm timeout; do
        ln -s "$(command -v "$tool")" "$tools/$tool"
    done
    export GITHUB_TOKEN=not-a-real-token
    RUNNER_FETCH_ATTEMPTS=1 run env PATH="$tools" CURL_FAILURES=99 \
        bash "$TEST_TEMP_DIR/github-runner/prepare-build-context.sh" 2.339.0 amd64 linux
    [ "$status" -eq 1 ]
    [[ "$output" == *"Runner agent 2.339.0 was not downloaded"* ]]
    [[ "$output" != *not-a-real-token* ]]
    [ "$(cat "$CURL_COUNT_FILE")" -gt 0 ]
    [ "$(_archives)" = '' ]
}

@test "prepare-build-context: an attempt that succeeds without a file, or with an empty one, is followed by another" {
    local given
    for given in 'exit 0' ': > "${!#}"; exit 0'; do
        : > "$CURL_COUNT_FILE"
        printf '%s\n' '#!/usr/bin/env bash' 'echo call >> "$CURL_COUNT_FILE"' \
            "[[ \"\$(grep -c call \"\$CURL_COUNT_FILE\")\" != 1 ]] || { $given; }" \
            'printf "the archive" > "${!#}"' > "$TEST_TEMP_DIR/bin/curl"
        RUNNER_FETCH_ATTEMPTS=2 run bash "$TEST_TEMP_DIR/github-runner/prepare-build-context.sh" 2.339.0 amd64 linux
        [ "$status" -eq 0 ]
        [ "$(grep -c call "$CURL_COUNT_FILE")" -eq 2 ]
        [ "$(_archives)" = "runner-2.339.0.tar.gz: the archive" ]
    done
}

@test "prepare-build-context: the part left by one attempt is not the archive of the next" {
    # The first attempt stops after a part of the file, the second says that it
    # succeeded and gives nothing.
    printf '%s\n' '#!/usr/bin/env bash' 'echo call >> "$CURL_COUNT_FILE"' \
        '[[ "$(grep -c call "$CURL_COUNT_FILE")" == 1 ]] || exit 0' \
        'printf "a part" > "${!#}"' 'exit 22' > "$TEST_TEMP_DIR/bin/curl"
    RUNNER_FETCH_ATTEMPTS=2 run bash "$TEST_TEMP_DIR/github-runner/prepare-build-context.sh" 2.339.0 amd64 linux
    [ "$(grep -c call "$CURL_COUNT_FILE")" -eq 2 ]
    [ "$status" -eq 1 ]
    [[ "$output" == *"Runner agent 2.339.0 was not downloaded"* ]]
    [ "$(_archives)" = '' ]
}

@test "prepare-build-context: an attempt that does not end is stopped" {
    printf '%s\n' '#!/bin/sh' 'exec sleep 30' > "$TEST_TEMP_DIR/bin/curl"
    SECONDS=0
    RUNNER_FETCH_TIMEOUT=1 _prepare 2.339.0 amd64 linux
    [ "$status" -eq 1 ]
    [ "$SECONDS" -lt 20 ]
    [ "$(_archives)" = '' ]
}

@test "prepare-build-context: another version, architecture or platform than those of a release touches nothing" {
    local given
    echo "ready" > "$TEST_TEMP_DIR/github-runner/runner-2.339.0.tar.gz"
    echo "ready" > "$TEST_TEMP_DIR/github-runner/runner.zip"
    while read -r given; do
        # shellcheck disable=SC2086
        _prepare $given
        [ "$status" -eq 1 ]
    done <<'EOF'
latest amd64 linux
2.339 amd64 linux
2.339.0/../x amd64 linux
v2.339.0 amd64 linux
2.339.* amd64 linux
2.339.0 x64 linux
2.339.0 amd64 darwin
EOF
    [ "$(cat "$CURL_COUNT_FILE")" -eq 0 ]
    [ "$(_archives)" = "runner-2.339.0.tar.gz: ready
runner.zip: ready" ]
}
