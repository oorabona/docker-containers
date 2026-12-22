#!/usr/bin/env bats

# Runs scripts/delete-dockerhub-tags.sh as the workflow does, with a curl that
# answers for Docker Hub and GHCR. A separate file from cleanup-outdated-tags.bats,
# whose setup sources that script instead of running a command.

setup() {
    PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    export CALLS="$BATS_TEST_TMPDIR/deletes" READS="$BATS_TEST_TMPDIR/reads" REQUESTS="$BATS_TEST_TMPDIR/requests"
    : > "$CALLS"
    : > "$READS"
    : > "$REQUESTS"
    mkdir "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/bin/bash
stale=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
other=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
current=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
echo "$*" >> "$REQUESTS"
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
            old-arm64) digest="$other" ;;
            old-*) digest="$stale" ;;
            moving) if [[ $(grep -cx moving "$READS") == 1 ]]; then digest="$stale"; else digest="$current"; fi ;;
            current) digest="$current" ;;
            *) printf 404; exit 0 ;;
        esac
        printf 'docker-content-digest: %s\r\n' "$digest" > "$headers"
        printf 200 ;;
    "GET https://ghcr.io/v2/owner/app/manifests/$stale"|"GET https://ghcr.io/v2/owner/app/manifests/$other") printf '%s' "${GHCR_STALE_STATUS:-404}" ;;
    "GET https://ghcr.io/v2/owner/app/manifests/$current") printf 200 ;;
    "DELETE https://hub.docker.com/v2/repositories/hubuser/app/tags/"*)
        echo "$url" >> "$CALLS"
        if [[ "$url" == *"/${DELETE_FAILS:-none}/" ]]; then printf 403; else printf 204; fi ;;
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

@test "one tag GHCR still serves keeps every tag, wherever it is in the list" {
    DRY_RUN=false delete_tags app current old-amd64
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
    DRY_RUN=false delete_tags app old-amd64 current
    [ "$status" -eq 1 ]
    [[ "$output" == *"current: GHCR still serves"* ]]
    [ ! -s "$CALLS" ]
}

@test "a GHCR error is not proof of absence" {
    local answer
    for answer in 401 403 500; do
        GHCR_STALE_STATUS=$answer DRY_RUN=false delete_tags app old-amd64
        [ "$status" -eq 1 ]
        [[ "$output" == *"could not check GHCR ($answer)"* ]]
    done
    [ ! -s "$CALLS" ]
}

@test "an unknown tag keeps every tag" {
    DRY_RUN=false delete_tags app old-amd64 missing
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

@test "a tag whose second read gives another digest is kept" {
    DRY_RUN=false delete_tags app moving
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

@test "a refused deletion fails the run and the other tag is still deleted" {
    local refused deleted
    for refused in old-amd64 old-arm64; do
        [[ "$refused" == old-amd64 ]] && deleted=old-arm64 || deleted=old-amd64
        : > "$CALLS"
        DELETE_FAILS=$refused DRY_RUN=false delete_tags app old-amd64 old-arm64
        [ "$status" -eq 1 ]
        [[ "$output" == *"$refused: deletion failed"* ]]
        [[ "$output" == *"Deleted $deleted"* ]]
        [ "$(wc -l < "$CALLS")" -eq 2 ]
    done
}

@test "a missing tag list or an unknown mode makes no request" {
    delete_tags app
    [ "$status" -eq 64 ]
    DRY_RUN=no delete_tags app old-amd64
    [ "$status" -eq 64 ]
    [ ! -s "$REQUESTS" ]
}

@test "the workflow step passes every tag, on one line or several" {
    local workflow="$PROJECT_ROOT/.github/workflows/delete-dockerhub-tags.yaml" step
    step="$(yq -r '.jobs.delete.steps[] | select(.name == "Delete the named tags") | .run' "$workflow")"
    cd "$PROJECT_ROOT"
    CONTAINER=app TAGS=$'old-amd64\r\nold-arm64 old-x' DRY_RUN=false run bash -eo pipefail -c "$step"
    [ "$status" -eq 0 ]
    [ "$(sort "$CALLS")" = "https://hub.docker.com/v2/repositories/hubuser/app/tags/old-amd64/
https://hub.docker.com/v2/repositories/hubuser/app/tags/old-arm64/
https://hub.docker.com/v2/repositories/hubuser/app/tags/old-x/" ]
}

@test "the workflow is a dry run by default and runs from master only" {
    local workflow="$PROJECT_ROOT/.github/workflows/delete-dockerhub-tags.yaml"
    [ "$(yq -r '.on.workflow_dispatch.inputs.dry_run.default' "$workflow")" = true ]
    [ "$(yq -r '.jobs.delete.if' "$workflow")" = "github.ref == 'refs/heads/master'" ]
}

@test "names that could reach another path are refused" {
    DRY_RUN=false delete_tags app "../other/tags/x"
    [ "$status" -eq 64 ]
    DRY_RUN=false delete_tags "app/../other" old-amd64
    [ "$status" -eq 64 ]
    [ ! -s "$REQUESTS" ]
}
