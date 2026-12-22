#!/usr/bin/env bats

# The build-lineage cache is one archive that a job restores, changes and saves
# whole. Two such jobs running at once lose the records of the first to save, so
# every job that saves it must run in one shared concurrency group.

load "../test_helper"

# Prints "<workflow>/<job> <concurrency group> <cancel-in-progress>" for each job
# with a step that saves .build-lineage (cache/save, or cache, which saves too).
lineage_cache_writers() {
    local workflow
    for workflow in "$1"/*.yaml "$1"/*.yml; do
        [[ -f "$workflow" ]] || continue
        yq -o=json '.' "$workflow" | jq -r --arg workflow "$(basename "$workflow")" '
            .jobs // {} | to_entries[]
            | select(any(.value.steps[]?;
                ((.uses // "") | test("^actions/cache(/save)?@"))
                and ((.with.path // "") | split("\n") | any(test("^(\\./)?\\.build-lineage(/|$)")))))
            | "\($workflow)/\(.key) \(.value.concurrency.group? // "none") \(.value.concurrency["cancel-in-progress"]? // false)"'
    done
}

@test "the jobs that save the build-lineage cache never run at the same time" {
    run lineage_cache_writers "$PROJECT_ROOT/.github/workflows"

    [ "$status" -eq 0 ]
    [ "$output" = "auto-build.yaml/cache-lineage build-lineage-cache false
recreate-manifests.yaml/process-sboms build-lineage-cache false" ]
}
