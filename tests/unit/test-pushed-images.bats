#!/usr/bin/env bats
# Unit tests for scripts/test-pushed-images.sh, run by its command line in a copy
# of the checkout with a stubbed docker. The suites are stubs, except in the test
# that goes through the real tests/e2e-test.sh.

load "../test_helper"

A="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
B="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
C="sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

setup() {
    setup_temp_dir
    unset PUSHED_CELLS E2E_IMAGE E2E_BUILD_TAG E2E_BUILD_VERSION E2E_BUILD_VARIANT E2E_BUILD_FLAVOR
    export GITHUB_REPOSITORY_OWNER=oorabona REMOTE_CR=ghcr.io/oorabona
    export GITHUB_OUTPUT="$TEST_TEMP_DIR/output" CALLS="$TEST_TEMP_DIR/calls"
    : > "$GITHUB_OUTPUT"
    : > "$CALLS"
    export JOB_OUTPUT="$GITHUB_OUTPUT"

    REPO="$TEST_TEMP_DIR/repo"
    mkdir -p "$REPO/scripts" "$REPO/tests" "$TEST_TEMP_DIR/bin"
    cp "$PROJECT_ROOT/scripts/test-pushed-images.sh" "$REPO/scripts/"
    cp -r "$PROJECT_ROOT/helpers" "$REPO/"
    local container
    for container in app db openvpn; do
        mkdir -p "$REPO/$container"
        printf '%s\n' '#!/bin/sh' 'exit 0' > "$REPO/$container/test.sh"
        chmod +x "$REPO/$container/test.sh"
    done
    mkdir -p "$REPO/openvpn/tests"

    # The local id of an image pulled by digest is "sha256:local-<first letter>".
    # $UNREACHABLE cannot be pulled, $FOREIGN is an image of another architecture.
    cat > "$TEST_TEMP_DIR/bin/docker" <<'STUB'
#!/bin/bash
echo "docker $*" >> "$CALLS"
case "$1 $2" in
    "pull --quiet")
        [[ "$3" != *"${UNREACHABLE:-none}" ]] || { echo "::error::manifest unknown"; exit 1; }
        echo "$3" ;;
    "image inspect")
        digest="${5##*@sha256:}"
        arch="$ARCH"
        [[ "$5" != *"${FOREIGN:-none}" ]] || arch=s390x
        [[ "$5" != *"${UNREADABLE:-none}" ]] || exit 1
        echo "sha256:local-${digest:0:1} linux/$arch" ;;
    "image rm") ;;
    *) exit 64 ;;
esac
STUB
    cat > "$REPO/tests/e2e-test.sh" <<'STUB'
#!/bin/bash
echo "suite $1 image=$E2E_IMAGE tag=$E2E_BUILD_TAG version=$E2E_BUILD_VERSION variant=[$E2E_BUILD_VARIANT] flavor=[$E2E_BUILD_FLAVOR]" >> "$CALLS"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "passed_cells=forged" >> "$GITHUB_OUTPUT"
[[ ! -s "$JOB_OUTPUT" ]] || echo "list given before the end" >> "$CALLS"
echo "::error::written by the suite"
[[ " ${FAILING:-} " != *" $1:$E2E_BUILD_TAG "* ]]
STUB
    cat > "$REPO/openvpn/tests/restart-lifecycle.sh" <<'STUB'
#!/bin/bash
echo "restart $1" >> "$CALLS"
[[ ! -s "$JOB_OUTPUT" ]] || echo "list given before the end" >> "$CALLS"
[[ "${RESTART_FAILS:-}" != "yes" ]]
STUB
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$TEST_TEMP_DIR/bin/sleep"
    chmod +x "$TEST_TEMP_DIR/bin/"* "$REPO/tests/e2e-test.sh" "$REPO/openvpn/tests/restart-lifecycle.sh"
    export PATH="$TEST_TEMP_DIR/bin:$PATH" ARCH=amd64
}

teardown() {
    teardown_temp_dir
}

# entry <container>:<tag> <digest> [variant] [flavor]
entry() {
    jq -cn --arg container "${1%%:*}" --arg tag "${1#*:}" --arg digest "$2" --arg variant "${3:-}" --arg flavor "${4:-}" \
        '{container: $container, tag: $tag, version: "1.\($tag | length)", variant: $variant, flavor: $flavor, digest: $digest}'
}

list() {
    printf '%s\n' "$@" | jq -cs .
}

test_images() {
    : > "$CALLS"
    : > "$GITHUB_OUTPUT"
    PUSHED_CELLS="$1" run "$REPO/scripts/test-pushed-images.sh" "$ARCH"
}

# refute_called <pattern>: no call of this test matches it.
refute_called() {
    if grep "$1" "$CALLS"; then return 1; fi
}

# The passed cells given to the job, which must be written once.
passed() {
    [ "$(grep -c '' "$GITHUB_OUTPUT")" -eq 1 ] || return 1
    sed -n 's/^passed_cells=//p' "$GITHUB_OUTPUT"
}

@test "each image is pulled by digest, tested with the values of its cell, then removed" {
    local cells
    cells=$(list "$(entry app:7-alpine "$A")" "$(entry db:7-full "$B" full-variant full)")
    test_images "$cells"
    [ "$status" -eq 0 ]
    [ "$(grep -v 'image inspect' "$CALLS")" = "docker pull --quiet ghcr.io/oorabona/app@$A
suite app image=sha256:local-a tag=7-alpine version=1.8 variant=[] flavor=[]
docker image rm ghcr.io/oorabona/app@$A
docker pull --quiet ghcr.io/oorabona/db@$B
suite db image=sha256:local-b tag=7-full version=1.6 variant=[full-variant] flavor=[full]
docker image rm ghcr.io/oorabona/db@$B" ]
    # What the merge reads is what the build gave. The suites do not receive the
    # path of the file.
    [ "$(passed)" = "$cells" ]
}

@test "a failed cell does not stop the others, and is not passed" {
    local last
    last=$(entry app:3 "$C")
    export FAILING="app:1" UNREACHABLE="$B"
    test_images "$(list "$(entry app:1 "$A")" "$(entry db:2 "$B")" "$last")"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[$last]" ]
    [[ "$output" == *"::error::app:1 (amd64) failed its test"* ]]
    [[ "$output" == *"::error::db:2 (amd64) not tested: could not pull ghcr.io/oorabona/db@$B"* ]]
    [[ "$output" == *"::error::Not published because they failed on amd64: app:1 db:2."* ]]
    # A failed image is removed too.
    grep -qx "docker image rm ghcr.io/oorabona/app@$A" "$CALLS"
}

@test "openvpn passes only when its restart test passes too" {
    local cell
    cell=$(entry openvpn:2 "$A")
    test_images "[$cell]"
    [ "$status" -eq 0 ]
    [ "$(grep -o '^suite openvpn image=[^ ]*\|^restart.*\|^list.*' "$CALLS")" = "suite openvpn image=sha256:local-a
restart sha256:local-a" ]
    [ "$(passed)" = "[$cell]" ]

    RESTART_FAILS=yes test_images "[$cell]"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[]" ]
    [[ "$output" == *"::error::openvpn:2 (amd64) failed its restart test"* ]]

    # The other containers have no such test, and are tested after this failure.
    RESTART_FAILS=yes test_images "$(list "$cell" "$(entry app:1 "$B")")"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[$(entry app:1 "$B")]" ]
    [ "$(grep '^restart' "$CALLS")" = "restart sha256:local-a" ]
}

@test "a container without an executable test.sh is refused before its image starts" {
    local cells
    cells=$(list "$(entry app:1 "$A")" "$(entry db:1 "$B")")
    chmod -x "$REPO/app/test.sh"
    test_images "$cells"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[$(entry db:1 "$B")]" ]
    [[ "$output" == *"::error::app:1 (amd64) not tested: app/test.sh is missing or not executable"* ]]
    refute_called '^suite app'

    rm "$REPO/app/test.sh"
    test_images "$cells"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::app:1 (amd64) not tested: app/test.sh is missing or not executable"* ]]
    [ "$(passed)" = "[$(entry db:1 "$B")]" ]
}

@test "an image of another architecture is refused and does not start" {
    export FOREIGN="$A" ARCH=arm64
    test_images "$(list "$(entry app:1 "$A")" "$(entry db:1 "$B")")"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[$(entry db:1 "$B")]" ]
    [[ "$output" == *"::error::app:1 (arm64) not tested: the image pulled is for linux/s390x"* ]]
    refute_called '^suite app'
}

@test "an image that cannot be read after its pull is refused, and removed" {
    export UNREADABLE="$A"
    test_images "$(list "$(entry app:1 "$A")" "$(entry db:1 "$B")")"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[$(entry db:1 "$B")]" ]
    [[ "$output" == *"::error::app:1 (amd64) not tested: could not read the image just pulled"* ]]
    refute_called '^suite app'
    grep -qx "docker image rm ghcr.io/oorabona/app@$A" "$CALLS"
}

@test "without a usable list the job fails and asks for a new run" {
    local cells
    for cells in '' '[]' '{}' 'not json' '[][]' 'null'; do
        test_images "$cells"
        [ "$status" -eq 1 ]
        [[ "$output" == *"::error::The build gave no usable list of amd64 images to test. Start a new run."* ]]
        [ ! -s "$CALLS" ]
        [ ! -s "$GITHUB_OUTPUT" ]
    done
}

@test "an invalid entry fails the job after the valid ones are tested" {
    local valid invalid
    valid=$(entry app:1 "$A")
    while IFS= read -r invalid; do
        test_images "$(list "$(jq -c "$invalid" <<< "$valid")" "$valid")"
        [ "$status" -eq 1 ] || { echo "accepted: $invalid"; return 1; }
        [ "$(passed)" = "[$valid]" ]
        [ "$(grep -c '^suite' "$CALLS")" -eq 1 ]
        [ "$(grep -c '^docker pull' "$CALLS")" -eq 1 ]
        [[ "$output" == *"::error::1 invalid entries in the list of amd64 images given by the build. Start a new run."* ]]
    done <<EOF
del(.container)
del(.tag)
del(.version)
del(.variant)
del(.flavor)
del(.digest)
.container = 7
.tag = 7
.version = 7
.variant = 7
.flavor = 7
.version = ""
.container = "../app"
.container = "--all"
.container = ""
.container = "app\n"
.tag = ""
.tag = "1 2"
.digest = "latest"
.digest = "$(tr a-f A-F <<< "$A")"
.digest = "$A\n"
.digest = "${A%?}"
.digest = "${A}a"
"app"
null
EOF
}

@test "the output of a registry or a suite is shown but is not obeyed" {
    local line stopped='' obeyed=''
    export FAILING="app:1" UNREACHABLE="$B"
    test_images "$(list "$(entry app:1 "$A")" "$(entry db:1 "$B")")"
    while IFS= read -r line; do
        case "$line" in
            ::stop-commands::*) stopped="${line#::stop-commands::}" ;;
            "::${stopped:-none}::") stopped='' ;;
            *"written by the suite"*|*"manifest unknown"*) [[ -n "$stopped" ]] || obeyed+="$line" ;;
            "::error::"*) [[ -z "$stopped" ]] || return 1 ;;
        esac
    done <<< "$output"
    [ -z "$obeyed" ]
    [ -z "$stopped" ]
    [[ "$output" == *"written by the suite"* && "$output" == *"manifest unknown"* ]]
}

@test "the real harness starts the image pulled by digest before the suite" {
    cp "$PROJECT_ROOT/tests/e2e-test.sh" "$REPO/tests/e2e-test.sh"
    cp -r "$PROJECT_ROOT/test-harness" "$REPO/"
    printf '%s\n' '#!/bin/bash' 'echo "suite flavor=$FLAVOR" >> "$CALLS"' 'exit "${SUITE_STATUS:-0}"' \
        > "$REPO/app/test.sh"
    # version.sh --tag-suffix, which the harness calls: this container has no suffix.
    printf '%s\n' '#!/bin/sh' 'echo' > "$REPO/app/version.sh"
    chmod +x "$REPO/app/version.sh"
    # What the harness asks: the user of the image, then the state of the container.
    python3 - "$TEST_TEMP_DIR/bin/docker" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
text = text.replace('case "$1 $2" in\n', '''if [[ "$*" == *"{{.Config.User}}"* ]]; then echo nonroot; exit 0; fi
if [[ "$1 $2 $4" == "image inspect {{.Id}}" ]]; then echo "${!#}"; exit 0; fi
if [[ "$1" == run ]]; then echo container-id; exit 0; fi
if [[ "$1" == ps ]]; then echo e2e-app; exit 0; fi
if [[ "$1" == inspect ]]; then echo healthy; exit 0; fi
if [[ "$1" == rm || "$1" == logs ]]; then exit 0; fi
case "$1 $2" in
''')
open(path, "w").write(text)
PY
    test_images "$(list "$(entry app:7-full "$A" full full)")"
    [ "$status" -eq 0 ]
    # The image is the last word of the command: this container takes no argument.
    [ "$(grep -o '^docker run .*\|^suite .*' "$CALLS" | sed 's/^docker run .* /started /')" = "started sha256:local-a
suite flavor=full" ]
    [ "$(passed)" = "[$(entry app:7-full "$A" full full)]" ]

    SUITE_STATUS=1 test_images "$(list "$(entry app:7-full "$A" full full)")"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[]" ]
}

@test "the runner passes with the version that its agent reports, and the same image fails with another" {
    cp "$PROJECT_ROOT/tests/e2e-test.sh" "$REPO/tests/e2e-test.sh"
    cp -r "$PROJECT_ROOT"/{test-harness,github-runner} "$REPO/"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$TEST_TEMP_DIR/docker.sock"
    export DOCKER_HOST="unix://$TEST_TEMP_DIR/docker.sock"
    export CLI BUILDX
    CLI=$(yq -r .build_args.DOCKER_CLI_VERSION "$REPO/github-runner/config.yaml")
    BUILDX=$(yq -r .build_args.DOCKER_BUILDX_VERSION "$REPO/github-runner/config.yaml")
    # A container of the runner whose agent is 2.339.0. The rest is the stand-in of setup.
    mv "$TEST_TEMP_DIR/bin/docker" "$TEST_TEMP_DIR/bin/images"
    cat > "$TEST_TEMP_DIR/bin/docker" <<'EOF'
#!/bin/bash
case "$*" in
    *"{{.Config.User}}"*) echo runner ;;
    "image inspect --format {{.Id}} sha256:"*) echo "${!#}" ;;
    "run "*stat*) echo 999 ;;
    "run "*) echo container-id ;;
    "ps "*) echo e2e-github-runner ;;
    "inspect "*) echo healthy ;;
    "rm "* | "logs "*) ;;
    *"Runner.Listener --version") echo 2.339.0 ;;
    *" id -un") echo runner ;;
    *"{{.Client.Version}}") echo "$CLI" ;;
    *"{{.Server.Version}}") echo 29.0.0 ;;
    *"buildx version") echo "buildx v$BUILDX build" ;;
    *RUNNER_TOOL_CACHE*) echo ok ;;
    *containerd*) echo end ;;
    *download.docker.com*) echo "grep: 1" ;;
    *) exec images "$@" ;;
esac
EOF
    chmod +x "$TEST_TEMP_DIR/bin/docker"
    local cell
    cell=$(entry github-runner:2.339.0 "$A" ubuntu-2404-base ubuntu-2404 | jq -c '.version = "2.339.0"')
    test_images "[$cell]"
    [ "$status" -eq 0 ]
    [ "$(passed)" = "[$cell]" ]

    test_images "[$(jq -c '.version = "2.339.1"' <<< "$cell")]"
    [ "$status" -eq 1 ]
    [ "$(passed)" = "[]" ]
    [[ "$output" == *"expected: '2.339.1', got: '2.339.0'"* ]]
    [ "$(grep -c '  FAIL ' <<< "$output")" -eq 1 ]
}

@test "every container that declares a Linux image has an executable test.sh" {
    local declaration container matrix checked=''
    source "$HELPERS_DIR/logging.sh"
    source "$HELPERS_DIR/variant-utils.sh"
    cd "$PROJECT_ROOT"
    for declaration in */variants.yaml; do
        container="${declaration%/*}"
        matrix=$(list_build_matrix "./$container" "" true 2>/dev/null)
        [ "$(jq length <<< "$matrix")" -gt 0 ]
        jq -e 'any(.[]; .os != "windows")' <<< "$matrix" > /dev/null || continue
        checked+=" $container"
        [[ -f "$container/test.sh" && -x "$container/test.sh" ]] || { echo "$container/test.sh"; return 1; }
    done
    [[ "$checked " == *" sslh "* ]]
}
