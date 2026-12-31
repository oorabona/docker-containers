# shellcheck shell=bash
# Sourced by the tests of the stacks where OpenResty proxies to another service.
# Needs COMPOSE_FILE and COMPOSE_PROJECT_NAME.

# After an image update, `docker compose up -d` recreates only the service behind
# OpenResty, and Docker may give the new container another address. OpenResty looks the
# name up only when it starts. Requests the URL until it answers 200.
# Further arguments go to curl.
check_recreated_service() {
    local service=$1 url=$2
    shift 2
    local holder="${COMPOSE_PROJECT_NAME}-address-holder"
    local old_id new_id openresty_id network old_address new_address override deadline rc=0
    echo "  Checking that OpenResty follows a recreated $service container..."

    old_id=$(docker compose -f "$COMPOSE_FILE" ps -q "$service")
    openresty_id=$(docker compose -f "$COMPOSE_FILE" ps -q openresty)
    network=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$openresty_id" | head -n 1)
    old_address=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$network\").IPAddress}}" "$old_id")

    # Docker gives a free address again, so another container takes the old one first
    docker compose -f "$COMPOSE_FILE" stop "$service"
    docker run -d --rm --name "$holder" --label autoclean=true --network "$network" \
        --entrypoint sleep "$(docker inspect -f '{{.Image}}' "$old_id")" 600 > /dev/null || rc=1

    # A new label makes Compose recreate this service and no other, as a new image does
    override=$(mktemp)
    printf 'services:\n  %s:\n    labels:\n      example-test: recreated\n' "$service" > "$override"
    [ "$rc" -ne 0 ] || docker compose -f "$COMPOSE_FILE" -f "$override" up -d || rc=1
    rm -f "$override"

    if [ "$rc" -eq 0 ]; then
        new_id=$(docker compose -f "$COMPOSE_FILE" ps -q "$service")
        new_address=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$network\").IPAddress}}" "$new_id")
        echo "  $service moved from $old_address to $new_address"
        if [ "$new_id" = "$old_id" ] || [ -z "$new_address" ] || [ "$new_address" = "$old_address" ]; then
            echo "  FAIL: $service was not recreated with another address, so nothing was checked"
            rc=1
        elif [ "$(docker compose -f "$COMPOSE_FILE" ps -aq openresty)" != "$openresty_id" ]; then
            echo "  FAIL: OpenResty was recreated too, so nothing was checked"
            rc=1
        fi
    fi

    if [ "$rc" -eq 0 ]; then
        deadline=$((SECONDS + 30))
        until curl -fsS --max-time 5 -o /dev/null "$@" "$url"; do
            if [ "$SECONDS" -ge "$deadline" ]; then
                echo "  FAIL: $url does not answer 200 after $service was recreated"
                rc=1
                break
            fi
            sleep 2
        done
    fi

    # It would keep the network from being removed
    docker rm -f "$holder" > /dev/null 2>&1 || true
    [ "$rc" -ne 0 ] || echo "  OK $url answers after $service was recreated"
    return "$rc"
}
