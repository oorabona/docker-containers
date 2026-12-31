#!/bin/bash
# Integration test for PostgreSQL + Vector + Grafana observability stack
set -euo pipefail

# In the checks below, grep -q reads a here-string rather than a pipe: it stops at the
# first match, and pipefail would report the interrupted writer as a failed check.

COMPOSE_FILE="$(dirname "$0")/docker-compose.yaml"
# Not the default project: the cleanup must not delete the volumes of a stack in use
export COMPOSE_PROJECT_NAME="observability-stack-test"
TIMEOUT=60

if ! command -v jq >/dev/null 2>&1; then
    echo "  FAIL: 'jq' is required on the host to run this test (reads Grafana's answers)"
    exit 1
fi

cleanup() {
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        docker compose -f "$COMPOSE_FILE" logs --tail 50 || true
    fi
    echo "  Cleaning up..."
    docker compose -f "$COMPOSE_FILE" down -v --remove-orphans 2>/dev/null || true
}
trap cleanup EXIT

echo "  Testing Observability Stack..."

# Start the stack
echo "  Starting services..."
docker compose -f "$COMPOSE_FILE" up -d

# Wait for PostgreSQL
echo "  Waiting for PostgreSQL..."
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    if docker compose -f "$COMPOSE_FILE" exec -T postgres pg_isready -U vector -d observability 2>/dev/null; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ $elapsed -ge $TIMEOUT ]; then
    echo "  FAIL: PostgreSQL did not become ready in ${TIMEOUT}s"
    exit 1
fi
echo "  OK PostgreSQL ready"

# Wait for Vector
echo "  Waiting for Vector API..."
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    if out=$(docker compose -f "$COMPOSE_FILE" exec -T vector wget -qO- http://127.0.0.1:8686/health 2>/dev/null) && grep -q "ok" <<< "$out"; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ $elapsed -ge $TIMEOUT ]; then
    echo "  FAIL: Vector API did not respond in ${TIMEOUT}s"
    exit 1
fi
echo "  OK Vector API healthy"

# Test: Logs table has data
echo "  Checking logs pipeline..."
log_count=0
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    log_count=$(docker compose -f "$COMPOSE_FILE" exec -T postgres psql -U vector -d observability -tAc "SELECT count(*) FROM logs" 2>/dev/null || echo "0")
    if [ "${log_count:-0}" -gt 0 ]; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ "${log_count:-0}" -gt 0 ]; then
    echo "  OK Logs flowing ($log_count rows)"
else
    echo "  FAIL: No log reached PostgreSQL in ${TIMEOUT}s"
    exit 1
fi

# Test: both kinds of metrics have a value
echo "  Checking counters and gauges..."
both=""
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    both=$(docker compose -f "$COMPOSE_FILE" exec -T postgres psql -U vector -d observability -tAc \
        "SELECT count(counter->>'value') > 0 AND count(gauge->>'value') > 0 FROM metrics" || true)
    if [ "$both" = "t" ]; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ "$both" = "t" ]; then
    echo "  OK Counters and gauges have a value"
else
    echo "  FAIL: counters or gauges have no value in PostgreSQL"
    exit 1
fi

# Test: Grafana is accessible
echo "  Checking Grafana..."
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    status=$(docker compose -f "$COMPOSE_FILE" exec -T grafana curl -fsS -o /dev/null -w "%{http_code}" http://127.0.0.1:3000/api/health 2>/dev/null || echo "000")
    if [ "$status" = "200" ]; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ "$status" = "200" ]; then
    echo "  OK Grafana accessible"
else
    echo "  FAIL: Grafana returned HTTP $status"
    exit 1
fi

grafana_api() {
    docker compose -f "$COMPOSE_FILE" exec -T grafana curl -sS --fail-with-body -u admin:admin "$@"
}

# Test: Grafana datasource provisioned, as the default one: the panels name none
echo "  Checking Grafana datasource..."
datasource=$(grafana_api http://127.0.0.1:3000/api/datasources | jq -c '.[] | select(.name == "PostgreSQL" and .isDefault) | {type, uid}' || true)
if [ -n "$datasource" ]; then
    echo "  OK PostgreSQL datasource provisioned"
else
    echo "  FAIL: PostgreSQL is not the default datasource"
    exit 1
fi

# Test: the metrics table of the dashboard shows values. Runs the panel's own
# query through Grafana, so it covers the Vector sink, the schema and the panel.
echo "  Checking metric values in the Grafana table..."
answer=""
rows=0
with_value=0
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    # Read again on each try: Grafana answers before it has loaded its dashboards
    answer=$(grafana_api http://127.0.0.1:3000/api/dashboards/uid/observability-stack || true)
    query=$(jq -c --argjson ds "$datasource" '{from: "now-1h", to: "now", queries: [
        .dashboard.panels[] | select(.title == "Vector Internal Metrics")
        | (if (.datasource.uid // "") == "" then $ds else .datasource end) as $source
        | .targets[] | select(.hide | not) | {datasource: $source} + .]}' <<< "$answer" || true)
    if [ -n "$query" ]; then
        answer=$(grafana_api -H 'Content-Type: application/json' -d "$query" http://127.0.0.1:3000/api/ds/query || true)
    fi
    table=$(jq -c '[.results[].frames[0] | (.schema.fields | map(.name)) as $fields | .data.values
        | [.[$fields | index("name")], .[$fields | index("value")]] | transpose[] | {name: .[0], value: .[1]}]' <<< "$answer" || true)
    rows=$(jq 'length' <<< "${table:-[]}")
    with_value=$(jq 'map(select(.value | type == "number")) | length' <<< "${table:-[]}")
    if [ "$rows" -gt 0 ]; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ "$rows" -gt 0 ] && [ "$with_value" -eq "$rows" ]; then
    echo "  OK Metrics have a value ($with_value of $rows rows)"
else
    echo "  FAIL: $with_value of $rows metrics have a value; last answer of Grafana:"
    echo "  ${answer:0:500}"
    exit 1
fi

# Test: the largest value of the table is one that Vector stored
largest=$(jq -c 'max_by(.value)' <<< "$table")
stored=$(docker compose -f "$COMPOSE_FILE" exec -T postgres psql -U vector -d observability -tAc \
    "SELECT count(*) > 0 FROM metrics, (SELECT '$largest'::jsonb AS shown) AS s
     WHERE name = shown->>'name' AND shown->>'value' <> '0'
       AND (COALESCE(counter, gauge)->>'value')::float = (shown->>'value')::float")
if [ "$stored" = "t" ]; then
    echo "  OK The largest value of the table is stored in PostgreSQL"
else
    echo "  FAIL: PostgreSQL does not contain the value of the table: $largest"
    exit 1
fi

echo "  All Observability Stack tests passed"
