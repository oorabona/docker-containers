#!/usr/bin/env bash
# Which version of a dependency may be proposed, given its release age.
#
# Sourced by scripts/check-dependency-versions.sh. A version is proposed once it
# is RELEASE_AGE_DAYS old. The newest version is proposed earlier when the pinned
# version has a published advisory (osv.dev) that the newest one does not have.
#
# Usage: one release_age_list_* call, then release_age_decide. Results are
# returned in RELEASE_AGE_* variables, so these functions must not be called in
# a subshell.
#
# A failed or incomplete answer never makes a young version eligible.
#
# shellcheck disable=SC2034  # results are read by the sourcing script

RELEASE_AGE_DAYS=14
# One instant for the whole run.
RELEASE_AGE_NOW="${RELEASE_AGE_NOW:-$(date +%s)}"
RELEASE_AGE_HELPERS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Candidates, one per line: VERSION<TAB>TAG<TAB>DATE
# DATE is an epoch, "unknown", or "lookup" (a tag, dated only when needed).
RELEASE_AGE_LIST=""

# Same shape as the tags latest-github-release accepts.
RELEASE_AGE_TAG_REGEX='^([a-zA-Z]+-|v)?[0-9]+(\.([0-9]+|windows|linux|darwin|macos|alpine))*$'

# shellcheck disable=SC2016  # jq variables, not shell ones
RELEASE_AGE_JQ='
    # A fraction of a second counts as a full one: never early.
    def epoch: try ((if test("\\.0*[1-9]") then 1 else 0 end) as $up
        | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601 + $up) catch null;
    def newest_epoch: map(. // "" | epoch) | if length > 0 and all(. != null) then max else "unknown" end;
'

# _release_age_get <url> [curl args...]: body in RELEASE_AGE_BODY.
# Returns 0 on HTTP 200 with a body, 2 on HTTP 404, 1 on anything else.
_release_age_get() {
    local url="$1" out rc=0
    shift
    RELEASE_AGE_BODY=""
    # -f: a retried error page must not end up in front of the final answer.
    out=$(curl -fsSL --proto '=https' --connect-timeout 10 --max-time 15 \
        --retry 2 --retry-delay 2 --retry-max-time 30 \
        -w '\n%{http_code}' "$@" "$url" 2>/dev/null) || rc=$?
    # 22: HTTP error, read below. Anything else may have cut a 200 answer short.
    [[ "$rc" -eq 0 || "$rc" -eq 22 ]] || return 1
    case "${out##*$'\n'}" in
        200)
            RELEASE_AGE_BODY="${out%$'\n'*}"
            [[ "$RELEASE_AGE_BODY" == *[![:space:]]* ]]
            ;;
        404) return 2 ;;
        *) return 1 ;;
    esac
}

# _release_age_github <path>: the token goes through curl's stdin config, never argv.
_release_age_github() {
    local url="${GITHUB_API_URL:-https://api.github.com}/$1" token="${GITHUB_TOKEN:-}"
    if [[ -z "$token" ]]; then
        _release_age_get "$url" -H "Accept: application/vnd.github+json"
        return
    fi
    if [[ "$token" == *\"* || "$token" == *\\* || "$token" =~ [[:cntrl:]] ]]; then
        return 1
    fi
    _release_age_get "$url" -H "Accept: application/vnd.github+json" --config - \
        <<< "header = \"Authorization: Bearer ${token}\""
}

_release_age_urlencode() {
    jq -rn --arg v "$1" '$v | @uri'
}

# release_age_list_github_release <owner/repo> [tag_pattern] [exclude_regex]
# The 100 most recent releases. When none can be used, the tags that are not
# among them: a repository may publish tags only.
release_age_list_github_release() {
    local repo="$1" tag_pattern="${2:-}" exclude="${3:-}" rows
    RELEASE_AGE_LIST=""
    _release_age_github "repos/${repo}/releases?per_page=100" || return 1
    rows=$(jq -r --arg re "$RELEASE_AGE_TAG_REGEX" --arg ex "$exclude" "$RELEASE_AGE_JQ"'
        ("" | test($ex)) as $valid_regex
        | if type == "array" then .[] else error("not a list") end
        | if [.prerelease, .draft] | all(type == "boolean") then . else error("no status") end
        | select(.prerelease == false and .draft == false)
        | select(.tag_name | test($re))
        | [(.tag_name | sub("^[^0-9]*"; "")), .tag_name, ([.published_at] | newest_epoch)]
        | select($ex == "" or (.[0] | test($ex) | not))
        | @tsv' <<< "$RELEASE_AGE_BODY" 2>/dev/null) || return 1

    if [[ -z "$rows" ]]; then
        local listed
        listed=$(jq -c '[.[].tag_name]' <<< "$RELEASE_AGE_BODY") || return 1
        rows=$("$RELEASE_AGE_HELPERS/latest-github-tag" "$repo" --output all \
            --tag-filter "$RELEASE_AGE_TAG_REGEX" --version-extract '^[^0-9]*([0-9].*)$' 2>/dev/null) || return 1
        rows=$(jq -Rr --arg ex "$exclude" --argjson listed "$listed" '
            split("\t") | select(.[1] | IN($listed[]) | not)
            | select($ex == "" or (.[0] | test($ex) | not)) | . + ["lookup"] | @tsv' <<< "$rows") || return 1
    fi

    if [[ -n "$tag_pattern" ]]; then
        local version tag date extracted matched=""
        while IFS=$'\t' read -r version tag date; do
            extracted=$(grep -oP -- "$tag_pattern" <<< "$tag" 2>/dev/null) || continue
            matched+="${extracted}"$'\t'"${tag}"$'\t'"${date}"$'\n'
        done <<< "$rows"
        [[ -n "$matched" ]] || return 1
        rows="${matched%$'\n'}"
    fi
    RELEASE_AGE_LIST="$rows"
}

# release_age_list_github_tag <owner/repo> <tag_filter> <version_extract>
release_age_list_github_tag() {
    local rows
    RELEASE_AGE_LIST=""
    rows=$("$RELEASE_AGE_HELPERS/latest-github-tag" "$1" --output all \
        --tag-filter "$2" --version-extract "$3" 2>/dev/null) || return 1
    RELEASE_AGE_LIST="${rows//$'\n'/$'\tlookup\n'}"$'\tlookup'
}

# release_age_list_pypi <package>: a version is dated by its last file; a version
# whose files are all yanked is not a candidate.
release_age_list_pypi() {
    local name
    name=$(tr '_' '-' <<< "$1" | tr '[:upper:]' '[:lower:]')
    RELEASE_AGE_LIST=""
    _release_age_get "${PYPI_URL:-https://pypi.org}/pypi/${name}/json" -H "Accept: application/json" || return 1
    RELEASE_AGE_LIST=$(jq -r "$RELEASE_AGE_JQ"'
        if (.releases | type) == "object" then .releases else error("no releases") end
        | to_entries[]
        | select(.key | test("^[0-9]+(\\.[0-9]+)*(\\.post[0-9]+)?$"))
        | .value |= map(select(.yanked != true))
        | select(.value | length > 0)
        | [.key, .key, (.value | map(.upload_time_iso_8601) | newest_epoch)]
        | @tsv' <<< "$RELEASE_AGE_BODY" 2>/dev/null) && [[ -n "$RELEASE_AGE_LIST" ]]
}

# release_age_list_rubygems <gem>
release_age_list_rubygems() {
    RELEASE_AGE_LIST=""
    _release_age_get "${RUBYGEMS_URL:-https://rubygems.org}/api/v1/versions/${1}.json" -H "Accept: application/json" || return 1
    RELEASE_AGE_LIST=$(jq -r "$RELEASE_AGE_JQ"'
        if type == "array" then . else error("not a list") end
        | map(select(.prerelease == false and (.number | test("^[0-9]+(\\.[0-9]+)*$"))))
        | group_by(.number)[]
        | [.[0].number, .[0].number, (map(.created_at) | newest_epoch)]
        | @tsv' <<< "$RELEASE_AGE_BODY" 2>/dev/null) && [[ -n "$RELEASE_AGE_LIST" ]]
}

# _release_age_version_gt <a> <b>: is a newer than b, in version order?
_release_age_version_gt() {
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# _release_age_tag_date <owner/repo> <tag>: epoch, "unknown", or "prerelease"
# in RELEASE_AGE_DATE.
# The commit dates a tag only when GitHub answers that the tag has no release.
_release_age_tag_date() {
    local repo="$1" tag rc=0 field=".published_at"
    tag=$(_release_age_urlencode "$2")
    RELEASE_AGE_DATE="unknown"
    _release_age_github "repos/${repo}/releases/tags/${tag}" || rc=$?
    if [[ "$rc" -eq 2 ]]; then
        rc=0
        field=".commit.committer.date"
        _release_age_github "repos/${repo}/commits/${tag}" || rc=$?
    fi
    [[ "$rc" -eq 0 ]] || return 0
    RELEASE_AGE_DATE=$(jq -r "$RELEASE_AGE_JQ if .prerelease == true then \"prerelease\" else [$field] | newest_epoch end" <<< "$RELEASE_AGE_BODY" 2>/dev/null) \
        || RELEASE_AGE_DATE="unknown"
}

# _release_age_advisories <github|PyPI|RubyGems> <source> <version> <tag>
# Sorted advisory ids in RELEASE_AGE_IDS. Fails unless the answer is complete.
_release_age_advisories() {
    local ecosystem="$1" source="$2" version="$3" tag="$4" query sha
    RELEASE_AGE_IDS=""
    if [[ "$ecosystem" == "github" ]]; then
        [[ -n "$tag" ]] || return 1
        # This endpoint answers with the commit, also for an annotated tag;
        # osv.dev knows commits, not tag objects.
        _release_age_github "repos/${source}/commits/$(_release_age_urlencode "$tag")" || return 1
        sha=$(jq -r '.sha // ""' <<< "$RELEASE_AGE_BODY" 2>/dev/null) || return 1
        [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
        query=$(jq -nc --arg c "$sha" '{commit: $c}')
    else
        query=$(jq -nc --arg e "$ecosystem" --arg n "$source" --arg v "$version" \
            '{version: $v, package: {name: $n, ecosystem: $e}}')
    fi
    _release_age_get "${OSV_API_URL:-https://api.osv.dev}/v1/query" \
        -H "Content-Type: application/json" --data "$query" || return 1
    RELEASE_AGE_IDS=$(jq -r '
        # Any other key is a further page or an error message.
        if type != "object" or (keys - ["vulns"]) != [] then error("incomplete") else . end
        | if has("vulns") then .vulns else [] end
        | if type == "array" then map(.id) else error("no list") end
        | if all(test("^[A-Za-z0-9._:-]+$")) then unique[] else error("bad id") end' \
        <<< "$RELEASE_AGE_BODY" 2>/dev/null)
}

# release_age_decide <github|PyPI|RubyGems> <source> <pinned version> <exempt: true|false>
# Reads RELEASE_AGE_LIST. Sets:
#   RELEASE_AGE_VERSION / RELEASE_AGE_TAG  version to propose, empty when none
#   RELEASE_AGE_CLEARED                    JSON list of the advisories it clears
#   RELEASE_AGE_HELD                       version that waits, empty when none
#   RELEASE_AGE_HELD_UNTIL                 UTC day it becomes eligible, empty when unknown
#   RELEASE_AGE_ERRORS                     array of diagnostics
release_age_decide() {
    local ecosystem="$1" source="$2" pin="$3" exempt="$4"
    local wait=$((RELEASE_AGE_DAYS * 86400))
    local version tag date newest="" newest_tag="" newest_date="" pin_tag="" pin_ids cleared
    RELEASE_AGE_VERSION="" RELEASE_AGE_TAG="" RELEASE_AGE_CLEARED="[]"
    RELEASE_AGE_HELD="" RELEASE_AGE_HELD_UNTIL="" RELEASE_AGE_ERRORS=()

    # From the highest version down to the first one old enough. Below
    # that one, a version the list gave without a date is reported; the date of
    # a tag, which needs a request, is not looked up.
    while IFS=$'\t' read -r version tag date; do
        _release_age_version_gt "$version" "$pin" || break
        if [[ "$exempt" == "true" ]]; then
            RELEASE_AGE_VERSION="$version" RELEASE_AGE_TAG="$tag"
            return 0
        fi
        if [[ -n "$RELEASE_AGE_VERSION" ]]; then
            [[ "$date" != "unknown" ]] || RELEASE_AGE_ERRORS+=("release date of ${version} is unknown")
            continue
        fi
        if [[ "$date" == "lookup" ]]; then
            _release_age_tag_date "$source" "$tag"
            date="$RELEASE_AGE_DATE"
            [[ "$date" != "prerelease" ]] || continue
        fi
        if [[ -z "$newest" ]]; then
            newest="$version" newest_tag="$tag" newest_date="$date"
        fi
        if [[ "$date" == "unknown" ]]; then
            RELEASE_AGE_ERRORS+=("release date of ${version} is unknown")
        elif [[ "$date" -le $((RELEASE_AGE_NOW - wait)) ]]; then
            RELEASE_AGE_VERSION="$version" RELEASE_AGE_TAG="$tag"
        fi
    done < <(sort -t $'\t' -k1,1Vr <<< "$RELEASE_AGE_LIST")

    [[ -n "$newest" && "$newest" != "$RELEASE_AGE_VERSION" ]] || return 0

    if [[ "$newest_date" != "unknown" ]]; then
        pin_tag=$(awk -F '\t' -v pin="$pin" '($1 "") == (pin "") { print $2; exit }' <<< "$RELEASE_AGE_LIST")
        # An old pinned version may have left the list: same tag prefix.
        [[ -n "$pin_tag" || "$newest_tag" != *"$newest" ]] || pin_tag="${newest_tag%"$newest"}${pin}"
        if ! _release_age_advisories "$ecosystem" "$source" "$pin" "$pin_tag"; then
            RELEASE_AGE_ERRORS+=("advisories of ${pin} could not be read")
        elif [[ -n "$RELEASE_AGE_IDS" ]]; then
            pin_ids="$RELEASE_AGE_IDS"
            if ! _release_age_advisories "$ecosystem" "$source" "$newest" "$newest_tag"; then
                RELEASE_AGE_ERRORS+=("advisories of ${newest} could not be read")
            else
                cleared=$(jq -nc --arg a "$pin_ids" --arg b "$RELEASE_AGE_IDS" \
                    '($a | split("\n")) - ($b | split("\n"))')
                if [[ "$cleared" != "[]" ]]; then
                    RELEASE_AGE_VERSION="$newest" RELEASE_AGE_TAG="$newest_tag"
                    RELEASE_AGE_CLEARED="$cleared"
                    return 0
                fi
            fi
        fi
        RELEASE_AGE_HELD_UNTIL=$(jq -rn --argjson t "$((newest_date + wait))" '$t | strftime("%Y-%m-%d")')
    fi
    RELEASE_AGE_HELD="$newest"
}
