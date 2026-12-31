#!/usr/bin/env bats

# tor/version.sh announces the Tor version Alpine currently ships, because the
# image installs that package: an upstream tag Alpine has not packaged cannot be
# built. Only curl is replaced; the package indexes are real tar.gz files.

bats_require_minimum_version 1.5.0

setup() {
    TEST_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    PROJECT_ROOT="$(cd "$TEST_DIR/../.." && pwd)"
    TEST_TEMP_DIR="$(mktemp -d)"
    export INDEX_DIR="$TEST_TEMP_DIR/indexes"
    export CURL_CALLS="$TEST_TEMP_DIR/curl-calls"
    mkdir -p "$TEST_TEMP_DIR/bin" "$INDEX_DIR"

    cat > "$TEST_TEMP_DIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${!#}"
echo "$url" >> "$CURL_CALLS"
# A retry would write a second archive after a broken one in the caller's pipe.
# curl reads .curlrc, which can ask for retries too, unless -q comes first.
if [[ "$1" != "-q" || " $* " == *" --retry"* ]]; then
    echo "retries are possible: $*" >&2
    exit 2
fi
case "$url" in
    https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/x86_64/APKINDEX.tar.gz) arch=x86_64 ;;
    https://dl-cdn.alpinelinux.org/alpine/latest-stable/community/aarch64/APKINDEX.tar.gz) arch=aarch64 ;;
    *) echo "unexpected URL: $url" >&2; exit 22 ;;
esac
[[ -f "$INDEX_DIR/$arch.tar.gz" ]] || exit 22
cat "$INDEX_DIR/$arch.tar.gz"
exit "${CURL_EXIT_STATUS:-0}"
STUB
    chmod +x "$TEST_TEMP_DIR/bin/curl"
    PATH="$TEST_TEMP_DIR/bin:$PATH"
}

teardown() {
    rm -rf "$TEST_TEMP_DIR"
}

# Usage: publish_index <arch> <tor package version, empty for none>
publish_index() {
    local dir="$TEST_TEMP_DIR/index-$1"
    mkdir -p "$dir"
    {
        printf 'P:tor-openrc\nV:9.9.9.9-r0\nA:%s\n\n' "$1"
        [[ -z "$2" ]] || printf 'P:tor\nV:%s\nA:%s\n\n' "$2" "$1"
        printf 'P:torsocks\nV:2.4.0-r0\nA:%s\n\n' "$1"
    } > "$dir/APKINDEX"
    tar -czf "$INDEX_DIR/$1.tar.gz" -C "$dir" APKINDEX
}

@test "tor version is the one Alpine packages, without its package revision" {
    publish_index x86_64 0.4.9.15-r2
    publish_index aarch64 0.4.9.15-r2

    run "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "0.4.9.15-alpine" ]

    run "$PROJECT_ROOT/tor/version.sh" --upstream
    [ "$status" -eq 0 ]
    [ "$output" = "0.4.9.15" ]
}

@test "tor version fails while the two architectures have different versions" {
    publish_index x86_64 0.4.9.10-r0
    publish_index aarch64 0.4.9.9-r0
    run --separate-stderr "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    [[ "$stderr" == *"0.4.9.10"*"0.4.9.9"* ]]

    publish_index x86_64 0.4.9.9-r0
    publish_index aarch64 0.4.9.10-r0
    run --separate-stderr "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "tor version ignores a package revision that differs between architectures" {
    publish_index x86_64 0.4.9.18-r1
    publish_index aarch64 0.4.9.18-r0
    run "$PROJECT_ROOT/tor/version.sh" --upstream
    [ "$status" -eq 0 ]
    [ "$output" = "0.4.9.18" ]
}

@test "tor version fails when a download breaks after a readable index" {
    publish_index x86_64 0.4.9.18-r0
    publish_index aarch64 0.4.9.18-r0
    export CURL_EXIT_STATUS=18
    run --separate-stderr "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "tor version fails when one architecture's index cannot be fetched" {
    publish_index x86_64 0.4.9.18-r0

    run --separate-stderr "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

# Both indexes agree here, so the refusal cannot come from their difference.
@test "tor version fails when the indexes have no tor package or an unexpected version" {
    publish_index x86_64 ""
    publish_index aarch64 ""
    run --separate-stderr "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    [ "$stderr" = "No usable tor version in Alpine's x86_64 package index" ]

    publish_index x86_64 0.5.0.1_alpha-r0
    publish_index aarch64 0.5.0.1_alpha-r0
    run --separate-stderr "$PROJECT_ROOT/tor/version.sh"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    [ "$stderr" = "No usable tor version in Alpine's x86_64 package index" ]
}

@test "tor tag suffix and registry pattern need no network" {
    run "$PROJECT_ROOT/tor/version.sh" --tag-suffix
    [ "$status" -eq 0 ]
    [ "$output" = "-alpine" ]

    run "$PROJECT_ROOT/tor/version.sh" --registry-pattern
    [ "$status" -eq 0 ]
    [ "$output" = '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+-alpine$' ]

    [ ! -e "$CURL_CALLS" ]

    # The same record does see the two downloads of a version lookup.
    publish_index x86_64 0.4.9.18-r0
    publish_index aarch64 0.4.9.18-r0
    run "$PROJECT_ROOT/tor/version.sh" --upstream
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$CURL_CALLS")" -eq 2 ]
}
