#!/usr/bin/env bash

# What the registry serves for a tag, read once, for the pages of the site.
#
# The tag is read a single time. Everything else is read by digest, from the
# index that this read gave: the platforms and their sizes, the configuration of
# the image, the build record that BuildKit attached to it, and the package list
# that was signed for it. So a page can never mix two images.
#
# Three answers are distinct: the thing, its absence when the service says so,
# and everything else, which is an error and ends the generation of the site.
#
# Requires: curl, jq, gh (signed in), sha256sum

_PUBLISHED_IMAGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=helpers/registry-utils.sh
source "$_PUBLISHED_IMAGE_DIR/registry-utils.sh"
# shellcheck source=helpers/sbom-utils.sh
source "$_PUBLISHED_IMAGE_DIR/sbom-utils.sh"
# shellcheck source=helpers/attestation-utils.sh
source "$_PUBLISHED_IMAGE_DIR/attestation-utils.sh"

PUBLISHED_OWNER="oorabona"
IMAGE_HISTORY_URL="https://oorabona.github.io/docker-containers/image-history.json"
IMAGE_HISTORY_ROWS=10
PUBLISHED_PARALLEL_READS=8

# Wait before the next attempt, longer each time.
_registry_wait() {
    sleep "$(( ${REGISTRY_RETRY_DELAY:-5} * $1 ))"
}

# Succeed when GHCR says that it does not know this repository, or refuses it.
# Usage: ghcr_repository_refused <owner/image>
ghcr_repository_refused() {
    local repository="$1" token answer code status=1
    answer=$(mktemp) || return 1
    token=$(ghcr_get_token "$repository")
    if [[ -n "$token" ]]; then
        code=$(curl -sS --connect-timeout 5 --max-time 20 -o "$answer" -w '%{http_code}' \
            -H "Authorization: Bearer $token" \
            "https://ghcr.io/v2/${repository}/tags/list?n=1" 2>/dev/null) || code=000
    else
        code=$(curl -sS --connect-timeout 5 --max-time 20 -o "$answer" -w '%{http_code}' \
            "https://ghcr.io/token?scope=repository:${repository}:pull" 2>/dev/null) || code=000
    fi
    case "$code" in
        403|404)
            if jq -e 'any(.errors[]?; .code == "DENIED" or .code == "NAME_UNKNOWN")' \
                "$answer" >/dev/null 2>&1; then
                status=0
            fi
            ;;
    esac
    rm -f -- "$answer"
    return "$status"
}

# Read what a tag names, and print its digest. The answer is checked against the
# digest that the registry announces, so a truncated one is refused.
# Usage: _ghcr_read_tag <owner/image> <tag> <output_file>
# Returns 0, 4 when GHCR says that the tag does not exist, and 1 otherwise.
_ghcr_read_tag() {
    local repository="$1" tag="$2" output="$3"
    local attempt token code headers expected status=1
    headers=$(mktemp) || return 1
    for attempt in 1 2 3; do
        [[ "$attempt" -eq 1 ]] || _registry_wait "$((attempt - 1))"
        token=$(ghcr_get_token "$repository")
        code=$(curl -sS --proto '=https' --max-filesize 4194304 --connect-timeout 5 --max-time 30 \
            -D "$headers" -o "$output" -w '%{http_code}' \
            -H "Authorization: Bearer $token" \
            -H "Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json" \
            "https://ghcr.io/v2/${repository}/manifests/${tag}" 2>/dev/null) || code=000
        if [[ "$code" == 200 ]] \
            && expected=$(_ghcr_extract_content_digest_hex "$(tr -d '\r' < "$headers")") \
            && _ghcr_verify_content_digest "$output" "$expected" \
            && jq -e 'type == "object"' "$output" >/dev/null 2>&1; then
            printf 'sha256:%s\n' "$expected"
            status=0
            break
        fi
        if [[ "$code" == 404 ]] \
            && jq -e 'any(.errors[]?; .code == "MANIFEST_UNKNOWN")' "$output" >/dev/null 2>&1; then
            status=4
            break
        fi
        ghcr_invalidate_token "$repository"
    done
    rm -f -- "$headers"
    return "$status"
}

# Print an object that the index names, checked against its digest: the copy kept
# on this machine, or what the registry gives. Having neither is an error, since
# the index says that the object exists.
# Usage: _ghcr_read_object <owner/image> manifests|blobs <sha256:digest>
_ghcr_read_object() {
    local repository="$1" kind="$2" digest="$3" attempt token
    [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
    for attempt in 1 2 3; do
        [[ "$attempt" -eq 1 ]] || _registry_wait "$((attempt - 1))"
        token=$(ghcr_get_token "$repository")
        _ghcr_fetch_by_digest "$repository" "$kind" "${digest#sha256:}" "$token" && return 0
        ghcr_invalidate_token "$repository"
    done
    return 1
}

# Print the build record of an image as {"images", "commit", "build_args"}, or
# null when the index ties none to it, or when the record is about another image.
# Usage: _read_build_record <owner/image> <index_file> <sha256:digest of the image>
_read_build_record() {
    local repository="$1" index="$2" image="$3" attached manifest blob record
    attached=$(jq -r --arg image "$image" '
        [ .manifests[]?
          | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest"
                   and .annotations["vnd.docker.reference.digest"] == $image)
          | .digest ] | .[0] // empty' "$index") || return 1
    if [[ -z "$attached" ]]; then
        echo null
        return 0
    fi
    manifest=$(_ghcr_read_object "$repository" manifests "$attached") || return 1
    blob=$(jq -r '[ .layers[]?
        | select(.annotations["in-toto.io/predicate-type"] == "https://slsa.dev/provenance/v1")
        | .digest ] | .[0] // empty' <<< "$manifest") || return 1
    if [[ -z "$blob" ]]; then
        echo null
        return 0
    fi
    record=$(_ghcr_read_object "$repository" blobs "$blob") || return 1
    jq -c --arg image "${image#sha256:}" '
        def image_name:
            ltrimstr("pkg:docker/") | split("?")[0] | gsub("%3A"; ":") | gsub("%2F"; "/")
            | split("@") | if length > 1 then "\(.[0]):\(.[1])" else .[0] end;
        if any(.subject[]?; .digest.sha256 == $image) | not then null else
            .predicate.buildDefinition as $definition
            | ($definition.externalParameters.request // {}) as $request
            | {
                images: [ $definition.resolvedDependencies[]?
                    | select((.uri | type) == "string" and (.uri | startswith("pkg:docker/")))
                    | {ref: (.uri | image_name),
                       digest: (if .digest.sha256 then "sha256:" + .digest.sha256 else null end)} ]
                    | unique,
                commit: (.predicate.runDetails.metadata.buildkit_metadata.vcs.revision
                         | if type == "string" and test("^[a-f0-9]{40}$") then . else null end),
                build_args: [ (($request.args // {}) + ($request.root.request.args // {}))
                    | to_entries[] | select(.key | startswith("build-arg:"))
                    | {name: (.key | ltrimstr("build-arg:")), value: (.value | tostring)} ]
              }
        end' <<< "$record"
}

# Describe what a tag serves, in <directory>:
#   image.json     {"published": false}, or the description used by published_fields
#   sbom.json      the signed package list, when the image has one
#   packages.json  that list as the page shows it
# Usage: _read_published_image <container> <tag> <directory>
_read_published_image() {
    local container="$1" tag="$2" directory="$3"
    local repository="$PUBLISHED_OWNER/$1" name="$1:$2" index="$3/index.json"
    local digest status=0
    digest=$(_ghcr_read_tag "$repository" "$tag" "$index") || status=$?
    if [[ "$status" -eq 4 ]]; then
        echo '{"published": false}' > "$directory/image.json"
        return 0
    elif [[ "$status" -ne 0 ]]; then
        log_error "$name: GHCR gave no valid answer for the tag"
        return 1
    fi

    # One line per platform; a BuildKit record is listed as unknown/unknown.
    local entries config="" is_index=true
    if jq -e '(.manifests | type) == "array"' "$index" >/dev/null; then
        entries=$(jq -r '.manifests[]
            | select((.platform.os == "unknown" and .platform.architecture == "unknown") | not)
            | "\(.platform.os) \(.platform.architecture) \(.digest)"' "$index") || entries=""
    else
        is_index=false
        config=$(_ghcr_read_object "$repository" blobs "$(jq -r '.config.digest // empty' "$index")") || {
            log_error "$name: GHCR did not give the configuration of the image"
            return 1
        }
        entries=$(jq -r --arg digest "$digest" '"\(.os) \(.architecture) \($digest)"' <<< "$config") || entries=""
    fi

    local platforms="" os architecture image_digest manifest platform
    while read -r os architecture image_digest; do
        if [[ ! "$os" =~ ^[a-z0-9]+$ || ! "$architecture" =~ ^[a-z0-9]+$ \
            || "$os" == null || "$architecture" == null ]]; then
            log_error "$name: GHCR gave no valid platform for the tag"
            return 1
        fi
        if [[ "$is_index" == true ]]; then
            manifest=$(_ghcr_read_object "$repository" manifests "$image_digest") || {
                log_error "$name: GHCR did not give the $os/$architecture image that the index names"
                return 1
            }
        else
            manifest=$(< "$index")
        fi
        platform=$(jq -c --arg os "$os" --arg architecture "$architecture" --arg digest "$image_digest" '
            {os: $os, architecture: $architecture, digest: $digest, config: .config.digest,
             bytes: ([.config.size, .layers[]?.size | numbers] | add // 0)}' <<< "$manifest") || return 1
        platforms+="$platform"$'\n'
    done <<< "$entries"

    # The details describe linux/amd64, or the only image of a Windows tag.
    local described
    described=$(jq -cs '
        ([.[] | select(.os == "linux" and .architecture == "amd64")]
         + (if length == 1 then [.[] | select(.os == "windows")] else [] end)) | .[0] // empty' \
        <<< "$platforms") || return 1

    local created=null base_digest=null signature=null packages=null command=""
    echo null > "$directory/record.json"
    if [[ -n "$described" ]]; then
        image_digest=$(jq -r '.digest' <<< "$described")
        if [[ -z "$config" ]]; then
            config=$(_ghcr_read_object "$repository" blobs "$(jq -r '.config // empty' <<< "$described")") || {
                log_error "$name: GHCR did not give the configuration of the image"
                return 1
            }
        fi
        created=$(jq -c '.created | if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T") then . else null end' \
            <<< "$config") || return 1
        _read_build_record "$repository" "$index" "$image_digest" > "$directory/record.json" || {
            log_error "$name: GHCR did not give the build record that the index names"
            return 1
        }
        if jq -e '. == null' "$directory/record.json" >/dev/null; then
            base_digest=$(jq -c '.config.Labels["org.opencontainers.image.base.digest"]
                | if type == "string" and test("^sha256:[a-f0-9]{64}$") then . else null end' <<< "$config") || return 1
        fi

        status=0
        read_signed_sbom "$repository" "$image_digest" "$directory/sbom.json" "$directory/signature.json" || status=$?
        if [[ "$status" -eq 0 ]]; then
            sbom_package_view "$directory/sbom.json" > "$directory/packages.json" || {
                log_error "$name: the signed package list cannot be read"
                return 1
            }
            signature=$(< "$directory/signature.json")
            packages=$(jq '.summary.total' "$directory/packages.json") || return 1
            command=$(image_verify_command "$repository" "$image_digest")
        elif [[ "$status" -ne 4 ]]; then
            log_error "$name: the signed package list could not be read"
            return 1
        fi
    fi

    jq -s --arg repository "$repository" --arg tag "$tag" --arg digest "$digest" \
        --argjson is_index "$is_index" --slurpfile record "$directory/record.json" --argjson created "$created" \
        --argjson base_digest "$base_digest" --argjson signature "$signature" \
        --argjson packages "$packages" --arg command "$command" \
        --argjson described "${described:-null}" '
        {published: true, repository: $repository, tag: $tag, digest: $digest,
         is_index: $is_index, platforms: map(del(.config)),
         image: (if $described == null then null else {
             platform: "\($described.os)/\($described.architecture)", digest: $described.digest,
             created: $created, base_digest: $base_digest, record: $record[0],
             packages: $packages, signature: $signature, command: $command} end)}' \
        <<< "$platforms" > "$directory/image.json"
}

# --- History ------------------------------------------------------------------

# Read the history that the online site holds: for each tag, the images that the
# site saw it serve, the last one first.
# Usage: load_image_history <output_file>
# Returns 0, 4 when there is none online (the output is then an empty history),
# and 1 when it could not be read or is not such a file.
load_image_history() {
    local output="$1" attempt code
    for attempt in 1 2 3; do
        [[ "$attempt" -eq 1 ]] || _registry_wait "$((attempt - 1))"
        code=$(curl -sS --proto '=https' --max-filesize 268435456 --connect-timeout 5 --max-time 120 \
            --compressed -o "$output" -w '%{http_code}' \
            "${IMAGE_HISTORY_URL}?at=$(date +%s)" 2>/dev/null) || code=000
        if [[ "$code" == 404 ]]; then
            echo '{"format": 1, "tags": {}}' > "$output"
            return 4
        fi
        if [[ "$code" == 200 ]] && jq -es '
            def count: type == "number" and . >= 0 and floor == .;
            length == 1 and (.[0] | type == "object" and .format == 1 and (.tags | type == "object")
            and all(.tags | to_entries[];
                (.key | test("^[a-z0-9][a-z0-9._-]*:[A-Za-z0-9_][A-Za-z0-9_.-]*$"))
                and (.value | type == "array" and length > 0 and all(.[];
                    type == "object"
                    and ((.digest | type) == "string") and (.digest | test("^sha256:[a-f0-9]{64}$"))
                    and (.created == null or (.created | type) == "string")
                    and (.packages == null or (.packages | count))
                    and (.changes == null or ((.changes | type) == "object"
                        and (.changes.changes | type) == "array"
                        and all(.changes.summary | .added, .removed, .updated; count)))))))' \
            "$output" >/dev/null 2>&1; then
            return 0
        fi
    done
    log_error "The image history of the online site could not be read, or is not one: $IMAGE_HISTORY_URL"
    return 1
}

# Write the changes between two package lists, with the marks about newer
# versions, which ask the package repositories of the image.
_compute_image_changes() {
    local new="$1" old="$2" output="$3" image_ref="$4" platform="$5"
    rm -f -- "$output"
    compare_sboms "$new" "$old" "$output" >&2 || return 1
    # Two tags can name the same image: one reader at a time pulls and removes it.
    (
        flock 9 || exit 1
        had_image=true
        docker image inspect "$image_ref" >/dev/null 2>&1 || had_image=false
        enrich_changelog "$output" "$image_ref" "$platform" >&2 \
            || echo "::warning::The marks about newer versions are missing for $image_ref" >&2
        # One generation can compare every image of the site, so an image that was
        # not there is removed, when Docker accepts it.
        [[ "$had_image" == true ]] || docker image rm "$image_ref" >/dev/null 2>&1 || true
    ) 9> "$IMAGE_LOCKS_DIR/${image_ref##*:}"
}

# Bring the history of a tag up to date with the image just read, in
# <directory>/rows.json.
# Usage: _update_image_history <container> <tag> <directory> <history_file>
_update_image_history() {
    local container="$1" tag="$2" directory="$3" history="$4"
    local repository="$PUBLISHED_OWNER/$1" rows="$3/rows.json" previous status=0
    jq --arg key "$container:$tag" --slurpfile image "$directory/image.json" --argjson keep "$IMAGE_HISTORY_ROWS" '
        (.tags[$key] // []) as $rows | $image[0].image as $image
        | if $image == null then $rows
          elif $rows[0].digest != $image.digest then
              ([{digest: $image.digest, created: $image.created, packages: $image.packages, changes: null}] + $rows)[:$keep]
          elif $rows[0].packages == null then $rows | .[0].packages = $image.packages
          else $rows end' "$history" > "$rows" || return 1

    # Computed once, when both documents exist, while this image is the last one.
    [[ -f "$directory/sbom.json" ]] || return 0
    previous=$(jq -r 'if length > 1 and .[0].changes == null then .[1].digest else empty end' "$rows") || return 1
    [[ -n "$previous" ]] || return 0
    read_signed_sbom "$repository" "$previous" "$directory/previous.json" "$directory/previous-signature.json" || status=$?
    [[ "$status" -ne 4 ]] || return 0
    if [[ "$status" -ne 0 ]]; then
        log_error "$container:$tag: the signed package list of the previous image could not be read"
        return 1
    fi
    if ! _compute_image_changes "$directory/sbom.json" "$directory/previous.json" "$directory/changes.json" \
        "ghcr.io/$repository@$(jq -r '.image.digest' "$directory/image.json")" \
        "$(jq -r '.image.platform' "$directory/image.json")"; then
        log_error "$container:$tag: the changes since the previous image could not be computed"
        return 1
    fi
    jq --slurpfile changes "$directory/changes.json" '.[0].changes = $changes[0]' "$rows" > "$rows.new" \
        && mv -f "$rows.new" "$rows"
}

# --- Entry points of the generator ----------------------------------------------

# Read tags of a container, several at a time, under <directory>/<container>/<tag>.
# Fails when one of them could not be read.
# Usage: read_published_tags <directory> <history_file> <container> <tag>...
read_published_tags() {
    local root="$1" history="$2" container="$3" tag reader failed=0
    local -a readers=()
    shift 3
    # Settled here: the readers run in subshells.
    _ghcr_ensure_cachedir
    local IMAGE_LOCKS_DIR="$root/$container"
    mkdir -p "$IMAGE_LOCKS_DIR" || return 1
    for tag in "$@"; do
        if [[ ! "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
            log_error "$container: '$tag' is not a tag"
            failed=1
            continue
        fi
        mkdir -p "$root/$container/$tag"
        (
            set +e
            _read_published_image "$container" "$tag" "$root/$container/$tag" \
                && _update_image_history "$container" "$tag" "$root/$container/$tag" "$history"
        ) &
        readers+=("$!")
        # Each one is waited for by its number: its status is kept when it has ended.
        if (( ${#readers[@]} >= PUBLISHED_PARALLEL_READS )); then
            wait "${readers[0]}" || failed=1
            readers=("${readers[@]:1}")
        fi
    done
    for reader in "${readers[@]}"; do
        wait "$reader" || failed=1
    done
    return "$failed"
}

# Print what the page shows for a tag, as a JSON object.
# Usage: published_fields <directory> <container> <tag>
published_fields() {
    local directory="$1/$2/$3" packages="/dev/null"
    if [[ ! -f "$directory/image.json" ]]; then
        echo '{"published": false}'
        return 0
    fi
    if [[ ! -f "$directory/rows.json" ]]; then
        cat "$directory/image.json"
        return 0
    fi
    [[ ! -f "$directory/packages.json" ]] || packages="$directory/packages.json"
    jq -c --slurpfile rows "$directory/rows.json" --slurpfile packages "$packages" \
        --arg owner_repo "$ATTESTATION_UTILS_OWNER_REPO" '
        def megabytes: (. / 104857.6 | round) as $tenths | "\($tenths / 10 | floor).\($tenths % 10)MB";
        def size($architecture): ([.platforms[] | select(.architecture == $architecture) | .bytes][0]) // null
            | if . == null then "" else megabytes end;
        def digest_of($os; $architecture):
            [.platforms[] | select(.os == $os and .architecture == $architecture) | .digest][0];
        if .published | not then {published: false} else
            .image as $image | $image.record as $record | $rows[0] as $rows | $packages[0] as $packages
            | {
                published: true,
                size_amd64: size("amd64"), size_arm64: size("arm64"),
                multi_arch_platforms: ([.platforms[].architecture] | unique),
                publication_observation: {registry: "ghcr.io", repository, tag,
                    source: "registry_manifest_lookup", index_digest: .digest}
              }
            + (if .is_index then {multi_arch_index_digest: .digest} else {} end)
            + ({manifest_digest_amd64: (digest_of("linux"; "amd64") // digest_of("windows"; "amd64")),
                manifest_digest_arm64: digest_of("linux"; "arm64")} | with_entries(select(.value != null)))
            + (if $image == null then {} else
                {image_platform: $image.platform, image_digest: $image.digest}
                + ({last_build_iso: $image.created, base_image_digest: $image.base_digest,
                    build_commit: $record.commit} | with_entries(select(.value != null)))
                + (if ($record.images // []) != [] then {base_images: $record.images} else {} end)
                + (if ($record.build_args // []) != [] then {build_args: $record.build_args} else {} end)
                + (if $packages == null then {} else
                    {sbom_summary: $packages.summary, sbom_packages: $packages.packages,
                     verify_command: $image.command}
                    + {attestation_id: $image.signature.id,
                       attestation_url: "https://github.com/\($owner_repo)/attestations/\($image.signature.id)"} end)
                + {build_history: [$rows[] | {digest, created, packages, changes: .changes.summary}]}
                + (if $rows[0].changes == null then {} else {changelog: $rows[0].changes} end) end)
        end' "$directory/image.json"
}

# Write the history of every tag: that of the online site, with the rows of the
# tags read in this generation.
# Usage: write_image_history <directory> <history_file> <output_file>
write_image_history() {
    local root="$1" history="$2" output="$3" list rows key
    { list=$(find "$root" -mindepth 3 -maxdepth 3 -name rows.json) && list=$(sort <<< "$list"); } || {
        log_error "The rows read in this generation cannot be listed"
        return 1
    }
    while IFS= read -r rows; do
        [[ -n "$rows" ]] || continue
        key="${rows%/rows.json}"
        key="${key#"$root"/}"
        jq -c --arg key "${key/\//:}" 'if length > 0 then {($key): .} else {} end' "$rows" || return 1
    done <<< "$list" > "$root/updates.json"
    jq -c --slurpfile updates "$root/updates.json" '.tags += ($updates | add // {})' "$history" > "$output"
}
