#!/bin/bash
# E2E test for the web-shell container.
#
# Uses the repository's test harness so the exit code is the verdict. This suite
# was already the strictest of the unrun ones — five hard checks and no
# warnings — so the change is the summary carrying them, and every check being
# reported rather than the run stopping at the first failure.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../test-harness/test-harness.sh
source "${SCRIPT_DIR}/../test-harness/test-harness.sh"

CONTAINER_NAME="${CONTAINER_NAME:-e2e-web-shell}"

th_init --name "Web Shell E2E" --report "${REPORT_FORMAT:-table}"

th_group "Terminal service"

th_assert_cmd_contains "ttyd reports its version" "ttyd" \
    docker exec "$CONTAINER_NAME" ttyd --version

# The token endpoint is what a browser fetches before opening the socket, so it
# proves the service is serving rather than merely running.
#
# Parsed, not pattern-matched: `contains "token"` would accept an error page that
# happens to mention it, and a `^\{"token":` prefix would accept `{"token":garbage`
# or a body truncated at that exact point — which is what a curl partial transfer
# produces. Parsing also catches the failed transfer that a discarded exit status
# would otherwise let through.
#
# The value is deliberately not asserted, only its type: with no credential
# configured ttyd answers an empty token, and that is the configuration the e2e
# runs — the harness starts the image with no TTYD_CREDENTIAL, no TLS and the
# default port. This probe is written for exactly that shape and is not valid
# against an authenticated, TLS or alternate-port deployment; the image's own
# healthcheck is what handles those.
token_check="the token endpoint answers a JSON object with a string token"
if th_capture "$token_check" \
        docker exec "$CONTAINER_NAME" curl -fsS --connect-timeout 5 --max-time 15 \
        http://localhost:7681/token; then
    # Slurped, not streamed: `jq -e` on a stream takes its status from the LAST
    # value, so `{"error":true}{"token":""}` would pass an assertion that says the
    # response is one JSON object. Requiring exactly one is the assertion.
    if printf '%s' "$TH_OUTPUT" |
            jq -se 'length == 1 and (.[0] | has("token") and (.token | type == "string"))' \
            >/dev/null 2>&1; then
        th_pass "$token_check"
    else
        # The body is described, never echoed: on a deployment that does configure
        # a credential, a malformed response could carry a live token straight
        # into the CI log. Its length is enough to tell the failures apart.
        th_fail "$token_check" \
            "response of ${#TH_OUTPUT} characters did not parse as one {\"token\": <string>}"
    fi
fi

th_group "Shell environment"

# The image names its unprivileged shell user in the environment; a terminal
# whose user does not exist opens onto nothing.
shell_user=""
if th_capture "SHELL_USER is set in the image" \
        docker exec "$CONTAINER_NAME" printenv SHELL_USER; then
    shell_user=$TH_OUTPUT
    th_assert_not_empty "SHELL_USER is set in the image" "$shell_user"
fi

# Only ask whether the user exists once its name is known. Reporting `id` as
# failed when it was never run inflates the count and blames the wrong command —
# the unreadable name is already recorded above.
if [ -z "$shell_user" ]; then
    th_skip "the shell user exists" "SHELL_USER was not readable"
elif docker exec "$CONTAINER_NAME" id "$shell_user" >/dev/null 2>&1; then
    th_pass "the shell user '$shell_user' exists"
else
    th_fail "the shell user '$shell_user' exists" "id '$shell_user' failed"
fi

th_group "Tools"

for tool in bash git curl jq htop; do
    # `command -v` is a POSIX shell builtin; `which` is a separate package the
    # rocky variant does not ship, so testing with it failed every tool there.
    if docker exec "$CONTAINER_NAME" sh -c 'command -v "$1" >/dev/null 2>&1' _ "$tool"; then
        th_pass "$tool is on PATH"
    else
        th_fail "$tool is on PATH" "command -v $tool found nothing"
    fi
done

th_group "SSH host keys"

# A key in any layer is public, even when a later layer deletes the file, so
# this reads every layer of the image rather than the container's filesystem.
image=$(docker inspect --format '{{.Image}}' "$CONTAINER_NAME")
layer_scan='
import sys, tarfile
layers, keys = 0, set()
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as image:
    for blob in image:
        if not blob.isfile():
            continue
        try:
            names = [m.name for m in tarfile.open(fileobj=image.extractfile(blob), mode="r|*")]
        except tarfile.ReadError:
            continue
        layers += 1
        keys.update(n for n in names if "etc/ssh/ssh_host_" in n)
print("layers read:", "some" if layers else "none", "- host keys:", " ".join(sorted(keys)) or "none")
'
layer_report=$(docker save "$image" | python3 -c "$layer_scan")
th_assert_eq "no image layer holds an SSH host key" \
    "$layer_report" "layers read: some - host keys: none"

# Two containers from one image, each with the documented ENABLE_SSH=true and
# SSH_PUBLIC_KEY, and no password.
ssh_containers=()
client_dir=$(mktemp -d)
ssh-keygen -q -t ed25519 -N '' -f "$client_dir/id"
cleanup_ssh() {
    [ "${#ssh_containers[@]}" -eq 0 ] || docker stop -t 1 "${ssh_containers[@]}" >/dev/null 2>&1
    rm -f "$client_dir/id" "$client_dir/id.pub"
    rmdir "$client_dir"
}
trap cleanup_ssh EXIT

# Prints the ed25519 key the server presents, read over the network.
served_host_key() {
    local port key
    for _ in $(seq 1 15); do
        port=$(docker port "$1" 2222/tcp 2>/dev/null | head -n1)
        key=$(ssh-keyscan -T 2 -t ed25519 -p "${port##*:}" 127.0.0.1 2>/dev/null | awk '{print $3}')
        [ -n "$key" ] && { printf '%s\n' "$key"; return 0; }
        docker inspect "$1" >/dev/null 2>&1 || return 1  # it exited: --rm removed it
        sleep 1
    done
    return 1
}

host_keys=()
for n in 1 2; do
    name="${CONTAINER_NAME}-ssh${n}"
    if docker run -d --rm --name "$name" -p 127.0.0.1::2222 \
            -e ENABLE_SSH=true -e SSH_PUBLIC_KEY="$(<"$client_dir/id.pub")" "$image" >/dev/null; then
        ssh_containers+=("$name")
    fi
    host_keys+=("$(served_host_key "$name")")
    th_assert_not_empty "container $n answers on SSH with a host key" "${host_keys[-1]}"
done

if [ -n "${host_keys[0]}" ] && [ -n "${host_keys[1]}" ]; then
    th_assert_ne "two containers have different host keys" "${host_keys[0]}" "${host_keys[1]}"
else
    th_skip "two containers have different host keys" "a container did not serve a key"
fi

port=$(docker port "${CONTAINER_NAME}-ssh1" 2222/tcp 2>/dev/null | head -n1)
if [ -z "$shell_user" ] || [ -z "$port" ]; then
    th_skip "SSH_PUBLIC_KEY lets the shell user log in" "no shell user or no SSH port"
else
    # The last line only: the image's .bashrc prints a banner first.
    login=$(ssh -i "$client_dir/id" -p "${port##*:}" -o IdentitiesOnly=yes -o BatchMode=yes \
        -o ConnectTimeout=15 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR "${shell_user}@127.0.0.1" whoami 2>&1 | tail -n1)
    th_assert_eq "SSH_PUBLIC_KEY lets the shell user log in" "$login" "$shell_user"
fi

th_summary
