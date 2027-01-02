#!/bin/bash
# Generate dashboard data as YAML for Jekyll consumption
# This script outputs container data that Jekyll can iterate over
#
# Architecture: data is collected as JSON objects, then converted to YAML via yq.
# This eliminates fragile echo/heredoc YAML generation and ensures consistency
# between containers.yml and per-container page files.
# The sources use the runtime-resolved SCRIPT_DIR; shellcheck -x follows them.
# shellcheck disable=SC1091

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

source "$SCRIPT_DIR/helpers/logging.sh"
source "$SCRIPT_DIR/helpers/variant-utils.sh"
source "$SCRIPT_DIR/helpers/build-args-utils.sh"
source "$SCRIPT_DIR/helpers/version-utils.sh"
source "$SCRIPT_DIR/helpers/published-image.sh"
source "$SCRIPT_DIR/helpers/trivy-utils.sh"
source "$SCRIPT_DIR/helpers/extension-utils.sh"

DATA_FILE="$SCRIPT_DIR/docs/site/_data/containers.yml"
STATS_FILE="$SCRIPT_DIR/docs/site/_data/stats.yml"
CONTAINERS_DIR="$SCRIPT_DIR/docs/site/_containers"
DASHBOARD_BUILD_DATE="$(date -u +"%Y-%m-%d")"
# Pinned once, and overridable, because two runs of this script are compared
# byte-for-byte to prove a change alters nothing. Reading the clock at each
# emission made that comparison fail whenever the two runs straddled a minute
# boundary, which looks exactly like the real behaviour difference the
# comparison exists to catch.
DASHBOARD_BUILD_TIMESTAMP="${DASHBOARD_BUILD_TIMESTAMP:-$(date -u +"%Y-%m-%d %H:%M UTC")}"

# Get build_args filtered for a specific variant as JSON array
# Reads build_args_include from variants.yaml; if absent, includes all build_args
# For containers with extensions (e.g. postgres), resolves extension versions from flavors
# These are the values of the repository, used to select the monitored dependencies
# of a variant. The page reads the arguments of an image in its build record.
# Usage: get_variant_build_args_json <container> <variant_name> [version_tag]
get_variant_build_args_json() {
    local container="$1"
    local variant_name="$2"
    local version_tag="${3:-latest}"
    local container_dir="$SCRIPT_DIR/$container"
    local variants_file="$container_dir/variants.yaml"
    local ext_config="$container_dir/extensions/config.yaml"

    # Strategy 1: containers with build_args in config.yaml (terraform, etc.)
    local args_json
    args_json=$(build_args_json "$container_dir")
    if [[ "$args_json" != "{}" ]] && [[ -n "$args_json" ]]; then
        # Check if this variant has build_args_include filter
        local filter_list=""
        if [[ -f "$variants_file" ]]; then
            filter_list=$(yq -r ".versions[] | select(.tag == \"$version_tag\") | .variants[] | select(.name == \"$variant_name\") | .build_args_include // [] | .[]" "$variants_file" 2>/dev/null)
            # Fallback to "latest" tag
            if [[ -z "$filter_list" ]]; then
                filter_list=$(yq -r '.versions[] | select(.tag == "latest") | .variants[] | select(.name == "'"$variant_name"'") | .build_args_include // [] | .[]' "$variants_file" 2>/dev/null)
            fi
        fi

        if [[ -n "$filter_list" ]]; then
            local jq_filter
            jq_filter=$(echo "$filter_list" | awk '{printf "\"%s\",", $0}' | sed 's/,$//')
            echo "$args_json" | jq '[to_entries[] | select(.key == ('"$jq_filter"')) | {"name": .key, "value": (.value | tostring)}]' 2>/dev/null || echo "[]"
        else
            echo "$args_json" | jq '[to_entries[] | {"name": .key, "value": (.value | tostring)}]' 2>/dev/null || echo "[]"
        fi
        return
    fi

    # Strategy 2: containers with extensions (postgres) — resolve from flavor files
    local flavor_file="$container_dir/flavors/${variant_name}.yaml"
    if [[ -f "$ext_config" ]] && [[ -f "$flavor_file" ]]; then
        local ext_names
        ext_names=$(yq -r '.extensions // [] | .[]' "$flavor_file" 2>/dev/null)
        if [[ -z "$ext_names" ]]; then
            echo "[]"
            return
        fi
        # Build JSON array of {name: ext_name, value: version} from extensions/config.yaml
        local result="["
        local first=true
        while IFS= read -r ext; do
            [[ -z "$ext" ]] && continue
            local ver
            # ext name comes from yq output — use strenv() to prevent injection.
            ver=$(YQ_EXT="$ext" yq -r '.extensions[strenv(YQ_EXT)].version // ""' "$ext_config" 2>/dev/null)
            [[ -z "$ver" ]] && continue
            $first || result+=","
            first=false
            result+="{\"name\":\"${ext}\",\"value\":\"${ver}\"}"
        done <<< "$ext_names"
        result+="]"
        echo "$result"
        return
    fi

    echo "[]"
}

# --- Container metadata helpers ---

# Function to check if a directory should be skipped
is_skip_directory() {
    local container=$1
    [[ "$container" == "helpers" || "$container" == "docs" || "$container" == "backup-"* || \
       "$container" == ".github" || "$container" == "archive"* || "$container" == "_"* || \
       "$container" == "test-"* || "$container" == "scripts" ]]
}

# List what GHCR publishes for a container, and print its current version.
# Returns 0 (with an empty line when no published version fits the pattern), 4
# when GHCR says that it does not know the repository, and 1 when the list could
# not be read.
# Run from the directory of the container.
read_current_version() {
    local repository="$1" attempt version status
    for attempt in 1 2 3; do
        [[ "$attempt" -eq 1 ]] || sleep "$(( ${REGISTRY_RETRY_DELAY:-5} * (attempt - 1) ))"
        status=0
        version=$(get_current_published_version "$repository") || status=$?
        # 1 is a list that was read and holds no matching version.
        if [[ "$status" -eq 0 || "$status" -eq 1 ]]; then
            printf '%s\n' "$version"
            return 0
        fi
        ! ghcr_repository_refused "$repository" || return 4
    done
    return 1
}

# Get container versions
# Returns 3 when the published versions could not be read, and 4 when GHCR does
# not know the repository.
get_container_versions() {
    local container=$1

    pushd "$container" >/dev/null 2>&1 || {
        echo "unknown|unknown|indeterminate|warning|Publication information unavailable|false"
        return 1
    }

    local current_version latest_version comparison_outcome status_color status_text current_version_confirmed="false"

    local _t0_skopeo=${EPOCHREALTIME:-}
    local read_status=0
    current_version=$(read_current_version "oorabona/$container") || read_status=$?
    log_latency "skopeo-list-tags oorabona/$container" "$_t0_skopeo" 60
    if [[ -n "$current_version" && "$current_version" != "unknown" ]]; then
        current_version_confirmed="true"
    fi

    case "$read_status" in
        0) ;;
        4) popd >/dev/null 2>&1; return 4 ;;
        *) popd >/dev/null 2>&1; return 3 ;;
    esac

    latest_version=$(timeout 30 ./version.sh 2>/dev/null | head -1 | tr -d '\n' || echo "unknown")

    popd >/dev/null 2>&1

    if [[ "$current_version_confirmed" != "true" ]]; then
        comparison_outcome="indeterminate"
        status_color="warning"
        status_text="Publication information unavailable"
    elif [[ "$current_version" == "unknown" || "$latest_version" == "unknown" ]]; then
        comparison_outcome="indeterminate"
        status_color="secondary"
        status_text="Unknown Status"
    elif [[ "$current_version" == "$latest_version" ]]; then
        comparison_outcome="up_to_date"
        status_color="green"
        status_text="Up to Date"
    elif version_is_greater "$latest_version" "$current_version"; then
        comparison_outcome="update_available"
        status_color="warning"
        status_text="Update Available"
    else
        # A lower or unordered candidate must not be presented as an update.
        # version_is_greater returns 1 for not-greater and 2 for unparseable.
        comparison_outcome="indeterminate"
        status_color="secondary"
        status_text="Unknown Status"
    fi

    echo "${current_version}|${latest_version}|${comparison_outcome}|${status_color}|${status_text}|${current_version_confirmed}"
}

# Get container description from README
get_container_description() {
    local container=$1
    local description=""

    if [[ -f "$container/README.md" ]]; then
        description=$(awk '
            BEGIN { found_desc = 0 }
            /^---$/ && NR == 1 { in_frontmatter = 1; next }
            /^---$/ && in_frontmatter { in_frontmatter = 0; next }
            in_frontmatter { next }
            /^# / && !found_desc {
                title = $0
                gsub(/^# /, "", title)
                gsub(/[Dd]ocker [Cc]ontainer[[:space:]]*/, "", title)
                gsub(/^[[:space:]]*/, "", title)
                gsub(/[[:space:]]*$/, "", title)
                if (length(title) > 15 && length(title) < 120) {
                    print title
                    found_desc = 1
                }
            }
            /^[^#\[]/ && !/^\[!?\[/ && length($0) > 20 && !found_desc {
                gsub(/^[[:space:]]*/, "")
                gsub(/[[:space:]]*$/, "")
                if (length($0) > 0) {
                    print $0
                    found_desc = 1
                }
            }
        ' "$container/README.md")
    fi

    if [[ -z "$description" ]]; then
        description="Docker container for ${container}"
    fi

    echo "$description"
}

# Escape YAML string (handle quotes and special chars)
yaml_escape() {
    local str="$1"
    str="${str//\\/\\\\}"
    str="${str//\"/\\\"}"
    echo "$str"
}

# --- JSON data collection ---
# These functions build container data as JSON objects, eliminating the need
# for manual YAML string construction. The JSON is converted to YAML via yq.

# Return the JSON array of dependency names visible in the dashboard for a given container+flavor.
#
# Lifecycle-driven (AC-20): lifecycle: is the single source of truth.
# The legacy monitor: boolean is NOT consulted — it was the cause of stable-pin
# entries being incorrectly omitted from variant_deps (RESTY_OPENSSL_VERSION
# has lifecycle: stable-pin + monitor: false → was wrongly excluded).
#
# Inclusion rule (mirrors build_dependency_monitoring_json):
#   tracked     → included (actively monitored)
#   stable-pin  → included (pinned with EOL date — shown with countdown badge)
#   eol-migrate → included (needs migration action)
#   untracked   → excluded (build-only values: parallelism flags, fallback tags)
#   (empty)     → included (backward-compat: empty lifecycle defaults to "tracked")
#
# For postgres (which has per-flavor extension lists):
#   - Reads the flavor's extension list from postgres/flavors/<flavor>.yaml
#   - Intersects with lifecycle-included names with flavor extensions
#   - Returns [] for base flavor (no extensions) or unknown flavors
#
# For all other containers (no flavor concept):
#   - Returns all lifecycle-included dependency_sources names
#   - The "flavor" argument is ignored for non-postgres containers
#
# Usage: variant_deps_for_flavor <container> <flavor>
# Output: JSON array of dep names, e.g. ["RESTY_OPENSSL_VERSION","RESTY_PCRE_VERSION"]
variant_deps_for_flavor() {
    local container="$1"
    local flavor="${2:-}"
    local dep_config="${SCRIPT_DIR:-.}/${container}/config.yaml"

    if [[ ! -f "$dep_config" ]]; then
        echo "[]"
        return 0
    fi

    # Postgres MUST have a flavor; empty/null flavor returns [] (not container-wide).
    if [[ "$container" == "postgres" && ( -z "$flavor" || "$flavor" == "null" ) ]]; then
        echo "[]"
        return 0
    fi

    # Collect dep names by lifecycle (AC-20): exclude only lifecycle: untracked.
    # stable-pin, tracked, eol-migrate, and empty-lifecycle are all included.
    local included_names
    included_names=$(yq -r '
        .dependency_sources // {} | to_entries[] |
        select((.value.lifecycle // "") != "untracked") |
        .key' "$dep_config" 2>/dev/null) || true

    if [[ -z "$included_names" ]]; then
        echo "[]"
        return 0
    fi

    # For postgres with a known flavor: intersect included names with flavor extensions
    if [[ "$container" == "postgres" && -n "$flavor" && "$flavor" != "null" ]]; then
        local flavor_exts
        flavor_exts=$(get_flavor_extensions_yaml "$flavor")

        # If flavor has no extensions, return empty (base flavor)
        if [[ "$flavor_exts" == "[]" || -z "$flavor_exts" ]]; then
            echo "[]"
            return 0
        fi

        # Intersect: keep only included names that appear in flavor_exts
        echo "$included_names" | \
            jq -Rs 'split("\n") | map(select(length > 0))' | \
            jq --argjson exts "$flavor_exts" \
               '[.[] | select(. as $n | $exts | index($n) != null)]'
        return 0
    fi

    # Non-postgres (or postgres with no flavor): return all lifecycle-included dep names
    echo "$included_names" | \
        jq -Rs 'split("\n") | map(select(length > 0))'
}

# Print the Trivy summary of a tag, or the explicit unavailable state.
trivy_summary_for_tag() {
    local category summary
    category=$(build_trivy_category "$1" "$2" "linux/amd64")
    if ! summary=$(get_trivy_summary "$category"); then
        log_warning "Trivy summary unavailable for category $category: get_trivy_summary failed; publishing unavailable evidence"
        summary="$_TRIVY_EMPTY"
    elif ! printf '%s\n' "$summary" | jq -e "$(trivy_summary_jq)"'trivy_summary_valid' >/dev/null 2>&1; then
        log_warning "Trivy summary unavailable for category $category: invalid helper result; publishing unavailable evidence"
        summary="$_TRIVY_EMPTY"
    fi
    printf '%s\n' "$summary"
}

# List the tags that the site shows for a container: those of the versions and
# variants that the repository declares, and the current version. Fails when the
# declaration cannot be read.
# Usage: container_site_tags <container_dir> <current_version or empty>
container_site_tags() {
    local container_dir="$1" current_version="$2" declared="" variant
    local variants_file="$1/variants.yaml"
    local -a cells=()
    if has_variants "$container_dir"; then
        # A line for each version: its tag, then the names of its variants.
        # Without versions, the variants are those of the current version.
        # shellcheck disable=SC2016
        declared=$(CURRENT="$current_version" yq -r '
            with(select(tag != "!!map"); error("not a map"))
            | with(.versions | select(tag != "!!null" and tag != "!!seq"); error("versions is not a list"))
            | with(.versions[] | select(tag != "!!map"); error("a version is not a map"))
            | with((.versions[].variants, .variants) | select(tag != "!!null" and tag != "!!seq"); error("variants is not a list"))
            | with((.versions[].variants[], .variants[]) | select(tag != "!!map"); error("a variant is not a map"))
            | ((.versions[] | [.tag] + [.variants[].name]),
               (select((.versions | length) == 0 and strenv(CURRENT) != "") | [strenv(CURRENT)] + [.variants[].name]))
            | @tsv' "$variants_file" 2>/dev/null) || {
            log_error "$variants_file cannot be read"
            return 1
        }
    fi
    {
        while IFS=$'\t' read -r -a cells; do
            [[ -n "${cells[0]:-}" ]] || continue
            [[ "${#cells[@]}" -gt 1 ]] || cells+=("")
            for variant in "${cells[@]:1}"; do
                variant_image_tag "${cells[0]}" "$variant" "$container_dir"
            done
        done <<< "$declared"
        [[ -z "$current_version" ]] || printf '%s\n' "$current_version"
    } | sort -u
}

# Build a single variant entry as JSON. What describes the image comes from the
# registry (published_fields); the rest is the configuration of the repository.
collect_variant_json() {
    local container="$1" container_dir="$2" variant_name="$3" version="$4"
    local is_versioned="${5:-false}"

    # The properties of a variant that belongs to a version are read in it.
    local -a in_version=()
    [[ "$is_versioned" != "true" ]] || in_version=("$version")

    local variant_tag variant_desc is_default flavor
    variant_tag=$(variant_image_tag "$version" "$variant_name" "$container_dir")
    variant_desc=$(variant_property "$container_dir" "$variant_name" "description" "${in_version[@]}")
    is_default=$(variant_property "$container_dir" "$variant_name" "default" "${in_version[@]}")
    flavor=$(variant_property "$container_dir" "$variant_name" "flavor" "${in_version[@]}")
    [[ "$is_default" == "true" ]] || is_default="false"

    # Postgres-specific: extensions and when_to_use from flavor file and variants.yaml
    local extensions_json="null" when_to_use=""
    if [[ "$container" == "postgres" && -n "$flavor" && "$flavor" != "null" ]]; then
        extensions_json=$(get_flavor_extensions_yaml "$flavor")
        when_to_use=$(variant_property "$container_dir" "$variant_name" "when_to_use" "${in_version[@]}")
    fi
    [[ -n "$extensions_json" ]] || extensions_json="null"

    # Variant-level monitored dependency names.
    # For postgres: intersection of flavor extensions with container-wide monitored deps
    #   (done inside variant_deps_for_flavor).
    # For all others: intersect container-wide monitored dep names with the names of
    #   the build arguments that the repository declares for this variant, so that
    #   build_args_include filters take effect (e.g. terraform base vs full).
    local variant_deps_json declared_args_json
    variant_deps_json=$(variant_deps_for_flavor "$container" "$flavor")
    [[ -n "$variant_deps_json" ]] || variant_deps_json="[]"
    if [[ "$container" != "postgres" ]]; then
        declared_args_json=$(get_variant_build_args_json "$container" "$variant_name" "${in_version[@]}")
        variant_deps_json=$(jq -n \
            --argjson vd "$variant_deps_json" \
            --argjson ba "${declared_args_json:-[]}" \
            '($ba | map(.name)) as $names | $vd | map(select(. as $n | $names | index($n) != null))')
    fi

    # The package list can be large: it is piped, never passed as an argument.
    local trivy_summary fields
    trivy_summary=$(trivy_summary_for_tag "$container" "$variant_tag")
    fields=$(published_fields "$PUBLISHED_DIR" "$container" "$variant_tag") || return 1
    printf '%s\n%s\n' "$fields" "$trivy_summary" | jq -s \
        --arg name "$variant_name" \
        --arg tag "$variant_tag" \
        --arg desc "$variant_desc" \
        --argjson is_default "$is_default" \
        --argjson extensions "$extensions_json" \
        --arg when_to_use "$when_to_use" \
        --argjson variant_deps "$variant_deps_json" '
        {name: $name, tag: $tag, description: $desc, is_default: $is_default,
         variant_deps: $variant_deps}
        + .[0]
        + {trivy_summary: .[1]}
        + (if ($extensions | type) == "array" and ($extensions | length) > 0 then {extensions: $extensions} else {} end)
        + (if ($when_to_use | length) > 0 then {when_to_use: $when_to_use} else {} end)'
}

# Build the variants structure for a container as JSON
# Handles both multi-version (postgres) and single-version (terraform) layouts
collect_variants_json() {
    local container="$1" container_dir="$2" current_version="$3"
    local ver_tag variant_name base_tag unavailable var_json

    if [[ "$(version_count "$container_dir")" -gt 0 ]]; then
        # Multi-version: {has_variants: true, versions: [{tag, base_tag, variants: [...]}]}
        while IFS= read -r ver_tag; do
            [[ -n "$ver_tag" ]] || continue
            local -a names=()
            mapfile -t names < <(list_variants "$container_dir" "$ver_tag" | sed '/^$/d')
            # A version without variants (sslh, jekyll, openvpn) is shown as its
            # only variant, without a name.
            [[ "${#names[@]}" -gt 0 ]] || names=("")
            base_tag=$(variant_image_tag "$ver_tag" "base" "$container_dir")
            # Variants other versions have and this one lacks, with the reason.
            unavailable=$(ver_tag="$ver_tag" yq -o=json -I=0 \
                '[.versions[] | select(.tag == strenv(ver_tag)) | .unavailable // [] | .[]]' \
                "$container_dir/variants.yaml") || return 1
            for variant_name in "${names[@]}"; do
                var_json=$(collect_variant_json "$container" "$container_dir" "$variant_name" "$ver_tag" true) || return 1
                printf '%s\n' "$var_json"
            done | jq -s --arg tag "$ver_tag" --arg base_tag "$base_tag" \
                --argjson unavailable "$unavailable" \
                '{tag: $tag, base_tag: $base_tag, variants: .}
                 + (if ($unavailable | length) > 0 then {unavailable: $unavailable} else {} end)' || return 1
        done < <(list_versions "$container_dir") | jq -s '{has_variants: true, versions: .}'
    else
        # Single-version: {has_variants: true, variants: [...]}
        while IFS= read -r variant_name; do
            [[ -n "$variant_name" ]] || continue
            var_json=$(collect_variant_json "$container" "$container_dir" "$variant_name" "$current_version" false) || return 1
            printf '%s\n' "$var_json"
        done < <(list_variants "$container_dir") | jq -s '{has_variants: true, variants: .}'
    fi
}

# --- Dependency monitoring helpers ---

# Build dependency monitoring JSON for a container's front matter
# Reads dependency_sources from config.yaml and produces a static summary
# (no network calls — just config introspection)
# T16/AC-20: includes lifecycle counts and per-entry badges
build_dependency_monitoring_json() {
    local container="$1"
    local dep_config="$2"

    local deps_json="[]"
    local total=0
    local monitored=0
    local disabled=0
    # Lifecycle counts (AC-20)
    local lc_tracked=0
    local lc_stable_pin=0
    local lc_eol_migrate=0
    local lc_untracked=0

    # Named constant for EOL countdown — matches check-dependency-versions.sh
    local STABLE_PIN_WARN_DAYS="${STABLE_PIN_WARN_DAYS:-90}"

    # Read all dependency_sources keys
    local dep_names
    dep_names=$(yq -r '.dependency_sources // {} | keys | .[]' "$dep_config" 2>/dev/null) || return

    while IFS= read -r dep_name; do
        [[ -z "$dep_name" ]] && continue
        total=$((total + 1))

        # dep_name comes from yq .dependency_sources keys — a PR author
        # controls config.yaml key names. Never interpolate ${dep_name} into the yq
        # query expression. Pass via env-var + strenv() so yq treats it as a literal.
        # Read lifecycle field (required; backward-compat: empty defaults to "tracked")
        local lifecycle
        lifecycle=$(YQ_DEP="$dep_name" yq -r '.dependency_sources[strenv(YQ_DEP)].lifecycle // ""' "$dep_config")

        # Backward-compat: empty lifecycle defaults to "tracked" (transition
        # period). Resolved BEFORE the counter case so that entries without
        # an explicit lifecycle: field are counted in lc_tracked — matching
        # the per-entry status they receive from effective_lifecycle below.
        # (Bug: using raw $lifecycle in the case misses empty-lifecycle entries,
        # causing the summary counter to undercount vs per-entry listing.)
        local effective_lifecycle="${lifecycle:-tracked}"

        # Increment lifecycle counters using the resolved value.
        case "$effective_lifecycle" in
            tracked)      lc_tracked=$((lc_tracked + 1)) ;;
            stable-pin)   lc_stable_pin=$((lc_stable_pin + 1)) ;;
            eol-migrate)  lc_eol_migrate=$((lc_eol_migrate + 1)) ;;
            untracked)    lc_untracked=$((lc_untracked + 1)) ;;
        esac

        # Status assignment is PURELY lifecycle-driven (AC-20).
        # The legacy monitor: boolean is no longer consulted here; lifecycle:
        # is the single source of truth for dashboard classification.

        case "$effective_lifecycle" in
            untracked|eol-migrate)
                disabled=$((disabled + 1))
                local reason
                reason=$(YQ_DEP="$dep_name" yq -r '.dependency_sources[strenv(YQ_DEP)].reason // ""' "$dep_config")
                local entry_badge=""
                [[ "$effective_lifecycle" == "eol-migrate" ]] && entry_badge="needs-migration"
                deps_json=$(echo "$deps_json" | jq \
                    --arg name "$dep_name" \
                    --arg status "$effective_lifecycle" \
                    --arg lc "$effective_lifecycle" \
                    --arg reason "$reason" \
                    --arg badge "$entry_badge" \
                    '. + [{"name": $name, "status": $status, "lifecycle": $lc, "reason": $reason, "badge": $badge}]')
                ;;
            stable-pin|tracked)
                monitored=$((monitored + 1))
                local dep_type current_version source_ref
                dep_type=$(YQ_DEP="$dep_name" yq -r '.dependency_sources[strenv(YQ_DEP)].type // ""' "$dep_config")
                current_version=$(YQ_DEP="$dep_name" yq -r '.build_args[strenv(YQ_DEP)] // ""' "$dep_config")
                # Fallback: check extensions/config.yaml for postgres-style extensions
                if [[ -z "$current_version" ]]; then
                    local ext_config
                    ext_config="$(dirname "$dep_config")/extensions/config.yaml"
                    if [[ -f "$ext_config" ]]; then
                        current_version=$(YQ_DEP="$dep_name" yq -r '.extensions[strenv(YQ_DEP)].version // ""' "$ext_config")
                    fi
                fi

                # Build source reference for display
                case "$dep_type" in
                    github-release|github-tag)
                        source_ref=$(YQ_DEP="$dep_name" yq -r '.dependency_sources[strenv(YQ_DEP)].repo // ""' "$dep_config")
                        ;;
                    pypi)
                        source_ref=$(YQ_DEP="$dep_name" yq -r '.dependency_sources[strenv(YQ_DEP)].package // ""' "$dep_config")
                        ;;
                    *) source_ref="" ;;
                esac

                # Compute per-entry badge for stable-pin date escalation (AC-20)
                local badge=""
                if [[ "$effective_lifecycle" == "stable-pin" ]]; then
                    local supported_until
                    supported_until=$(YQ_DEP="$dep_name" yq -r '.dependency_sources[strenv(YQ_DEP)].supported_until // ""' "$dep_config")
                    if [[ -n "$supported_until" && "$supported_until" != "null" ]]; then
                        local today_epoch until_epoch days_left
                        today_epoch=$(date +%s)
                        until_epoch=$(date -d "$supported_until" +%s 2>/dev/null || date -j -f "%Y-%m-%d" "$supported_until" +%s 2>/dev/null || echo "0")
                        days_left=$(( (until_epoch - today_epoch) / 86400 ))
                        if [[ "$days_left" -le 0 ]]; then
                            badge="eol-passed"
                        elif [[ "$days_left" -le "$STABLE_PIN_WARN_DAYS" ]]; then
                            badge="eol-approaching"
                        fi
                    fi
                fi

                deps_json=$(echo "$deps_json" | jq \
                    --arg name "$dep_name" \
                    --arg status "monitored" \
                    --arg lc "$effective_lifecycle" \
                    --arg type "$dep_type" \
                    --arg current "$current_version" \
                    --arg source "$source_ref" \
                    --arg badge "$badge" \
                    '. + [{"name": $name, "status": "monitored", "lifecycle": $lc, "type": $type, "current": $current, "source": $source, "badge": $badge}]')
                ;;
        esac
    done <<< "$dep_names"

    jq -n \
        --argjson total "$total" \
        --argjson monitored "$monitored" \
        --argjson disabled "$disabled" \
        --argjson lc_tracked "$lc_tracked" \
        --argjson lc_stable_pin "$lc_stable_pin" \
        --argjson lc_eol_migrate "$lc_eol_migrate" \
        --argjson lc_untracked "$lc_untracked" \
        --argjson deps "$deps_json" \
        '{enabled: true, total: $total, monitored: $monitored, disabled: $disabled,
          lifecycle_counts: {tracked: $lc_tracked, "stable-pin": $lc_stable_pin,
            "eol-migrate": $lc_eol_migrate, untracked: $lc_untracked},
          deps: $deps}'
}

# --- Output functions ---

# Generate a Jekyll collection page for a container
# Takes a JSON object and writes YAML front matter via yq
generate_container_page() {
    local container="$1"
    local container_json="$2"
    local page_file="$CONTAINERS_DIR/${container}.md"

    # Add layout field and convert JSON to YAML front matter
    echo "---" > "$page_file"
    echo "$container_json" | jq '{layout: "container-detail"} + .' | yq -P >> "$page_file"
    echo "---" >> "$page_file"

    # Append README content (strip front matter if present)
    if [[ -f "$container/README.md" ]]; then
        local extension_versions_note=""
        if [[ "$container" == "postgres" ]]; then
            extension_versions_note="_Extension versions as of the last dashboard build (${DASHBOARD_BUILD_DATE})._"
        fi

        awk -v note="$extension_versions_note" '
            BEGIN { in_fm = 0; fm_done = 0 }
            NR == 1 && /^---$/ { in_fm = 1; next }
            in_fm && /^---$/ { in_fm = 0; fm_done = 1; next }
            in_fm { next }
            {
                print
                if (note != "" && !inserted && /^### Compiled Extensions[[:space:]]*$/) {
                    print ""
                    print note
                    inserted = 1
                }
            }
        ' "$container/README.md" >> "$page_file"
    else
        echo "" >> "$page_file"
        echo "No README available for this container." >> "$page_file"
    fi
}

# --- Registry wrappers ---
# Thin wrappers over helpers/registry-utils.sh
# Preserves dashboard-specific calling conventions and output formats

# Get Docker Hub stats (pulls and stars)
# Usage: get_dockerhub_stats <user> <repo>
# Output: "pulls:N stars:M"
get_dockerhub_stats() {
    dockerhub_get_repo_stats "$@"
}

# Legacy wrapper for backward compatibility
get_dockerhub_pulls() {
    local stats
    stats=$(get_dockerhub_stats "$1" "$2")
    echo "$stats" | grep -oP 'pulls:\K[0-9]+'
}

# Format number with K/M suffix
format_number() {
    local num=$1
    if [[ $num -ge 1000000 ]]; then
        printf "%.1fM" "$(echo "scale=1; $num/1000000" | bc)"
    elif [[ $num -ge 1000 ]]; then
        printf "%.1fK" "$(echo "scale=1; $num/1000" | bc)"
    else
        echo "$num"
    fi
}

# Cached daily download history, keyed by container name: Docker Hub pull
# counts, with the GHCR download total on the days it was recorded.
declare -g DOCKERHUB_PULL_TRENDS_CACHE=""

load_dockerhub_pull_trends() {
    if [[ -n "${DOCKERHUB_PULL_TRENDS_CACHE:-}" ]]; then
        echo "$DOCKERHUB_PULL_TRENDS_CACHE"
        return
    fi

    local history_file="$SCRIPT_DIR/stats/dockerhub-pull-history.jsonl"
    if [[ ! -f "$history_file" ]]; then
        DOCKERHUB_PULL_TRENDS_CACHE="{}"
        echo "$DOCKERHUB_PULL_TRENDS_CACHE"
        return
    fi

    DOCKERHUB_PULL_TRENDS_CACHE=$(jq -Rn '
        [
          inputs
          | (try fromjson catch empty)
          | select((.date? | type) == "string")
          | select((.container? | type) == "string")
          | select(has("pull_count"))
          | (.pull_count | tonumber?) as $pull_count
          | select($pull_count != null)
          | {date: .date, container: .container, pull_count: $pull_count}
            + (if (.ghcr_downloads? | type) == "number" then {ghcr_downloads} else {} end)
        ] as $rows
        | reduce $rows[] as $row ({}; .[$row.container + "\u0000" + $row.date] = $row)
        | [.[]]
        | sort_by(.container, .date)
        | group_by(.container)
        | map({
            key: .[0].container,
            value: (.[-30:] | map(del(.container)))
          })
        | from_entries
    ' "$history_file" 2>/dev/null || echo "{}")

    echo "$DOCKERHUB_PULL_TRENDS_CACHE"
}

get_dockerhub_pull_trend() {
    local container="$1"
    local trends="${DOCKERHUB_PULL_TRENDS_CACHE:-}"
    if [[ -z "$trends" ]]; then
        trends=$(load_dockerhub_pull_trends)
        DOCKERHUB_PULL_TRENDS_CACHE="$trends"
    fi
    jq -c --arg container "$container" '.[$container] // []' <<< "$trends"
}

# --- GitHub API helper ---

# Fetch from GitHub API with gh CLI (authenticated) or curl fallback
# Usage: github_api_get "endpoint" [max_time]
github_api_get() {
    local endpoint="$1"
    local max_time="${2:-15}"

    local _t0=${EPOCHREALTIME:-}
    local _rc=0
    if command -v gh &>/dev/null && gh auth status &>/dev/null 2>&1; then
        gh api "$endpoint" 2>/dev/null || _rc=$?
    else
        curl -s --max-time "$max_time" \
            "https://api.github.com/$endpoint" 2>/dev/null || _rc=$?
    fi
    log_latency "gh-api ${endpoint%%\?*}" "$_t0" 30
    return $_rc
}

# --- Stats calculation functions ---

# Calculate build success rate from auto-build workflow jobs (last 30 days)
# Only counts jobs that start with "Build" to exclude detection, manifest, etc.
# Output: "success_count:total_count:rate_percent"
calculate_build_success_rate() {
    local build_success=0 build_total=0 build_success_rate=0
    local thirty_days_ago
    thirty_days_ago=$(date -u -d "30 days ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -v-30d +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null)

    # Filter to master-push runs only. Without this, the rate dilutes with PR-CI
    # failures from iterative development cycles (six PRs of #515 alone added 40+
    # expected-fail jobs to the rolling window) which aren't representative of
    # production health. The dashboard signal should reflect shipped-master state.
    local build_runs_json
    build_runs_json=$(github_api_get "repos/oorabona/docker-containers/actions/workflows/auto-build.yaml/runs?per_page=20&branch=master&event=push&created=>$thirty_days_ago" 30 || true)

    if [[ -n "$build_runs_json" ]] && echo "$build_runs_json" | jq -e '.workflow_runs' >/dev/null 2>&1; then
        local run_ids
        run_ids=$(echo "$build_runs_json" | jq -r '.workflow_runs[] | select(.status == "completed") | .id' 2>/dev/null)

        for run_id in $run_ids; do
            local jobs_json
            jobs_json=$(github_api_get "repos/oorabona/docker-containers/actions/runs/$run_id/jobs?per_page=50" 10 || true)

            if [[ -n "$jobs_json" ]] && echo "$jobs_json" | jq -e '.jobs' >/dev/null 2>&1; then
                local run_build_total run_build_success
                run_build_total=$(echo "$jobs_json" | jq '[.jobs[] | select(.name | startswith("Build")) | select(.status == "completed" and .conclusion != "skipped" and .conclusion != "cancelled")] | length' 2>/dev/null || echo "0")
                run_build_success=$(echo "$jobs_json" | jq '[.jobs[] | select(.name | startswith("Build")) | select(.status == "completed" and .conclusion == "success")] | length' 2>/dev/null || echo "0")

                build_total=$((build_total + run_build_total))
                build_success=$((build_success + run_build_success))
            fi
        done

        [[ $build_total -gt 0 ]] && build_success_rate=$(( (build_success * 100) / build_total ))
    fi

    echo "${build_success}:${build_total}:${build_success_rate}"
}

# Global cache for per-container build status (populated once, used by get_container_build_status)
# Format: JSON object {"container_name": "status", ...} where status is success/failure/cancelled/pending
declare -g CONTAINER_BUILD_STATUS_CACHE=""

# Populate per-container build status cache from GitHub API
# Queries the most recent auto-build workflow run to get actual CI status per container
populate_container_build_status_cache() {
    log_info "Fetching per-container build status from GitHub Actions..."

    # Get the most recent completed auto-build run
    # `|| true` shields against transient GitHub API failures (502/rate-limit/network).
    # The defensive `[[ -z "$runs_json" ]] || ...` check below handles empty output gracefully;
    # without `|| true`, `set -e` propagates the non-zero exit and kills the script silently.
    local runs_json
    runs_json=$(github_api_get "repos/oorabona/docker-containers/actions/workflows/auto-build.yaml/runs?per_page=5&status=completed" 15 || true)

    if [[ -z "$runs_json" ]] || ! echo "$runs_json" | jq -e '.workflow_runs[0]' >/dev/null 2>&1; then
        log_warning "Could not fetch workflow runs; the build status of each container is unknown"
        CONTAINER_BUILD_STATUS_CACHE="{}"
        return
    fi

    # Get the most recent run ID
    local run_id
    run_id=$(echo "$runs_json" | jq -r '.workflow_runs[0].id' 2>/dev/null)

    if [[ -z "$run_id" || "$run_id" == "null" ]]; then
        CONTAINER_BUILD_STATUS_CACHE="{}"
        return
    fi

    # Get all jobs from this run
    local jobs_json
    jobs_json=$(github_api_get "repos/oorabona/docker-containers/actions/runs/$run_id/jobs?per_page=100" 20 || true)

    if [[ -z "$jobs_json" ]] || ! echo "$jobs_json" | jq -e '.jobs' >/dev/null 2>&1; then
        CONTAINER_BUILD_STATUS_CACHE="{}"
        return
    fi

    # Build the cache: extract container name from job names
    # Format: "Build <container>:<variant> (<arch>)" or "Build <container> (<arch>)"
    # Group by container, take the worst status if multiple variants
    CONTAINER_BUILD_STATUS_CACHE=$(echo "$jobs_json" | jq '
        [.jobs[] |
            select(.name | test("^Build [a-z]")) |
            {
                container: (.name | sub("^Build "; "") | split(":")[0] | split(" ")[0]),
                conclusion: .conclusion
            }
        ] |
        group_by(.container) |
        map({
            key: .[0].container,
            value: (
                if any(.[]; .conclusion == "failure") then "failure"
                elif any(.[]; .conclusion == "cancelled") then "cancelled"
                elif all(.[]; .conclusion == "success") then "success"
                elif any(.[]; .conclusion == "skipped") then "skipped"
                else "pending"
                end
            )
        }) |
        from_entries
    ' 2>/dev/null || echo "{}")

    local count
    count=$(echo "$CONTAINER_BUILD_STATUS_CACHE" | jq 'length' 2>/dev/null || echo "0")
    log_info "Cached build status for $count containers from run #$run_id"
}

# Get the CI build status for a specific container
# Returns: success/failure/cancelled/pending/unknown
get_container_build_status() {
    local container="$1"

    # Populate cache on first call
    if [[ -z "$CONTAINER_BUILD_STATUS_CACHE" ]]; then
        populate_container_build_status_cache
    fi

    local status
    status=$(echo "$CONTAINER_BUILD_STATUS_CACHE" | jq -r --arg c "$container" '.[$c] // "unknown"' 2>/dev/null)

    echo "${status:-unknown}"
}

# Fetch recent workflow runs for activity display
# Output: YAML fragment for recent_activity
fetch_recent_activity() {
    local runs_json activity_yaml=""
    runs_json=$(github_api_get "repos/oorabona/docker-containers/actions/runs?per_page=5&status=completed" || true)

    if [[ -n "$runs_json" ]] && echo "$runs_json" | jq -e '.workflow_runs' >/dev/null 2>&1; then
        activity_yaml="recent_activity:"
        while IFS= read -r run_line; do
            [[ -z "$run_line" ]] && continue
            local run_name run_conclusion run_date run_url
            run_name=$(echo "$run_line" | cut -d'|' -f1)
            run_conclusion=$(echo "$run_line" | cut -d'|' -f2)
            run_date=$(echo "$run_line" | cut -d'|' -f3)
            run_url=$(echo "$run_line" | cut -d'|' -f4)

            local formatted_date
            formatted_date=$(date -d "$run_date" +"%b %d, %H:%M" 2>/dev/null || echo "$run_date")

            activity_yaml+="
  - name: \"$(yaml_escape "$run_name")\"
    conclusion: \"$run_conclusion\"
    date: \"$formatted_date\"
    url: \"$run_url\""
        done < <(echo "$runs_json" | jq -r '.workflow_runs[] | "\(.display_title)|\(.conclusion)|\(.created_at)|\(.html_url)"' 2>/dev/null)
    else
        activity_yaml="recent_activity: []"
    fi

    echo "$activity_yaml"
}

# Write dashboard stats YAML file
# Args: total up_to_date updates_available build_success build_total build_success_rate activity_yaml
write_stats_file() {
    local total="$1" up_to_date="$2" updates_available="$3"
    local build_success="$4" build_total="$5" build_success_rate="$6"
    local activity_yaml="$7"

    cat > "$STATS_FILE" << EOF
# Auto-generated dashboard statistics
# Generated: ${DASHBOARD_BUILD_TIMESTAMP}

total_containers: $total
up_to_date: $up_to_date
updates_available: $updates_available
build_success_rate: $build_success_rate
build_success_count: $build_success
build_total_count: $build_total
last_updated: "$(date -u +"%Y-%m-%d %H:%M UTC")"

$activity_yaml
EOF
}

# --- Main function ---

generate_data() {
    log_info "Generating Jekyll data files..."

    # --- Profiling instrumentation (DASHBOARD_PROFILE gate) ---
    # Default OFF — zero behavior change when unset/empty.
    # All telemetry goes to $PROF temp dir + stderr.  Stdout fidelity is
    # preserved: shims pass through exit-code and stdout unchanged.
    # Shims use `command curl/jq/yq` to avoid infinite recursion.
    local _PROF_ENABLED=0
    local PROF=""
    if [[ -n "${DASHBOARD_PROFILE:-}" ]]; then
        _PROF_ENABLED=1
        PROF="${TMPDIR:-/tmp}/dash-prof-$$"
        ( umask 077; mkdir -p "$PROF" ) 2>/dev/null || true

        # --- curl shim ---
        # Classifies by URL, records elapsed + class to $PROF/curl.log.
        # Stdout/stderr/exit-code of the real curl are passed through unchanged.
        # set -e safety: `command curl "$@" || _rc=$?` — the left side of ||
        # is exempt from set -e abort; rc is captured regardless of success/failure.
        # A stalled curl (exit 28, --max-time hit) records a ge9-bucket entry —
        # that is the H2 (latency-bound) discriminator and MUST be recorded.
        # Telemetry write guarded by [ -n "${PROF:-}" ] so an unset/empty PROF
        # is a clean no-op rather than a set -u fatal expansion.
        curl() {
            local _t0 _t1 _rc _elapsed _class _url _arg
            _rc=0
            _t0=$(date +%s.%N 2>/dev/null || date +%s)
            command curl "$@" || _rc=$?
            _t1=$(date +%s.%N 2>/dev/null || date +%s)
            # Classify by scanning args for the last https: URL
            _url=""
            for _arg in "$@"; do
                case "$_arg" in https://*) _url="$_arg" ;; esac
            done
            case "$_url" in
                */manifests/sha256:*) _class="perarch"  ;;
                */manifests/*)        _class="indextag" ;;
                */token*)             _class="token"    ;;
                */blobs/*)            _class="blob"     ;;
                *)                    _class="other"    ;;
            esac
            # Compute elapsed with awk (handles both fractional and integer timestamps)
            _elapsed=$(awk "BEGIN{printf \"%.3f\", ${_t1} - ${_t0}}" 2>/dev/null || echo "0")
            if [[ -n "${PROF:-}" ]]; then
                printf '%s %s\n' "$_class" "$_elapsed" >> "$PROF/curl.log" 2>/dev/null || true
            fi
            return $_rc
        }

        # --- jq shim (count only — no per-call date; thousands of calls) ---
        # set -e safety: `command jq "$@" || _rc=$?` — non-zero exit (e.g. from
        # `jq -e` boolean tests that return 1) is captured, not aborted.
        # This ensures jq -e "false-path" calls are counted — critical for H3.
        jq() {
            local _rc=0
            command jq "$@" || _rc=$?
            if [[ -n "${PROF:-}" ]]; then
                printf 'x' >> "$PROF/jq.count" 2>/dev/null || true
            fi
            return $_rc
        }

        # --- yq shim (count only) ---
        # set -e safety: same || _rc=$? idiom.
        yq() {
            local _rc=0
            command yq "$@" || _rc=$?
            if [[ -n "${PROF:-}" ]]; then
                printf 'x' >> "$PROF/yq.count" 2>/dev/null || true
            fi
            return $_rc
        }

        # NO export -f: registry-utils.sh is sourced into this same shell —
        # function shadowing works without export.  NOT exporting intentionally
        # prevents shim leakage into child version.sh processes: those run under
        # their own set -euo pipefail and do not have $PROF exported, so a leaked
        # shim would hit an unbound-variable abort on "$PROF/..." expansion.
        # Child version.sh cost (~1 upstream curl/container) is captured by the
        # per-container phase timer, not the curl/jq shims (which target the ~150
        # manifest fetches inside registry-utils, all in-process).
    else
        # Disabled path: actively remove any shims left from a prior enabled call
        # in the same shell, restoring the real binaries.  This makes the invariant
        # literally true: disabled ⇒ no curl/jq/yq shell functions, zero overhead.
        unset -f curl jq yq 2>/dev/null || true
    fi

    local _ts_start _ts_loop_start _ts_loop_end _ts_finalize_end
    [[ "$_PROF_ENABLED" -eq 1 ]] && _ts_start=$(date +%s)

    cd "$SCRIPT_DIR"

    # Pre-populate build status cache (once, before the loop)
    populate_container_build_status_cache
    load_dockerhub_pull_trends >/dev/null

    # What GHCR serves is read into this directory, each tag once.
    PUBLISHED_DIR=$(mktemp -d "${TMPDIR:-/tmp}/published-images.XXXXXX")
    # The indexes of package repositories serve every image of this generation.
    export DEPENDENCY_FRESHNESS_DOWNLOAD_CACHE_DIR="$PUBLISHED_DIR/downloads"
    local image_history="$PUBLISHED_DIR/online-history.json" has_image_history=true history_status=0
    load_image_history "$image_history" || history_status=$?
    case "$history_status" in
        0) ;;
        4) has_image_history=false
           log_warning "The online site has no image history; it starts with the images served now" ;;
        *) return 1 ;;
    esac

    local total=0 up_to_date=0 updates_available=0
    local all_containers_json="[]"

    # Prepare containers collection directory
    mkdir -p "$CONTAINERS_DIR"
    rm -f "$CONTAINERS_DIR"/*.md

    [[ "$_PROF_ENABLED" -eq 1 ]] && _ts_loop_start=$(date +%s)

    for container in */; do
        local _ts_iter_start=0
        [[ "$_PROF_ENABLED" -eq 1 ]] && _ts_iter_start=$(date +%s)

        container=${container%/}

        is_skip_directory "$container" && continue
        [[ -f "$container/version.sh" ]] || continue
        has_dockerfile "$container" || continue

        log_info "Processing $container..."

        local version_info version_status=0 never_published=false
        version_info=$(get_container_versions "$container") || version_status=$?
        case "$version_status" in
            0) ;;
            3)
                log_error "$container: the list of published versions could not be read from GHCR"
                return 1
                ;;
            4)
                # A new container has no repository yet. The same answer for a known
                # one, or when nothing says which are known, is a failure.
                if [[ "$has_image_history" != true ]] \
                    || ! jq -e --arg prefix "$container:" 'any(.tags | keys[]; startswith($prefix)) | not' \
                        "$image_history" >/dev/null; then
                    log_error "$container: GHCR refuses the repository, and the image history does not show that it is a new one"
                    return 1
                fi
                never_published=true
                version_info="unknown|unknown|indeterminate|warning|Never published|false"
                ;;
            *) log_warning "Version probe failed for $container; using its returned indeterminate record" ;;
        esac

        # The version probe is a six-field contract.  Do not let a truncated or
        # hand-written record shift a presentation field into the comparison
        # outcome: invalid records fail closed before stats or pages consume it.
        local -a version_fields
        IFS='|' read -r -a version_fields <<< "$version_info"
        local current_version latest_version comparison_outcome status_color status_text current_version_confirmed
        if [[ "${#version_fields[@]}" -ne 6 ]]; then
            current_version=""
            latest_version="unknown"
            comparison_outcome="indeterminate"
            current_version_confirmed="false"
        else
            current_version="${version_fields[0]}"
            latest_version="${version_fields[1]}"
            comparison_outcome="${version_fields[2]}"
            current_version_confirmed="${version_fields[5]}"
        fi

        if [[ "$current_version" == "unknown" || -z "$current_version" ]]; then
            current_version_confirmed="false"
        elif [[ "$current_version_confirmed" != "true" ]]; then
            current_version_confirmed="false"
        fi
        case "$comparison_outcome" in
            up_to_date|update_available|indeterminate) ;;
            *) comparison_outcome="indeterminate" ;;
        esac

        # Read every tag of the container now, once. A tag that the list names and
        # whose index is absent is not published.
        local container_dir="./$container"
        if [[ "$never_published" != true ]]; then
            local readable_version=""
            [[ "$current_version_confirmed" != "true" ]] || readable_version="$current_version"
            local declared_tags
            local -a site_tags=()
            declared_tags=$(container_site_tags "$container_dir" "$readable_version") || return 1
            [[ -z "$declared_tags" ]] || mapfile -t site_tags <<< "$declared_tags"
            if ! read_published_tags "$PUBLISHED_DIR" "$image_history" "$container" "${site_tags[@]}"; then
                log_error "$container: what GHCR and GitHub hold for its tags could not be read; the site is not generated"
                return 1
            fi
        fi
        local container_fields='{"published": false}'
        if [[ "$current_version_confirmed" == "true" ]]; then
            container_fields=$(published_fields "$PUBLISHED_DIR" "$container" "$current_version") || return 1
            [[ "$(jq -r '.published' <<< "$container_fields")" == true ]] || current_version_confirmed="false"
        fi

        # A comparison cannot be concluded without two known versions, even if
        # a malformed producer claims a successful outcome.
        if [[ "$current_version_confirmed" != "true" || -z "$current_version" ||
              -z "$latest_version" || "$current_version" == "unknown" || "$latest_version" == "unknown" ]]; then
            comparison_outcome="indeterminate"
        fi

        # Presentation is derived from the validated outcome, never read from
        # the pipe record.  Indeterminate retains its existing distinction
        # between missing publication evidence and an unknown version value.
        case "$comparison_outcome" in
            up_to_date)
                status_color="green"
                status_text="Up to Date"
                ;;
            update_available)
                status_color="warning"
                status_text="Update Available"
                ;;
            *)
                if [[ "$current_version_confirmed" == "true" ]]; then
                    status_color="secondary"
                    status_text="Unknown Status"
                elif [[ "$never_published" == "true" ]]; then
                    status_color="warning"
                    status_text="Never published"
                else
                    status_color="warning"
                    status_text="Publication information unavailable"
                fi
                ;;
        esac

        local description
        description=$(get_container_description "$container")

        # Get CI build status from GitHub API (cached)
        local build_status
        build_status=$(get_container_build_status "$container")

        # Fallback logic if CI status is unknown
        if [[ "$build_status" == "unknown" ]]; then
            if [[ "$current_version_confirmed" != "true" ]]; then
                build_status="pending"
            else
                build_status="success"  # Assume success if published but no recent CI data
            fi
        fi

        total=$((total + 1))
        case "$comparison_outcome" in
            up_to_date) up_to_date=$((up_to_date + 1)) ;;
            update_available) updates_available=$((updates_available + 1)) ;;
        esac

        # Get Docker Hub stats (pulls and stars)
        local dockerhub_stats pull_count pull_count_formatted star_count pull_trend_json
        dockerhub_stats=$(get_dockerhub_stats "oorabona" "$container")
        pull_count=$(echo "$dockerhub_stats" | grep -oP 'pulls:\K[0-9]+')
        star_count=$(echo "$dockerhub_stats" | grep -oP 'stars:\K[0-9]+')
        pull_count_formatted=$(format_number "$pull_count")
        pull_trend_json=$(get_dockerhub_pull_trend "$container")

        # GHCR downloads: latest total recorded in the last 30 snapshots, or
        # empty when there is none (never 0, which would read as "no downloads").
        local ghcr_downloads ghcr_downloads_formatted=""
        ghcr_downloads=$(jq -r '[.[].ghcr_downloads | numbers] | last // empty' <<< "$pull_trend_json")
        if [[ -n "$ghcr_downloads" ]]; then
            ghcr_downloads_formatted=$(format_number "$ghcr_downloads")
        fi

        # Build container JSON with all metadata
        local attention_state
        if [[ "$comparison_outcome" == "up_to_date" ]]; then
            attention_state="none"
        else
            attention_state="needs_attention"
        fi
        local container_json
        container_json=$(
            NAME="$container" \
            CV="$current_version" LV="$latest_version" \
            CVC="$current_version_confirmed" \
            SC="$status_color" ST="$status_text" BS="$build_status" \
            DESC="$description" \
            GHCR="$([[ "$current_version_confirmed" == "true" ]] && printf 'ghcr.io/oorabona/%s:%s' "$container" "$current_version")" \
            DH="$([[ "$current_version_confirmed" == "true" ]] && printf 'docker.io/oorabona/%s:%s' "$container" "$current_version")" \
            PC="$pull_count" PCF="$pull_count_formatted" SC2="$star_count" \
            GD="$ghcr_downloads" GDF="$ghcr_downloads_formatted" \
            yq -n -o json '
                .name = strenv(NAME) |
                .current_version = strenv(CV) | .latest_version = strenv(LV) |
                .current_version_confirmed = (strenv(CVC) == "true") |
                .status_color = strenv(SC) | .status_text = strenv(ST) | .build_status = strenv(BS) |
                .description = strenv(DESC) |
                .ghcr_image = strenv(GHCR) | .dockerhub_image = strenv(DH) |
                .github_username = "oorabona" | .dockerhub_username = "oorabona" |
                .pull_count = strenv(PC) | .pull_count_formatted = strenv(PCF) | .star_count = strenv(SC2) |
                .ghcr_downloads = strenv(GD) | .ghcr_downloads_formatted = strenv(GDF)
            ')
        container_json=$(echo "$container_json" | jq \
            --arg comparison_outcome "$comparison_outcome" \
            --arg attention_state "$attention_state" \
            --argjson pt "$pull_trend_json" '
            . + {
                comparison_outcome: $comparison_outcome,
                attention_state: $attention_state,
                pull_trend: $pt
            } + (
                (
                    $pt
                    | map(select(
                        (.pull_count | type) == "number"
                        and ((.pull_count | isinfinite or isnan) | not)
                      ))
                ) as $pt
                | ($pt | length) as $n
                | if $n > 1 then
                    ($pt | map(.pull_count)) as $counts
                    | ($counts | min) as $tmin
                    | ($counts | max) as $tmax
                    | ($tmax - $tmin) as $trange
                    | ($n - 1) as $denom
                    | (
                        [
                          range(0; $n) as $i
                          | (((($i * 116) / $denom) | floor) + 2) as $x
                          | (
                              if $trange == 0 then 14
                              else 26 - (((($pt[$i].pull_count) - $tmin) * 24 / $trange) | floor)
                              end
                            ) as $y
                          | {x: $x, y: $y, date: $pt[$i].date, pull_count: $pt[$i].pull_count}
                        ]
                      ) as $points
                    # Validate the OUTPUT, not just the input: whatever
                    # combination of extreme-but-individually-finite values
                    # or intermediate overflow produced a bad coordinate,
                    # this is the one check that catches all of it. Never
                    # emit a partially-valid sparkline — fall back to no
                    # sparkline, same as the existing 0/1-point case.
                    | (
                        $points
                        | all(
                            ((.x | isinfinite or isnan) | not) and (.x >= 0) and (.x <= 120)
                            and ((.y | isinfinite or isnan) | not) and (.y >= 0) and (.y <= 28)
                          )
                      ) as $points_valid
                    | if $points_valid then
                        {
                            pull_trend_svg_points: ($points | map("\(.x),\(.y)") | join(" ")),
                            pull_trend_svg_dots: (
                              $points
                              | map(
                                  (@html "\(.date): \(.pull_count) pulls") as $label
                                  | "<circle class=\"pull-trend-dot\" cx=\"\(.x)\" cy=\"\(.y)\" r=\"2\"><title>\($label)</title></circle>"
                                )
                              | join("")
                            ),
                            pull_trend_first: $pt[0].pull_count,
                            pull_trend_last: $pt[-1].pull_count,
                            pull_trend_days: $n
                          }
                      else {}
                      end
                  else {}
                  end
            )
        ')

        # Add builtin_extensions from config.yaml (if present)
        local ext_config="./$container/extensions/config.yaml"
        if [[ -f "$ext_config" ]]; then
            local builtin_json
            builtin_json=$(yq -o json '.builtin_extensions // []' "$ext_config" 2>/dev/null)
            if [[ "$builtin_json" != "[]" && -n "$builtin_json" ]]; then
                container_json=$(echo "$container_json" | jq --argjson be "$builtin_json" '. + {builtin_extensions: $be}')
            fi
        fi

        # Add dependency monitoring info from config.yaml (if present)
        local dep_config="./$container/config.yaml"
        if [[ -f "$dep_config" ]] && yq -e '.dependency_sources' "$dep_config" &>/dev/null; then
            local dep_monitoring_json
            dep_monitoring_json=$(build_dependency_monitoring_json "$container" "$dep_config")
            if [[ -n "$dep_monitoring_json" && "$dep_monitoring_json" != "null" ]]; then
                container_json=$(echo "$container_json" | jq --argjson dm "$dep_monitoring_json" '. + {dependency_monitoring: $dm}')
            fi
        fi

        # Add value_proposition from config.yaml (if present)
        if [[ -f "./$container/config.yaml" ]]; then
            local value_proposition
            value_proposition=$(yq -r '.value_proposition // ""' "./$container/config.yaml" 2>/dev/null || echo "")
            if [[ -n "$value_proposition" ]]; then
                container_json=$(VP="$value_proposition" \
                    jq -n --argjson base "$container_json" \
                    '$base + {value_proposition: env.VP}')
            fi
        fi

        # Add upstream_monitor_url (constant — links to the upstream-monitor workflow)
        container_json=$(echo "$container_json" | jq \
            '. + {upstream_monitor_url: "https://github.com/oorabona/docker-containers/actions/workflows/upstream-monitor.yaml"}')

        # What describes the image of the address shown for the container. A
        # container with variants gives the rest of the details by variant.
        if has_variants "$container_dir"; then
            local variants_data
            variants_data=$(collect_variants_json "$container" "$container_dir" "$current_version") || return 1
            # Another tag can name the same image: that variant is the one shown,
            # with the scan of the tag that the page gives.
            local shown_variant shown_trivy
            shown_variant=$(printf '%s\n%s' "$container_fields" "$variants_data" | jq -s --arg tag "$current_version" '
                .[0].publication_observation.index_digest as $digest
                | [.[1] | .versions[]?.variants[], .variants[]? | select(.published)] as $variants
                | [($variants[] | select(.tag == $tag)),
                   ($variants[] | select($digest != null and .publication_observation.index_digest == $digest))][0]
                | if . == null then null elif .tag == $tag then {tag, trivy_summary} else {tag} end') || return 1
            if ! jq -e '.trivy_summary' <<< "$shown_variant" >/dev/null; then
                shown_trivy=$(trivy_summary_for_tag "$container" "$current_version")
                shown_variant=$(printf '%s\n%s' "$shown_variant" "$shown_trivy" | jq -s '(.[0] // {}) + {trivy_summary: .[1]}') || return 1
            fi
            container_json=$(printf '%s\n%s\n%s\n%s' "$container_json" "$container_fields" "$variants_data" "$shown_variant" | jq -s '
                .[0]
                + (.[1] | {published, size_amd64: (.size_amd64 // ""), size_arm64: (.size_arm64 // ""),
                           publication_observation}
                   + with_entries(select(.key | IN("multi_arch_platforms", "attestation_id", "attestation_url"))))
                + .[2]
                + (.[3] | {trivy_summary} + (if .tag then {shown_variant_tag: .tag} else {} end))')

            # A declared variant that is not published needs attention.
            if [[ "$build_status" == "success" ]] && jq -e '
                any(.versions[]?.variants[], .variants[]?; .published | not)' <<< "$variants_data" >/dev/null; then
                build_status="warning"
                container_json=$(echo "$container_json" | jq --arg bs "$build_status" '.build_status = $bs')
            fi
        else
            local trivy_summary
            trivy_summary=$(trivy_summary_for_tag "$container" "$current_version")
            container_json=$(printf '%s\n%s\n%s' "$container_json" "$container_fields" "$trivy_summary" | jq -s '
                .[0] + {has_variants: false, size_amd64: "", size_arm64: "", publication_observation: null}
                + .[1] + {trivy_summary: .[2]}')
        fi

        # Generate per-container Jekyll page (uses same JSON — no duplication)
        generate_container_page "$container" "$container_json"

        # Accumulate for containers.yml
        all_containers_json=$(printf '%s\n%s' "$all_containers_json" "$container_json" | jq -s '.[0] + [.[1]]')

        # Per-container timing (profiling gate)
        if [[ "$_PROF_ENABLED" -eq 1 ]]; then
            local _ts_iter_end
            _ts_iter_end=$(date +%s)
            local _iter_elapsed=$(( _ts_iter_end - _ts_iter_start ))
            { printf '%s %s\n' "$container" "$_iter_elapsed" >> "$PROF/containers.log"; } 2>/dev/null || true
        fi
    done

    [[ "$_PROF_ENABLED" -eq 1 ]] && _ts_loop_end=$(date +%s)

    # Published with the site, and read back by the next generation.
    write_image_history "$PUBLISHED_DIR" "$image_history" "${DATA_FILE%/_data/*}/image-history.json" || {
        log_error "The image history could not be written"
        return 1
    }
    rm -rf -- "$PUBLISHED_DIR"

    # Write containers.yml from accumulated JSON
    {
        echo "# Auto-generated container data"
        echo "# Generated: ${DASHBOARD_BUILD_TIMESTAMP}"
        echo ""
        echo "$all_containers_json" | yq -P
    } > "$DATA_FILE"

    # Calculate build success rate from auto-build workflow jobs (last 30 days)
    log_info "Calculating build success rate from GitHub Actions build jobs..."
    local build_stats build_success build_total build_success_rate
    build_stats=$(calculate_build_success_rate)
    IFS=':' read -r build_success build_total build_success_rate <<< "$build_stats"
    log_info "Build jobs stats (30 days): $build_success/$build_total successful (${build_success_rate}%)"

    # Fetch recent workflow runs from GitHub API
    log_info "Fetching recent workflow runs..."
    local activity_yaml
    activity_yaml=$(fetch_recent_activity)

    # Write stats file
    write_stats_file "$total" "$up_to_date" "$updates_available" \
        "$build_success" "$build_total" "$build_success_rate" "$activity_yaml"

    log_info "Generated $DATA_FILE with $total containers"
    log_info "Stats: $up_to_date/$total up-to-date, $updates_available updates, build jobs success ${build_success_rate}% ($build_success/$build_total)"

    # --- Profiling summary (emitted to stderr AFTER data file is written) ---
    if [[ "$_PROF_ENABLED" -eq 1 ]]; then
        _ts_finalize_end=$(date +%s)

        # step_wall_s
        local _step_wall=$(( _ts_finalize_end - _ts_start ))

        # phase timings (integer seconds)
        local _setup_s=$(( _ts_loop_start - _ts_start ))
        local _loop_s=$(( _ts_loop_end - _ts_loop_start ))
        local _finalize_s=$(( _ts_finalize_end - _ts_loop_end ))

        # curl stats — parse $PROF/curl.log with awk (avoid jq/yq — they are shimmed)
        local _curl_total_s=0 _curl_n=0
        local _curl_perarch=0 _curl_indextag=0 _curl_token=0 _curl_blob=0 _curl_other=0
        local _curl_lt1=0 _curl_b1_5=0 _curl_b5_9=0 _curl_ge9=0
        if [[ -f "$PROF/curl.log" ]]; then
            eval "$(awk '
                BEGIN { n=0; tot=0; pa=0; it=0; tk=0; bl=0; ot=0; lt1=0; b15=0; b59=0; ge9=0 }
                NF==2 {
                    n++
                    tot += $2
                    if      ($1=="perarch")  pa++
                    else if ($1=="indextag") it++
                    else if ($1=="token")    tk++
                    else if ($1=="blob")     bl++
                    else                     ot++
                    e=$2+0
                    if      (e <  1) lt1++
                    else if (e <  5) b15++
                    else if (e <  9) b59++
                    else             ge9++
                }
                END {
                    printf "_curl_n=%d; _curl_total_s=%.3f; _curl_perarch=%d; _curl_indextag=%d; _curl_token=%d; _curl_blob=%d; _curl_other=%d; _curl_lt1=%d; _curl_b1_5=%d; _curl_b5_9=%d; _curl_ge9=%d\n",
                        n, tot, pa, it, tk, bl, ot, lt1, b15, b59, ge9
                }
            ' "$PROF/curl.log" 2>/dev/null || echo ':')"
        fi

        # fork counts (wc -c on accumulation files)
        local _jq_n=0 _yq_n=0
        if [[ -f "$PROF/jq.count" ]]; then
            _jq_n=$(wc -c < "$PROF/jq.count" 2>/dev/null || echo 0)
        fi
        if [[ -f "$PROF/yq.count" ]]; then
            _yq_n=$(wc -c < "$PROF/yq.count" 2>/dev/null || echo 0)
        fi

        # top-5 slowest containers (awk sort by elapsed desc)
        local _top_containers=""
        if [[ -f "$PROF/containers.log" ]]; then
            _top_containers=$(awk '{print $2, $1}' "$PROF/containers.log" 2>/dev/null | \
                sort -rn | head -5 | awk '{printf "%s=%s ", $2, $1}' 2>/dev/null || echo "")
            _top_containers="${_top_containers% }"
        fi

        # Emit PROFILE block to stderr (stable PROFILE prefix, greppable from gh run view --log)
        {
            printf 'PROFILE step_wall_s=%d\n'       "$_step_wall"
            printf 'PROFILE curl calls=%d total_s=%.3f perarch=%d indextag=%d token=%d blob=%d other=%d\n' \
                "$_curl_n" "$_curl_total_s" "$_curl_perarch" "$_curl_indextag" \
                "$_curl_token" "$_curl_blob" "$_curl_other"
            printf 'PROFILE curl_lat lt1=%d b1_5=%d b5_9=%d ge9=%d\n' \
                "$_curl_lt1" "$_curl_b1_5" "$_curl_b5_9" "$_curl_ge9"
            printf 'PROFILE forks jq_calls=%d yq_calls=%d\n' "$_jq_n" "$_yq_n"
            printf 'PROFILE phase setup_s=%d loop_s=%d finalize_s=%d\n' \
                "$_setup_s" "$_loop_s" "$_finalize_s"
            printf 'PROFILE top_containers %s\n' "${_top_containers:-none}"
            printf 'PROFILE END\n'
        } >&2

        # Clean up temp profiling dir
        rm -rf "$PROF" 2>/dev/null || true
    fi
}

# Only run when executed directly (not when sourced for testing)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Cross-subshell cache for Trivy summary — collect_variant_json runs in $(…)
    # subshells, so the in-memory _TRIVY_SUMMARY_MAP is lost after each call.
    # Materialize the cache to a file so sibling subshells share one API fetch.
    TRIVY_CACHE_FILE=$(mktemp "${TMPDIR:-/tmp}/trivy-summary-cache.XXXXXX")
    export TRIVY_CACHE_FILE
    PUBLISHED_DIR=""
    trap 'rm -f -- "$TRIVY_CACHE_FILE"; [[ -z "$PUBLISHED_DIR" ]] || rm -rf -- "$PUBLISHED_DIR"' EXIT

    generate_data
fi
