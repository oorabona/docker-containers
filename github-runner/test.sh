#!/bin/bash
# E2E test for the Linux github-runner images.
#
# tests/e2e-test.sh starts the container as `runner` with the host's Docker socket
# mounted, so every command below runs as a workflow step would.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../test-harness/test-harness.sh
source "${SCRIPT_DIR}/../test-harness/test-harness.sh"

CONTAINER_NAME="${CONTAINER_NAME:-e2e-github-runner}"

th_init --name "GitHub Runner E2E" --report "${REPORT_FORMAT:-table}"

th_group "Docker client"

th_capture "the commands run as runner" docker exec "$CONTAINER_NAME" id -un &&
    th_assert_eq "the commands run as runner" "$TH_OUTPUT" "runner"

# `docker version` exits non-zero when the daemon does not answer.
th_capture "docker version reaches the mounted socket" \
    docker exec "$CONTAINER_NAME" docker version --format 'client={{.Client.Version}} server={{.Server.Version}}' &&
    th_assert_contains "docker version reaches the mounted socket" "$TH_OUTPUT" \
        "client=$(yq -r '.build_args.DOCKER_CLI_VERSION' "$SCRIPT_DIR/config.yaml") server="

th_assert_cmd_contains "docker buildx version" \
    "v$(yq -r '.build_args.DOCKER_BUILDX_VERSION' "$SCRIPT_DIR/config.yaml") " \
    docker exec "$CONTAINER_NAME" docker buildx version

th_summary
