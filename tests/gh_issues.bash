#!/usr/bin/env bash
# A stand-in of gh that keeps the issues of a repository, for the tests of what
# opens, comments and closes them. As on GitHub, a search without --limit or without
# --paginate gives only its first answers, the newest first.
#
# It reads and writes in $GH_STORE:
#   issues.json  [{number, title, labels, state, comments, body}]
#   calls        the first line of each call
#   fails        the calls that fail: patterns, one per line
#   cut          the page after which a paged answer stops with an error
#   jobs.json    the jobs of the run
#   runs.json    the earlier runs: [{databaseId, headSha}]
#   results/     the result files of the run

# setup_gh_issues: installs the stand-in, with no issue and no result.
setup_gh_issues() {
    export GH_STORE="$1"
    mkdir -p "$GH_STORE/bin" "$GH_STORE/results"
    echo '[]' > "$GH_STORE/issues.json"
    echo '[]' > "$GH_STORE/jobs.json"
    echo '[]' > "$GH_STORE/runs.json"
    : > "$GH_STORE/calls"
    : > "$GH_STORE/fails"
    : > "$GH_STORE/cut"
    cat > "$GH_STORE/bin/gh" <<'GH'
#!/usr/bin/env bash
issues="$GH_STORE/issues.json"
call="$*"
echo "${call%%$'\n'*}" >> "$GH_STORE/calls"
if [[ -s "$GH_STORE/fails" ]] && grep -qf "$GH_STORE/fails" <<< "${call%%$'\n'*}"; then
    echo "HTTP 503" >&2
    exit 1
fi
command="$1 $2" state=open paginate=false labels=() limit=30 filter=. title='' body='' number='' url='' directory=''
[[ "$1" == api ]] || shift
shift
while [[ $# -gt 0 ]]; do
    case "$1" in
        --label) IFS=, read -ra more <<< "$2"; labels+=("${more[@]}"); shift ;;
        --limit) limit="$2"; shift ;;
        --jq) filter="$2"; shift ;;
        --title) title="$2"; shift ;;
        --body) body="$2"; shift ;;
        -D) directory="$2"; shift ;;
        --paginate) paginate=true ;;
        --state) state="$2"; shift ;;
        --repo | --json | --color | --description | --pattern) shift ;;
        repos/*) url="$1" ;;
        *[!0-9]*) ;;
        *) number="$1" ;;
    esac
    shift
done
# select_issues <label>...: those in this state, or in any one for "all".
select_issues() {
    jq -c --arg state "$state" 'map(select(($state == "all" or .state == $state) and ($ARGS.positional - .labels == []))) | sort_by(-.number)' "$issues" --args "$@"
}
change() {
    jq -c --argjson number "${number:-0}" --arg title "$title" --arg body "$body" "$1" "$issues" --args "${labels[@]}" > "$issues.new" \
        && mv "$issues.new" "$issues"
}
case "$command" in
    "api "*)
        query="${url#*\?}" size=30
        [[ "$query" =~ (^|&)per_page=([0-9]+) ]] && size="${BASH_REMATCH[2]}"
        [[ "$query" =~ (^|&)labels=([^&]*) ]] && IFS=, read -ra labels <<< "${BASH_REMATCH[2]}"
        [[ "$query" =~ (^|&)state=([a-z]+) ]] && state="${BASH_REMATCH[2]}"
        found=$(select_issues "${labels[@]}")
        for ((page = 0; page == 0 || page * size < $(jq length <<< "$found"); page++)); do
            if [[ "$page" == "$(< "$GH_STORE/cut")" ]]; then
                echo "HTTP 502" >&2
                exit 1
            fi
            jq -c --argjson from "$((page * size))" --argjson size "$size" '.[$from:$from + $size]
                | map(.labels |= map({name: .}))' <<< "$found"
            [[ "$paginate" == true ]] || break
        done
        ;;
    "issue list") select_issues "${labels[@]}" | jq -c --argjson limit "$limit" '.[:$limit]' | jq -rc "$filter" ;;
    "issue create")
        change '. + [{number: ((map(.number) | max // 0) + 1), title: $title, body: $body, labels: $ARGS.positional, state: "open", comments: []}]'
        echo "https://github.com/me/repo/issues/$(jq 'map(.number) | max' "$issues")"
        ;;
    "issue comment") change 'map(if .number == $number then .comments += [$body] else . end)' ;;
    "issue close") change 'map(if .number == $number then .state = "closed" else . end)' ;;
    "label create" | "pr view") ;;
    "run list") jq -rc "$filter" "$GH_STORE/runs.json" ;;
    "run view") jq -c '{jobs: .}' "$GH_STORE/jobs.json" | jq -rc "$filter" ;;
    "run download") mkdir -p "$directory" && cp -r "$GH_STORE/results" "$directory/" ;;
    *) echo "unexpected gh call: $call" >&2; exit 64 ;;
esac
GH
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$GH_STORE/bin/sleep"
    chmod +x "$GH_STORE/bin/"*
    PATH="$GH_STORE/bin:$PATH"
}

# issues <jq filter on the array of issues>: lines of text.
issues() {
    jq -r "$1" "$GH_STORE/issues.json"
}

# issue_writes: how many calls would change an issue.
issue_writes() {
    grep -cE '^issue (create|comment|close|edit|reopen)' "$GH_STORE/calls" || true
}
