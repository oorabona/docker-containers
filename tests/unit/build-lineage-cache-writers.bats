#!/usr/bin/env bats

# The build-lineage cache is one archive that a job restores, changes and saves
# whole. Two such jobs running at once lose the records of the first to save, so
# the jobs that save it must share one concurrency group.

load "../test_helper"

# Prints "<workflow>/<job> <concurrency group> <cancel-in-progress>" for each job
# whose own steps save this cache (cache/save, or cache, which saves too), found
# by path or by key. Composite actions are not followed.
lineage_cache_writers() {
    local workflow json
    for workflow in "$1"/*.yaml; do
        json=$(yq -o=json '.' "$workflow") || return 1
        jq -r --arg workflow "$(basename "$workflow")" '
            .jobs | to_entries[]
            | select(any(.value.steps[]?;
                ((.uses // "") | test("^actions/cache(/save)?@"))
                and (((.with.path // "") | contains(".build-lineage"))
                    or ((.with.key // "") | startswith("build-lineage-")))))
            | "\($workflow)/\(.key) \(.value.concurrency.group? // "none") \(.value.concurrency["cancel-in-progress"]? // false)"' \
            <<<"$json" || return 1
    done
}

@test "the jobs that save the build-lineage cache share one concurrency group" {
    run lineage_cache_writers "$PROJECT_ROOT/.github/workflows"

    [ "$status" -eq 0 ]
    [ "$output" = "auto-build.yaml/cache-lineage build-lineage-cache false
recreate-manifests.yaml/process-sboms build-lineage-cache false" ]
}
