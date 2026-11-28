# shellcheck shell=bash
# Stateful GHCR stand-in for cleanup-outdated-tags.sh tests.
#
# REG_STATE is a JSON array of {id, digest, tags, body, mediaType} records;
# every digest is the sha256 of its exact body. gh() serves the package
# versions API from it and applies DELETE; curl() serves registry manifests by
# digest or tag and applies a manifest PUT as a new tag on the version whose
# digest matches the uploaded bytes. Every request is appended to REG_LOG.
#
# Optional knobs:
#   REG_PUT_STATUS     answer every manifest PUT with this HTTP status, unchanged
#   REG_REREAD_ID      version id whose single-record re-read reports...
#   REG_REREAD_TAGS    ...this JSON tag array instead of its stored tags, or
#   REG_REREAD_MODE    ...answers 404 or fails with another error
#   REG_GET_CORRUPT    when 1, a manifest GET written to a file returns other bytes
#   REG_PUT_DIGEST     answer a manifest PUT 201 with this digest, unchanged
#   REG_MANIFEST_FAIL_DIGEST  a manifest GET of this digest fails

registry_add_version() {
    local id="$1" tags_json="$2" body="$3" digest media_type
    digest="sha256:$(printf '%s' "$body" | sha256sum | cut -d' ' -f1)"
    media_type=$(jq -er '.mediaType' <<< "$body")
    jq -c --argjson id "$id" --arg digest "$digest" --argjson tags "$tags_json" \
        --arg body "$body" --arg media "$media_type" \
        '. + [{id: $id, digest: $digest, tags: $tags, body: $body, mediaType: $media}]' \
        "$REG_STATE" > "$REG_STATE.tmp" && mv "$REG_STATE.tmp" "$REG_STATE"
    printf '%s\n' "$digest"
}

registry_image_body() {
    printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:%064d","size":1},"layers":[],"annotations":{"fixture":"%s"}}' 0 "$1"
}

# An attestation manifest as BuildKit pushes it: a leaf whose subject is the
# image it describes.
registry_attestation_body() {
    printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","artifactType":"application/vnd.docker.attestation.manifest.v1+json","config":{"mediaType":"application/vnd.oci.empty.v1+json","digest":"sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a","size":2},"layers":[],"subject":{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"%s","size":1}}' "$1"
}

registry_index_body() {
    local children="" child
    for child in "$@"; do
        children+="${children:+,}{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"$child\",\"size\":1}"
    done
    printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' "$children"
}

registry_has_digest() {
    jq -e --arg d "$1" 'any(.[]; .digest == $d)' "$REG_STATE" >/dev/null
}

registry_tags_of() {
    jq -c --arg d "$1" '[.[] | select(.digest == $d) | .tags[]]' "$REG_STATE"
}

gh() {
    local args="$*" id record
    printf 'gh %s\n' "$args" >> "$REG_LOG"
    if [[ "$args" == *"--method DELETE"* ]]; then
        [[ "$args" =~ /versions/([0-9]+) ]] || return 1
        id="${BASH_REMATCH[1]}"
        jq -c --argjson id "$id" 'map(select(.id != $id))' "$REG_STATE" > "$REG_STATE.tmp" \
            && mv "$REG_STATE.tmp" "$REG_STATE"
    elif [[ "$args" =~ /versions/([0-9]+)$ ]]; then
        id="${BASH_REMATCH[1]}"
        if ! record=$(jq -ce --argjson id "$id" \
            '.[] | select(.id == $id) | {id, name: .digest, metadata: {container: {tags}}}' "$REG_STATE"); then
            printf 'gh: Not Found (HTTP 404)\n' >&2
            return 1
        fi
        if [[ "$id" == "${REG_REREAD_ID-}" && "${REG_REREAD_MODE-}" == 404 ]]; then
            printf 'gh: Not Found (HTTP 404)\n' >&2
            return 1
        elif [[ "$id" == "${REG_REREAD_ID-}" && "${REG_REREAD_MODE-}" == error ]]; then
            printf 'gh: Server Error (HTTP 500)\n' >&2
            return 1
        elif [[ "$id" == "${REG_REREAD_ID-}" ]]; then
            record=$(jq -c --argjson tags "$REG_REREAD_TAGS" '.metadata.container.tags = $tags' <<< "$record")
        fi
        printf '%s\n' "$record"
    elif [[ "$args" == *"/versions"* ]]; then
        jq -c 'map({id, name: .digest, metadata: {container: {tags}}})' "$REG_STATE"
    else
        jq -c '{version_count: length}' "$REG_STATE"
    fi
}

curl() {
    local arg previous="" output="" headers="" write_out="" method=GET data="" url="" ref body media digest
    for arg in "$@"; do
        case "$previous" in
            -o) output="$arg" ;;
            -D) headers="$arg" ;;
            -w) write_out="$arg" ;;
            -X) method="$arg" ;;
            --data-binary) data="${arg#@}" ;;
        esac
        [[ "$arg" != https://* ]] || url="$arg"
        previous="$arg"
    done
    printf 'curl %s %s\n' "$method" "$url" >> "$REG_LOG"
    case "$url" in
        *"ghcr.io/token"*)
            printf '%s\n' '{"token":"registry-token"}'
            ;;
        *"/manifests/"*)
            ref="${url##*/manifests/}"
            if [[ "$method" == PUT ]]; then
                if [[ -n "${REG_PUT_STATUS-}" ]]; then
                    printf '%s' "$REG_PUT_STATUS"
                    return 0
                fi
                if [[ -n "${REG_PUT_DIGEST-}" ]]; then
                    [[ -z "$headers" ]] || printf 'Docker-Content-Digest: %s\r\n' "$REG_PUT_DIGEST" > "$headers"
                    printf '%s' 201
                    return 0
                fi
                digest="sha256:$(sha256sum "$data" | cut -d' ' -f1)"
                registry_has_digest "$digest" || { printf '%s' 404; return 0; }
                jq -c --arg d "$digest" --arg t "$ref" \
                    'map(if .digest == $d then .tags = ((.tags + [$t]) | unique) else . end)' \
                    "$REG_STATE" > "$REG_STATE.tmp" && mv "$REG_STATE.tmp" "$REG_STATE"
                [[ -z "$headers" ]] || printf 'Docker-Content-Digest: %s\r\n' "$digest" > "$headers"
                printf '%s' 201
                return 0
            fi
            if [[ "$ref" == "${REG_MANIFEST_FAIL_DIGEST-}" ]]; then
                if [[ -n "$write_out" ]]; then printf '%s' 500; return 0; fi
                return 22
            fi
            if ! body=$(jq -er --arg r "$ref" \
                'first(.[] | select(.digest == $r or (.tags | index($r)))) | .body' "$REG_STATE"); then
                if [[ -n "$write_out" ]]; then printf '%s' 404; return 0; fi
                return 22
            fi
            media=$(jq -er '.mediaType' <<< "$body")
            digest="sha256:$(printf '%s' "$body" | sha256sum | cut -d' ' -f1)"
            if [[ -n "$output" ]]; then
                printf '%s' "$body" > "$output"
                [[ "${REG_GET_CORRUPT-}" != 1 ]] || printf ' ' >> "$output"
                [[ -z "$headers" ]] || printf 'Content-Type: %s\r\nDocker-Content-Digest: %s\r\n' "$media" "$digest" > "$headers"
                printf '%s' 200
            else
                printf '%s' "$body"
            fi
            ;;
        *)
            printf 'unexpected curl request: %s\n' "$*" >&2
            return 1
            ;;
    esac
}
