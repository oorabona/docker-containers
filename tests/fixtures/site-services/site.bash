# A small repository, and the services that the site generator reads, on disk.
# The generator runs as a program, with the curl, gh and docker of this directory.

site_setup() {
    export SERVICES="$TEST_TEMP_DIR/services" SITE="$TEST_TEMP_DIR/repository"
    mkdir -p "$SERVICES"/{objects,tags,refused,broken,accepted,listed,versions} \
        "$SITE/docs/site/_data" "$SITE/scripts"
    ln -s "$PROJECT_ROOT/helpers" "$SITE/helpers"
    cp "$PROJECT_ROOT/generate-dashboard.sh" "$SITE/"
}

# site_container <name> <current version> [line of variants.yaml]...
site_container() {
    local name="$1" version="$2"
    shift 2
    mkdir -p "$SITE/$name" "$SERVICES/tags/$name"
    printf '#!/bin/bash\necho "%s"\n' "$version" > "$SITE/$name/version.sh"
    chmod +x "$SITE/$name/version.sh"
    echo 'FROM scratch' > "$SITE/$name/Dockerfile"
    printf '# %s\n\nRead the guide.\n' "$name" > "$SITE/$name/README.md"
    (( $# == 0 )) || printf '%s\n' "$@" > "$SITE/$name/variants.yaml"
    jq -n --arg tag "$version" '{Tags: [$tag]}' > "$SERVICES/versions/$name"
}

site_generate() {
    (cd "$SITE" && PATH="$FIXTURES_DIR/site-services:$PATH" REGISTRY_RETRY_DELAY=0 \
        GHCR_CACHE_DIR="$(mktemp -d "$TEST_TEMP_DIR/cache.XXXXXX")" TMPDIR="$TEST_TEMP_DIR" ./generate-dashboard.sh)
}

# The next generation reads the history that this one published.
site_deploy() {
    cp "$SITE/docs/site/image-history.json" "$SERVICES/history"
}

# site_value <container> <jq filter>: a value of the data that the pages read.
site_value() {
    yq -o json '.' "$SITE/docs/site/_data/containers.yml" \
        | jq -r --arg name "$1" ".[] | select(.name == \$name) | $2"
}

site_history() { # <container:tag> <jq filter>
    jq -r --arg key "$1" ".tags[\$key] | $2" "$SITE/docs/site/image-history.json"
}

# put_object: keep the standard input as an object, and print its digest.
put_object() {
    local file hex
    file=$(mktemp "$SERVICES/object.XXXXXX")
    cat > "$file"
    hex=$(sha256sum < "$file" | cut -d' ' -f1)
    mv "$file" "$SERVICES/objects/$hex"
    printf '%s\n' "$hex"
}

# put_image <created> [os] [architecture] [labels as JSON] [bytes of a layer]:
# an image of 3 MB, unless that layer is given another size.
put_image() {
    local config
    config=$(jq -nc --arg created "$1" --arg os "${2:-linux}" --arg arch "${3:-amd64}" \
        --argjson labels "${4:-"{}"}" \
        '{created: $created, os: $os, architecture: $arch, config: {Labels: $labels}}' | put_object)
    jq -nc --arg config "sha256:$config" --argjson layer "${5:-1572864}" \
        '{schemaVersion: 2, config: {digest: $config, size: 1048576}, layers: [{size: $layer}, {size: 524288}]}' | put_object
}

# put_record <image it is about> <commit> [build arguments as JSON]
put_record() {
    local record
    record=$(jq -nc --arg image "$1" --arg commit "$2" --argjson args "${3:-"{}"}" '{
        predicateType: "https://slsa.dev/provenance/v1", subject: [{digest: {sha256: $image}}],
        predicate: {
            buildDefinition: {
                externalParameters: {request: {args: ({"dockerfilekey": "dockerfile"} + ($args | with_entries(.key |= "build-arg:" + .)))}},
                resolvedDependencies: [{uri: "pkg:docker/ghcr.io/oorabona/library/alpine@3.21?platform=linux%2Famd64",
                                        digest: {sha256: ("a" * 64)}}]},
            runDetails: {metadata: {buildkit_metadata: {vcs: {revision: $commit}}}}}}' | put_object)
    jq -nc --arg record "sha256:$record" '{config: {digest: "sha256:0", size: 2}, layers: [
        {digest: $record, size: 9000000, annotations: {"in-toto.io/predicate-type": "https://slsa.dev/provenance/v1"}}]}' | put_object
}

# put_index <os/architecture=digest | record:image=digest>...
put_index() {
    local entry
    for entry in "$@"; do
        case "$entry" in
            record:*)
                jq -nc --arg image "sha256:${entry#record:}" '($image | split("=")) as $part | {
                    digest: "sha256:\($part[1])", platform: {os: "unknown", architecture: "unknown"},
                    annotations: {"vnd.docker.reference.type": "attestation-manifest", "vnd.docker.reference.digest": $part[0]}}' ;;
            *)
                jq -nc --arg entry "$entry" '($entry | split("=")) as $part | ($part[0] | split("/")) as $platform
                    | {digest: "sha256:\($part[1])", platform: {os: $platform[0], architecture: $platform[1]}}' ;;
        esac
    done | jq -sc '{schemaVersion: 2, manifests: .}' | put_object
}

# serve <container> <tag> <digest>...: the tag names these digests, one per read.
serve() {
    local container="$1" tag="$2"
    shift 2
    printf '%s\n' "$@" > "$SERVICES/tags/$container/$tag"
}

# list_document <image> <attestation number>: GitHub lists it, newest first, with
# a document that describes the image, whatever the command thinks of it.
list_document() {
    local listed='[]'
    [[ ! -f "$SERVICES/listed/$1" ]] || listed=$(< "$SERVICES/listed/$1")
    jq -c --arg id "$2" --arg image "$1" '[{bundle_url: "https://storage.example/attestations/1/\($id).json.sn?sig=SECRET",
        bundle: {verificationMaterial: {tlogEntries: [{logIndex: "7000"}]},
            dsseEnvelope: {signatures: [{sig: "signature-\($id)"}], payload: ({predicate: {SPDXID: "SPDXRef-DOCUMENT", documentDescribes: ["SPDXRef-image"],
                packages: [{SPDXID: "SPDXRef-image", checksums: [{algorithm: "SHA256", checksumValue: $image}]},
                           {SPDXID: "SPDXRef-0", name: "listed-only"}]}} | tojson | @base64)}}}] + .' \
        <<< "$listed" > "$SERVICES/listed/$1"
}

# A signature is known by its own bytes: two public logs can give the same number.
# sign <image> <attestation number> <date> <image described> [package@version[@type]]...
# The documents of an image are listed in the order of the calls.
sign() {
    local image="$1" id="$2" date="$3" described="$4"
    shift 4
    [[ -f "$SERVICES/accepted/$image" ]] || echo '[]' > "$SERVICES/accepted/$image"
    jq -c --arg id "$id" --arg date "$date" --arg described "$described" '. + [{
        attestation: {bundle_url: "", bundle: {verificationMaterial: {tlogEntries: [{logIndex: "7000"}]},
            dsseEnvelope: {signatures: [{sig: "signature-\($id)"}]}}},
        verificationResult: {verifiedTimestamps: [{timestamp: $date}], statement: {predicate: {
            SPDXID: "SPDXRef-DOCUMENT",
            relationships: [{spdxElementId: "SPDXRef-DOCUMENT", relationshipType: "DESCRIBES", relatedSpdxElement: "SPDXRef-image"}],
            packages: ([{SPDXID: "SPDXRef-image", name: "image", versionInfo: $id,
                         checksums: [{algorithm: "SHA256", checksumValue: $described}]}]
                + [$ARGS.positional | to_entries[] | (.value | split("@")) as $p | {
                    SPDXID: "SPDXRef-\(.key)", name: $p[0]}
                    + (if ($p[1] // "") == "" then {} else {versionInfo: $p[1]} end)
                    + (if $p[2] == null then {} else {externalRefs: [{referenceCategory: "PACKAGE-MANAGER",
                        referenceType: "purl", referenceLocator: "pkg:\($p[2])/\($p[0])@\($p[1])"}]} end)])}}}}]' \
        "$SERVICES/accepted/$image" --args "$@" > "$SERVICES/accepted/new"
    mv "$SERVICES/accepted/new" "$SERVICES/accepted/$image"
    list_document "$image" "$id"
}

# For the tests that source the generator and replace its readers: GHCR has every
# tag, as an index without details, and the online site has no history yet.
mock_published_images() {
    load_image_history() { echo '{"format":1,"tags":{}}' > "$1"; return 4; }
    read_published_tags() {
        local root="$1" container="$3" tag
        shift 3
        for tag in "$@"; do
            mkdir -p "$root/$container/$tag"
            jq -n --arg repository "oorabona/$container" --arg tag "$tag" '{published: true,
                repository: $repository, tag: $tag, digest: ("sha256:" + "c" * 64),
                is_index: true, platforms: [], image: null}' > "$root/$container/$tag/image.json"
            echo '[]' > "$root/$container/$tag/rows.json"
        done
    }
}
