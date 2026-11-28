# shellcheck shell=bash
# Read-only GHCR manifest stand-in for cleanup-outdated-tags.sh tests whose
# listings use the placeholder digests sha256:aaaa..., sha256:bbbb..., and so on.
# sha256:aaaa... is an index whose only child is sha256:bbbb..., and
# sha256:cccc... an index whose only child is sha256:dddd...; every other
# digest is a plain OCI image manifest. Token requests answer a fixed token.

_topology_digest() {
    printf 'sha256:%s' "$(printf "${1}%.0s" {1..64})"
}

curl() {
    local url="${*: -1}" ref child=""
    case "$url" in
        *"ghcr.io/token"*) printf '%s\n' '{"token":"registry-token"}' ;;
        *"/manifests/"*)
            ref="${url##*/manifests/}"
            [[ "$ref" != "$(_topology_digest a)" ]] || child="$(_topology_digest b)"
            [[ "$ref" != "$(_topology_digest c)" ]] || child="$(_topology_digest d)"
            if [[ -n "$child" ]]; then
                printf '{"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"%s"}]}\n' "$child"
            else
                printf '%s\n' '{"mediaType":"application/vnd.oci.image.manifest.v1+json"}'
            fi
            ;;
        *) printf 'unexpected curl request: %s\n' "$*" >&2; return 1 ;;
    esac
}
