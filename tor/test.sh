#!/bin/bash
# E2E test for the tor container, both flavors.
#
# Everything is asked of the running container over its own loopback, so no check
# depends on reaching the public Tor network.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../test-harness/test-harness.sh
source "${SCRIPT_DIR}/../test-harness/test-harness.sh"
# shellcheck source=../test-harness/image-identity.sh
source "${SCRIPT_DIR}/../test-harness/image-identity.sh"

CONTAINER_NAME="${CONTAINER_NAME:-e2e-tor}"

in_container() {
    docker exec "$CONTAINER_NAME" sh -c "$1"
}

th_init --name "Tor E2E" --report "${REPORT_FORMAT:-table}"

th_group "Version"

if th_capture "tor reports its version" docker exec "$CONTAINER_NAME" tor --version; then
    # `Tor version 0.4.9.18.`, then licence and library lines.
    banner="${TH_OUTPUT%%$'\n'*}"
    if [[ "$banner" =~ ^Tor\ version\ ([^[:space:]]+)\.$ ]]; then
        e2e_assert_reported_component_version "${BASH_REMATCH[1]}"
    else
        th_fail "tor reports a parseable version token" "first line: '$banner'"
    fi
fi

th_group "Flavor"

if th_capture "the image tells whether Nyx is installed" in_container \
        'if command -v nyx >/dev/null; then echo monitoring; else echo default; fi'; then
    flavor="$TH_OUTPUT"
    e2e_assert_declared_flavor "$flavor"
    if [[ "$flavor" == "monitoring" ]]; then
        th_assert_cmd_contains "nyx starts" "nyx version" \
            docker exec "$CONTAINER_NAME" nyx --version
    fi
fi

th_group "SOCKS proxy"

# SOCKS5 greeting offering "no authentication". Tor answers version 5, method 0
# without needing a circuit.
if th_capture "the SOCKS port answers" in_container \
        'printf "\005\001\000" | nc -w 5 127.0.0.1 9050 | od -An -tx1'; then
    th_assert_eq "the SOCKS port accepts a SOCKS5 client" "${TH_OUTPUT//[[:space:]]/}" "0500"
fi

th_group "Control port"

# 0100007F:235B is 127.0.0.1:9051 and state 0A is LISTEN. The IPv6 table is
# absent when the kernel has IPv6 disabled; one that exists must be readable.
if th_capture "the listening sockets can be read" in_container "
        sockets=\$(cat /proc/net/tcp) || exit 1
        if [ -e /proc/net/tcp6 ]; then sockets6=\$(cat /proc/net/tcp6) || exit 1; fi
        printf '%s\n' \"\$sockets\" \"\${sockets6:-}\" | awk '\$4 == \"0A\" && \$2 ~ /:235B\$/ {print \$2}'"; then
    th_assert_eq "the control port listens on loopback only" "$TH_OUTPUT" "0100007F:235B"
fi

# PROTOCOLINFO lists every accepted method. A command sent before AUTHENTICATE
# is refused whatever the configuration and would prove nothing.
if th_capture "the control port answers without a cookie" in_container \
        'printf "PROTOCOLINFO 1\r\nAUTHENTICATE\r\nQUIT\r\n" | nc -w 5 127.0.0.1 9051'; then
    th_assert_contains "the cookie is the only way to authenticate" \
        "$TH_OUTPUT" "250-AUTH METHODS=COOKIE,SAFECOOKIE COOKIEFILE="
    th_assert_contains "the control port refuses a client without the cookie" \
        "$TH_OUTPUT" "515 Authentication failed"
fi

# shellcheck disable=SC2016 # expanded by the container's shell
if th_capture "the control port answers with the cookie" in_container '
        cookie=$(od -An -v -tx1 /var/lib/tor/control_auth_cookie | tr -d " \n")
        printf "AUTHENTICATE %s\r\nGETINFO version\r\nQUIT\r\n" "$cookie" | nc -w 5 127.0.0.1 9051'; then
    th_assert_contains "the control port accepts the cookie" "$TH_OUTPUT" "250-version="
fi

th_summary
