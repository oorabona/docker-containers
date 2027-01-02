#!/bin/bash
# E2E test for the Linux github-runner images.
#
# tests/e2e-test.sh starts the container as `runner` with the host's Docker socket
# mounted, and `sleep` instead of the entrypoint, which needs a GitHub token. These
# checks cover the Docker client, the version of the agent and the tool cache, not
# the start of a runner.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../test-harness/test-harness.sh
source "${SCRIPT_DIR}/../test-harness/test-harness.sh"
# shellcheck source=../test-harness/image-identity.sh
source "${SCRIPT_DIR}/../test-harness/image-identity.sh"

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

th_group "Runner"

th_capture "the agent reports its version" \
    docker exec "$CONTAINER_NAME" /home/runner/actions-runner/bin/Runner.Listener --version &&
    e2e_assert_reported_component_version "$TH_OUTPUT"

# Every job starts by creating this directory.
th_capture "runner can write to the default tool cache" \
    docker exec "$CONTAINER_NAME" sh -c 'mkdir -p "$RUNNER_TOOL_CACHE/probe" && rmdir "$RUNNER_TOOL_CACHE/probe" && echo ok' &&
    th_assert_eq "runner can write to the default tool cache" "$TH_OUTPUT" "ok"

th_group "Nothing else from Docker"

th_capture "the image has no daemon" \
    docker exec "$CONTAINER_NAME" sh -c 'for c in dockerd containerd; do command -v "$c"; done; echo end' &&
    th_assert_eq "the image has no daemon" "$TH_OUTPUT" "end"

# With the repository still there, the package upgrade would move both versions.
# As root, and with grep's status: 1 is "not found", 2 is "could not read".
th_capture "Docker's apt repository is removed" \
    docker exec --user root "$CONTAINER_NAME" sh -c 'grep -rlF download.docker.com /etc/apt; echo "grep: $?"' &&
    th_assert_eq "Docker's apt repository is removed" "$TH_OUTPUT" "grep: 1"

th_summary
