#!/bin/bash
# Integration test for WordPress Composer stack
set -euo pipefail

# In the checks below, grep -q reads a here-string rather than a pipe: it stops at the
# first match, and pipefail would report the interrupted writer as a failed check.

COMPOSE_FILE="$(dirname "$0")/docker-compose.yaml"
# Not the default project: the cleanup must not delete the volumes of a stack in use
export COMPOSE_PROJECT_NAME="wordpress-composer-test"
# The login is visible at first, whatever the environment or .env says
export WP_ADMIN_PATH=
TIMEOUT=120

# shellcheck source=../check-recreated-service.sh
source "$(dirname "$0")/../check-recreated-service.sh"

# wp-cli runs from /var/www where wp-cli.yml points to public/wp
wp_exec() {
    docker compose -f "$COMPOSE_FILE" exec -T wordpress wp "$@" 2>/dev/null
}

work_dir=$(mktemp -d)
cleanup() {
    local rc=$?
    rm -rf "$work_dir"
    if [ "$rc" -ne 0 ]; then
        docker compose -f "$COMPOSE_FILE" logs --tail 50 || true
    fi
    echo "  Cleaning up..."
    docker compose -f "$COMPOSE_FILE" down -v --remove-orphans 2>/dev/null || true
}
trap cleanup EXIT

echo "  Testing WordPress Composer Stack..."

# Build and start (Composer resolves deps during docker build)
echo "  Building image and starting services..."
docker compose -f "$COMPOSE_FILE" up -d --build

# Wait for WordPress to be ready
echo "  Waiting for WordPress to be ready..."
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    if out=$(wp_exec core version) && grep -qE '^[0-9]' <<< "$out"; then
        break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

if [ $elapsed -ge $TIMEOUT ]; then
    echo "  FAIL: WordPress did not become ready in ${TIMEOUT}s"
    exit 1
fi

# Test: Composer directory layout
echo "  Checking Composer directory layout..."
if docker compose -f "$COMPOSE_FILE" exec -T wordpress \
    test -d /var/www/public/wp/wp-admin; then
    echo "  OK WordPress core in public/wp/ (roots/wordpress)"
else
    echo "  FAIL: Composer layout not found"
    exit 1
fi

# Test: Vendor autoloader present
echo "  Checking Composer autoloader..."
if docker compose -f "$COMPOSE_FILE" exec -T wordpress \
    test -f /var/www/vendor/autoload.php; then
    echo "  OK Composer autoloader present"
else
    echo "  FAIL: vendor/autoload.php not found"
    exit 1
fi

# Test: Theme installed via Composer
echo "  Checking Composer-managed theme..."
if docker compose -f "$COMPOSE_FILE" exec -T wordpress \
    test -d /var/www/public/wp-content/themes/twentytwentyfive; then
    echo "  OK Theme installed via Composer (twentytwentyfive)"
else
    echo "  FAIL: Composer-managed theme not found"
    exit 1
fi

# Test: Security hardening
echo "  Checking security hardening..."
if out=$(wp_exec config get DISALLOW_FILE_MODS --format=json) && grep -qx "true" <<< "$out"; then
    echo "  OK DISALLOW_FILE_MODS is active"
else
    echo "  FAIL: DISALLOW_FILE_MODS not set"
    exit 1
fi

# Test: Database connectivity
echo "  Checking database connectivity..."
if wp_exec db check > /dev/null 2>&1; then
    echo "  OK Database connection successful"
else
    echo "  FAIL: Cannot connect to database"
    exit 1
fi

# Test: Install WordPress via wp-cli
echo "  Installing WordPress..."
wp_exec core install \
    --url="http://localhost:8080" \
    --title="Composer WordPress" \
    --admin_user=admin \
    --admin_password=test_pass_123 \
    --admin_email=admin@example.com \
    --skip-email

# Test: WordPress installed
echo "  Checking installation..."
if wp_exec core is-installed; then
    echo "  OK WordPress installed via Composer layout"
else
    echo "  FAIL: WordPress not installed"
    exit 1
fi

# Test: Site title
echo "  Checking site configuration..."
if out=$(wp_exec option get blogname) && grep -q "Composer WordPress" <<< "$out"; then
    echo "  OK Site title configured correctly"
else
    echo "  FAIL: Site title does not match"
    exit 1
fi

# Test: OpenResty reachable on its PUBLISHED host port — guards both the
# non-root port migration and the compose `ports:` mapping (catches a wrong
# listen port, failed startup, broken FastCGI proxy, or a bad host mapping)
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
# Until PHP-FPM listens, OpenResty answers 502. (Not curl --retry: it gives up after
# an answer with a body when the output is /dev/null.)
elapsed=0
while [ $elapsed -lt $TIMEOUT ]; do
    status=$(curl -sS -o /dev/null -w '%{http_code}' "http://${host_addr}/" || true)
    if grep -qE '^[23][0-9][0-9]$' <<< "$status"; then
        break
    fi
    sleep 2
    elapsed=$((elapsed + 2))
done
if grep -qE '^[23][0-9][0-9]$' <<< "$status"; then
    echo "  OK OpenResty serving on the published port (HTTP $status)"
else
    echo "  FAIL: OpenResty did not return 2xx/3xx on the published port (got: ${status:-no response})"
    exit 1
fi

# Requests a path and compares the answer with the file in the WordPress container.
check_static_file() {
    local label=$1 path=$2 want_type=$3 got
    got=$(curl -sS --max-time 20 -o "$work_dir/got" -w '%{http_code} %{content_type}' "http://${host_addr}/$path") || got="a transfer error"
    docker compose -f "$COMPOSE_FILE" exec -T wordpress cat "/var/www/public/${path%%\?*}" > "$work_dir/want"
    # PHP adds a charset to text types
    if [ "${got%%;*}" = "200 $want_type" ] && [ -s "$work_dir/want" ] && cmp -s "$work_dir/got" "$work_dir/want"; then
        echo "  OK $label served with its content"
    else
        echo "  FAIL: $label: /$path answered '$got' (expected 200 $want_type with the content of the file)"
        exit 1
    fi
}

# Requests a path that must answer with the given status. Further arguments go to curl.
check_status() {
    local want=$1 path=$2 got
    shift 2
    got=$(curl -sS --max-time 20 --path-as-is -o "$work_dir/got" -w '%{http_code}' "$@" "http://${host_addr}/$path") || got="a transfer error"
    if [ "$got" != "$want" ]; then
        echo "  FAIL: /$path answered '$got' (expected $want)"
        exit 1
    fi
}

# Test: OpenResty serves the files that only the WordPress container holds
echo "  Checking static files..."
check_static_file "WordPress stylesheet" "wp/wp-includes/css/dashicons.min.css?ver=1" text/css
check_status 200 wp/wp-includes/css/dashicons.min.css -D "$work_dir/headers"
grep -qiE '^Cache-Control: max-age=2592000\s*$' "$work_dir/headers" || { echo "  FAIL: browsers do not keep the stylesheet for 30 days"; exit 1; }
check_status 404 wp/wp-includes/css/missing.css -D "$work_dir/headers"
if grep -qi 'max-age=2592000' "$work_dir/headers"; then echo "  FAIL: browsers keep a missing file for 30 days"; exit 1; fi

# WordPress stores the image itself, so this also checks that it can write to the volume
# shellcheck disable=SC2016  # PHP variables, not shell ones
upload=$(wp_exec eval '$f = wp_upload_bits("probe.png", null, file_get_contents(ABSPATH . "wp-admin/images/w-logo-blue.png")); echo "\n", wp_parse_url($f["url"], PHP_URL_PATH);' | tail -n 1 || true)
check_static_file "uploaded image" "${upload#/}" image/png

# Files added to the running container, as WP_PLUGINS and WP-CLI do, in each type served
for type in css:text/css js:application/javascript png:image/png jpg:image/jpeg jpeg:image/jpeg \
    gif:image/gif ico:image/x-icon svg:image/svg+xml webp:image/webp avif:image/avif \
    woff:font/woff woff2:font/woff2 ttf:font/ttf eot:application/vnd.ms-fontobject; do
    file=wp-content/plugins/probe/probe.${type%%:*}
    docker compose -f "$COMPOSE_FILE" exec -T wordpress sh -c \
        'mkdir -p "${1%/*}" && echo "content of $1" > "$1"' sh "/var/www/public/$file"
    check_static_file "plugin file .${type%%:*}" "$file" "${type#*:}"
done

# Test: a .php file in the uploads directory is refused, not executed and not shown
echo "  Checking that .php files in uploads are refused..."
docker compose -f "$COMPOSE_FILE" exec -T wordpress sh -c \
    'echo "<?php echo 6 * 7;" | tee /var/www/public/wp-content/uploads/probe.php > /var/www/public/wp-content/uploads/probe.PHP'
check_status 403 wp-content/uploads/probe.php
check_status 403 wp-content/uploads/probe.PHP
check_status 404 wp-content/uploads/probe.php/x.css
echo "  OK .php files in uploads are refused"

# Test: private files are refused even with the extension of a public one
echo "  Checking that private files are refused..."
for file in wp-content/plugins/probe/.env.css wp-content/uploads/.env.css \
    wp-content/uploads/woocommerce_uploads/probe.png; do
    docker compose -f "$COMPOSE_FILE" exec -T wordpress sh -c \
        'mkdir -p "${1%/*}" && echo private > "$1"' sh "/var/www/public/$file"
    check_status 403 "$file"
done
echo "  OK private files are refused"

# Test: the site answers after an update recreates the container behind OpenResty
check_recreated_service wordpress "http://${host_addr}/wp/wp-login.php"

# Test: WP_ADMIN_PATH hides the login and the admin files, and its URL opens them.
# Its value ends like a static file, which must not change anything.
echo "  Checking the hidden login..."
admin_css=wp/wp-admin/css/login.min.css
check_status 200 "$admin_css"
check_status 200 wp/wp-login.php
WP_ADMIN_PATH=entry.webp docker compose -f "$COMPOSE_FILE" up -d --no-deps openresty
elapsed=0
until curl -sf --max-time 5 -o /dev/null "http://${host_addr}/" || [ $elapsed -ge $TIMEOUT ]; do
    sleep 1
    elapsed=$((elapsed + 1))
done
for path in wp/wp-login.php wp/wp-admin/ wp/wp-admin/index.php "$admin_css"; do
    check_status 404 "$path"
    check_status 404 "$path" -b _wpa=wrong
done
check_status 302 entry.webp -c "$work_dir/cookies" -D "$work_dir/headers"
if ! tr -d '\r' < "$work_dir/headers" | grep -qixF "Location: /wp/wp-login.php" ||
    ! tr -d '\r' < "$work_dir/headers" | grep -qix 'Cache-Control: no-store'; then
    echo "  FAIL: the secret URL must lead to the login form and must not be cached"
    cat "$work_dir/headers"
    exit 1
fi
check_status 200 wp/wp-login.php -b "$work_dir/cookies"
check_status 200 "$admin_css" -b "$work_dir/cookies"
echo "  OK hidden login"

echo "  All WordPress Composer Stack tests passed"
