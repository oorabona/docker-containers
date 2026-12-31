#!/usr/bin/env bash
# test-pushed-images.sh — start and test the images one bake build has pushed.
#
# Usage: scripts/test-pushed-images.sh <amd64|arm64>
#
# Runs on a machine of that architecture. For each cell of PUSHED_CELLS it pulls
# <REMOTE_CR>/<container>@<digest>, runs the container's test through
# tests/e2e-test.sh on the image just pulled (and the restart test for openvpn),
# then removes the reference it pulled. It goes on after a failure.
#
# It is made for a CI machine: tests/e2e-test.sh removes any container named
# e2e-<container> before it starts its own.
#
# Environment:
#   PUSHED_CELLS   JSON array of {container, tag, version, variant, flavor, digest},
#                  as printed by bake_pushed_cells (helpers/bake-buildresult.sh)
#   REMOTE_CR      registry namespace (default: ghcr.io/oorabona)
#   GITHUB_OUTPUT  when set, receives passed_cells=<JSON array>, once, at the end:
#                  the entries of PUSHED_CELLS whose tests all passed.
#                  scripts/bake-merge-manifests.sh publishes only those.
#
# Exit status: 0 when every cell passed; 1 when a cell failed, when an entry is
# invalid, or when there is nothing usable to test.
#
# Requirements: bash 4+, docker, jq, timeout, yq (used by tests/e2e-test.sh)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$PROJECT_ROOT"

# shellcheck source=../helpers/logging.sh
source "${PROJECT_ROOT}/helpers/logging.sh"
# shellcheck source=../helpers/retry.sh
source "${PROJECT_ROOT}/helpers/retry.sh"

REMOTE_CR="${REMOTE_CR:-ghcr.io/oorabona}"

# Longest pull and test seen on 89 arm64 images: 62 s and 32 s. The limit of a
# suite is above the one tests/e2e-test.sh sets itself (600 s), whose message is
# more precise.
readonly PULL_TIMEOUT=300 SUITE_TIMEOUT=900

# Prints a workflow error. The message may quote a registry or a container.
_error() {
    printf '::error::%s\n' "$(_escape_gha_command "$1")"
}

# Runs a command whose output comes from a registry or a container: it is shown,
# but GitHub does not obey the workflow commands it may contain.
_shown_only() {
    local token status=0
    token="end-of-output-${RANDOM}${RANDOM}${RANDOM}"
    printf '::stop-commands::%s\n' "$token"
    "$@" </dev/null 2>&1 || status=$?
    printf '\n::%s::\n' "$token"
    return "$status"
}

# Runs a command for a limited time, and says so when the time is over.
_limited() {
    local seconds="$1" status=0
    shift
    timeout -k 30 "$seconds" "$@" || status=$?
    [[ "$status" -ne 124 ]] || log_error "Stopped after ${seconds} s"
    return "$status"
}

# A suite does not receive the files a step uses to give values to its job.
_suite() {
    _shown_only _limited "$SUITE_TIMEOUT" \
        env -u GITHUB_OUTPUT -u GITHUB_ENV -u GITHUB_PATH -u GITHUB_STATE -u GITHUB_STEP_SUMMARY "$@"
}

# Tests one cell. Prints the reason of a failure with _error.
_test_cell() {
    local arch="$1" container="$2" tag="$3" version="$4" variant="$5" flavor="$6" digest="$7"
    local cell="${container}:${tag} (${arch})" ref="${REMOTE_CR}/${container}@${digest}"
    local image image_id platform result=0

    if [[ ! -f "${container}/test.sh" || ! -x "${container}/test.sh" ]]; then
        _error "${cell} not tested: ${container}/test.sh is missing or not executable"
        return 1
    fi
    if ! _shown_only retry_with_backoff 3 10 _limited "$PULL_TIMEOUT" docker pull --quiet "$ref"; then
        _error "${cell} not tested: could not pull ${ref}, see the registry's answer in the log"
        return 1
    fi
    image=$(timeout -k 5 30 docker image inspect --format '{{.Id}} {{.Os}}/{{.Architecture}}' "$ref") || image=""
    read -r image_id platform <<< "$image"
    echo "${cell}: ${ref} is image ${image_id:-unknown}, ${platform:-unknown}, on a $(uname -m) machine"

    if [[ -z "$image_id" ]]; then
        _error "${cell} not tested: could not read the image just pulled"
        result=1
    elif [[ "$platform" != "linux/${arch}" ]]; then
        _error "${cell} not tested: the image pulled is for ${platform}"
        result=1
    elif ! E2E_IMAGE="$image_id" E2E_BUILD_TAG="$tag" E2E_BUILD_VERSION="$version" \
        E2E_BUILD_VARIANT="$variant" E2E_BUILD_FLAVOR="$flavor" \
        _suite tests/e2e-test.sh "$container"; then
        _error "${cell} failed its test"
        result=1
    elif [[ "$container" == "openvpn" ]] && ! _suite openvpn/tests/restart-lifecycle.sh "$image_id"; then
        _error "${cell} failed its restart test"
        result=1
    fi

    # The weekly rebuild tests more images than the disk of the machine holds. Only
    # the reference pulled here goes: another tag of the same image stays.
    _shown_only timeout -k 5 60 docker image rm "$ref" || log_warning "Could not remove ${ref}"
    return "$result"
}

main() {
    local arch="${1:-}"
    if [[ $# -ne 1 || ( "$arch" != "amd64" && "$arch" != "arm64" ) ]]; then
        echo "Usage: $(basename "$0") <amd64|arm64>" >&2
        return 2
    fi

    local cells
    if ! cells=$(jq -ces 'if length == 1 and (.[0] | type == "array") and (.[0] | length > 0)
            then .[0] else error("no cell") end' <<< "${PUSHED_CELLS:-}" 2>/dev/null); then
        _error "The build gave no usable list of ${arch} images to test. Start a new run."
        return 1
    fi

    # The names become a path and an image reference: only their usual characters.
    # The expressions are anchored on the whole string, a final newline included.
    local valid total count
    valid=$(jq -c 'map(select(type == "object"
        and all(.container, .tag, .version, .variant, .flavor, .digest; type == "string")
        and (.container | test("\\A[a-z0-9][a-z0-9_-]*\\z"))
        and (.tag | test("\\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\\z"))
        and (.version | test("\\A[A-Za-z0-9_.+-]+\\z"))
        and all(.variant, .flavor; test("\\A[A-Za-z0-9_.+-]*\\z"))
        and (.digest | test("\\Asha256:[a-f0-9]{64}\\z"))))' <<< "$cells")
    total=$(jq length <<< "$cells")
    count=$(jq length <<< "$valid")

    local passed='[]' failed=() i entry
    local container tag version variant flavor digest
    for (( i=0; i<count; i++ )); do
        entry=$(jq -c ".[$i]" <<< "$valid")
        container=$(jq -r .container <<< "$entry")
        tag=$(jq -r .tag <<< "$entry")
        version=$(jq -r .version <<< "$entry")
        variant=$(jq -r .variant <<< "$entry")
        flavor=$(jq -r .flavor <<< "$entry")
        digest=$(jq -r .digest <<< "$entry")

        echo "::group::${container}:${tag} (${arch})"
        if _test_cell "$arch" "$container" "$tag" "$version" "$variant" "$flavor" "$digest"; then
            passed=$(jq -c --argjson entry "$entry" '. + [$entry]' <<< "$passed")
        else
            failed+=("${container}:${tag}")
        fi
        echo "::endgroup::"
    done

    echo "Passed on ${arch}: $(jq length <<< "$passed") of ${total}"
    jq -r '.[] | "  \(.container):\(.tag) \(.digest)"' <<< "$passed"

    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'passed_cells=%s\n' "$passed" >> "$GITHUB_OUTPUT"
    fi
    df -h --output=avail,target / | tail -n 1 || true

    local result=0
    if (( ${#failed[@]} > 0 )); then
        _error "Not published because they failed on ${arch}: ${failed[*]}. Run the failed jobs again, or fix the image."
        result=1
    fi
    if (( count < total )); then
        _error "$(( total - count )) invalid entries in the list of ${arch} images given by the build. Start a new run."
        result=1
    fi
    return "$result"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
