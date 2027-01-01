# shellcheck shell=bash
# Sourced by the tests of the stacks where OpenResty proxies to another service.
# Needs Docker Compose 2.35.0 or later, COMPOSE_FILE, COMPOSE_PROJECT_NAME and `set -e`.

# Prints the address of a container on a network.
container_address() {
    docker inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$1"
}

# After an image update, `docker compose up -d` recreates only the service behind
# OpenResty, and Docker may give the new container another address. OpenResty looks the
# name up only when it starts. Requests the URL until it answers 200.
# Further arguments go to curl. Runs in a subshell, for its own cleanup.
check_recreated_service() (
    service=$1 url=$2
    shift 2
    echo "  Checking that OpenResty follows a recreated $service container..."

    holder='' override=$(mktemp)
    # The holder would keep the network from being removed
    trap 'rm -f "$override"; [ -z "$holder" ] || docker rm -f "$holder" > /dev/null' EXIT

    old_id=$(docker compose -f "$COMPOSE_FILE" ps -q "$service")
    openresty_id=$(docker compose -f "$COMPOSE_FILE" ps -q openresty)
    network=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$openresty_id" | head -n 1)
    old_address=$(container_address "$old_id" "$network")

    # Docker gives the lowest free address, here the old one, so another container takes
    # it. If it got another one, the comparison below fails instead of checking nothing.
    docker compose -f "$COMPOSE_FILE" stop "$service"
    holder=$(docker run -d --rm --label autoclean=true --network "$network" --entrypoint sleep \
        "$(docker inspect -f '{{.Image}}' "$old_id")" 600)
    docker compose -f "$COMPOSE_FILE" start "$service"

    # A new label makes Compose recreate this service and no other, as a new image does
    printf 'services:\n  %s:\n    labels:\n      example-test: recreated\n' "$service" > "$override"
    docker compose -f "$COMPOSE_FILE" -f "$override" up -d

    new_id=$(docker compose -f "$COMPOSE_FILE" ps -q "$service")
    new_address=$(container_address "$new_id" "$network")
    echo "  $service moved from $old_address to $new_address"
    if [ "$new_id" = "$old_id" ] || [ -z "$new_address" ] || [ "$new_address" = "$old_address" ]; then
        echo "  FAIL: $service was not recreated with another address, so nothing was checked"
        exit 1
    fi
    if [ "$(docker compose -f "$COMPOSE_FILE" ps -aq openresty)" != "$openresty_id" ]; then
        echo "  FAIL: OpenResty was recreated too, so nothing was checked"
        exit 1
    fi

    deadline=$((SECONDS + 30))
    until status=$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "$@" "$url") && [ "$status" = 200 ]; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "  FAIL: $url answers '$status' (expected 200) after $service was recreated"
            exit 1
        fi
        sleep 2
    done
    echo "  OK $url answers after $service was recreated"
)
