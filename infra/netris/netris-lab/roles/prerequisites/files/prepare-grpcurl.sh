#!/bin/bash
set -euo pipefail

archive="$1"
# Version and SHA-256 of the Linux x86_64 archive from the release checksums.
read -r version checksum < "${BASH_SOURCE[0]%/*}/grpcurl-release"
tarball="grpcurl_${version}_linux_x86_64.tar.gz"

verify() {
    [[ -f "$1" && ! -L "$1" ]] &&
        printf '%s  %s\n' "$checksum" "$1" | sha256sum --check --status
}

if verify "$archive"; then
    exit 0
fi

mkdir -p -- "$(dirname -- "$archive")"
temp="$(mktemp "${archive}.XXXXXX")"
trap 'rm -f -- "$temp"' EXIT
# curl avoids Ansible get_url's CA loading failure after the host package upgrades.
# Retry transient release errors, including HTTP 618, within this download's budget.
curl --disable --fail --location --silent --show-error \
    --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 30 \
    --output "$temp" "https://github.com/fullstorydev/grpcurl/releases/download/v${version}/${tarball}"
if ! verify "$temp"; then
    echo 'Downloaded grpcurl release archive failed SHA-256 verification' >&2
    exit 1
fi
mv -fT -- "$temp" "$archive"
