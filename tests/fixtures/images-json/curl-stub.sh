#!/usr/bin/env bash
# curl stand-in serving a fake registry and a fake published site from files.
#
# Files live in $STUB_ROOT at the path of the URL without its scheme, for
# example ghcr.io/v2/oorabona/tor/manifests/1.0. A "<file>.status" beside one
# holds the HTTP status to answer; without it, an existing file answers 200 and
# a missing one 404. Every requested URL is appended to $STUB_ROOT/calls.
out="" headers="" fail=0 url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -D) headers="$2"; shift ;;
        -H | -u | --connect-timeout | --max-time | --retry | --max-filesize) shift ;;
        --fail) fail=1 ;;
        --*) ;;
        -*) [[ "$1" == *f* ]] && fail=1 ;;
        *) url="$1" ;;
    esac
    shift
done
printf '%s\n' "$url" >> "$STUB_ROOT/calls"

if [[ "$url" == https://ghcr.io/token\?* ]]; then
    printf '{"token":"stub"}'
    exit 0
fi

file="$STUB_ROOT/${url#https://}"
status=200
[[ -f "$file" ]] || status=404
[[ -f "$file.status" ]] && status="$(<"$file.status")"
body=/dev/null
[[ -f "$file" ]] && body="$file"

if [[ -n "$headers" ]]; then
    printf 'HTTP/2 %s\r\ndocker-content-digest: sha256:%s\r\n\r\n' \
        "$status" "$(sha256sum < "$body" | cut -d' ' -f1)" > "$headers"
fi
if (( fail && status >= 400 )); then
    exit 22
fi
if [[ -n "$out" ]]; then
    cat "$body" > "$out"
else
    cat "$body"
fi
