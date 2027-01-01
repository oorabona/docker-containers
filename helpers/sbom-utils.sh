#!/usr/bin/env bash
# SBOM (Software Bill of Materials) utilities
# Provides functions for SBOM generation, comparison, and build history tracking.
#
# Dependencies: jq (required); install_syft requires curl, uname, mktemp, tar, install, mv, mkdir, rm, head, and sha256sum or shasum; syft (installed on demand)
# SBOM output validation: readable JSON object

_SBOM_UTILS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source logging if available
if [[ -f "$_SBOM_UTILS_DIR/logging.sh" ]]; then
    # shellcheck source=helpers/logging.sh
    # shellcheck disable=SC1091
    if ! source "$_SBOM_UTILS_DIR/logging.sh"; then
        echo "ERROR: Failed to load logging utilities" >&2
        return 1
    fi
else
    log_info()    { echo "INFO: $*" >&2; }
    log_success() { echo "OK: $*" >&2; }
    log_error()   { echo "ERROR: $*" >&2; }
    log_warning() { echo "WARN: $*" >&2; }
fi

# shellcheck source=helpers/retry.sh
# shellcheck disable=SC1091
if ! source "$_SBOM_UTILS_DIR/retry.sh"; then
    log_error "Failed to load retry utilities"
    return 1
fi

_is_single_json_type() {
    local expected_type="$1"
    local file="$2"

    jq -en --arg expected_type "$expected_type" \
        '([limit(2; inputs)] | length == 1 and (.[0] | type == $expected_type))' \
        -- "$file" >/dev/null 2>&1
}

# Install syft if not present
install_syft() {
    if command -v syft &>/dev/null; then
        log_info "syft already installed: $(syft version 2>/dev/null | head -1)"
        return 0
    fi

    # Keep the version and release-asset digests together so updating this
    # local convenience installer remains auditable.
    local syft_version="1.51.0"
    local syft_linux_amd64_sha256="2a2e837a2c8d59ec9af5472ee22d3b04ee463c4e44476ecf993fd1e5ab6ebc7f"
    local syft_linux_arm64_sha256="6c0466811541ea03add5213a60a1562f0851e4c0b0ecfdee1a694a9455285900"
    local syft_darwin_amd64_sha256="cddf9a044145caf0a1a3194d00d1dd51a1666f4814f2919cdb4768a0c062ad95"
    local syft_darwin_arm64_sha256="4f37f4c7fefce0a68e4cf71ba3f5f9829a99e65d89b29f7ee41b8c2c10ea8c59"
    local syft_asset syft_sha256
    # This helper deliberately supports only the verified Linux and Darwin
    # amd64/arm64 assets below; it is not a complete list of syft releases.
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64|Linux-amd64)
            syft_asset="syft_${syft_version}_linux_amd64.tar.gz"
            syft_sha256="$syft_linux_amd64_sha256"
            ;;
        Linux-aarch64|Linux-arm64)
            syft_asset="syft_${syft_version}_linux_arm64.tar.gz"
            syft_sha256="$syft_linux_arm64_sha256"
            ;;
        Darwin-x86_64|Darwin-amd64)
            syft_asset="syft_${syft_version}_darwin_amd64.tar.gz"
            syft_sha256="$syft_darwin_amd64_sha256"
            ;;
        Darwin-arm64)
            syft_asset="syft_${syft_version}_darwin_arm64.tar.gz"
            syft_sha256="$syft_darwin_arm64_sha256"
            ;;
        *)
            log_error "No verified syft ${syft_version} release asset for $(uname -s)/$(uname -m)"
            return 1
            ;;
    esac

    local syft_tmp syft_archive syft_binary syft_destination syft_stage installed_version syft_version_output line syft_actual_sha256
    local -a syft_checksum_command
    syft_tmp=$(mktemp -d) || {
        log_error "Failed to create temporary directory for syft download"
        return 1
    }
    syft_archive="$syft_tmp/$syft_asset"
    syft_binary="$syft_tmp/syft"

    log_info "Installing syft ${syft_version}..."
    if ! curl -fsSL --retry 3 --retry-delay 2 \
        "https://github.com/anchore/syft/releases/download/v${syft_version}/${syft_asset}" \
        -o "$syft_archive"; then
        rm -rf "$syft_tmp"
        log_error "Failed to download syft ${syft_version}"
        return 1
    fi
    if command -v sha256sum &>/dev/null; then
        syft_checksum_command=(sha256sum)
    elif command -v shasum &>/dev/null; then
        syft_checksum_command=(shasum -a 256)
    else
        rm -rf "$syft_tmp"
        log_error "No SHA-256 checker available to verify syft ${syft_version}"
        return 1
    fi
    if ! syft_actual_sha256=$("${syft_checksum_command[@]}" "$syft_archive"); then
        rm -rf "$syft_tmp"
        log_error "Downloaded syft ${syft_version} failed SHA-256 verification"
        return 1
    fi
    syft_actual_sha256="${syft_actual_sha256#\\}"
    if [[ "${syft_actual_sha256%% *}" != "$syft_sha256" ]]; then
        rm -rf "$syft_tmp"
        log_error "Downloaded syft ${syft_version} failed SHA-256 verification"
        return 1
    fi
    if ! tar -xzf "$syft_archive" -C "$syft_tmp" syft || [[ ! -f "$syft_binary" ]]; then
        rm -rf "$syft_tmp"
        log_error "Failed to extract verified syft ${syft_version} archive"
        return 1
    fi

    syft_destination="/usr/local/bin/syft"
    if syft_stage=$(mktemp "${syft_destination}.tmp.XXXXXX") && install -m 0755 "$syft_binary" "$syft_stage"; then
        :
    else
        [[ -n "$syft_stage" ]] && rm -f "$syft_stage"
        local user_bin="$HOME/.local/bin"
        syft_destination="$user_bin/syft"
        if ! mkdir -p "$user_bin" || ! syft_stage=$(mktemp "${syft_destination}.tmp.XXXXXX") || ! install -m 0755 "$syft_binary" "$syft_stage"; then
            [[ -n "$syft_stage" ]] && rm -f "$syft_stage"
            rm -rf "$syft_tmp"
            log_error "Failed to stage verified syft ${syft_version}"
            return 1
        fi
        export PATH="$user_bin:$PATH"
    fi
    rm -rf "$syft_tmp"

    if ! syft_version_output=$("$syft_stage" version 2>/dev/null); then
        rm -f "$syft_stage"
        log_error "Installed syft did not report its version"
        return 1
    fi
    installed_version=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^Version:[[:space:]]*(.+)$ ]]; then
            installed_version="${BASH_REMATCH[1]}"
            break
        fi
    done <<< "$syft_version_output"
    if [[ -z "$installed_version" ]]; then
        rm -f "$syft_stage"
        log_error "Installed syft did not report its version"
        return 1
    fi
    if [[ "${installed_version#v}" != "$syft_version" ]]; then
        rm -f "$syft_stage"
        log_error "Installed syft reported version ${installed_version}, expected ${syft_version}"
        return 1
    fi
    installed_version="${installed_version#v}"

    if ! mv -f "$syft_stage" "$syft_destination"; then
        rm -f "$syft_stage"
        log_error "Failed to install verified syft ${syft_version}"
        return 1
    fi

    log_success "syft ${installed_version} installed successfully" || :
    return 0
}

# Generate SBOM from a registry image
# Usage: generate_sbom <image_ref> <output_file>
# image_ref: full image reference (e.g., ghcr.io/owner/repo:tag)
# output_file: path for the generated JSON-object output
# The public SBOM operations use subshells only to isolate their shell options
# from scripts that source this helper. Their failure contract is explicit:
# artifact reads and publications fail closed. Individual dependency-freshness
# workers deliberately fail open into per-row query-failed results.
generate_sbom() (
    set -uo pipefail
    if [[ "$#" -ne 2 || -z "$1" || -z "$2" ]]; then
        log_error "generate_sbom requires an image reference and output path"
        return 2
    fi
    local image_ref="$1"
    local output_file="$2"

    if ! command -v syft &>/dev/null; then
        log_error "syft not found. Run install_syft first."
        return 1
    fi

    if [[ -L "$output_file" ]]; then
        log_error "SBOM output path must not be a symlink: $output_file"
        return 1
    fi
    if [[ -d "$output_file" ]]; then
        log_error "SBOM output path is a directory: $output_file"
        return 1
    fi

    local output_dir output_size staged_output=""
    cleanup_staged_sbom() {
        if [[ -n "$staged_output" && -e "$staged_output" ]] && ! rm -f -- "$staged_output"; then
            log_error "Could not remove staged SBOM temporary file; retained: $staged_output"
            return 1
        fi
    }
    if ! output_dir=$(dirname -- "$output_file"); then
        log_error "Failed to determine SBOM output directory: $output_file"
        return 1
    fi
    if ! mkdir -p -- "$output_dir"; then
        log_error "Failed to create SBOM output directory: $output_dir"
        return 1
    fi
    if ! staged_output=$(mktemp -- "$output_dir/.sbom-stage.XXXXXX"); then
        log_error "Failed to create staged SBOM file in: $output_dir"
        return 1
    fi
    trap cleanup_staged_sbom EXIT
    trap 'exit 128' INT TERM

    log_info "Generating SBOM for $image_ref..."
    local syft_args=("registry:${image_ref}" -o "spdx-json=${staged_output}" --quiet)
    local image_repository="${image_ref%@*}"
    image_repository="${image_repository##*/}"
    image_repository="${image_repository%%:*}"
    local syft_cmd=(syft)
    if syft --timeout 10m --help &>/dev/null; then
        syft_args=(--timeout 10m "${syft_args[@]}")
    elif command -v timeout &>/dev/null; then
        syft_cmd=(timeout 10m syft)
    fi
    if [[ "$image_repository" == "github-runner" ]]; then
        syft_args+=(--select-catalogers=-pe-binary-package-cataloger)
    fi

    if ! retry_with_backoff 2 30 "${syft_cmd[@]}" "${syft_args[@]}"; then
        log_error "Failed to generate SBOM for $image_ref"
        return 1
    fi
    if [[ ! -f "$staged_output" || ! -r "$staged_output" ]]; then
        log_error "SBOM producer did not create a readable staged output: $staged_output"
        return 1
    fi
    if [[ "$image_repository" == "github-runner" ]]; then
        local filtered_output
        if ! filtered_output=$(mktemp -- "$output_dir/.sbom-filter.XXXXXX"); then
            log_error "Failed to create filtered SPDX output in: $output_dir"
            return 1
        fi
        if ! jq '
            (if has("files") then
                (.files | if type == "array" then . else error("SPDX files must be an array") end)
             else []
             end
             | map(
                 if type == "object" then
                     if (.SPDXID | type) == "string" then .SPDXID else error("SPDX file must have a string SPDXID") end
                 else error("SPDX file must be an object")
                 end
             )
             | map({(.): true}) | add // {}) as $file_ids
            | del(.files)
            | if has("relationships") then
                  if (.relationships | type) == "array" then
                  .relationships |= map(select(
                      if type == "object" then
                          (.spdxElementId as $spdx_element_id
                           | $file_ids[$spdx_element_id] | not)
                          and
                          (.relatedSpdxElement as $related_spdx_element
                           | $file_ids[$related_spdx_element] | not)
                      else error("SPDX relationship must be an object")
                      end
                  ))
              else error("SPDX relationships must be an array")
              end
              else .
              end
            | if (.packages | type) == "array" then
                  .packages |= map(
                      if type != "object" then error("SPDX package must be an object")
                      elif has("hasFiles") then
                          if (.hasFiles | type) == "array" then
                              .hasFiles |= map(
                                  if type == "string" then
                                      select(. as $file_id | $file_ids[$file_id] | not)
                                  else error("SPDX package hasFiles entries must be strings")
                                  end
                              )
                          else error("SPDX package hasFiles must be an array")
                          end
                      else .
                      end
                  )
              else error("SPDX packages must be an array")
              end
        ' -- "$staged_output" > "$filtered_output"; then
            rm -f -- "$filtered_output"
            log_error "Failed to remove SPDX file entries from $staged_output"
            return 1
        fi
        if ! mv -fT -- "$filtered_output" "$staged_output"; then
            rm -f -- "$filtered_output"
            log_error "Failed to replace staged SBOM with its filtered form: $staged_output"
            return 1
        fi
    fi
    # Require one SPDX JSON document with the fields downstream consumers need;
    # this validates a minimal contract, not the complete SPDX schema.
    if ! jq -en '([limit(2; inputs)] | length == 1 and
        (.[0] | type == "object"
          and (.spdxVersion | type == "string" and startswith("SPDX-"))
          and (.SPDXID | type == "string")
          and (.packages | type == "array")))' -- "$staged_output" >/dev/null 2>&1; then
        log_error "SBOM producer did not write a valid SPDX JSON document: $staged_output"
        return 1
    fi
    if ! output_size=$(wc -c < "$staged_output"); then
        log_error "Failed to measure generated SBOM: $staged_output"
        return 1
    fi
    output_size="${output_size//[[:space:]]/}"
    if [[ ! "$output_size" =~ ^[0-9]+$ ]]; then
        log_error "Generated SBOM has an invalid size: $staged_output"
        return 1
    fi
    if ! mv -fT -- "$staged_output" "$output_file"; then
        log_error "Failed to publish generated SBOM: $output_file"
        return 1
    fi
    staged_output=""
    log_success "SBOM generated: $output_file (${output_size} bytes)"
    return 0
)

# jq filter: the one package that an SPDX document says it describes, or nothing
# when the document names none, several, or one that it does not hold.
# shellcheck disable=SC2034,SC2016 # read by the scripts that source this file
SPDX_DESCRIBED_PACKAGE_JQ='
def spdx_described_id:
    .SPDXID as $document
    | [ (.documentDescribes // [])[],
        ((.relationships // [])[]
         | if .relationshipType == "DESCRIBES" and .spdxElementId == $document then .relatedSpdxElement
           elif .relationshipType == "DESCRIBED_BY" and .relatedSpdxElement == $document then .spdxElementId
           else empty end) ]
    | map(strings) | unique
    | if length == 1 then .[0] else empty end;
def spdx_described_package:
    spdx_described_id as $id
    | [ .packages[]? | select(.SPDXID == $id) ]
    | if length == 1 then .[0] else empty end;
def spdx_described_digest:
    spdx_described_package
    | [ (.checksums // [])[] | select(.algorithm == "SHA256") | .checksumValue | strings ] | unique
    | if length == 1 and (.[0] | test("^[a-f0-9]{64}$")) then "sha256:" + .[0] else empty end;
'

# Succeed only when the package that the SPDX document describes is the image of
# this digest. A package inside the document that has the digest does not count.
# Usage: sbom_describes_image <sbom_file> <sha256:digest>
sbom_describes_image() {
    local described
    described=$(jq -r "$SPDX_DESCRIBED_PACKAGE_JQ"' spdx_described_digest' "$1") || return 1
    [[ -n "$described" && "$described" == "$2" ]]
}

# Write the raw manifest of a reference to a file, emptying it at each attempt.
_raw_manifest_to_file() {
    docker buildx imagetools inspect "$1" --raw > "$2"
}

# Print the digest of the amd64 image that a registry reference holds: that of
# the image itself, or that of the one image for <os>/amd64 in an index.
# Usage: registry_image_digest <reference> <os>
registry_image_digest() {
    local ref="$1" os="$2" raw content_digest digest
    raw=$(mktemp) || return 1
    if ! retry_with_backoff 3 10 _raw_manifest_to_file "$ref" "$raw"; then
        rm -f -- "$raw"
        log_error "Could not read the manifest of $ref"
        return 1
    fi
    content_digest="sha256:$(sha256sum < "$raw" | cut -d' ' -f1)"
    if [[ "$ref" == *@* && "${ref##*@}" != "$content_digest" ]]; then
        rm -f -- "$raw"
        log_error "The registry answered $ref with the content of $content_digest"
        return 1
    fi
    digest=$(jq -r --arg os "$os" --arg self "$content_digest" '
        if (.manifests | type) == "array" then
            [ .manifests[] | select(.platform.os == $os and .platform.architecture == "amd64") | .digest ]
            | if length == 1 then .[0] else empty end
        elif (.config.digest | type) == "string" then $self
        else empty end' "$raw") || digest=""
    rm -f -- "$raw"
    if [[ ! "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then
        log_error "$ref holds no single ${os}/amd64 image"
        return 1
    fi
    printf '%s\n' "$digest"
}

# Make the SBOM of the amd64 image that a reference holds, read by the digest of
# the image, and give the signing step its subject. Fails, and gives nothing to
# sign, when the SBOM is missing or describes another image.
# Usage: generate_signable_sbom <reference> <os> <output_file>
# Outputs (GITHUB_OUTPUT): digest, sbom_file
generate_signable_sbom() {
    local ref="$1" os="$2" sbom_file="$3" repository digest
    repository="${ref%%@*}"
    [[ "${repository##*/}" == *:* ]] && repository="${repository%:*}"
    digest=$(registry_image_digest "$ref" "$os") || return 1
    generate_sbom "${repository}@${digest}" "$sbom_file" || return 1
    if ! sbom_describes_image "$sbom_file" "$digest"; then
        echo "::warning::The SBOM made for ${repository}@${digest} describes another image; it is not signed"
        return 1
    fi
    {
        echo "digest=$digest"
        echo "sbom_file=$sbom_file"
    } >> "$GITHUB_OUTPUT"
}

# jq filter: the packages that an SPDX document lists, without the one that
# stands for the image, each with its type ("other" when it declares none).
# shellcheck disable=SC2016 # jq variables
SPDX_LISTED_PACKAGES_JQ="$SPDX_DESCRIBED_PACKAGE_JQ"'
def package_url:
    [ .externalRefs[]?
      | select(.referenceType == "purl")
      | .referenceLocator | strings | select(startswith("pkg:")) ] | .[0];
def package_type:
    (package_url // "" | ltrimstr("pkg:") | split("/")[0]) as $type
    | if ($type // "") == "" then "other" else $type end;
def listed_packages:
    [spdx_described_package.SPDXID] as $image
    | [ .packages[]? | select(.SPDXID as $id | any($image[]; . == $id) | not) ];
'

# Print the packages of an SBOM as the site shows them: their number, in all and
# by type, and the list by type. Both count the same packages.
# Usage: sbom_package_view <sbom_file>
# Output: {"summary": {"total": N, "apk": N}, "packages": {"apk": [{"n", "v"}]}}
sbom_package_view() {
    jq -c "$SPDX_LISTED_PACKAGES_JQ"'
        listed_packages | map({type: package_type, n: .name, v: (.versionInfo // "")})
        | length as $total
        | group_by(.type)
        | {summary: ((map({key: .[0].type, value: length}) | from_entries) + {total: $total}),
           packages: (map({key: .[0].type, value: map({n, v})}) | from_entries)}' "$1"
}

# Extract SBOM summary (package counts by type), the image itself excluded
# Usage: extract_sbom_summary <sbom_file>
# Output: JSON {"total": N, "apk": N, "pip": N, ...}
extract_sbom_summary() (
    set -uo pipefail
    if [[ "$#" -ne 1 || -z "$1" ]]; then
        log_error "extract_sbom_summary requires an SBOM path"
        return 2
    fi
    local sbom_file="$1"

    if [[ ! -f "$sbom_file" ]]; then
        if ! printf '%s\n' '{"total": 0}'; then
            return 1
        fi
        return 0
    fi

    if ! jq "$SPDX_LISTED_PACKAGES_JQ"'
        listed_packages | length as $total
        | group_by(package_type)
        | map({key: (.[0] | package_type), value: length})
        | from_entries + {total: $total}
    ' "$sbom_file" 2>/dev/null; then
        log_error "Failed to extract SBOM summary: $sbom_file"
        return 1
    fi
    return 0
)

# Extract packages grouped by type (for dashboard drill-down)
# Usage: extract_sbom_packages <sbom_file>
# Output: JSON {"apk": [{"n":"busybox","v":"1.37.0"},...], "golang": [...], ...}

# Compare two SBOMs and produce changelog JSON
# Usage: compare_sboms <new_sbom> <old_sbom> <output_file>
# Output: JSON with added/removed/updated arrays + summary counts, written only when
#         both SBOMs are present.
# Returns: 0 when the changelog is written, or when the old SBOM is missing
#          (warning logged, output_file untouched); 1 on operational failures,
#          including an unreadable or malformed new SBOM; 2 on invalid arguments
#          or an output path that aliases an input SBOM; 3 on a malformed old
#          SBOM. The argument, alias and new-SBOM checks run before the
#          missing-old return, so a missing old SBOM still yields 1 or 2 when
#          one of them fails.
compare_sboms() (
    set -uo pipefail
    if [[ "$#" -ne 3 || -z "$1" || -z "$2" || -z "$3" ]]; then
        log_error "compare_sboms requires new SBOM, old SBOM, and output paths"
        return 2
    fi
    local new_sbom="$1"
    local old_sbom="$2"
    local output_file="$3"

    if [[ ! -f "$new_sbom" || ! -r "$new_sbom" ]]; then
        log_error "New SBOM is not readable: $new_sbom"
        return 1
    fi

    if [[ "$output_file" -ef "$new_sbom" || "$output_file" -ef "$old_sbom" ]]; then
        log_error "Changelog output aliases an input SBOM: $output_file"
        return 2
    fi

    local new_validation_status=0
    if jq -en '([limit(2; inputs)] | length == 1 and (.[0] | type == "object") and (.[0].packages | type == "array"))' -- "$new_sbom" >/dev/null 2>&1; then
        :
    else
        new_validation_status=$?
    fi
    if [[ "$new_validation_status" -ne 0 ]]; then
        log_error "New SBOM is malformed (must be one object with an array .packages): $new_sbom"
        return 1
    fi

    if [[ ! -f "$old_sbom" ]]; then
        log_warning "Old SBOM not found: $old_sbom — skipping comparison"
        return 0
    fi

    local old_validation_status=0
    if jq -en '([limit(2; inputs)] | length == 1 and (.[0] | type == "object") and (.[0].packages | type == "array"))' -- "$old_sbom" >/dev/null 2>&1; then
        :
    else
        old_validation_status=$?
    fi
    case "$old_validation_status" in
        0) ;;
        1|5)
            log_error "Old SBOM is malformed (missing or non-array .packages): $old_sbom"
            return 3
            ;;
        *)
            log_error "Failed to validate old SBOM (jq status $old_validation_status): $old_sbom"
            return 1
            ;;
    esac

    if [[ -d "$output_file" ]]; then
        log_error "Changelog output path is a directory: $output_file"
        return 1
    fi

    local output_dir generated_at
    if ! output_dir=$(dirname -- "$output_file"); then
        log_error "Failed to determine changelog output directory: $output_file"
        return 1
    fi
    if ! mkdir -p -- "$output_dir"; then
        log_error "Failed to create changelog output directory: $output_dir"
        return 1
    fi
    if ! generated_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ"); then
        log_error "Failed to determine changelog generation time"
        return 1
    fi

    # Read both SBOMs in jq so package data never travels through argv.
    if ! jq -n \
        --slurpfile new_sboms "$new_sbom" \
        --slurpfile old_sboms "$old_sbom" \
        --arg generated_at "$generated_at" \
    "$SPDX_LISTED_PACKAGES_JQ"'
        def purl_without_version:
            . as $purl |
            (try ($purl | capture("^(?<base>[^@]+)@[^?#]*(?<suffix>[?#].*)?$")) catch null) as $parts |
            if $parts == null then $purl else $parts.base + ($parts.suffix // "") end;

        def packages:
            listed_packages |
            map(
                select(.name != null) |
                ([.externalRefs // [] | .[] |
                    select(
                        .referenceCategory == "PACKAGE-MANAGER" and
                        .referenceType == "purl" and
                        (.referenceLocator | type == "string") and
                        (.referenceLocator | startswith("pkg:"))
                    ) | .referenceLocator] | first // null) as $purl |
                (.versionInfo // "") as $version |
                {
                    name: .name,
                    version: $version,
                    pkg_type: (if $purl then ($purl | ltrimstr("pkg:") | split("/")[0]) else "other" end),
                    identity: (if $purl and $version != "" then ($purl | purl_without_version) else "nopurl:" + .name end),
                    has_purl: ($purl != null)
                }
            );

        # Return the occurrences in $left whose versions are not matched by $right.
        def surplus($left; $right):
            ($right | group_by(.version) |
                map({key: .[0].version, value: length}) | from_entries) as $right_counts |
            reduce $left[] as $package
                ({seen: {}, result: []};
                    (.seen[$package.version] // 0) as $seen |
                    .seen[$package.version] = ($seen + 1) |
                    if $seen < ($right_counts[$package.version] // 0)
                    then . else .result += [$package] end
                ) | .result;

        ($old_sboms[0] | packages) as $old_pkgs |
        ($new_sboms[0] | packages) as $new_pkgs |
        ($old_pkgs | sort_by(.identity) | group_by(.identity) |
            map({key: .[0].identity, value: .}) | from_entries) as $old_groups |
        ($new_pkgs | sort_by(.identity) | group_by(.identity) |
            map({key: .[0].identity, value: .}) | from_entries) as $new_groups |
        ([($old_groups | keys[]), ($new_groups | keys[])] | unique) as $identities |
        reduce $identities[] as $identity
            ({added: [], removed: [], updated: []};
                ($old_groups[$identity] // []) as $old_group |
                ($new_groups[$identity] // []) as $new_group |
                (surplus($old_group; $new_group)) as $old_surplus |
                (surplus($new_group; $old_group)) as $new_surplus |
                if ($old_surplus | length) == 1 and
                   ($new_surplus | length) == 1 and
                   ($old_surplus[0].has_purl) then
                    .updated += [{
                        type: "updated",
                        name: $new_surplus[0].name,
                        pkg_type: $new_surplus[0].pkg_type,
                        from: $old_surplus[0].version,
                        to: $new_surplus[0].version
                    }]
                else
                    .removed += ($old_surplus | map({type: "removed", name, pkg_type, version})) |
                    .added += ($new_surplus | map({type: "added", name, pkg_type, version}))
                end
            ) |
        # A package that gains or loses its version has another identity on each
        # side: it is compared by its name, when the name says which one it is.
        reduce ((.removed + .added) | group_by(.name)[]) as $named (.;
            [$named[] | select(.type == "removed")] as $old |
            [$named[] | select(.type == "added")] as $new |
            if ($old | length) == 1 and ($new | length) == 1 and
               (($old[0].version == "") != ($new[0].version == "")) and
               ($old[0].pkg_type == $new[0].pkg_type or any($old[0], $new[0]; .pkg_type == "other")) then
                .removed -= $old | .added -= $new |
                .updated += [{
                    type: "updated",
                    name: $named[0].name,
                    pkg_type: (if $new[0].pkg_type == "other" then $old[0].pkg_type else $new[0].pkg_type end),
                    from: $old[0].version,
                    to: $new[0].version
                }]
            else . end
        ) |
        .added as $added |
        .removed as $removed |
        .updated as $updated |

        {
            generated_at: $generated_at,
            summary: {
                added: ($added | length),
                removed: ($removed | length),
                updated: ($updated | length)
            },
            changes: ($added + $removed + $updated | sort_by(.name))
        }
    ' > "$output_file"; then
        log_error "Failed to generate changelog: $output_file"
        return 1
    fi
    if [[ ! -f "$output_file" || ! -r "$output_file" ]] \
        || ! _is_single_json_type object "$output_file"; then
        log_error "Generated changelog is not readable valid JSON: $output_file"
        return 1
    fi

    local added removed updated
    if ! added=$(jq -er '.summary.added | select(type == "number" and . >= 0 and floor == .)' "$output_file") \
        || ! removed=$(jq -er '.summary.removed | select(type == "number" and . >= 0 and floor == .)' "$output_file") \
        || ! updated=$(jq -er '.summary.updated | select(type == "number" and . >= 0 and floor == .)' "$output_file"); then
        log_error "Generated changelog has invalid summary counts: $output_file"
        return 1
    fi
    log_info "Changelog: +$added -$removed ~$updated"
    return 0
)

_enrich_changelog_latest_results() {
    local queries_json="$1"
    local helper="${_DEPENDENCY_FRESHNESS_HELPER:-${_SBOM_UTILS_DIR}/dependency-freshness.sh}"
    local concurrency="${DEPENDENCY_FRESHNESS_CONCURRENCY:-4}"
    local max_concurrency=16
    local non_apk_encoded apk_encoded non_apk_results apk_results

    [[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=4
    if (( concurrency > max_concurrency )); then
        concurrency="$max_concurrency"
    fi
    non_apk_results="[]"
    apk_results="[]"

    non_apk_encoded=$(jq -r '.[] | select(.pkg_type != "apk") | @base64' <<< "$queries_json")
    if [[ -n "$non_apk_encoded" ]]; then
        if (( concurrency > 1 )); then
            non_apk_results=$(
                printf '%s\n' "$non_apk_encoded" \
                    | xargs -r -n1 -P "$concurrency" bash "$helper" __latest_worker \
                    | jq -s '.'
            )
        else
            non_apk_results=$(
                while IFS= read -r encoded; do
                    [[ -n "$encoded" ]] || continue
                    bash "$helper" __latest_worker "$encoded"
                done <<< "$non_apk_encoded" | jq -s '.'
            )
        fi
    fi

    # The repositories are read in the image and their indexes loaded once, before
    # the lookups: each lookup runs in a subshell, which keeps nothing it loads.
    apk_encoded=$(jq -r '.[] | select(.pkg_type == "apk") | @base64' <<< "$queries_json")
    if [[ -n "$apk_encoded" ]]; then
        apk_results=$(
            _freshness_load_apk_indexes || true
            while IFS= read -r encoded; do
                [[ -n "$encoded" ]] || continue
                _freshness_latest_worker "$encoded"
            done <<< "$apk_encoded" | jq -s '.'
        )
    fi

    jq -cn --argjson non_apk "$non_apk_results" --argjson apk "$apk_results" '$non_apk + $apk'
}

_enrich_changelog_add_enrichment() {
    local enrichments_json="$1"
    local pkg_type="$2"
    local name="$3"
    local installed="$4"
    local latest="$5"
    local freshness="$6"
    local latest_is_null=false

    [[ -z "$latest" || "$latest" == "null" ]] && latest_is_null=true

    jq -cn \
        --argjson enrichments "$enrichments_json" \
        --arg pkg_type "$pkg_type" \
        --arg name "$name" \
        --arg installed "$installed" \
        --arg latest "$latest" \
        --arg freshness "$freshness" \
        --argjson latest_is_null "$latest_is_null" \
        '$enrichments + [{
            pkg_type: $pkg_type,
            name: $name,
            installed: $installed,
            latest: (if $latest_is_null then null else $latest end),
            freshness: $freshness
        }]'
}

# Enrich compare_sboms output with latest-version and freshness metadata.
# Usage: enrich_changelog <changelog_file> [image_ref] [platform]
# image_ref and platform say which image's package repositories are asked.
enrich_changelog() (
    set -uo pipefail
    if [[ "$#" -lt 1 || "$#" -gt 3 || -z "$1" ]]; then
        log_error "enrich_changelog requires a changelog path"
        return 2
    fi
    local changelog_file="$1" image_ref="${2:-}" platform="${3:-}"

    if [[ ! -f "$changelog_file" ]]; then
        log_warning "Changelog not found for freshness enrichment: $changelog_file"
        return 0
    fi
    if ! jq -e '(.changes // empty | type) == "array"' "$changelog_file" >/dev/null 2>&1; then
        log_warning "Changelog has no changes[] array; skipping freshness enrichment: $changelog_file"
        return 0
    fi

    if ! declare -F _freshness_resolver_for >/dev/null 2>&1; then
        if [[ -f "${_SBOM_UTILS_DIR}/dependency-freshness.sh" ]]; then
            # shellcheck source=helpers/dependency-freshness.sh
            # shellcheck disable=SC1091
            if ! source "${_SBOM_UTILS_DIR}/dependency-freshness.sh"; then
                log_error "Failed to load dependency-freshness helper"
                return 1
            fi
            # dependency-freshness.sh has file-scope errexit; this public
            # function continues to use its explicit return-value contract.
            set +e
        else
            log_warning "dependency-freshness helper unavailable; skipping enrichment"
            return 0
        fi
    fi

    if ! _freshness_reset_apk_state; then
        log_error "Failed to reset dependency freshness state"
        return 1
    fi
    unset DEPENDENCY_FRESHNESS_IMAGE_REF DEPENDENCY_FRESHNESS_PLATFORM

    if [[ -n "$image_ref" ]]; then
        export DEPENDENCY_FRESHNESS_IMAGE_REF="$image_ref"
    fi
    if [[ -n "$platform" ]]; then
        export DEPENDENCY_FRESHNESS_PLATFORM="$platform"
    fi

    local eligible_json eligible_count queries_json latest_results
    local max_queries_raw max_queries query_count skipped_count skipped_queries_json skipped_results_json
    if ! eligible_json=$(jq -c '
        [
            .changes[]?
            | select(.type == "updated" or .type == "added")
            | select(.pkg_type != null and .name != null)
            | {pkg_type, name, installed: (.to // .version // null)}
            | select((.installed // "") != "")
        ]
    ' "$changelog_file"); then
        log_error "Failed to read changelog changes: $changelog_file"
        return 1
    fi
    if ! eligible_count=$(jq -er 'length | select(type == "number")' <<< "$eligible_json"); then
        log_error "Failed to count eligible changelog changes: $changelog_file"
        return 1
    fi
    if [[ "$eligible_count" -eq 0 ]]; then
        return 0
    fi

    if ! queries_json=$(jq -c 'sort_by([.pkg_type, .name]) | unique_by([.pkg_type, .name])' <<< "$eligible_json"); then
        log_error "Failed to construct dependency freshness queries: $changelog_file"
        return 1
    fi
    if ! query_count=$(jq -er 'length | select(type == "number")' <<< "$queries_json"); then
        log_error "Failed to count dependency freshness queries: $changelog_file"
        return 1
    fi
    max_queries_raw="${DEPENDENCY_FRESHNESS_MAX_QUERIES:-200}"
    if [[ "$max_queries_raw" =~ ^[0-9]+$ ]]; then
        max_queries=$((10#$max_queries_raw))
    else
        max_queries=200
    fi
    skipped_results_json="[]"
    if (( query_count > max_queries )); then
        skipped_count=$((query_count - max_queries))
        if ! skipped_queries_json=$(jq -c --argjson max "$max_queries" '.[$max:]' <<< "$queries_json"); then
            log_error "Failed to select skipped dependency freshness queries: $changelog_file"
            return 1
        fi
        if ! skipped_results_json=$(jq -c '
            map({
                pkg_type,
                name,
                latest: null,
                query_failed: false,
                skipped: true
            })
        ' <<< "$skipped_queries_json"); then
            log_error "Failed to mark skipped dependency freshness queries: $changelog_file"
            return 1
        fi
        if ! queries_json=$(jq -c --argjson max "$max_queries" '.[0:$max]' <<< "$queries_json"); then
            log_error "Failed to limit dependency freshness queries: $changelog_file"
            return 1
        fi
        log_warning "Dependency freshness query cap reached: checking ${max_queries} of ${query_count} unique packages; skipped ${skipped_count} packages as not-computed (set DEPENDENCY_FRESHNESS_MAX_QUERIES to adjust)"
    fi

    if ! latest_results=$(_enrich_changelog_latest_results "$queries_json"); then
        log_warning "Dependency freshness latest-version batch failed; marking affected checks as query-failed"
        latest_results="[]"
    elif ! jq -e 'type == "array"' <<< "$latest_results" >/dev/null 2>&1; then
        log_warning "Dependency freshness latest-version batch returned malformed JSON; marking affected checks as query-failed"
        latest_results="[]"
    fi
    if ! latest_results=$(jq -cn --argjson latest "$latest_results" --argjson skipped "$skipped_results_json" '$latest + $skipped'); then
        log_error "Failed to combine dependency freshness results: $changelog_file"
        return 1
    fi

    local enrichments row pkg_type name installed resolver latest_record latest query_failed skipped freshness version_gt_status
    enrichments="[]"
    local eligible_rows
    if ! eligible_rows=$(jq -c '.[]' <<< "$eligible_json"); then
        log_error "Failed to enumerate eligible changelog changes: $changelog_file"
        return 1
    fi
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        if ! pkg_type=$(jq -er '.pkg_type | select(type == "string")' <<< "$row") \
            || ! name=$(jq -er '.name | select(type == "string")' <<< "$row") \
            || ! installed=$(jq -er '.installed | select(type == "string")' <<< "$row") \
            || ! resolver=$(_freshness_resolver_for "$pkg_type"); then
            log_error "Failed to read dependency freshness query: $changelog_file"
            return 1
        fi

        if ! latest_record=$(jq -c --arg pkg_type "$pkg_type" --arg name "$name" '
            map(select(.pkg_type == $pkg_type and .name == $name)) | first // {latest:null, query_failed:true}
        ' <<< "$latest_results"); then
            log_error "Failed to select dependency freshness result: $changelog_file"
            return 1
        fi
        if ! latest=$(jq -r '.latest // "null"' <<< "$latest_record") \
            || ! query_failed=$(jq -r 'if has("query_failed") then .query_failed else true end' <<< "$latest_record") \
            || ! skipped=$(jq -r 'if has("skipped") then .skipped else false end' <<< "$latest_record"); then
            log_error "Failed to read dependency freshness result: $changelog_file"
            return 1
        fi
        if [[ "$query_failed" != "true" && "$query_failed" != "false" ]] \
            || [[ "$skipped" != "true" && "$skipped" != "false" ]]; then
            log_error "Dependency freshness result has invalid flags: $changelog_file"
            return 1
        fi
        freshness="not-computed"

        if [[ -z "$resolver" ]]; then
            freshness="not-computed"
        elif [[ "$skipped" == "true" ]]; then
            freshness="not-computed"
        elif [[ "$query_failed" == "true" ]]; then
            freshness="query-failed"
        elif [[ "$latest" != "null" && "$installed" == "$latest" ]]; then
            freshness="up-to-date"
        elif [[ "$latest" != "null" ]]; then
            if _freshness_version_gt "$pkg_type" "$latest" "$installed"; then
                freshness="update-available"
            else
                version_gt_status=$?
                if [[ "$version_gt_status" -eq 2 ]]; then
                    freshness="not-computed"
                else
                    freshness="up-to-date"
                fi
            fi
        else
            freshness="query-failed"
        fi

        if ! enrichments=$(_enrich_changelog_add_enrichment \
            "$enrichments" "$pkg_type" "$name" "$installed" "$latest" "$freshness"); then
            log_error "Failed to construct dependency freshness enrichment: $changelog_file"
            return 1
        fi
    done <<< "$eligible_rows"

    local tmp_file
    if ! tmp_file=$(mktemp); then
        log_error "Failed to create temporary enriched changelog: $changelog_file"
        return 1
    fi
    if ! jq --argjson enrichments "$enrichments" '
        def installed_version: .to // .version;
        ($enrichments
            | map({
                key: ([.pkg_type, .name, .installed] | @json),
                value: {latest, freshness}
              })
            | from_entries) as $enrichment_map
        | .changes = ((.changes // []) | map(
            if (.type == "updated" or .type == "added") then
                ([.pkg_type, .name, installed_version] | @json) as $key
                | if $enrichment_map[$key] then . + $enrichment_map[$key] else . end
            else
                .
            end
          ))
    ' "$changelog_file" > "$tmp_file"; then
        rm -f -- "$tmp_file"
        log_warning "Dependency freshness enrichment failed; leaving changelog unchanged: $changelog_file"
        return 1
    fi
    if [[ ! -f "$tmp_file" || ! -r "$tmp_file" ]] \
        || ! _is_single_json_type object "$tmp_file"; then
        rm -f -- "$tmp_file"
        log_warning "Dependency freshness enrichment produced invalid JSON: $changelog_file"
        return 1
    fi
    if ! mv "$tmp_file" "$changelog_file"; then
        rm -f -- "$tmp_file"
        log_warning "Dependency freshness enrichment failed while writing changelog: $changelog_file"
        return 1
    fi
    log_info "Dependency freshness enriched: $changelog_file"
    return 0
)
