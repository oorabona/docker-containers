#!/usr/bin/env bash
# shellcheck disable=SC1091
# generate-bake-hcl.sh — Synthesise a docker buildx bake definition (JSON) to
# stdout from the repo's canonical metadata, driven by the ADR-013
# dependency-ordered build.
#
# Usage:
#   scripts/generate-bake-hcl.sh                  # whole fleet
#   scripts/generate-bake-hcl.sh wordpress         # wordpress + dep closure
#   scripts/generate-bake-hcl.sh github-runner     # github-runner + debian dep
#   scripts/generate-bake-hcl.sh --cells --scope-versions 1.31 openresty
#   scripts/generate-bake-hcl.sh --scope-flavors aws terraform
#   scripts/generate-bake-hcl.sh --container-scopes '{"terraform":{"flavors":"aws"}}' terraform
#   scripts/generate-bake-hcl.sh --scope alpine web-shell
#   scripts/generate-bake-hcl.sh --include-final-build postgres
#
# Output is a JSON bake file (same schema as HCL; docker-buildx bake -f -)
# written to stdout.  It is a generated artifact — do NOT commit it.
# Source of truth: <container>/variants.yaml + <container>/config.yaml.
#
# Enumerator: helpers/variant-utils.sh::list_build_matrix — the same canonical
# per-container build-cell enumerator used by the real CI pipeline.
#
# Template containers (ADR-006) — Dockerfile contains @@MARKER@@ placeholders.
# The generator expands them IN MEMORY and emits dockerfile-inline in the bake
# target (no working-tree file written; compatible with --print and real builds):
#   web-shell     — generate-dockerfile.sh <template> <flavor> <version>
#   github-runner — generate-dockerfile.sh <template> <flavor> <version> <build_flavor>
#   postgres      — extension-marker template via generate-dockerfile.sh
#
# CUSTOM_BUILD_ARGS: operator-supplied extra args are applied at the R3 merge-job
# layer via `bake --set "*.args.KEY=VAL"`, NOT embedded here.
#
# Requirements:
#   bash 4+, yq (mikefarah v4), jq

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve PROJECT_ROOT (parent of the scripts/ directory)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"

# REMOTE_CR resolved ONCE at generation time from the environment.
# All emitted refs (tags, args.REMOTE_CR, contexts keys, intermediate_ref) use
# this concrete value — no bake-time variable.  Override at generation with
#   REMOTE_CR=myreg.io/myorg ./scripts/generate-bake-hcl.sh …
# ARCH_SUFFIX and NPROC remain bake-time variables (they genuinely vary per arch/job).
readonly _BAKE_REMOTE_CR="${REMOTE_CR:-ghcr.io/oorabona}"

# UTC day passed to the Dockerfiles that declare ARG OS_UPDATES_DATE, so that their
# package upgrade step runs again each day instead of being reused from the cache.
_BAKE_OS_UPDATES_DATE=$(date -u +%F)
readonly _BAKE_OS_UPDATES_DATE

# ---------------------------------------------------------------------------
# Source helpers — variant enumerator + dependency graph + build-args utils
# ---------------------------------------------------------------------------
# shellcheck source=../helpers/variant-utils.sh
source "${PROJECT_ROOT}/helpers/variant-utils.sh"
# shellcheck source=../helpers/container-scopes.sh
source "${PROJECT_ROOT}/helpers/container-scopes.sh"
# shellcheck source=../helpers/base-image-utils.sh
source "${PROJECT_ROOT}/helpers/base-image-utils.sh"

# Force config-only dep resolution (no ./make list-builds fan-out needed).
# The generator runs before any build lineage exists.
export _DEPGRAPH_LINEAGE_DIR=/nonexistent
# shellcheck source=../helpers/dependency-graph.sh
source "${PROJECT_ROOT}/helpers/dependency-graph.sh"

# build-args-utils provides build_args_json (config.yaml build_args as JSON).
# shellcheck source=../helpers/logging.sh
source "${PROJECT_ROOT}/helpers/logging.sh"
# shellcheck source=../helpers/gha.sh
source "${PROJECT_ROOT}/helpers/gha.sh"
# shellcheck source=../helpers/build-args-utils.sh
source "${PROJECT_ROOT}/helpers/build-args-utils.sh"
# artifact-utils resolves config.yaml artifact_url into the ARTIFACT_URL build arg.
# shellcheck source=../helpers/artifact-utils.sh
source "${PROJECT_ROOT}/helpers/artifact-utils.sh"
# validate-base-cache-schema provides _vbc_validate_build_args_config — the
# canonical fail-closed validator for config.yaml build_args entries.
# shellcheck source=../helpers/validate-base-cache-schema.sh
source "${PROJECT_ROOT}/helpers/validate-base-cache-schema.sh"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Sanitise a string to a valid bake target identifier.
# Dots, hyphens, slashes → underscores; leading digit → "v" prefix.
# Only [A-Za-z_][A-Za-z0-9_]* is valid.
_target_id() {
    local s="$1"
    s="${s//[.\-\/]/_}"
    if [[ "$s" =~ ^[0-9] ]]; then
        s="v${s}"
    fi
    printf '%s' "$s"
}

# Assert a string is a valid bake target identifier; fail loudly if not.
_assert_id() {
    local id="$1" ctx="${2:-identifier}"
    if [[ ! "$id" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        printf 'ERROR: %s is not a valid bake target identifier: %q\n' "$ctx" "$id" >&2
        return 1
    fi
}

# Assert a build_arg key is valid (^[A-Za-z_][A-Za-z0-9_]*$); fail loudly.
_assert_arg_key() {
    local key="$1"
    if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        printf 'ERROR: invalid build_arg key %q in config.yaml — must match ^[A-Za-z_][A-Za-z0-9_]*$\n' "$key" >&2
        return 1
    fi
}

# The bake matrix intentionally does not call version.sh after a build: the
# detector's BAKE_BUILDS_JSON is the authoritative per-run resolution.  Match
# on the same cell identity used for the bake target (container, matrix version
# and variant) and carry only its already-resolved full_version into --cells.
_bake_plan_full_version() {
    local container="$1" matrix_version="$2" variant="$3"
    [[ -n "${BAKE_BUILDS_JSON:-}" ]] || return 1

    jq -er --arg c "$container" --arg v "$matrix_version" --arg variant "$variant" '
        if type != "array" then error("BAKE_BUILDS_JSON is not an array") else . end
        | [ .[]
            | select((.container // null) == $c and (.version // null) == $v and (.variant // "") == $variant)
            | .full_version // ""
          ]
        | if length == 1 and (.[0] | type == "string") then .[0]
          elif length == 0 then error("bake plan has no matching cell")
          else error("ambiguous bake plan cell identity")
          end
    ' <<< "$BAKE_BUILDS_JSON"
}

# Print CLI help.
_usage() {
    cat <<'EOF'
Usage:
  scripts/generate-bake-hcl.sh [options] [container ...]

Options:
  --cells                 Emit compact cell JSON instead of a bake document.
  --all-retained          Include every declared version, not the latest one only.
  --include-final-build   include flag-marked extension containers' FINAL image build in the graph
                          (requires their extension lineage artifacts to be present; used by the
                          postgres bake routing -- NOT by the whole-fleet smoke).
  --scope-versions <csv>  Restrict versions to a comma-separated version list.
  --scope-flavors <csv>   Restrict cells to flavors in a comma-separated list.
  --scope <str>           Restrict cells whose variant/os/build_flavor/flavor contains this string.
  --container-scopes <json>
                          Per-container scope map:
                          {"<container>":{"versions":"csv","flavors":"csv","extensions":"csv"}}

Non-empty per-container versions/flavors must select a Linux cell for that
container when it has Linux candidates; otherwise scope selection is aggregate.
Already-empty and Windows-only matrices remain successful empty plans.
Container-scope keys/filter values and build-matrix string fields containing LF
or U+001F are refused rather than being passed through record-oriented readers.
  -h, --help              Show this help.
EOF
}

# Enumerate all containers from `./make list`, strictly filtered to container-
# name characters to drop any diagnostic noise.
_list_all_containers() {
    local out stderr_file="" stderr_target="/dev/null"
    # `./make list` writes to stderr on success too, so it is captured rather
    # than left to the log, and replayed only when the command fails. The replay
    # is bounded because it is loaded into a variable; gha.sh escapes it so a
    # forged workflow command in that text cannot start a line.
    #
    # Capturing is best-effort: enumeration worked without a temporary file
    # before the diagnostic existed, so unwritable temporary storage costs the
    # diagnostic rather than the enumeration.
    local stderr_replay_bytes=65536
    if stderr_file=$(mktemp "${TMPDIR:-/tmp}/generate-bake-hcl-make-list.XXXXXX" 2>/dev/null); then
        stderr_target="$stderr_file"
    else
        stderr_file=""
    fi
    if ! out=$({ cd "${PROJECT_ROOT}" && ./make list; } 2>"$stderr_target"); then
        if [[ -n "$stderr_file" ]]; then
            local replay
            replay=$(head -c "$stderr_replay_bytes" "$stderr_file")
            if (( $(wc -c < "$stderr_file") > stderr_replay_bytes )); then
                replay+=$'\n'"[stderr truncated after ${stderr_replay_bytes} bytes]"
            fi
            gha_error '%s' "$replay" >&2
            rm -f "$stderr_file"
        fi
        printf 'ERROR: ./make list failed\n' >&2
        return 1
    fi
    [[ -n "$stderr_file" ]] && rm -f "$stderr_file"
    printf '%s' "$out" | grep -E '^[a-z0-9_-]+$' || true
}

# Expand a list of requested container names to their transitive dep closure,
# in topological order (leaves first).  Output: one name per line.
_expand_closure() {
    local -a requested=("$@")
    local -a closure=()

    _add_unique() {
        local item="$1"
        local e
        for e in "${closure[@]:-}"; do
            [[ "$e" == "$item" ]] && return 0
        done
        closure+=("$item")
    }

    local c
    for c in "${requested[@]}"; do
        local deps
        # Fail-closed on graph errors: empty output with rc=0 is the normal leaf
        # case (no internal deps); non-zero means a genuine graph failure that
        # would silently drop required base-image contexts if coerced to "".
        if ! deps="$(_depgraph_get_deps_transitive "$c")"; then
            printf '::error::dependency-graph resolution failed for %s — refusing to emit an incomplete bake graph (would drop required internal base contexts)\n' \
                "$c" >&2
            return 1
        fi
        local dep
        for dep in ${deps}; do
            # F1: extension compilation stays out of bake; a flag-gated FINAL
            # image build may enter the graph when explicitly requested.
            if _is_bake_excluded_extension_container "$dep"; then
                printf '::notice::Skipping %s from bake graph (extension sub-pipeline owns it; see build-extensions)\n' \
                    "$dep" >&2
                continue
            fi
            _add_unique "$dep"
        done
        _add_unique "$c"
    done

    printf '%s\n' "${closure[@]:-}"
}

_scope_filters_active_for_container() {
    local container="$1"
    local container_scopes="${_BAKE_CONTAINER_SCOPES:-}"
    [[ -n "$container_scopes" ]] || container_scopes='{}'

    local jq_status
    if jq -e \
        --arg c "$container" \
        --arg global_versions "${_BAKE_SCOPE_VERSIONS:-}" \
        --arg global_flavors "${_BAKE_SCOPE_FLAVORS:-}" \
        --arg build_scope "${_BAKE_SCOPE:-}" '
            if has($c) then
                (.[$c].versions // "") != "" or (.[$c].flavors // "") != ""
            else
                $global_versions != "" or $global_flavors != ""
            end
            or $build_scope != ""
        ' <<< "$container_scopes" >/dev/null 2>/dev/null; then
        return 0
    else
        jq_status=$?
    fi

    if [[ "$jq_status" -eq 1 ]]; then
        return 1
    fi

    gha_error 'could not determine whether the scope is active for container %s' "$container" >&2
    return 2
}

# A scope request needs preflight only when it can narrow a build matrix.  An
# empty container-scopes object (and entries with no filter) is
# intentionally a no-op.
_scope_request_active() {
    [[ -n "${_BAKE_SCOPE_VERSIONS:-}" || -n "${_BAKE_SCOPE_FLAVORS:-}" || \
       -n "${_BAKE_SCOPE:-}" ]] && return 0

    [[ -n "${_BAKE_CONTAINER_SCOPES:-}" ]] || return 1

    local jq_status
    jq -e 'any(.[]; (.versions // "") != "" or (.flavors // "") != "" or (.extensions // "") != "")' \
        <<< "$_BAKE_CONTAINER_SCOPES" >/dev/null || {
        jq_status=$?
        [[ "$jq_status" -eq 1 ]] && return 1
        gha_error 'could not determine whether a scope request is active' >&2
        exit "$jq_status"
    }
}

# Describe the active request in diagnostics.  This is deliberately limited to
# filters that can remove cells; an empty --container-scopes object is a no-op.
_requested_scope_description() {
    local -a requested_scope=()

    [[ -n "${_BAKE_SCOPE_VERSIONS:-}" ]] && requested_scope+=("--scope-versions=${_BAKE_SCOPE_VERSIONS}")
    [[ -n "${_BAKE_SCOPE_FLAVORS:-}" ]] && requested_scope+=("--scope-flavors=${_BAKE_SCOPE_FLAVORS}")
    [[ -n "${_BAKE_SCOPE:-}" ]] && requested_scope+=("--scope=${_BAKE_SCOPE}")
    [[ -n "${_BAKE_CONTAINER_SCOPES:-}" ]] && requested_scope+=("--container-scopes=${_BAKE_CONTAINER_SCOPES}")

    printf '%s' "${requested_scope[*]}"
}

# A non-empty per-container filter must name one of the containers the caller
# requested.  Otherwise the request would silently become pass-all for that
# filter, which is broader than the requested plan.
_assert_container_scope_filters_apply_to_requested() {
    local -a requested_containers=("$@")
    [[ -n "${_BAKE_CONTAINER_SCOPES:-}" ]] || return 0

    # The active keys below are read one record per line, and their filters are
    # carried through shell records. Reject record separators before either
    # transport so no scope value can impersonate another value.
    if ! jq -e '
        all(
            (to_entries[]
            | select((.value.versions // "") != "" or (.value.flavors // "") != "" or (.value.extensions // "") != ""));
            (.key | (contains("\n") | not) and (contains("\u001f") | not))
            and ([
                .value.versions // "",
                .value.flavors // "",
                .value.extensions // ""
            ] | all(.[]; (contains("\n") | not) and (contains("\u001f") | not)))
        )
    ' <<< "$_BAKE_CONTAINER_SCOPES" >/dev/null; then
        gha_error 'container-scope key or filter contains LF or U+001F; refusing record-oriented transport' >&2
        return 1
    fi

    local scoped_container requested_container matched
    while IFS= read -r scoped_container; do
        [[ -n "$scoped_container" ]] || continue
        matched=false
        for requested_container in "${requested_containers[@]}"; do
            if [[ "$scoped_container" == "$requested_container" ]]; then
                matched=true
                break
            fi
        done
        if [[ "$matched" == "false" ]]; then
            gha_error 'requested scope %s matched no Linux build cells for requested container(s): %s' \
                "$(_requested_scope_description)" "${requested_containers[*]}" >&2
            return 1
        fi
    done < <(jq -r '
        to_entries[]
        | select((.value.versions // "") != "" or (.value.flavors // "") != "" or (.value.extensions // "") != "")
        | .key
    ' <<< "$_BAKE_CONTAINER_SCOPES")
}

# Decode the matrix fields shared by scope preflight, dependency setup, and
# emission. Matrix output is external input. The decoder uses U+001F as a
# record delimiter, so reject its fields' record separators rather than let a
# value truncate or shift a later field.
_decode_build_matrix_cell() {
    local cell="$1"
    local decoded unsafe_fields

    if ! unsafe_fields=$(jq -r '
        if type == "object"
           and (.version | type) == "string"
           and ((.tag // "") | type) == "string"
           and ((.flavor // "") | type) == "string"
           and ((.variant // "") | type) == "string"
           and ((.os // "linux") | type) == "string"
           and ((.build_flavor // "") | type) == "string"
           and ((.dockerfile // "") | type) == "string"
        then [
            .version,
            (.tag // ""),
            (.flavor // ""),
            (.variant // ""),
            (.os // "linux"),
            (.build_flavor // ""),
            (.dockerfile // "")
        ] | any(.[]; contains("\n") or contains("\u001f"))
        else false
        end
    ' <<< "$cell" 2>/dev/null); then
        return 1
    fi
    if [[ "$unsafe_fields" == "true" ]]; then
        gha_error 'build matrix cell contains LF or U+001F; refusing record-oriented transport' >&2
        return 1
    fi

    if ! decoded=$(jq -er '
        if type != "object"
           or (.version | type) != "string"
           or ((.tag // "") | type) != "string"
           or ((.flavor // "") | type) != "string"
           or ((.variant // "") | type) != "string"
           or ((.os // "linux") | type) != "string"
           or ((.build_flavor // "") | type) != "string"
           or ((.dockerfile // "") | type) != "string"
        then error("invalid build matrix cell")
        else [
            .version,
            (.tag // ""),
            (.flavor // ""),
            (.variant // ""),
            (.os // "linux"),
            (.build_flavor // ""),
            (.dockerfile // ""),
            (if .is_default then "true" else "false" end),
            (if .is_latest_version then "true" else "false" end)
        ] | join("\u001f")
        end
    ' <<< "$cell" 2>/dev/null); then
        return 1
    fi

    IFS=$'\x1f' read -r _EC_cell_version _EC_cell_tag _EC_cell_flavor \
        _EC_cell_variant _EC_cell_os _EC_cell_build_flavor _EC_cell_dockerfile \
        _EC_cell_is_default _EC_cell_is_latest_version <<< "$decoded"
}

# A non-empty per-container versions/flavors filter must select a Linux cell
# for that requested container when it has Linux candidates. Otherwise,
# selection is aggregate across requested containers and refuses only if it
# selects no Linux cells. Already-empty and Windows-only matrices remain
# successful empty plans. A per-container entry overrides global
# versions/flavors for that container, while --scope applies to every
# container; empty and extensions-only entries do not narrow cells.
_assert_requested_scope_matches_cells() {
    local -a requested_containers=("$@")
    local matrix_cells=0
    local candidate_cells=0
    local selected_cells=0
    local -a empty_scoped_containers=()
    local c

    _scope_request_active || return 0
    _assert_container_scope_filters_apply_to_requested "${requested_containers[@]}" || return 1

    for c in "${requested_containers[@]}"; do
        local matrix="${_EC_all_matrix_json[$c]}"
        local has_scope="${_EC_scope_active[$c]:-false}"
        local has_per_container_scope=false
        if [[ -n "${_BAKE_CONTAINER_SCOPES:-}" ]]; then
            local jq_status
            if jq -e --arg c "$c" 'has($c)' <<< "$_BAKE_CONTAINER_SCOPES" >/dev/null && \
               jq -e --arg c "$c" \
                   '(.[$c].versions // "") != "" or (.[$c].flavors // "") != ""' \
                   <<< "$_BAKE_CONTAINER_SCOPES" >/dev/null; then
                has_per_container_scope=true
            else
                jq_status=$?
                [[ "$jq_status" -eq 1 ]] || {
                    gha_error 'could not determine whether a per-container scope applies to %s' "$c" >&2
                    exit "$jq_status"
                }
            fi
        fi

        local ncells
        if ! ncells=$(jq -er 'if type == "array" then length else error("not array") end' \
                <<< "$matrix" 2>/dev/null); then
            gha_error 'could not parse build matrix for %s while checking requested scope' "$c" >&2
            return 1
        fi
        local container_matrix_cells=0
        local container_candidate_cells=0
        local container_selected_cells=0
        matrix_cells=$((matrix_cells + ncells))
        container_matrix_cells=$((container_matrix_cells + ncells))
        local i
        for (( i=0; i<ncells; i++ )); do
            local cell
            if ! cell=$(jq -ce ".[$i]" <<< "$matrix" 2>/dev/null); then
                gha_error 'could not parse build matrix cell for %s while checking requested scope' "$c" >&2
                return 1 # parser-cell-json
            fi

            if ! _decode_build_matrix_cell "$cell"; then
                gha_error 'could not parse build matrix cell for %s while checking requested scope' "$c" >&2
                return 1 # parser-cell
            fi

            [[ "$_EC_cell_os" == "windows" ]] && continue
            candidate_cells=$((candidate_cells + 1))
            container_candidate_cells=$((container_candidate_cells + 1))

            if [[ "$has_scope" == "false" ]] || _cell_passes_scope "$c" "$cell"; then
                selected_cells=$((selected_cells + 1))
                container_selected_cells=$((container_selected_cells + 1))
            fi
        done

        # Per-container filters must not be allowed to disappear from a
        # multi-container plan just because a sibling selected cells.  Preserve
        # the established successful empty-plan cases for already-empty and
        # Windows-only matrices.
        if [[ "$has_per_container_scope" == "true" &&
              "$container_matrix_cells" -gt 0 &&
              "$container_candidate_cells" -gt 0 &&
              "$container_selected_cells" -eq 0 ]]; then
            empty_scoped_containers+=("$c")
        fi
    done

    if [[ ${#empty_scoped_containers[@]} -gt 0 ]]; then
        gha_error 'requested scope %s matched no Linux build cells for requested container(s): %s' \
            "$(_requested_scope_description)" "${empty_scoped_containers[*]}" >&2
        return 1
    fi

    if [[ "$selected_cells" -eq 0 ]]; then
        # These are distinct successful empty-plan states. Keep the guards
        # separate so each contract is independently mutation-tested.
        [[ "$matrix_cells" -eq 0 ]] && return 0
        [[ "$matrix_cells" -gt 0 && "$candidate_cells" -eq 0 ]] && return 0

        # Scope values and requested container names originate with the caller.
        # gha_error escapes CR/LF, legacy commands, control bytes, and bidi
        # controls before the runner can interpret this annotation.
        gha_error 'requested scope %s matched no Linux build cells for requested container(s): %s' \
            "$(_requested_scope_description)" "${requested_containers[*]}" >&2
        return 1
    fi
}

# _cell_passes_scope <container> <cell-json>
# Returns 0 if the cell passes the active bake scope filters. Per-container
# values remain JSON inside jq through comparison; they never cross a shell
# record transport. On a jq fault this exits the shell: every caller is a
# direct main-shell call (preflight, first-target discovery, bake and cells
# emission), so no command substitution can contain that termination.
_cell_passes_scope() {
    local container="$1"
    local cell="$2"
    local container_scopes="${_BAKE_CONTAINER_SCOPES:-}"
    [[ -n "$container_scopes" ]] || container_scopes='{}'

    local jq_status
    jq -e \
        --arg c "$container" \
        --arg global_versions "${_BAKE_SCOPE_VERSIONS:-}" \
        --arg global_flavors "${_BAKE_SCOPE_FLAVORS:-}" \
        --arg build_scope "${_BAKE_SCOPE:-}" \
        --argjson container_scopes "$container_scopes" "
            . as \$cell
            | (if \$container_scopes | has(\$c) then
                    \$container_scopes[\$c]
               else
                    {versions: \$global_versions, flavors: \$global_flavors}
               end) as \$filters
            | (if (\$filters.versions | type) == \"string\" then \$filters.versions | split(\",\") else [] end) as \$sv
            | (if (\$filters.flavors | type) == \"string\" then \$filters.flavors | split(\",\") else [] end) as \$sf
            | ([\$cell] | ${_CONTAINER_SCOPE_FILTER_JQ} | length == 1) as \$version_flavor_match
            | \$version_flavor_match and
              (\$build_scope == \"\" or
               (\$cell.variant // \"\" | contains(\$build_scope)) or
               (\$cell.os // \"\" | contains(\$build_scope)) or
               (\$cell.build_flavor // \"\" | contains(\$build_scope)) or
               (\$cell.flavor // \"\" | contains(\$build_scope)))
        " <<< "$cell" >/dev/null || {
        jq_status=$?
        [[ "$jq_status" -eq 1 ]] && return 1
        gha_error 'could not determine whether cell %s for container %s passes the requested scope' \
            "${_EC_cell_tag:-unknown}" "$container" >&2
        exit "$jq_status"
    }
}

# ---------------------------------------------------------------------------
# Dockerfile resolution for a build cell.
#
# Uses the matrix cell's .dockerfile field VERBATIM — never reconstruct it.
# list_build_matrix already encodes the correct path from variants.yaml.
#
# Fallback precedence when .dockerfile is empty (not set in variants.yaml):
#   1. web-shell with flavor → Dockerfile.<flavor>  (generator pre-step)
#   2. Everything else      → Dockerfile
# ---------------------------------------------------------------------------
_resolve_dockerfile() {
    local container="$1"
    local matrix_dockerfile="$2"
    local flavor="$3"
    # build_flavor kept for API compatibility; unused here.
    # shellcheck disable=SC2034
    local build_flavor="$4"

    # Use the matrix-provided dockerfile verbatim when non-empty.
    if [[ -n "$matrix_dockerfile" ]]; then
        printf '%s' "$matrix_dockerfile"
        return 0
    fi

    # Empty dockerfile field — apply conventional fallback.
    case "$container" in
        web-shell)
            if [[ -n "$flavor" ]]; then
                printf 'Dockerfile.%s' "$flavor"
            else
                printf 'Dockerfile'
            fi
            ;;
        *)
            printf 'Dockerfile'
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Build-args from config.yaml for a container.
# Delegates to helpers/build-args-utils.sh::build_args_json (canonical source).
# Returns a compact jq JSON object {"KEY":"VALUE",...}
#
# DEFECT 1 FIX: before returning, calls the canonical fail-closed validator
# _vbc_validate_build_args_config (helpers/validate-base-cache-schema.sh:266).
# It rejects: REMOTE_CR key, non-identifier keys, non-scalar values, and
# shell-unsafe values.  Keeps _assert_arg_key as belt-and-suspenders.
# ---------------------------------------------------------------------------
_config_build_args() {
    local container="$1"
    local container_dir="${PROJECT_ROOT}/${container}"
    local config="${container_dir}/config.yaml"
    [[ -f "$config" ]] || { printf '{}'; return 0; }

    local raw
    raw=$(build_args_json "$container_dir") || { printf '{}'; return 0; }

    # Canonical validator (fail-closed): rejects REMOTE_CR key, non-identifier
    # keys, non-scalar/shell-unsafe values.  Failure aborts generation.
    if ! _vbc_validate_build_args_config "$container" "$config"; then
        printf '::error::container %s: config.yaml build_args failed validation\n' "$container" >&2
        return 1
    fi

    # Belt-and-suspenders: also validate each key via the identifier regex.
    local keys
    keys=$(jq -r 'keys[]' <<< "$raw" 2>/dev/null) || { printf '%s' "$raw"; return 0; }
    local key
    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        _assert_arg_key "$key" || return 1
    done <<< "$keys"

    printf '%s' "$raw"
}

# ---------------------------------------------------------------------------
# Return the repository-relative Dockerfile source for a cells-mode build.
# A flavor-specific path that is generated from the container's Dockerfile is
# reported as that source template.  This deliberately does not materialize a
# template or inspect a FROM line.
# ---------------------------------------------------------------------------
_cell_dockerfile_source() {
    local container="$1" matrix_dockerfile="$2" flavor="$3" build_flavor="$4"
    local dockerfile
    dockerfile=$(_resolve_dockerfile "$container" "$matrix_dockerfile" "$flavor" "$build_flavor")
    if [[ -f "${PROJECT_ROOT}/${container}/${dockerfile}" ]]; then
        printf '%s' "$dockerfile"
    else
        printf '%s' 'Dockerfile'
    fi
}

# ---------------------------------------------------------------------------
# Substitute a declared config.yaml base reference from a cell's build args.
# This is intentionally a single pass: nested expansions remain unresolved.
# Match Docker parameter expansion: `:-` uses its default for unset or empty
# arguments, while `-` uses it only when the argument is unset.
# ---------------------------------------------------------------------------
_substitute_declared_base_ref() {
    local declared_ref="$1" args_json="$2"
    jq -ern --arg ref "$declared_ref" --argjson args "$args_json" '
      $ref
      | gsub("\\$\\{(?<name>[A-Za-z_][A-Za-z0-9_]*)(?<operator>:-|-)(?<default>[^{}]*)\\}";
          . as $capture
          | if $capture.operator == ":-" then
              if ($args | has($capture.name)) and ($args[$capture.name] != "")
              then $args[$capture.name] else $capture.default end
            else
              if $args | has($capture.name) then $args[$capture.name] else $capture.default end
            end)
      | gsub("\\$\\{(?<name>[A-Za-z_][A-Za-z0-9_]*)\\}";
          . as $capture
          | if $args | has($capture.name) then $args[$capture.name] else "${\($capture.name)}" end)
      | gsub("\\$(?<name>[A-Za-z_][A-Za-z0-9_]*)";
          . as $capture
          | if $args | has($capture.name) then $args[$capture.name] else "$\($capture.name)" end)
    '
}

_declared_base_ref_has_tag() {
    local ref="$1"
    [[ "${ref##*/}" == *:* ]]
}

# Project container image names are a single path component below the owner.
# Keep registry namespaces such as ghcr.io/<owner>/library/<image> external,
# even when a namespace happens to share a container name.
_declared_base_ref_has_nested_image_path() {
    local ref="$1"
    [[ "$ref" =~ ^(ghcr\.io|hub\.docker\.io|docker\.io)/[^/]+/[^/]+/ ]]
}

# ---------------------------------------------------------------------------
# Whether a reference to an internal container must be left to the registry
# because it names another image than the selected bake target: ":latest" or no tag
# when that target is an older version, and any other tag or a digest when it is not
# the tag of that target. A reference that still holds a variable is not compared.
# Bake contexts and --cells base identities both use this decision.
# ---------------------------------------------------------------------------
_ref_excludes_selected_target() {
    local container="$1" name="${2##*/}"
    [[ "$name" != *'$'* ]] || return 1
    [[ "$name" == *:* ]] || name+=":latest"
    if [[ "$name" == *:latest ]]; then
        [[ "${_EC_first_target_is_latest[$container]:-true}" != "true" ]]
    else
        [[ "${name#*:}" != "${_EC_first_target_tag[$container]:-${name#*:}}" ]]
    fi
}

# ---------------------------------------------------------------------------
# Return the lineage supplier object for the selected bake target of an
# internal container.  --cells is architecture-independent, so platform is
# deliberately absent; the lineage writer adds it for its per-platform record.
# ---------------------------------------------------------------------------
_declared_base_supplier() {
    local supplier_container="$1" textual_ref="$2"
    local supplier_target_id="${_EC_first_target_per_container[$supplier_container]:-}"
    [[ -n "$supplier_target_id" ]] || {
        printf 'ERROR: no selected bake target for declared base supplier %s\n' "$supplier_container" >&2
        return 1
    }

    local matrix="${_EC_all_matrix_json[$supplier_container]:-}" cell i ncells
    [[ -n "$matrix" ]] || return 1
    ncells=$(jq 'length' <<< "$matrix") || return 1
    for (( i=0; i<ncells; i++ )); do
        cell=$(jq -ce ".[$i]" <<< "$matrix" 2>/dev/null) || return 1
        _decode_build_matrix_cell "$cell" || return 1
        [[ "$_EC_cell_os" != "windows" ]] || continue
        if [[ "${_EC_scope_active[$supplier_container]:-false}" == "true" ]] && \
                ! _cell_passes_scope "$supplier_container" "$cell"; then
            continue
        fi

        local candidate_target_id
        if [[ -z "$_EC_cell_variant" ]]; then
            candidate_target_id="$(_target_id "${supplier_container}_${_EC_cell_tag}")"
        else
            candidate_target_id="$(_target_id "${supplier_container}_${_EC_cell_version}_${_EC_cell_variant}")"
        fi
        [[ "$candidate_target_id" == "$supplier_target_id" ]] || continue

        local supplier_version base_sfx
        base_sfx=$(base_suffix "${PROJECT_ROOT}/${supplier_container}" 2>/dev/null || true)
        supplier_version="${_EC_cell_version}${base_sfx}"
        jq -cn \
            --arg container "$supplier_container" \
            --arg version "$supplier_version" \
            --arg flavor "$_EC_cell_flavor" \
            --arg textual_ref "$textual_ref" \
            --arg bake_target_id "$supplier_target_id" \
            '{container:$container, version:$version, flavor:$flavor,
              textual_ref:$textual_ref, bake_target_id:$bake_target_id}'
        return 0
    done

    printf 'ERROR: selected bake target %s for declared base supplier %s was not found\n' \
        "$supplier_target_id" "$supplier_container" >&2
    return 1
}

# ---------------------------------------------------------------------------
# Return a cell's declared config.yaml base identity.  This function reads only
# config.yaml for the declaration; its build_args input is computed by the
# caller using the canonical per-cell calculation.
# ---------------------------------------------------------------------------
_declared_base_identity() {
    local container="$1" flavor="$2" args_json="$3"
    local config="${PROJECT_ROOT}/${container}/config.yaml" declared_ref
    [[ -f "$config" ]] || { jq -cn '{kind:"not_evaluated"}'; return 0; }

    if ! declared_ref=$(base_flavor="$flavor" yq -er \
            '(.distros // {})[strenv(base_flavor)].base_image // .base_image // ""' \
            "$config" 2>/dev/null); then
        printf 'ERROR: could not read declared base image from %s\n' "$config" >&2
        return 1
    fi
    [[ -n "$declared_ref" ]] || { jq -cn '{kind:"not_evaluated"}'; return 0; }

    local substituted_ref
    substituted_ref=$(_substitute_declared_base_ref "$declared_ref" "$args_json") || return 1
    if [[ -z "$substituted_ref" || "$substituted_ref" == *'$'* ]]; then
        jq -cn --arg ref "$declared_ref" '{kind:"unresolved",ref:$ref}'
        return 0
    fi
    if [[ "$substituted_ref" == "scratch" ]]; then
        jq -cn '{kind:"no_external_base"}'
        return 0
    fi
    # Docker defaults every concrete tagless image reference to latest. A bare
    # reference means Docker Hub; declarations that mean this repository's
    # mirror must include ${REMOTE_CR}/library/ explicitly.
    if ! _declared_base_ref_has_tag "$substituted_ref"; then
        substituted_ref="${substituted_ref}:latest"
    fi

    local valid_containers internal_container rc
    valid_containers=$(_depgraph_valid_containers) || {
        printf 'ERROR: could not enumerate containers while classifying declared base for %s\n' "$container" >&2
        return 1
    }
    if internal_container=$(_depgraph_is_internal_ref "$substituted_ref" "$valid_containers"); then
        :
    else
        rc=$?
        if [[ "$rc" -eq 2 ]]; then
            gha_error 'could not resolve project owner while classifying declared base reference %s for %s' \
                "$substituted_ref" "$container" >&2
        fi
        return "$rc"
    fi

    if _declared_base_ref_has_nested_image_path "$substituted_ref"; then
        internal_container=""
    fi

    if [[ -n "$internal_container" ]] && \
            ! _ref_excludes_selected_target "$internal_container" "$substituted_ref"; then
        local supplier
        supplier=$(_declared_base_supplier "$internal_container" "$substituted_ref") || return 1
        jq -cn --argjson supplier "$supplier" '{kind:"sibling_target",supplier:$supplier}'
    else
        if ! _is_fleet_external_ref "$substituted_ref"; then
            gha_error 'bake cell %s (flavor %s) declares unsupported external base reference %s; declare a tagged image reference (tag@sha256 is supported, digest-only is not)' \
                "$container" "${flavor:-default}" "$substituted_ref" >&2
            return 1
        fi
        jq -cn --arg ref "$substituted_ref" '{kind:"external",ref:$ref}'
    fi
}

# ---------------------------------------------------------------------------
# Materialize a template Dockerfile IN MEMORY for a given build cell.
#
# DEFECT 2 FIX: template Dockerfiles (those containing @@MARKER@@ patterns)
# are expanded via the container's own generate-dockerfile.sh to a string,
# then emitted as dockerfile-inline in the bake target — no file is written.
#
# Args: <container> <template_path_rel_to_container> <flavor> <version> <build_flavor>
# Returns: 0 and prints expanded content on stdout
#          non-0 on generator failure or remaining @@ markers after expansion
# ---------------------------------------------------------------------------
_materialize_dockerfile() {
    local container="$1"
    local template_rel="$2"    # relative to container dir (e.g. "Dockerfile.linux")
    local flavor="$3"
    local version="$4"
    local build_flavor="$5"

    local generator="${PROJECT_ROOT}/${container}/generate-dockerfile.sh"

    if [[ ! -x "$generator" ]]; then
        printf 'ERROR: template container %s has no generate-dockerfile.sh\n' "$container" >&2
        return 1
    fi

    local content
    # Convention from build-container.sh L505:
    #   "$PROJECT_ROOT/$container/generate-dockerfile.sh" "$dockerfile" "${flavor:-}" "$version" "${build_flavor:-}"
    # Run from the container's own directory so that relative template paths
    # (e.g. "Dockerfile") resolve correctly inside expand_template().
    # Both github-runner (4-arg via parse_generator_args) and web-shell (3-arg)
    # accept this 4-arg call; extra args are safely ignored.
    # The generator's stderr is kept and replayed on failure. Discarding it left
    # "generate-dockerfile.sh failed" as the whole of the diagnosis, which is a
    # message that says a thing happened and nothing about why — four wrong
    # hypotheses' worth of guessing before anyone reads the generator's own words.
    local _gen_err
    _gen_err=$(mktemp) || return 1
    content=$(cd "${PROJECT_ROOT}/${container}" && \
        "${generator}" "$template_rel" "${flavor:-}" "$version" "${build_flavor:-}" 2>"$_gen_err")
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        printf 'ERROR: generate-dockerfile.sh failed for %s (flavor=%s version=%s build_flavor=%s)\n' \
            "$container" "$flavor" "$version" "$build_flavor" >&2
        printf -- '--- generator stderr ---\n' >&2
        tail -c 4000 "$_gen_err" >&2
        printf -- '------------------------\n' >&2
        rm -f "$_gen_err"
        return 1
    fi
    rm -f "$_gen_err"

    # Verify no @@ markers remain after expansion.
    if grep -qE '@@[A-Z_]+@@' <<< "$content" 2>/dev/null; then
        printf 'ERROR: unexpanded @@ markers remain in generated Dockerfile for %s (flavor=%s)\n' \
            "$container" "$flavor" >&2
        return 1
    fi

    printf '%s' "$content"
}

# ---------------------------------------------------------------------------
# Returns 0 if the Dockerfile declares "ARG <name>" (no default, any spacing).
# Args: <arg_name> <df_content_or_path> <is_inline>
#   is_inline=1 → second arg is inline Dockerfile content
#   is_inline=0 → second arg is an absolute path to the Dockerfile
# Returns 1 (false) when df is empty or the file is missing.
# ---------------------------------------------------------------------------
_df_declares_arg() {
    local arg_name="$1" df="$2" is_inline="${3:-0}"
    [[ -n "$df" ]] || return 1
    local re="^ARG[[:space:]]+${arg_name}([[:space:]=]|\$)"
    if [[ "$is_inline" == "1" ]]; then
        grep -qE "$re" <<< "$df" 2>/dev/null
    else
        [[ -f "$df" ]] && grep -qE "$re" "$df" 2>/dev/null
    fi
}

# ---------------------------------------------------------------------------
# Compute the complete build-args JSON object for one build cell.
# Replicates helpers/build-args-utils.sh::prepare_build_args, except OS_UPDATES_DATE,
# which only the bake document receives (see _on_cell_bake):
#
#   1. config.yaml build_args entries (base layer)
#   2. VERSION=<version>
#   3. MAJOR_VERSION=<leading-integer> (when extractable)
#   4. UPSTREAM_VERSION=<upstream>     (when version.sh --upstream succeeds
#                                       AND its output differs from version)
#   5. FLAVOR=<effective_build_flavor> (when non-empty; effective_build_flavor
#                                       is build_flavor || flavor, mirroring
#                                       build_container's "$6:-$4" fallback)
#   6. REMOTE_CR=<concrete>            (resolved once from env at generation time)
#   7. NPROC="${NPROC}"               (bake variable, only when Dockerfile
#                                       declares ARG NPROC; see DEFECT 3 FIX)
#
# Args: <container> <version> <flavor> <build_flavor> <config_args_json>
#       <dockerfile_content_or_path>  <is_inline>
#   is_inline=1 → dockerfile_content_or_path is the full content (string)
#   is_inline=0 → dockerfile_content_or_path is an absolute path to the file
# Output: compact JSON {"KEY":"VALUE",...}
# ---------------------------------------------------------------------------
_compute_cell_build_args() {
    local container="$1"
    local version="$2"
    local flavor="$3"
    local build_flavor="$4"
    local config_args="$5"     # pre-computed _config_build_args output
    local df_content_or_path="${6:-}"
    local is_inline="${7:-0}"

    # Start from config.yaml build_args; overlay computed args so VERSION etc.
    # always win over any accidental config key collision.
    local args
    args="$config_args"

    # 2. VERSION — mirror the non-bake build's base_image_version
    #    (build-container.sh: "${major_version}${base_suffix}"). postgres declares
    #    base_suffix "-alpine", and its Dockerfile does FROM library/postgres:${VERSION},
    #    so VERSION must carry the suffix ("18" -> "18-alpine") or the bake build would
    #    pull the Debian base and publish *-alpine tags backed by the wrong distro.
    #    base_suffix is empty for every container except postgres today, so this is a
    #    no-op for the rest of the fleet.
    local _base_sfx
    _base_sfx=$(base_suffix "${PROJECT_ROOT}/${container}" 2>/dev/null || echo "")
    args=$(jq -cn --argjson base "$args" --arg v "${version}${_base_sfx}" '$base + {VERSION: $v}')

    # 3. MAJOR_VERSION (leading integer: "18" from "18-alpine", "2" from "2.334.0")
    local major
    major=$(printf '%s' "$version" | grep -oE '^[0-9]+' | head -1 || true)
    if [[ -n "$major" ]]; then
        args=$(jq -cn --argjson base "$args" --arg m "$major" '$base + {MAJOR_VERSION: $m}')
    fi

    # 4. UPSTREAM_VERSION — derived DETERMINISTICALLY from the selected cell tag
    #    ($version) by stripping the tag suffix returned by version.sh --tag-suffix.
    #    Never a live upstream query: a live query can drift past the pinned tag
    #    (build a newer source under an older tag → silent wrong-version) or fail.
    #    Emit only when: upstream is non-empty AND differs from version AND the
    #    Dockerfile declares ARG UPSTREAM_VERSION (avoids unused build-arg warnings
    #    and keeps parity with the matrix path, which only passes what the Dockerfile
    #    consumes — same rationale as NPROC in STEP 7 below).
    local upstream
    upstream=$(derive_upstream_version "${PROJECT_ROOT}/${container}" "$version" 2>/dev/null || true)
    if [[ -n "$upstream" && "$upstream" != "$version" ]] && \
           _df_declares_arg "UPSTREAM_VERSION" "$df_content_or_path" "$is_inline"; then
        args=$(jq -cn --argjson base "$args" --arg u "$upstream" \
            '$base + {UPSTREAM_VERSION: $u}')
    fi

    # 4b. ARTIFACT_URL / ARTIFACT_SIGNATURE_URL — config.yaml `artifact_url`
    #    resolved for this cell's frozen tag (same derivation as STEP 4 and as
    #    the monitor). Emitted unconditionally when declared, exactly like
    #    prepare_build_args, so both paths hand the Dockerfile the same URLs.
    local artifact_lines artifact_rc=0 artifact_line
    artifact_lines=$(artifact_build_args "${PROJECT_ROOT}/${container}" "$version") || artifact_rc=$?
    if [[ "$artifact_rc" -ne 0 ]]; then
        printf 'ERROR: %s: artifact_url cannot be resolved for %q (rc=%s)\n' \
            "$container" "$version" "$artifact_rc" >&2
        return 1
    fi
    while IFS= read -r artifact_line; do
        [[ -n "$artifact_line" ]] || continue
        args=$(jq -cn --argjson base "$args" --arg k "${artifact_line%%=*}" --arg v "${artifact_line#*=}" \
            '$base + {($k): $v}')
    done <<< "$artifact_lines"

    # 5. FLAVOR — explicit build_flavor takes priority, else fall back to flavor.
    #    Mirrors build_container parameter default: local build_flavor="${6:-$flavor}".
    local effective_flavor="${build_flavor:-$flavor}"
    if [[ -n "$effective_flavor" ]]; then
        args=$(jq -cn --argjson base "$args" --arg f "$effective_flavor" \
            '$base + {FLAVOR: $f}')
    fi

    # 6. REMOTE_CR — concrete generation-time value (resolved once from env at startup).
    #    Using a concrete value (not a bake variable token) ensures args.REMOTE_CR and
    #    the contexts key always match, regardless of any bake-time override.
    args=$(jq -cn --argjson base "$args" --arg rcr "$_BAKE_REMOTE_CR" '$base + {REMOTE_CR: $rcr}')

    # 7. NPROC (DEFECT 3 FIX) — inject only when the Dockerfile declares ARG NPROC.
    #    Avoids Docker "unused build-arg" warnings for containers that don't use it.
    #    The NPROC bake variable is declared in the document header (default "1");
    #    CI sets NPROC env var for parallel builds.
    #    NOTE: CUSTOM_BUILD_ARGS are an R3 concern — applied via `bake --set "*.args.KEY=VAL"`
    #    at the merge-job layer, never embedded in this generated document.
    if _df_declares_arg "NPROC" "$df_content_or_path" "$is_inline"; then
        args=$(jq -cn --argjson base "$args" '$base + {NPROC: "${NPROC}"}')
    fi

    printf '%s' "$args"
}

# ---------------------------------------------------------------------------
# Resolve the base image reference that a specific build cell's Dockerfile
# uses at runtime, after substituting ARG defaults and build_args.
#
# Important constraints:
#   - "${REMOTE_CR}" is a declared bake variable — never substitute it.
#     Leave the literal string "${REMOTE_CR}" so bake resolves it at print time.
#   - For unresolved "${KEY}" where KEY is an ARG with a known default from the
#     Dockerfile or config, substitute that default.
#
# DEFECT 2 FIX: for template cells (is_inline=1), the FROM is extracted from
# the in-memory materialized content, not a file.  Non-template cells unchanged.
#
# Args: <container> <dockerfile_or_content> <flavor> <config> <is_inline>
#   is_inline=1 → 2nd arg is the full materialized content
#   is_inline=0 → 2nd arg is the Dockerfile path relative to container dir
# Returns the resolved FROM string on stdout, or empty if undeterminable.
# ---------------------------------------------------------------------------
_resolve_cell_base_ref() {
    local container="$1"
    local df_or_content="$2"   # path (relative to container) OR content string
    local flavor="$3"
    local config="${4:-${PROJECT_ROOT}/${container}/config.yaml}"
    local is_inline="${5:-0}"

    # Apply variable substitutions to a ref string.
    # REMOTE_CR is excluded here — it is already substituted concretely via
    # _BAKE_REMOTE_CR after this function returns (see callers below).
    _subst_args() {
        local ref="$1"
        local entries="$2"
        local k v
        while IFS=$'\t' read -r k v; do
            [[ -n "$k" ]] || continue
            [[ "$k" == "REMOTE_CR" ]] && continue   # handled separately below
            ref="${ref//\$\{${k}\}/${v}}"
            ref="${ref//\$${k}/${v}}"
        done <<< "$entries"
        printf '%s' "$ref"
    }

    local df_text=""

    if [[ "$is_inline" == "1" ]]; then
        # Template cell: content is already in memory
        df_text="$df_or_content"
    else
        # Committed file cell.
        # F3: _on_cell_bake passes an ABSOLUTE path; guard against double-prefixing.
        local abs_dockerfile
        if [[ "$df_or_content" == /* && -f "$df_or_content" ]]; then
            abs_dockerfile="$df_or_content"
        else
            abs_dockerfile="${PROJECT_ROOT}/${container}/${df_or_content}"
        fi
        [[ -f "$abs_dockerfile" ]] || { printf ''; return 0; }
        df_text=$(< "$abs_dockerfile")
    fi

    if [[ -n "$df_text" ]]; then
        # Collect ARG KEY=default lines before the first FROM
        local arg_entries=""
        local line
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*FROM[[:space:]] ]]; then break; fi
            # ARG KEY=value  or  ARG KEY="value"
            if [[ "$line" =~ ^[[:space:]]*ARG[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
                local akey="${BASH_REMATCH[1]}"
                local aval="${BASH_REMATCH[2]}"
                aval="${aval%\"}" ; aval="${aval#\"}"
                aval="${aval%\'}" ; aval="${aval#\'}"
                arg_entries="${arg_entries}${akey}"$'\t'"${aval}"$'\n'
            fi
        done <<< "$df_text"

        # Extract first non-AS FROM line
        local from_line
        from_line=$(grep -m1 -E '^FROM ' <<< "$df_text") || from_line=""
        local raw_ref
        raw_ref=$(awk '{print $2}' <<< "$from_line") || raw_ref=""
        [[ -z "$raw_ref" ]] && { printf ''; return 0; }

        # Substitute ARG defaults first, then build_args (build_args override)
        local resolved="$raw_ref"
        resolved=$(_subst_args "$resolved" "$arg_entries")

        if [[ -f "$config" ]]; then
            local build_entries
            build_entries=$(yq e '.build_args // {} | to_entries | .[] | .key + "\t" + .value' \
                "$config" 2>/dev/null) || build_entries=""
            resolved=$(_subst_args "$resolved" "$build_entries")
        fi

        # Concretise the REMOTE_CR token so the contexts key is a concrete registry
        # ref (e.g. ghcr.io/oorabona/debian:trixie) that bake can match against the
        # target's resolved FROM without relying on variable interpolation in map keys.
        resolved="${resolved//\$\{REMOTE_CR\}/${_BAKE_REMOTE_CR}}"
        resolved="${resolved//\$REMOTE_CR/${_BAKE_REMOTE_CR}}"

        printf '%s' "$resolved"
        return 0
    fi

    # df_text is empty (file not found for non-inline path) —
    # infer base ref from config.yaml + dep knowledge (web-shell fallback).
    [[ -n "$flavor" && -f "$config" ]] || { printf ''; return 0; }

    local distro_base
    distro_base=$(yq e ".distros.${flavor}.base_image // \"\"" "$config" 2>/dev/null) || distro_base=""
    [[ -z "$distro_base" ]] && { printf ''; return 0; }

    # Strip bash default-value syntax ${VAR:-fallback} → keep fallback
    local resolved="$distro_base"
    if [[ "$resolved" =~ ^\$\{[A-Za-z_][A-Za-z0-9_]*:-([^}]+)\}$ ]]; then
        resolved="${BASH_REMATCH[1]}"
    fi

    # Substitute build_args (skip REMOTE_CR as above)
    local build_entries
    build_entries=$(yq e '.build_args // {} | to_entries | .[] | .key + "\t" + .value' \
        "$config" 2>/dev/null) || build_entries=""
    resolved=$(_subst_args "$resolved" "$build_entries")

    # Any remaining "${KEY}" pattern: try reading the ARG default from the
    # master template Dockerfile.
    if [[ "$resolved" == *"\${"* ]]; then
        local template="${PROJECT_ROOT}/${container}/Dockerfile"
        if [[ -f "$template" ]]; then
            local tline targ_entries=""
            while IFS= read -r tline; do
                if [[ "$tline" =~ ^[[:space:]]*ARG[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)=(.+)$ ]]; then
                    local tkey="${BASH_REMATCH[1]}"
                    local tval="${BASH_REMATCH[2]}"
                    tval="${tval%\"}" ; tval="${tval#\"}"
                    targ_entries="${targ_entries}${tkey}"$'\t'"${tval}"$'\n'
                fi
            done < "$template"
            resolved=$(_subst_args "$resolved" "$targ_entries")
        fi
    fi

    # Last-resort: if an unresolved "${KEY}" still remains in the ref, check if
    # the dep container name appears in the ref (e.g. "debian" in
    # "ghcr.io/oorabona/debian:${DEBIAN_TAG}").  If so, resolve the tag
    # portion from the dep container's first entry in its variants.yaml.
    if [[ "$resolved" == *"\${"* ]]; then
        local dep_containers_space
        if ! dep_containers_space="$(_depgraph_get_deps "$container")"; then
            printf '::error::dependency-graph resolution failed for %s — refusing to emit an incomplete bake graph (would drop required internal base contexts)\n' \
                "$container" >&2
            return 1
        fi
        local dep2
        for dep2 in ${dep_containers_space}; do
            if [[ "$resolved" == *"/${dep2}:"* ]]; then
                local dep_first_tag
                dep_first_tag=$(yq e '.versions[0].tag // ""' \
                    "${PROJECT_ROOT}/${dep2}/variants.yaml" 2>/dev/null) || dep_first_tag=""
                if [[ -n "$dep_first_tag" ]]; then
                    resolved=$(printf '%s' "$resolved" | \
                        sed "s|/${dep2}:\\\${[^}]*}|/${dep2}:${dep_first_tag}|g")
                fi
            fi
        done
    fi

    # Concretise REMOTE_CR token in the fallback path as well.
    resolved="${resolved//\$\{REMOTE_CR\}/${_BAKE_REMOTE_CR}}"
    resolved="${resolved//\$REMOTE_CR/${_BAKE_REMOTE_CR}}"

    printf '%s' "$resolved"
}

# ---------------------------------------------------------------------------
# Contexts entry for a specific build cell.
#
# Resolves the cell's actual FROM base ref, checks if it references a
# project-internal dep, and if so produces:
#   { "<FROM-resolved-ref>": "target:<dep-target-id>" }
#
# BuildKit drops ":latest" from the FROM ref before it looks up the context, and
# bake passes the key unchanged. A key that ends in ":latest" is never found, and
# the image is pulled from the registry instead. Other tags are kept.
#
# DEFECT 2 FIX: passes is_inline through to _resolve_cell_base_ref so that
# template cells' FROM is extracted from in-memory content.
# ---------------------------------------------------------------------------
_contexts_for_cell() {
    local container="$1"
    local df_or_content="$2"   # path (relative to container) OR content string
    local flavor="$3"
    local dep_target_ids_json="$4"
    local is_inline="${5:-0}"

    local deps
    if ! deps="$(_depgraph_get_deps "$container")"; then
        printf '::error::dependency-graph resolution failed for %s — refusing to emit an incomplete bake graph (would drop required internal base contexts)\n' \
            "$container" >&2
        return 1
    fi
    [[ -z "$deps" ]] && { printf '{}'; return 0; }

    local base_ref
    base_ref=$(_resolve_cell_base_ref "$container" "$df_or_content" "$flavor" \
        "${PROJECT_ROOT}/${container}/config.yaml" "$is_inline") || base_ref=""
    [[ -z "$base_ref" ]] && { printf '{}'; return 0; }

    local ctx='{}'
    local dep
    for dep in ${deps}; do
        # Check if the resolved base_ref references this dep
        if [[ "$base_ref" == *"/${dep}:"* || "$base_ref" == *"/${dep}" ]]; then
            local dep_target_id
            dep_target_id=$(jq -r --arg d "$dep" '.[$d] // ""' <<< "$dep_target_ids_json") || dep_target_id=""
            [[ -n "$dep_target_id" ]] || continue
            if _ref_excludes_selected_target "$dep" "$base_ref"; then
                continue
            fi
            ctx=$(jq -cn --argjson base "$ctx" --arg k "${base_ref%:latest}" \
                --arg v "target:${dep_target_id}" '$base + {($k): $v}')
        fi
    done

    printf '%s' "$ctx"
}

# ---------------------------------------------------------------------------
# _validate_internal_dependency_base_refs <targets_json> <dep_target_ids_json>
#
# A dependency has exactly one selected bake target per generated document.
# Therefore every cell of a consumer that uses that dependency must use the
# same resolved FROM ref. This is a deliberate conservative policy: contexts
# can map both refs to the selected target, but the generator cannot tell
# whether two refs name the same image, so it refuses rather than guess which
# one the cell meant. Make the refs identical to use the selected target.
# Validate emitted contexts (not every cell): cells with an external base have
# no internal context and are deliberately ignored.
# ---------------------------------------------------------------------------
_validate_internal_dependency_base_refs() {
    local targets_json="$1"
    local dep_target_ids_json="$2"
    local conflicts

    conflicts=$(jq -r --argjson dep_targets "$dep_target_ids_json" '
        ($dep_targets | to_entries | map({key: .value, value: .key}) | from_entries) as $dep_for_target
        | [
            to_entries[]
            | .value as $target
            | ($target.contexts // {})
            | to_entries[]
            | select(.value | type == "string" and startswith("target:"))
            | (.value | sub("^target:"; "")) as $dep_target
            | $dep_for_target[$dep_target] as $dep
            | select($dep != null)
            | {container: $target.context, dependency: $dep, base_ref: .key}
          ]
        | group_by([.container, .dependency])[]
        | (map(.base_ref) | unique) as $refs
        | select($refs | length > 1)
        | "\(.[0].container)\t\(.[0].dependency)\t\($refs | join(", "))"
    ' <<< "$targets_json") || return 1

    if [[ -n "$conflicts" ]]; then
        local container dependency refs
        while IFS=$'\t' read -r container dependency refs; do
            [[ -n "$container" ]] || continue
            printf '::error::bake: %s references internal dependency %s through different base refs: %s — conservative policy refuses to guess whether they name the same image; make the refs identical\n' \
                "$container" "$dependency" "$refs" >&2
        done <<< "$conflicts"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Shared validation + closure builder — common preamble for both modes.
#
# Sets shell variables (in caller's scope via eval-free pattern):
#   _EC_CLOSURE_CONTAINERS  — nameref or positional array not available in bash 4
#   We use a global-ish approach: caller passes arrays by reference via
#   _enumerate_cells_init which populates three associative arrays in the
#   caller's scope:
#     _EC_all_matrix_json[container]        — list_build_matrix JSON array
#     _EC_first_target_per_container[c]     — first target ID (for dep-contexts)
#     _EC_first_target_is_latest[c]         — whether that target is the latest version
#     _EC_first_target_tag[c]               — the tag of that target
#   and one indexed array:
#     _EC_closure_containers[...]           — topological order
#
# Args: requested_containers[@]
# ---------------------------------------------------------------------------
_enumerate_cells_init() {
    local -a requested_containers=("$@")

    local -A _requested_set=()
    local _rc
    for _rc in "${requested_containers[@]}"; do
        _requested_set["$_rc"]=1
    done

    # Validate each requested container against ./make list
    local all_containers_newline
    if ! all_containers_newline="$(_list_all_containers)"; then
        printf 'ERROR: cannot enumerate valid containers\n' >&2
        return 1
    fi

    local c
    for c in "${requested_containers[@]}"; do
        if ! grep -qxF -- "$c" <<< "$all_containers_newline"; then
            printf 'ERROR: unknown container %q — not in ./make list\n' "$c" >&2
            printf 'Valid containers:\n%s\n' "$all_containers_newline" >&2
            return 1
        fi
    done

    # Determine containers to process: retain the complete closure in this
    # process. Command substitution preserves an explicit producer failure.
    local closure_newline
    if ! closure_newline="$(_expand_closure "${requested_containers[@]}")"; then
        return 1
    fi

    _EC_closure_containers=()
    while IFS= read -r c || [[ -n "$c" ]]; do
        if [[ -n "$c" ]]; then
            _EC_closure_containers+=("$c")
        fi
    done <<< "$closure_newline"

    # Matrix enumeration + first-target-per-container for dep-context lookup
    # F4: use the caller-supplied include_all_retained flag (default false = latest-only).
    local _ec_all_retained="${_BAKE_INCLUDE_ALL_RETAINED:-false}"
    for c in "${_EC_closure_containers[@]}"; do
        local matrix
        if ! matrix=$(list_build_matrix "./${c}" "" "$_ec_all_retained" 2>/dev/null); then
            printf 'ERROR: list_build_matrix failed for %q\n' "$c" >&2
            return 1
        fi
        if ! jq -e 'if type == "array" then true else error("not array") end' \
                <<< "$matrix" >/dev/null 2>&1; then
            printf 'ERROR: list_build_matrix for %q returned non-array JSON\n' "$c" >&2
            return 1
        fi
        _EC_all_matrix_json[$c]="$matrix"

        # Decide scope activity once for every requested container. The jq
        # status distinguishes pass-all (1) from a malformed scope input (>1),
        # so a failed parse can never silently become an inactive scope.
        local scope_active=false scope_status
        if [[ -n "${_requested_set[$c]+set}" ]]; then
            if _scope_filters_active_for_container "$c"; then
                scope_active=true
            else
                scope_status=$?
                if [[ "$scope_status" -ne 1 ]]; then
                    return "$scope_status"
                fi
            fi
        fi
        _EC_scope_active[$c]="$scope_active"

        local first_entry
        if [[ "${_EC_scope_active[$c]}" == "true" ]]; then
            first_entry=""
            local _first_ncells
            _first_ncells=$(jq 'length' <<< "$matrix")
            local _first_i
            for (( _first_i=0; _first_i<_first_ncells; _first_i++ )); do
                local _first_cell
                if ! _first_cell=$(jq -ce ".[$_first_i]" <<< "$matrix" 2>/dev/null) || \
                   ! _decode_build_matrix_cell "$_first_cell"; then
                    gha_error 'could not parse build matrix cell for %s while checking requested scope' "$c" >&2
                    return 1
                fi

                if [[ "$_EC_cell_os" == "windows" ]]; then
                    continue
                fi
                if _cell_passes_scope "$c" "$_first_cell"; then
                    first_entry="$_first_cell"
                    break
                fi
            done
        else
            first_entry=$(jq -c 'first(.[] | select(.is_latest_version == true)) // .[0]' \
                <<< "$matrix" 2>/dev/null) || first_entry=""
        fi
        if [[ -n "$first_entry" && "$first_entry" != "null" ]]; then
            if ! _decode_build_matrix_cell "$first_entry"; then
                gha_error 'could not parse build matrix cell for %s' "$c" >&2
                return 1
            fi

            local ftid
            if [[ -z "$_EC_cell_variant" ]]; then
                ftid="$(_target_id "${c}_${_EC_cell_tag}")"
            else
                ftid="$(_target_id "${c}_${_EC_cell_version}_${_EC_cell_variant}")"
            fi
            _EC_first_target_per_container[$c]="$ftid"
            _EC_first_target_is_latest[$c]="$_EC_cell_is_latest_version"
            _EC_first_target_tag[$c]="$_EC_cell_tag"
        fi
    done
}

# ---------------------------------------------------------------------------
# Bake-mode cell handler — accumulates each decoded Linux cell into the
# caller-scope variables:
#   targets_json, container_target_lists[c]
# ---------------------------------------------------------------------------
_on_cell_bake() {
    local c="$1"
    local cell="$2"
    local dep_target_ids_json="$3"
    local config_args="$4"
    local version="$5"
    local variant="$6"
    local tag="$7"
    local flavor="$8"
    local build_flavor="$9"
    local cell_dockerfile="${10}"

    # Compute target ID
    local tid
    if [[ -z "$variant" ]]; then
        tid="$(_target_id "${c}_${tag}")"
    else
        tid="$(_target_id "${c}_${version}_${variant}")"
    fi
    _assert_id "$tid" "target ID for ${c} tag=${tag} variant=${variant}" || return 1

    # Platforms (linux only — windows filtered above)
    local platforms_json='["linux/amd64","linux/arm64"]'

    # Dockerfile (relative to the container context dir)
    local dockerfile
    dockerfile=$(_resolve_dockerfile "$c" "$cell_dockerfile" "$flavor" "$build_flavor")

    # Tags: intermediate-only GHCR ref with arch suffix.
    # REMOTE_CR is concrete (generation-time); ARCH_SUFFIX stays a bake variable
    # (varies per-arch job at bake invocation time).
    local tags_json
    tags_json=$(jq -cn --arg t "${_BAKE_REMOTE_CR}/${c}:${tag}\${ARCH_SUFFIX}" '[$t]')

    # Template Dockerfile detection and materialization (DEFECT 2 FIX)
    local abs_dockerfile="${PROJECT_ROOT}/${c}/${dockerfile}"
    local template_for_gen="$dockerfile"
    local is_inline=0
    local df_content_or_path="$abs_dockerfile"
    local inline_content=""
    local _is_template=false

    if [[ -f "$abs_dockerfile" ]] && grep -qE '@@[A-Z_]+@@' "$abs_dockerfile" 2>/dev/null; then
        _is_template=true
    elif [[ ! -f "$abs_dockerfile" ]]; then
        local base_df="${PROJECT_ROOT}/${c}/Dockerfile"
        if [[ -f "$base_df" ]] && grep -qE '@@[A-Z_]+@@' "$base_df" 2>/dev/null; then
            _is_template=true
            template_for_gen="Dockerfile"
        fi
    fi

    if [[ "$_is_template" == "true" ]]; then
        if ! inline_content=$(_materialize_dockerfile "$c" "$template_for_gen" \
                "$flavor" "$version" "$build_flavor"); then
            printf 'ERROR: template materialization failed for %q (flavor=%q)\n' "$c" "$flavor" >&2
            return 1
        fi
        is_inline=1
        df_content_or_path="$inline_content"
    fi

    # Build args: complete per-cell arg set replicating prepare_build_args.
    local args_json
    if ! args_json=$(_compute_cell_build_args "$c" "$version" "$flavor" \
            "$build_flavor" "$config_args" "$df_content_or_path" "$is_inline"); then
        printf 'ERROR: _compute_cell_build_args failed for %q version=%q\n' "$c" "$version" >&2
        return 1
    fi

    # Only in the document docker builds from: --cells feeds the build records, which
    # do not carry the date.
    if _df_declares_arg "OS_UPDATES_DATE" "$df_content_or_path" "$is_inline"; then
        if ! args_json=$(jq -cn --argjson base "$args_json" --arg d "$_BAKE_OS_UPDATES_DATE" \
                '$base + {OS_UPDATES_DATE: $d}'); then
            printf 'ERROR: cannot add OS_UPDATES_DATE for %q version=%q\n' "$c" "$version" >&2
            return 1
        fi
    fi

    # Multi-stage target: emit "target" when Dockerfile has a named stage for build_flavor.
    local target_stage=""
    if [[ -n "$build_flavor" ]]; then
        local df_text_for_stage=""
        if [[ "$is_inline" == "1" ]]; then
            df_text_for_stage="$df_content_or_path"
        elif [[ -f "$abs_dockerfile" ]]; then
            df_text_for_stage=$(< "$abs_dockerfile")
        fi
        if [[ -n "$df_text_for_stage" ]] && \
           grep -qE "^FROM .* AS ${build_flavor}\b" <<< "$df_text_for_stage" 2>/dev/null; then
            target_stage="$build_flavor"
        fi
    fi

    # Cell-specific contexts — must use the un-escaped inline content so that
    # FROM extraction sees "FROM ${DEBIAN_TRIXIE_BASE}" (not "FROM $${…}")
    # and the resulting contexts key stays as the concrete ghcr.io/… ref.
    local ctx_json
    if ! ctx_json=$(_contexts_for_cell "$c" "$df_content_or_path" \
            "$flavor" "$dep_target_ids_json" "$is_inline"); then
        printf 'ERROR: _contexts_for_cell failed for %q\n' "$c" >&2
        return 1
    fi

    # Escape bake/HCL interpolation triggers in the inline Dockerfile content
    # before writing it into the JSON.  bake performs HCL variable interpolation
    # over the entire bake file, including dockerfile-inline string values.  Any
    # ${DOCKER_ARG} or %{…} that is not a declared bake variable causes
    # "docker buildx bake --print" to abort with "undefined variable".
    # Escaping: ${ -> $${  (HCL un-escapes to literal ${; Docker sees ${ARG})
    #           %{ -> %%{  (HCL template escape; harmless if absent)
    # Ordering: all prior operations (contexts extraction, NPROC detection,
    # args computation) already ran on df_content_or_path (un-escaped content).
    # Only the emitted dockerfile-inline string receives this escaping.
    local inline_content_escaped="$inline_content"
    if [[ "$is_inline" == "1" ]]; then
        inline_content_escaped="${inline_content_escaped//\$\{/\$\$\{}"
        inline_content_escaped="${inline_content_escaped//%\{/%%\{}"
    fi

    # Assemble the target object.
    local target_obj
    if [[ "$is_inline" == "1" ]]; then
        target_obj=$(jq -cn \
            --arg ctx "$c" \
            --arg dfi "$inline_content_escaped" \
            --argjson platforms "$platforms_json" \
            --argjson tags      "$tags_json" \
            --argjson args      "$args_json" \
            '{"context": $ctx, "dockerfile-inline": $dfi, "platforms": $platforms, "tags": $tags, "args": $args}')
    else
        target_obj=$(jq -cn \
            --arg ctx "$c" \
            --arg df "$dockerfile" \
            --argjson platforms "$platforms_json" \
            --argjson tags      "$tags_json" \
            --argjson args      "$args_json" \
            '{context: $ctx, dockerfile: $df, platforms: $platforms, tags: $tags, args: $args}')
    fi

    if [[ -n "$target_stage" ]]; then
        target_obj=$(jq -cn --argjson t "$target_obj" --arg s "$target_stage" \
            '$t + {target: $s}')
    fi

    local ctx_len
    ctx_len=$(jq -r 'length' <<< "$ctx_json")
    if [[ "$ctx_len" -gt 0 ]]; then
        target_obj=$(jq -cn --argjson t "$target_obj" --argjson c "$ctx_json" \
            '$t + {contexts: $c}')
    fi

    # Registry cache: per-target ref keyed by container+tag+arch so each target
    # reuses its own layer cache across runs.  ARCH_SUFFIX is the bake variable
    # (declared in the document header); it interpolates to -amd64/-arm64 at bake
    # invocation time.  ignore-error on cache-to ensures a transient GHCR export
    # failure never fails the build job.
    #
    # cache-from is UNCONDITIONAL — reading is always safe and PR/dry-run builds
    # benefit from master's warm cache.
    # cache-to is GATED on BAKE_CACHE_EXPORT=true — writing to canonical GHCR
    # buildcache refs must only happen on the real publish path (push/dispatch).
    # PR builds have packages:write but must NOT poison the canonical buildcache
    # that master builds consume via cache-from.
    local cache_ref="${_BAKE_REMOTE_CR}/${c}:buildcache-${tag}\${ARCH_SUFFIX}"
    local cache_from_json
    cache_from_json=$(jq -cn --arg ref "$cache_ref" \
        '[{"type": "registry", "ref": $ref}]')
    target_obj=$(jq -cn --argjson t "$target_obj" \
        --argjson cf "$cache_from_json" \
        '$t + {"cache-from": $cf}')

    if [[ "${BAKE_CACHE_EXPORT:-false}" == "true" ]]; then
        local cache_to_json
        cache_to_json=$(jq -cn --arg ref "$cache_ref" \
            '[{"type": "registry", "ref": $ref, "mode": "max", "ignore-error": true}]')
        target_obj=$(jq -cn --argjson t "$target_obj" \
            --argjson ct "$cache_to_json" \
            '$t + {"cache-to": $ct}')
    fi

    # The build record that BuildKit attaches to each image. Its default mode leaves
    # out the build arguments, which the site shows. Everything in the record is
    # public: no secret may be passed as a build argument.
    target_obj=$(jq -c '. + {attest: ["type=provenance,mode=max"]}' <<< "$target_obj")

    # A second image with the same target, a base included, would replace the first one.
    if [[ -n "${target_images[$tid]:-}" ]]; then
        gha_error '%s and %s have the same bake target %s' "${target_images[$tid]}" "${c}:${tag}" "$tid" >&2
        return 1
    fi
    target_images[$tid]="${c}:${tag}"

    # Accumulate into caller-scope variables (set -n nameref not in bash 4.3; use globals)
    targets_json=$(printf '%s\n%s\n' "$targets_json" "$target_obj" | \
        jq -sc --arg tid "$tid" '.[0] + {($tid): .[1]}')

    container_targets=$(jq -cn --argjson arr "$container_targets" --arg tid "$tid" \
        '$arr + [$tid]')
}

# ---------------------------------------------------------------------------
# Build the complete bake JSON document and print it to stdout.
# ---------------------------------------------------------------------------
_build_bake_json() {
    local -a requested_containers=("$@")

    local -A _requested_set=()
    local _rc
    for _rc in "${requested_containers[@]}"; do
        _requested_set["$_rc"]=1
    done

    # Shared init: validate, expand closure, fetch matrices
    declare -a _EC_closure_containers=()
    declare -A _EC_all_matrix_json=()
    declare -A _EC_first_target_per_container=()
    declare -A _EC_first_target_is_latest=()
    declare -A _EC_first_target_tag=()
    declare -A _EC_scope_active=()
    if ! _enumerate_cells_init "${requested_containers[@]}"; then
        return 1
    fi
    if _scope_request_active && \
            ! _assert_requested_scope_matches_cells "${requested_containers[@]}"; then
        return 1
    fi

    # Build dep_target_ids_json: {"container": "first_target_id", ...}
    local dep_target_ids_json='{}'
    local c
    for c in "${!_EC_first_target_per_container[@]}"; do
        dep_target_ids_json=$(jq -cn --argjson base "$dep_target_ids_json" \
            --arg k "$c" --arg v "${_EC_first_target_per_container[$c]}" \
            '$base + {($k): $v}')
    done

    # -----------------------------------------------------------------------
    # Target construction: one bake target per build cell
    # -----------------------------------------------------------------------
    local targets_json='{}'
    declare -A container_target_lists   # container -> JSON array of target IDs
    declare -A target_images=()         # target ID -> container:tag

    for c in "${_EC_closure_containers[@]}"; do
        local container_targets='[]'

        _on_cell_plain() { :; }   # no-op placeholder for cells mode (unused here)

        # _on_cell_bake accumulates into targets_json and container_targets
        local ncells
        ncells=$(jq 'length' <<< "${_EC_all_matrix_json[$c]}")
        local config_args
        if ! config_args=$(_config_build_args "$c"); then
            printf 'ERROR: _config_build_args failed for %q\n' "$c" >&2
            return 1
        fi

        local matrix="${_EC_all_matrix_json[$c]}"
        local i
        for (( i=0; i<ncells; i++ )); do
            local cell
            if ! cell=$(jq -ce ".[$i]" <<< "$matrix" 2>/dev/null) || \
               ! _decode_build_matrix_cell "$cell"; then
                gha_error 'could not parse build matrix cell for %s' "$c" >&2
                return 1
            fi

            # Skip Windows cells
            if [[ "$_EC_cell_os" == "windows" ]]; then
                continue
            fi
            if [[ "${_EC_scope_active[$c]:-false}" == "true" ]] && ! _cell_passes_scope "$c" "$cell"; then
                continue
            fi

            _on_cell_bake "$c" "$cell" "$dep_target_ids_json" "$config_args" \
                "$_EC_cell_version" "$_EC_cell_variant" "$_EC_cell_tag" \
                "$_EC_cell_flavor" "$_EC_cell_build_flavor" \
                "$_EC_cell_dockerfile" || return 1
        done

        container_target_lists[$c]="$container_targets"
    done

    local dangling_context_targets
    dangling_context_targets=$(jq -r '
        . as $targets
        | [
            to_entries[]
            | (.value.contexts // {})
            | to_entries[]
            | .value
            | select(type == "string" and startswith("target:"))
            | sub("^target:"; "") as $target_id
            | select(($targets | has($target_id)) | not)
            | $target_id
        ]
        | unique
        | .[]
    ' <<< "$targets_json")
    if [[ -n "$dangling_context_targets" ]]; then
        local dangling_target
        while IFS= read -r dangling_target; do
            [[ -n "$dangling_target" ]] || continue
            printf '::error::bake: dangling internal base context target:%s — refusing to emit an incomplete bake graph\n' \
                "$dangling_target" >&2
        done <<< "$dangling_context_targets"
        return 1
    fi

    if ! _validate_internal_dependency_base_refs "$targets_json" "$dep_target_ids_json"; then
        return 1
    fi

    # -----------------------------------------------------------------------
    # Group construction
    # -----------------------------------------------------------------------
    local groups_json='{}'

    # group "default": ONLY the originally requested containers' targets
    local default_targets='[]'
    for c in "${requested_containers[@]}"; do
        local ctargets="${container_target_lists[$c]:-[]}"
        default_targets=$(jq -cn --argjson acc "$default_targets" \
            --argjson add "$ctargets" '$acc + $add')
    done
    groups_json=$(jq -cn --argjson base "$groups_json" --argjson dt "$default_targets" \
        '$base + {"default": {"targets": $dt}}')

    # Per-container groups (for explicit targeting by name)
    for c in "${_EC_closure_containers[@]}"; do
        local ctargets="${container_target_lists[$c]:-[]}"
        groups_json=$(jq -cn --argjson base "$groups_json" \
            --arg c "$c" --argjson ct "$ctargets" \
            '$base + {($c): {"targets": $ct}}')
    done

    # -----------------------------------------------------------------------
    # Assemble the final bake document; validate; emit atomically
    # -----------------------------------------------------------------------
    local bake_doc
    # REMOTE_CR is NOT a bake variable — it is resolved concretely at generation
    # time from the environment (_BAKE_REMOTE_CR).  Emitting it as a bake
    # variable would allow a bake-time override that diverges from the concrete
    # contexts keys, breaking BuildKit named-context matching.
    # ARCH_SUFFIX and NPROC genuinely vary per-arch job and remain bake variables.
    bake_doc=$(printf '%s\n%s\n' "$targets_json" "$groups_json" | jq -sc \
        '{
            variable: {
                ARCH_SUFFIX: { default: "" },
                NPROC:       { default: "1" }
            },
            target:   .[0],
            group:    .[1]
        }')

    # Belt-and-suspenders: verify the assembled document is valid JSON
    jq -e . <<< "$bake_doc" > /dev/null 2>&1 || {
        printf 'ERROR: generated bake JSON is not valid — internal bug\n' >&2
        return 1
    }

    jq . <<< "$bake_doc"
}

# ---------------------------------------------------------------------------
# --cells mode: emit a compact JSON array — one object per linux build cell.
# Same cell set as the bake mode (same closure + matrix + os==windows skip).
# Cells mode computes the canonical per-cell build args for declared-base
# substitution, but does not materialize templates or interpret FROM lines.
#
# Output per element:
#   {
#     "container":       "<name>",
#     "tag":             "<tag>",
#     "flavor":          "<flavor>",          -- "" when not set
#     "is_default":      true|false,
#     "intermediate_ref": "<concrete-registry>/<container>:<tag>",
#     "version":         "<matrix version plus base suffix>",
#     "dockerfile":      "<repository-relative source Dockerfile>",
#     "build_args":      { ... },
#     "base_identity":   { ... }
#   }
#
# intermediate_ref is a concrete registry ref (no ${REMOTE_CR} token) — the
# registry is resolved once at generation time from the REMOTE_CR env var.
# ---------------------------------------------------------------------------
_emit_cells_json() {
    local -a requested_containers=("$@")

    # FIX D: Build a lookup set of the originally-requested containers so that
    # cells mode only emits cells for containers bake actually pushes (the
    # requested set, NOT the dep closure).  Dep targets are built cacheonly
    # (in-memory context handoff) and are never pushed, so must not be merged.
    # When the requested set IS the full fleet (whole-fleet mode), every
    # container in the closure is a requested container so the filter is a no-op.
    local -A _requested_set=()
    local _rc
    for _rc in "${requested_containers[@]}"; do
        _requested_set["$_rc"]=1
    done

    # Shared init: validate, expand closure, fetch matrices
    declare -a _EC_closure_containers=()
    declare -A _EC_all_matrix_json=()
    declare -A _EC_first_target_per_container=()
    declare -A _EC_first_target_is_latest=()
    declare -A _EC_first_target_tag=()
    declare -A _EC_scope_active=()
    if ! _enumerate_cells_init "${requested_containers[@]}"; then
        return 1
    fi
    if _scope_request_active && \
            ! _assert_requested_scope_matches_cells "${requested_containers[@]}"; then
        return 1
    fi

    # Accumulate cell objects into a JSON array
    local cells_json='[]'

    # Define the cells-mode callback — each call appends one object.
    # F2: include is_latest_version so the merge job can gate rolling tags.
    # FIX F: include variant (unique per cell) for rolling-alias routing in merge;
    #        flavor is non-unique for multi-build_flavor containers (github-runner).
    # #595: include target_id (byte-identical to the bake target key) so that
    #        bake-buildresult.sh can correlate --metadata-file keys to cells.
    _on_cell_plain() {
        local _c="$1" _tag="$2" _flavor="$3" _is_default="$4" _iref="$5" _is_latest="${6:-false}" _variant="${7:-}" _tid="${8:-}" _version="${9:-}" _dockerfile="${10:-}" _build_args="${11:-}" _base_identity="${12:-}" _matrix_version="${13:-}" _full_version="${14:-}"
        [[ -n "$_build_args" && -n "$_base_identity" ]] || return 1
        local _obj
        _obj=$(jq -cn \
            --arg container    "$_c" \
            --arg tag          "$_tag" \
            --arg flavor       "$_flavor" \
            --arg variant      "$_variant" \
            --argjson is_default       "$( [ "$_is_default" = "true" ] && echo 'true' || echo 'false')" \
            --argjson is_latest_version "$( [ "$_is_latest"  = "true" ] && echo 'true' || echo 'false')" \
            --arg intermediate_ref "$_iref" \
            --arg target_id    "$_tid" \
            --arg version      "$_version" \
            --arg matrix_version "$_matrix_version" \
            --arg full_version "$_full_version" \
            --arg dockerfile   "$_dockerfile" \
            --argjson build_args "$_build_args" \
            --argjson base_identity "$_base_identity" \
            '{container: $container, tag: $tag, flavor: $flavor, variant: $variant, is_default: $is_default, is_latest_version: $is_latest_version, intermediate_ref: $intermediate_ref, target_id: $target_id, version: $version, matrix_version: $matrix_version, full_version: $full_version, dockerfile: $dockerfile, build_args: $build_args, base_identity: $base_identity}')
        cells_json=$(jq -cn --argjson arr "$cells_json" --argjson obj "$_obj" '$arr + [$obj]')
    }

    local c
    for c in "${_EC_closure_containers[@]}"; do
        # FIX D: skip dep-closure containers that were not in the original
        # requested set — their intermediates are never pushed.
        if [[ -z "${_requested_set[$c]+set}" ]]; then
            continue
        fi

        local matrix="${_EC_all_matrix_json[$c]}"
        local config_args
        if ! config_args=$(_config_build_args "$c"); then
            printf 'ERROR: _config_build_args failed for %q\n' "$c" >&2
            return 1
        fi
        local ncells
        ncells=$(jq 'length' <<< "$matrix")
        local i
        for (( i=0; i<ncells; i++ )); do
            local cell
            if ! cell=$(jq -ce ".[$i]" <<< "$matrix" 2>/dev/null) || \
               ! _decode_build_matrix_cell "$cell"; then
                gha_error 'could not parse build matrix cell for %s' "$c" >&2
                return 1
            fi

            # Skip Windows cells — same filter as bake mode
            if [[ "$_EC_cell_os" == "windows" ]]; then
                continue
            fi
            if [[ "${_EC_scope_active[$c]:-false}" == "true" ]] && ! _cell_passes_scope "$c" "$cell"; then
                continue
            fi

            # #595: Compute target_id using IDENTICAL logic to _on_cell_bake so
            # that --cells[].target_id matches the bake --metadata-file keys.
            local cell_tid
            if [[ -z "$_EC_cell_variant" ]]; then
                cell_tid="$(_target_id "${c}_${_EC_cell_tag}")"
            else
                cell_tid="$(_target_id "${c}_${_EC_cell_version}_${_EC_cell_variant}")"
            fi

            local intermediate_ref="${_BAKE_REMOTE_CR}/${c}:${_EC_cell_tag}"
            local cell_dockerfile abs_dockerfile args_json base_identity base_sfx cell_version full_version=""
            cell_dockerfile=$(_cell_dockerfile_source "$c" "$_EC_cell_dockerfile" \
                "$_EC_cell_flavor" "$_EC_cell_build_flavor")
            abs_dockerfile="${PROJECT_ROOT}/${c}/${cell_dockerfile}"
            if ! args_json=$(_compute_cell_build_args "$c" "$_EC_cell_version" \
                    "$_EC_cell_flavor" "$_EC_cell_build_flavor" "$config_args" \
                    "$abs_dockerfile" 0); then
                printf 'ERROR: _compute_cell_build_args failed for %q version=%q\n' \
                    "$c" "$_EC_cell_version" >&2
                return 1
            fi
            if ! base_identity=$(_declared_base_identity "$c" "$_EC_cell_flavor" "$args_json"); then
                printf 'ERROR: could not determine declared base identity for %q\n' "$c" >&2
                return 1
            fi
            local base_identity_kind
            base_identity_kind=$(jq -er '.kind' <<< "$base_identity") || return 1
            case "$base_identity_kind" in
                not_evaluated)
                    gha_error 'bake cell %s (flavor %s) has no declared base; declare base_image (or distros.<flavor>.base_image) or scratch before it can be bake-managed' \
                        "$c" "${_EC_cell_flavor:-default}" >&2
                    return 1
                    ;;
                unresolved)
                    gha_error 'bake cell %s (flavor %s) has an unresolved declared base; declare a concrete base_image or scratch before it can be bake-managed' \
                        "$c" "${_EC_cell_flavor:-default}" >&2
                    return 1
                    ;;
            esac
            base_sfx=$(base_suffix "${PROJECT_ROOT}/${c}" 2>/dev/null || true)
            cell_version="${_EC_cell_version}${base_sfx}"
            if [[ -n "${BAKE_BUILDS_JSON:-}" ]]; then
                if ! full_version=$(_bake_plan_full_version "$c" "$_EC_cell_version" "$_EC_cell_variant"); then
                    printf 'ERROR: could not resolve authoritative full_version for bake cell %s version=%s variant=%s\n' \
                        "$c" "$_EC_cell_version" "$_EC_cell_variant" >&2
                    return 1
                fi
            fi
            _on_cell_plain "$c" "$_EC_cell_tag" "$_EC_cell_flavor" \
                "$_EC_cell_is_default" "$intermediate_ref" "$_EC_cell_is_latest_version" \
                "$_EC_cell_variant" "$cell_tid" "$cell_version" "$cell_dockerfile" \
                "$args_json" "$base_identity" "$_EC_cell_version" "$full_version"
        done
    done

    # Two cells with one target would be one image, published under both tags.
    local shared
    shared=$(jq -r 'group_by(.target_id)[] | select(length > 1)
        | "\(.[0].target_id): \(map("\(.container):\(.tag)") | join(" "))"' <<< "$cells_json") || return 1
    if [[ -n "$shared" ]]; then
        gha_error 'several images have the same bake target %s' "${shared//$'\n'/, }" >&2
        return 1
    fi

    # Validate and emit
    jq -e 'if type == "array" then . else error("not array") end' <<< "$cells_json"
}

# ---------------------------------------------------------------------------
# Extension-sub-pipeline exclusion checks (F1).
#
# _is_extension_container returns 0 when a container has
# <container>/extensions/config.yaml. Extension COMPILATION remains excluded;
# only the FINAL image build (flag-gated by build.bake_final_build) may enter
# the graph.
# ---------------------------------------------------------------------------
_is_extension_container() {
    local container="$1"
    [[ -f "${PROJECT_ROOT}/${container}/extensions/config.yaml" ]]
}

_bake_final_build_enabled() {
    local container="$1"
    local variants_file="${PROJECT_ROOT}/${container}/variants.yaml"
    [[ -f "$variants_file" ]] || return 1

    local flag
    flag=$(yq -r '.build.bake_final_build // false' "$variants_file" 2>/dev/null || echo "false")
    [[ "$flag" == "true" ]]
}

_is_bake_excluded_extension_container() {
    local container="$1"
    _is_extension_container "$container" || return 1

    # build.bake_final_build is only a capability marker. Existing whole-fleet
    # smoke (bake-build.yaml) and bake_managed fleet builds do not pass
    # --include-final-build, so postgres stays excluded there; only the future
    # postgres bake-build job, after downloading extension lineage artifacts,
    # should activate final-image inclusion.
    if [[ "${_BAKE_INCLUDE_FINAL_BUILD:-}" == "1" ]] && _bake_final_build_enabled "$container"; then
        return 1
    fi

    return 0
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
main() {
    local -a requested=()
    local mode="bake"      # default mode
    local include_all_retained="false"   # F4: default = latest-only
    local include_final_build=""
    local scope_versions=""
    local scope_flavors=""
    local scope_versions_set=false
    local scope_flavors_set=false
    local scope=""
    local container_scopes=""

    unset _BAKE_INCLUDE_FINAL_BUILD

    # Parse flags (order-independent):
    #   --cells                → cells plan mode
    #   --all-retained         → pass include_all_retained=true to list_build_matrix
    #   --include-final-build  → include flag-marked extension final image builds
    #   --scope-versions <csv> → scope version filter
    #   --scope-flavors <csv>  → scope flavor filter
    #   --scope <str>          → free-form variant/os/build_flavor/flavor filter
    #   --container-scopes <json>
    #                           → per-container version/flavor scope map
    local -a args=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cells)        mode="cells" ;;
            --all-retained) include_all_retained="true" ;;
            --include-final-build) include_final_build="1" ;;
            --scope-versions)
                if [[ $# -lt 2 ]]; then
                    printf 'ERROR: --scope-versions requires a value\n' >&2
                    _usage >&2
                    exit 2
                fi
                scope_versions="$2"
                scope_versions_set=true
                shift
                ;;
            --scope-versions=*) scope_versions="${1#*=}"; scope_versions_set=true ;;
            --scope-flavors)
                if [[ $# -lt 2 ]]; then
                    printf 'ERROR: --scope-flavors requires a value\n' >&2
                    _usage >&2
                    exit 2
                fi
                scope_flavors="$2"
                scope_flavors_set=true
                shift
                ;;
            --scope-flavors=*) scope_flavors="${1#*=}"; scope_flavors_set=true ;;
            --scope)
                if [[ $# -lt 2 ]]; then
                    printf 'ERROR: --scope requires a value\n' >&2
                    _usage >&2
                    exit 2
                fi
                scope="$2"
                shift
                ;;
            --scope=*)      scope="${1#*=}" ;;
            --container-scopes)
                if [[ $# -lt 2 ]]; then
                    printf 'ERROR: --container-scopes requires a JSON object value\n' >&2
                    _usage >&2
                    exit 2
                fi
                container_scopes="$2"
                shift
                ;;
            --container-scopes=*) container_scopes="${1#*=}" ;;
            -h|--help)
                _usage
                exit 0
                ;;
            *)              args+=("$1") ;;
        esac
        shift
    done

    if [[ -n "$container_scopes" ]]; then
        if ! container_scopes=$(normalize_container_scopes "$container_scopes"); then
            exit 2
        fi
    fi

    local scope_csv scope_option scope_set
    for scope_option in versions flavors; do
        if [[ "$scope_option" == "versions" ]]; then
            scope_csv="$scope_versions"
            scope_set="$scope_versions_set"
        else
            scope_csv="$scope_flavors"
            scope_set="$scope_flavors_set"
        fi
        if [[ "$scope_set" == true ]] && [[ -z "$scope_csv" || "$scope_csv" == ,* || "$scope_csv" == *, || "$scope_csv" == *,,* ]]; then
            # Use the same refusal wording as normalize_container_scopes for
            # per-container fields.
            printf '::error::--scope-%s contains an empty CSV element\n' "$scope_option" >&2
            exit 2
        fi
    done

    if [[ "$include_final_build" == "1" ]]; then
        export _BAKE_INCLUDE_FINAL_BUILD=1
    fi

    if [[ ${#args[@]} -gt 0 ]]; then
        requested=("${args[@]}")
    else
        # Full fleet: enumerate from ./make list
        while IFS= read -r c; do
            [[ -n "$c" ]] && requested+=("$c")
        done < <(_list_all_containers)
        if [[ ${#requested[@]} -eq 0 ]]; then
            printf 'ERROR: ./make list returned no containers\n' >&2
            exit 1
        fi
    fi

    # F1: Remove extension-sub-pipeline containers from the requested set.
    # The exclusion is applied before closure expansion so that an explicitly
    # requested extension container is still skipped (not just dropped from
    # the fleet enumeration).
    local -a filtered_requested=()
    for c in "${requested[@]}"; do
        if _is_bake_excluded_extension_container "$c"; then
            printf '::notice::Skipping %s from bake graph (extension sub-pipeline owns it; see build-extensions)\n' \
                "$c" >&2
        else
            filtered_requested+=("$c")
        fi
    done

    # If every requested container was excluded, emit an empty graph and exit 0.
    if [[ ${#filtered_requested[@]} -eq 0 ]]; then
        printf '::notice::All requested containers excluded from bake graph (extension sub-pipeline)\n' >&2
        if [[ "$mode" == "cells" ]]; then
            printf '[]\n'
        else
            # No REMOTE_CR variable — it is generation-time concrete.
            jq -cn \
                '{"variable":{"ARCH_SUFFIX":{"default":""},"NPROC":{"default":"1"}},"target":{},"group":{"default":{"targets":[]}}}'
        fi
        exit 0
    fi
    requested=("${filtered_requested[@]}")

    # Export include_all_retained so _enumerate_cells_init can read it.
    export _BAKE_INCLUDE_ALL_RETAINED="$include_all_retained"
    export _BAKE_SCOPE_VERSIONS="$scope_versions"
    export _BAKE_SCOPE_FLAVORS="$scope_flavors"
    export _BAKE_SCOPE="$scope"
    export _BAKE_CONTAINER_SCOPES="$container_scopes"

    if [[ "$mode" == "cells" ]]; then
        _emit_cells_json "${requested[@]}"
    else
        _build_bake_json "${requested[@]}"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
