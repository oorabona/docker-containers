#!/bin/bash
# E2E test for the Linux github-runner images.
#
# tests/e2e-test.sh starts the container as `runner` with the host's Docker socket
# mounted, and `sleep` instead of the entrypoint, which needs a GitHub token. These
# checks cover the Docker client in the image, not the start of a runner.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../test-harness/test-harness.sh
source "${SCRIPT_DIR}/../test-harness/test-harness.sh"

CONTAINER_NAME="${CONTAINER_NAME:-e2e-github-runner}"

th_init --name "GitHub Runner E2E" --report "${REPORT_FORMAT:-table}"

th_group "Docker client"

th_capture "the commands run as runner" docker exec "$CONTAINER_NAME" id -un &&
    th_assert_eq "the commands run as runner" "$TH_OUTPUT" "runner"

th_capture "docker has the declared version" \
    docker exec "$CONTAINER_NAME" docker version --format '{{.Client.Version}}' &&
    th_assert_eq "docker has the declared version" "$TH_OUTPUT" \
        "$(yq -r '.build_args.DOCKER_CLI_VERSION' "$SCRIPT_DIR/config.yaml")"

th_capture "docker reaches the daemon of the mounted socket" \
    docker exec "$CONTAINER_NAME" docker -H unix:///var/run/docker.sock version --format '{{.Server.Version}}' &&
    th_assert_not_empty "docker reaches the daemon of the mounted socket" "$TH_OUTPUT"

th_assert_cmd_contains "docker buildx has the declared version" \
    "v$(yq -r '.build_args.DOCKER_BUILDX_VERSION' "$SCRIPT_DIR/config.yaml") " \
    docker exec "$CONTAINER_NAME" docker buildx version

th_group "Nothing else from Docker"

th_capture "the image has no daemon" \
    docker exec "$CONTAINER_NAME" sh -c 'command -v dockerd containerd || echo none' &&
    th_assert_eq "the image has no daemon" "$TH_OUTPUT" "none"

# With the repository still there, the package upgrade would move both versions.
th_capture "Docker's apt repository is removed" \
    docker exec "$CONTAINER_NAME" sh -c 'grep -rl download.docker.com /etc/apt || echo none' &&
    th_assert_eq "Docker's apt repository is removed" "$TH_OUTPUT" "none"

th_summary
