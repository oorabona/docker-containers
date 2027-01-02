#!/usr/bin/env bash

# The signed package list (SPDX document) of a published image.
#
# GitHub keeps the documents that this repository signed, under the digest of
# the image. They are read with `gh attestation verify`, the command that the
# site gives to its readers, so a document is used only when that command
# accepts it.
#
# Requires: gh (signed in), jq

ATTESTATION_UTILS_OWNER_REPO="oorabona/docker-containers"
SIGNED_SBOM_PREDICATE_TYPE="https://spdx.dev/Document/v2.3"

_ATTESTATION_UTILS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! declare -F log_error &>/dev/null; then
    # shellcheck source=helpers/logging.sh
    source "$_ATTESTATION_UTILS_DIR/logging.sh"
fi
if [[ -z "${SPDX_DESCRIBED_PACKAGE_JQ:-}" ]]; then
    # shellcheck source=helpers/sbom-utils.sh
    source "$_ATTESTATION_UTILS_DIR/sbom-utils.sh"
fi

# Print the command that checks the package list of an image.
# Usage: image_verify_command <owner/image> <sha256:digest>
image_verify_command() {
    printf 'gh attestation verify oci://ghcr.io/%s@%s --repo %s --predicate-type %s\n' \
        "$1" "$2" "$ATTESTATION_UTILS_OWNER_REPO" "$SIGNED_SBOM_PREDICATE_TYPE"
}

# Print the documents that GitHub lists for this image: a JSON object that gives,
# for each signature, the number of the document on GitHub, or null when the
# answer does not say it. It is empty only when GitHub says that it has none.
_listed_signed_sboms() {
    local digest="$1" answer error_file status=1
    error_file=$(mktemp) || return 1
    if answer=$(timeout 60 gh api --paginate \
        "repos/${ATTESTATION_UTILS_OWNER_REPO}/attestations/${digest}?per_page=100&predicate_type=$(jq -rn --arg type "$SIGNED_SBOM_PREDICATE_TYPE" '$type | @uri')" \
        --jq '.attestations[] | {(.bundle.dsseEnvelope.signatures[0].sig // "unknown"):
              ((.bundle_url | strings | capture("/(?<id>[0-9]+)\\.json") | .id) // null)}' \
        2> "$error_file") && answer=$(jq -sce 'add // {}' <<< "$answer"); then
        printf '%s\n' "$answer"
        status=0
    elif grep -q 'HTTP 404' "$error_file" \
        && jq -se 'length == 1 and .[0].status == "404"' <<< "$answer" >/dev/null 2>&1; then
        # The answer is that one alone: no page before it gave a document.
        echo '{}'
        status=0
    fi
    rm -f -- "$error_file"
    return "$status"
}

# Read the signed package list of an image. Among the documents that the command
# accepts, those whose described package is the image qualify, and the one signed
# first is used, so that a new signature of the same image changes nothing.
#
# Usage: read_signed_sbom <owner/image> <sha256:digest> <document> <signature>
#   <document>   receives the SPDX document
#   <signature>  receives {"id": "<number>" or null, "signed_at": "<date>" or null}
# Returns 0 when the image has a document, 4 when it has none, and 1 when that
# is not known.
read_signed_sbom() {
    local repository="$1" digest="$2" document="$3" signature="$4"
    local accepted chosen listed attempt status=1
    accepted=$(mktemp) && chosen=$(mktemp) || return 1

    for attempt in 1 2 3; do
        [[ "$attempt" -eq 1 ]] || sleep "$(( ${REGISTRY_RETRY_DELAY:-5} * (attempt - 1) ))"
        # The answer holds signed addresses: it is never written to the log. Dates
        # come in the local time of the command, and are compared as text.
        if TZ=UTC timeout 180 gh attestation verify "oci://ghcr.io/${repository}@${digest}" \
            --repo "$ATTESTATION_UTILS_OWNER_REPO" \
            --predicate-type "$SIGNED_SBOM_PREDICATE_TYPE" \
            --limit 1000 --format json > "$accepted" 2>/dev/null \
            && jq -e 'type == "array" and length > 0
                      and all(.[]; .verificationResult.statement.predicate | type == "object")' \
                "$accepted" >/dev/null 2>&1; then
            # The command does not give the number of a document on GitHub, which the
            # link to it needs: the list gives it, for the same signature.
            listed=$(_listed_signed_sboms "$digest") || continue
            if ! jq -c --arg digest "$digest" --argjson listed "$listed" "$SPDX_DESCRIBED_PACKAGE_JQ"'
                [ .[] | {
                    document: .verificationResult.statement.predicate,
                    signed_at: ([.verificationResult.verifiedTimestamps[]?.timestamp | strings] | min),
                    id: $listed[.attestation.bundle.dsseEnvelope.signatures[0].sig // "none"]
                  } | select([.document | spdx_described_digest] == [$digest]) ]
                | sort_by(.signed_at // "9") | .[0] // empty' "$accepted" > "$chosen"; then
                break
            fi
            if [[ ! -s "$chosen" ]]; then
                echo "::warning::The documents signed for ghcr.io/${repository}@${digest} all describe another image; none is used" >&2
                status=4
            elif ! jq -e '.id != null' "$chosen" >/dev/null; then
                continue
            elif jq -c '.document' "$chosen" > "$document" \
                && jq -c '{id, signed_at}' "$chosen" > "$signature"; then
                status=0
            fi
            break
        fi
        if [[ "$(_listed_signed_sboms "$digest")" == "{}" ]]; then
            status=4
            break
        fi
    done
    rm -f -- "$accepted" "$chosen"
    [[ "$status" -ne 1 ]] \
        || log_error "The signed package list of ghcr.io/${repository}@${digest} could not be read"
    return "$status"
}
