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
# A layer the manifest names but that could not be read is reported too.
image=$(docker inspect --format '{{.Image}}' "$CONTAINER_NAME")
layer_scan='
import json, sys, tarfile
wanted, read, keys = None, set(), set()
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as image:
    for blob in image:
        if blob.name == "manifest.json":
            wanted = set(json.load(image.extractfile(blob))[0]["Layers"])
        elif blob.isfile():
            try:
                with tarfile.open(fileobj=image.extractfile(blob), mode="r|*") as layer:
                    keys.update(m.name for m in layer if "etc/ssh/ssh_host_" in m.name)
            except tarfile.ReadError:
                continue
            read.add(blob.name)
if not wanted:
    sys.exit("no layer list in the exported image")
print("unread layers:", len(wanted - read), "- host keys:", " ".join(sorted(keys)) or "none")
'
layer_report=$(docker save "$image" | python3 -c "$layer_scan" 2>&1) ||
    layer_report="export failed: $layer_report"
th_assert_eq "no image layer holds an SSH host key" \
    "$layer_report" "unread layers: 0 - host keys: none"

no_keys_check="a container started without ENABLE_SSH holds no host key"
if th_capture "$no_keys_check" docker exec "$CONTAINER_NAME" find /etc/ssh -name 'ssh_host_*'; then
    th_assert_eq "$no_keys_check" "$TH_OUTPUT" ""
fi

client_dir=$(mktemp -d) || exit 1
ssh-keygen -q -t ed25519 -N '' -f "$client_dir/id"
# ssh runs this to obtain a password; it never reads one from standard input.
# shellcheck disable=SC2016
printf '#!/bin/sh\nprintf "%%s\\n" "$TEST_PASSWORD"\n' > "$client_dir/askpass"
chmod 700 "$client_dir/askpass"

# Unique names keep a container or volume left by an earlier run from being used.
run_id="$$-$RANDOM$RANDOM"
first="${CONTAINER_NAME}-ssh1-$run_id"
second="${CONTAINER_NAME}-ssh2-$run_id"
recreated="${CONTAINER_NAME}-ssh3-$run_id"
read_only="${CONTAINER_NAME}-ssh4-$run_id"
volume="${CONTAINER_NAME}-ssh-$run_id"

ssh_containers=()
cleanup_ssh() {
    local name
    for name in "${ssh_containers[@]}"; do
        docker rm -f "$name" >/dev/null 2>&1
    done
    docker volume rm "$volume" >/dev/null 2>&1
    rm -f "$client_dir"/{id,id.pub,askpass}
    rmdir "$client_dir" 2>/dev/null
}
trap cleanup_ssh EXIT

# start_ssh <name> [docker run options]: a container with SSH enabled.
start_ssh() {
    local name=$1
    shift
    ssh_containers+=("$name")
    docker run -d --name "$name" -p 127.0.0.1::2222 -e ENABLE_SSH=true "$@" "$image" \
        >/dev/null
}

ssh_port() {
    local port
    port=$(docker port "$1" 2222/tcp 2>/dev/null | head -n1)
    printf '%s\n' "${port##*:}"
}

# Prints "type key" for each key the server presents, read over the network.
# Tries again until all three types answer, then prints what it has.
served_host_keys() {
    local keys
    for _ in $(seq 1 15); do
        keys=$(ssh-keyscan -T 2 -t rsa,ecdsa,ed25519 -p "$(ssh_port "$1")" 127.0.0.1 2>/dev/null |
            awk '!/^#/ {print $2, $3}' | sort)
        [ "$(grep -c . <<<"$keys")" -eq 3 ] && break
        [ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" = true ] || break
        sleep 1
    done
    printf '%s\n' "$keys"
}

# ssh_login <name> [ssh options]: prints the remote user name, or the failure.
# The last line only: the image's .bashrc prints a banner first.
ssh_login() {
    local name=$1 output status=0
    shift
    output=$(ssh -F /dev/null -p "$(ssh_port "$name")" -o ConnectTimeout=15 -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o IdentityAgent=none "$@" \
        "${shell_user}@127.0.0.1" whoami 2>&1 </dev/null) || status=$?
    [ "$status" -eq 0 ] || printf 'exit %s: ' "$status"
    printf '%s\n' "${output##*$'\n'}"
}

password_login() {
    TEST_PASSWORD=$2 SSH_ASKPASS="$client_dir/askpass" SSH_ASKPASS_REQUIRE=force \
        ssh_login "$1" -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1
}

password="e2e-$RANDOM$RANDOM$RANDOM"
# One with SSH_PUBLIC_KEY and no password; one with a password and a volume on
# /etc/ssh, as documented to keep the host keys.
start_ssh "$first" -e SSH_PUBLIC_KEY="$(<"$client_dir/id.pub")"
start_ssh "$second" -e SHELL_PASSWORD="$password" -v "$volume:/etc/ssh"
first_keys=$(served_host_keys "$first")
second_keys=$(served_host_keys "$second")

for keys in "$first_keys" "$second_keys"; do
    th_assert_eq "a container serves host keys of its own" "$(cut -d' ' -f1 <<<"$keys" | xargs)" \
        "ecdsa-sha2-nistp256 ssh-ed25519 ssh-rsa"
done
th_assert_eq "two containers share no host key" \
    "$(comm -12 <(printf '%s\n' "$first_keys") <(printf '%s\n' "$second_keys"))" ""

th_group "SSH logins"

key_login() {
    ssh_login "$1" -i "$client_dir/id" -o IdentitiesOnly=yes -o BatchMode=yes
}

th_assert_eq "SSH_PUBLIC_KEY lets the shell user log in" "$(key_login "$first")" "$shell_user"
th_assert_eq "SHELL_PASSWORD lets the shell user log in" \
    "$(password_login "$second" "$password")" "$shell_user"

# "<distribution> <owner id> <mode>"
shadow_state=$(docker exec "$first" sh -c '. /etc/os-release && echo "$ID $(stat -c "%u %a" /etc/shadow)"')
case "$shadow_state" in
    rocky*) th_assert_eq "/etc/shadow is readable by root only" "$shadow_state" "rocky 0 400" ;;
    *) th_assert_matches "/etc/shadow is closed to other users" "$shadow_state" '^[a-z]+ 0 [0-7]+0$' ;;
esac

# A password set in a container that has no SHELL_PASSWORD lasts until its next start.
docker exec "$first" sh -c 'echo "$1" | chpasswd' _ "$shell_user:$password"
th_assert_eq "a password set by hand works" "$(password_login "$first" "$password")" "$shell_user"

if docker restart -t 1 "$first" >/dev/null; then
    th_assert_eq "a restart keeps the host keys" "$(served_host_keys "$first")" "$first_keys"
    th_assert_eq "SSH_PUBLIC_KEY still works after a restart" "$(key_login "$first")" "$shell_user"
    for guess in "$password" '*'; do
        th_assert_contains "without SHELL_PASSWORD, a start disables password login" \
            "$(password_login "$first" "$guess")" "Permission denied"
    done
    th_assert_eq "without SHELL_PASSWORD, the password field is *" \
        "$(docker exec "$first" grep -o "^$shell_user:[^:]*" /etc/shadow)" "$shell_user:*"
else
    th_fail "a container with SSH restarts" "docker restart failed"
fi

docker stop -t 1 "$second" >/dev/null
start_ssh "$recreated" -v "$volume:/etc/ssh" -e SSH_PUBLIC_KEY="$(<"$client_dir/id.pub")"
th_assert_eq "a volume on /etc/ssh keeps the host keys of a recreated container" \
    "$(served_host_keys "$recreated")" "$second_keys"
th_assert_eq "SSH_PUBLIC_KEY works with the volume" "$(key_login "$recreated")" "$shell_user"

# On a read-only filesystem the password cannot be disabled.
refusal=$(timeout 60 docker run --rm --read-only -e ENABLE_SSH=true "$image" 2>&1)
th_assert_ne "SSH does not start when the password cannot be disabled" "$?" "0"
th_assert_contains "the refusal to start SSH is explained" "$refusal" "not starting SSH"

ssh_containers+=("$read_only")
docker run -d --read-only --name "$read_only" "$image" >/dev/null
sleep 3
th_assert_cmd_contains "without SSH, the terminal still starts" '"token"' \
    docker exec "$read_only" curl -fsS --retry 5 --retry-connrefused http://localhost:7681/token
th_assert_not_contains "a password that stays is not reported as disabled" \
    "$(docker logs "$read_only" 2>&1)" "password login disabled"

cleanup_ssh
if inventory=$(docker ps -a --format '{{.Names}}' && docker volume ls -q); then
    th_assert_eq "the SSH tests leave nothing behind" \
        "$(grep -F -- "-$run_id" <<<"$inventory"; ls -d "$client_dir" 2>/dev/null)" ""
else
    th_fail "the SSH tests leave nothing behind" "could not list containers and volumes"
fi

th_summary
