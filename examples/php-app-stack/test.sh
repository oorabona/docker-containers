#!/bin/bash
# Integration test for PHP + PostgreSQL + OpenResty stack
set -euo pipefail

# In the checks below, grep -q reads a here-string rather than a pipe: it stops at the
# first match, and pipefail would report the interrupted writer as a failed check.

COMPOSE_FILE="$(dirname "$0")/docker-compose.yaml"
# Not the default project: the cleanup must not delete the volumes of a stack in use
export COMPOSE_PROJECT_NAME="php-app-stack-test"
TIMEOUT=60

# shellcheck source=../check-recreated-service.sh
source "$(dirname "$0")/../check-recreated-service.sh"

cleanup() {
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        docker compose -f "$COMPOSE_FILE" logs --tail 50 || true
    fi
    echo "  Cleaning up..."
    docker compose -f "$COMPOSE_FILE" down -v --remove-orphans 2>/dev/null || true
}
trap cleanup EXIT

echo "  Testing PHP App Stack..."

# Start the stack
echo "  Starting services..."
docker compose -f "$COMPOSE_FILE" up -d --build

# Wait for the PHP container
echo "  Waiting for the PHP container..."
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    if out=$(docker compose -f "$COMPOSE_FILE" exec -T php php -r 'echo "ok";' 2>/dev/null) && grep -q "ok" <<< "$out"; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ $elapsed -ge $TIMEOUT ]; then
    echo "  FAIL: the PHP container did not become ready in ${TIMEOUT}s"
    exit 1
fi

# Test: OpenResty responds with PHP content (use PHP curl). It starts last, so
# give it time to listen.
echo "  Checking OpenResty -> PHP-FPM..."
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    response=$(docker compose -f "$COMPOSE_FILE" exec -T php php -r '
        $ch = curl_init("http://openresty:8080/");
        curl_setopt($ch, CURLOPT_RETURNTRANSFER, true);
        echo curl_exec($ch);
    ' 2>/dev/null || echo "")
    if grep -q "PHP App Stack" <<< "$response"; then
        break
    fi
    sleep 2
    elapsed=$((elapsed + 2))
done
if grep -q "PHP App Stack" <<< "$response"; then
    echo "  OK OpenResty serving PHP content"
else
    echo "  FAIL: OpenResty did not return PHP content"
    exit 1
fi

# Test: PHP connects to PostgreSQL
echo "  Checking PHP -> PostgreSQL..."
if grep -q "<strong>connected</strong>" <<< "$response"; then
    echo "  OK PHP connected to PostgreSQL"
else
    echo "  FAIL: PHP cannot connect to PostgreSQL"
    exit 1
fi

# Test: Sample data present
echo "  Checking sample data..."
if grep -q "admin@example.com" <<< "$response"; then
    echo "  OK Sample data loaded"
else
    echo "  FAIL: Sample data not found"
    exit 1
fi

# Test: OpenResty reachable on its PUBLISHED host port — guards the compose
# `ports:` mapping (a broken host mapping is invisible to the internal checks)
echo "  Checking OpenResty on its published host port..."
host_addr=$(docker compose -f "$COMPOSE_FILE" port openresty 8080 2>/dev/null || true)
if [ -z "$host_addr" ]; then
    echo "  FAIL: container port 8080 is not published (check the ports: mapping)"
    exit 1
fi
# `docker compose port` may print a wildcard host (0.0.0.0 / [::]); curl needs
# a routable loopback address.
host_addr="${host_addr/#0.0.0.0:/127.0.0.1:}"
host_addr="${host_addr/#\[::\]:/[::1]:}"
status=$(curl -sS -o /dev/null -w '%{http_code}' "http://${host_addr}/" || true)
if grep -qE '^[23][0-9][0-9]$' <<< "$status"; then
    echo "  OK OpenResty serving on the published port (HTTP $status)"
else
    echo "  FAIL: OpenResty did not return 2xx/3xx on the published port (got: ${status:-no response})"
    exit 1
fi

# Test: the site answers after an update recreates the container behind OpenResty
check_recreated_service php "http://${host_addr}/"

echo "  All PHP App Stack tests passed"
