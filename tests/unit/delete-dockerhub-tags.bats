#!/usr/bin/env bats

# Runs scripts/delete-dockerhub-tags.sh as the workflow does, with a curl that
# answers for Docker Hub and GHCR. A separate file from cleanup-outdated-tags.bats,
# whose setup sources that script instead of running a command.

setup() {
    PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    export CALLS="$BATS_TEST_TMPDIR/deletes" READS="$BATS_TEST_TMPDIR/reads"
    : > "$CALLS"
    : > "$READS"
    mkdir "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/bin/bash
stale=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
current=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
url="" headers="" method=GET previous=""
for arg in "$@"; do
    [[ "$arg" == https://* ]] && url="$arg"
    [[ "$previous" == -D ]] && headers="$arg"
    [[ "$previous" == -X ]] && method="$arg"
    previous="$arg"
done
case "$method $url" in
    "POST https://hub.docker.com/v2/users/login") cat > /dev/null; echo '{"token":"hub"}' ;;
    "GET https://auth.docker.io/token"*|"GET https://ghcr.io/token"*) echo '{"token":"registry"}' ;;
    "GET https://registry-1.docker.io/v2/hubuser/app/manifests/"*)
        tag="${url##*/}"
        echo "$tag" >> "$READS"
        case "$tag" in
            old-*) digest="$stale" ;;
            moving) if [[ $(grep -cx moving "$READS") == 1 ]]; then digest="$stale"; else digest="$current"; fi ;;
            current) digest="$current" ;;
            *) printf 404; exit 0 ;;
        esac
        printf 'docker-content-digest: %s\r\n' "$digest" > "$headers"
        printf 200 ;;
    "GET https://ghcr.io/v2/owner/app/manifests/$stale") printf '%s' "${GHCR_STALE_STATUS:-404}" ;;
    "GET https://ghcr.io/v2/owner/app/manifests/$current") printf 200 ;;
    "DELETE https://hub.docker.com/v2/repositories/hubuser/app/tags/"*)
        echo "$url" >> "$CALLS"
        printf '%s' "${DELETE_STATUS:-204}" ;;
    *) echo "unexpected request: $method $url" >&2; exit 1 ;;
esac
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/curl"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    export GH_TOKEN=gh OWNER=owner DOCKERHUB_USERNAME=hubuser DOCKERHUB_TOKEN=secret
    unset DRY_RUN DOCKERHUB_DRY_RUN
}

delete_tags() {
    run "$PROJECT_ROOT/scripts/delete-dockerhub-tags.sh" "$@"
}

@test "deletes exactly the named tags" {
    DRY_RUN=false delete_tags app old-amd64 old-arm64
    [ "$status" -eq 0 ]
    [ "$(sort "$CALLS")" = "https://hub.docker.com/v2/repositories/hubuser/app/tags/old-amd64/
https://hub.docker.com/v2/repositories/hubuser/app/tags/old-arm64/" ]
}

@test "deletes nothing unless DRY_RUN is false" {
    delete_tags app old-amd64
    [ "$status" -eq 0 ]
    [[ "$output" == *"[DRY RUN] Would delete old-amd64"* ]]
    [ ! -s "$CALLS" ]
}

@test "one tag GHCR still serves keeps every tag" {
    DRY_RUN=false delete_tags app old-amd64 current
    [ "$status" -eq 1 ]
    [[ "$output" == *"current: GHCR still serves"* ]]
    [ ! -s "$CALLS" ]
}

@test "a GHCR error is not proof of absence" {
    GHCR_STALE_STATUS=500 DRY_RUN=false delete_tags app old-amd64
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

@test "an unknown tag keeps every tag" {
    DRY_RUN=false delete_tags app old-amd64 missing
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

@test "a tag that moves after the check is kept" {
    DRY_RUN=false delete_tags app moving
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

@test "a refused deletion fails the run" {
    DELETE_STATUS=403 DRY_RUN=false delete_tags app old-amd64
    [ "$status" -eq 1 ]
    [[ "$output" == *"old-amd64: deletion failed"* ]]
}

@test "names that could reach another path are refused" {
    DRY_RUN=false delete_tags app "../other/tags/x"
    [ "$status" -eq 64 ]
    DRY_RUN=false delete_tags "app/../other" old-amd64
    [ "$status" -eq 64 ]
    [ ! -s "$READS" ]
}
