#!/usr/bin/env bats

# php/version.sh keeps upstream discovery on PHP 8.5 while config.yaml pins an
# APCu release that does not build against PHP 8.6 (anything before 5.1.29).

setup() {
    TEST_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
    PROJECT_ROOT="$(cd "$TEST_DIR/../.." && pwd)"
    TEST_TEMP_DIR="$(mktemp -d)"
    mkdir -p "$TEST_TEMP_DIR/php" "$TEST_TEMP_DIR/helpers"
    cp "$PROJECT_ROOT/php/version.sh" "$PROJECT_ROOT/php/config.yaml" "$TEST_TEMP_DIR/php/"
    # Stand-in registry lookup: echoes the tag pattern it was asked for.
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$2"\n' > "$TEST_TEMP_DIR/helpers/latest-docker-tag"
    chmod +x "$TEST_TEMP_DIR/helpers/latest-docker-tag"
}

teardown() {
    rm -rf "$TEST_TEMP_DIR"
}

set_apcu() {
    APCU="$1" yq -i '.build_args.APCU_VERSION = strenv(APCU)' "$TEST_TEMP_DIR/php/config.yaml"
}

@test "APCu 5.1.28 keeps discovery on the 8.5 line" {
    set_apcu 5.1.28
    run "$TEST_TEMP_DIR/php/version.sh"
    [ "$status" -eq 0 ]
    [ "$output" = '^8\.5\.[0-9]+-fpm-alpine$' ]
}

@test "APCu 5.1.29 lifts the cap" {
    set_apcu 5.1.29
    run "$TEST_TEMP_DIR/php/version.sh"
    [ "$status" -eq 0 ]
    [ "$output" = '^[0-9]+\.[0-9]+\.[0-9]+-fpm-alpine$' ]
}

@test "APCu 5.2.0 lifts the cap" {
    set_apcu 5.2.0
    run "$TEST_TEMP_DIR/php/version.sh"
    [ "$status" -eq 0 ]
    [ "$output" = '^[0-9]+\.[0-9]+\.[0-9]+-fpm-alpine$' ]
}

@test "missing APCU_VERSION fails instead of guessing" {
    yq -i 'del(.build_args.APCU_VERSION)' "$TEST_TEMP_DIR/php/config.yaml"
    run "$TEST_TEMP_DIR/php/version.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"APCU_VERSION missing"* ]]
}
