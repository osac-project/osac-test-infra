#!/usr/bin/env bash
# Publish the captured golden image (qcow2 + .meta) as an OCI artifact.
#
#   push-golden.sh <golden-image> <ref> [ref...]
#
# The disk is published as slices of PART_SIZE, one OCI layer each, so a pull
# can fetch whole blobs (measured ~165 MB/s) instead of HTTP ranges (~11 MB/s
# per connection), which is the difference between ~12 and ~44 minutes for the
# golden. Each slice is compressed with zstd when PART_COMPRESSION is a level;
# `off` (or empty) publishes raw slices, which is what artifacts published
# before this script have.
#
# The capture dates travel as manifest annotations so the weekly freshness
# check can read them with a single manifest fetch instead of pulling the disk.
#
# Environment:
#   PART_SIZE         slice size, `split` syntax (default 8G)
#   PART_COMPRESSION  zstd level (default 3); `off`/empty publishes raw slices
#   PART_TYPE         media type of a raw slice
#   PART_TYPE_ZSTD    media type of a compressed slice
#   REGISTRY_CONFIG   docker config for oras, when it has no other login
set -euo pipefail

usage() { echo "usage: push-golden.sh <golden-image> <ref> [ref...]" >&2; exit 2; }

image="${1:-}"
[[ -n "$image" ]] || usage
shift
[[ $# -ge 1 ]] || usage

PART_SIZE="${PART_SIZE:-8G}"
PART_COMPRESSION="${PART_COMPRESSION:-3}"
PART_TYPE="${PART_TYPE:-application/vnd.osac.vast-golden.qcow2.part}"
PART_TYPE_ZSTD="${PART_TYPE_ZSTD:-application/vnd.osac.vast-golden.qcow2.part.zstd}"

[[ -f "$image" ]] || { echo "ERROR: $image does not exist; run make capture-golden" >&2; exit 2; }

meta="$image.meta"
[[ -f "$meta" ]] || { echo "ERROR: $meta does not exist; run make capture-golden" >&2; exit 2; }
captured="$(sed -n 's/^captured=//p' "$meta")"
expires="$(sed -n 's/^license_expires=//p' "$meta")"
[[ -n "$expires" ]] || { echo "ERROR: no license_expires in $meta" >&2; exit 2; }

name="$(basename "$image")"
full_size="$(stat -c %s "$image")"
part_size="$(numfmt --from=iec "$PART_SIZE")"
full="$(sha256sum "$image" | cut -d' ' -f1)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT INT TERM

# `split --filter` compresses each slice as it is written, so the uncompressed
# 109 GiB never exists as a second copy on a host that already holds the image.
if [[ -n "$PART_COMPRESSION" && "$PART_COMPRESSION" != off ]]; then
    part_type="$PART_TYPE_ZSTD"
    split -b "$PART_SIZE" --numeric-suffixes=0 --suffix-length=3 \
        --filter="zstd -${PART_COMPRESSION} -T4 -c > \"\$FILE.zst\"" \
        "$image" "$work/$name.part-"
    extra_annotation=(--annotation "osac.vast.part-compression=zstd")
else
    part_type="$PART_TYPE"
    split -b "$PART_SIZE" --numeric-suffixes=0 --suffix-length=3 \
        "$image" "$work/$name.part-"
    extra_annotation=()
fi

cp "$meta" "$work/$name.meta"
count="$(find "$work" -name "$name.part-*" | wc -l)"
if [[ "$count" -lt 1 ]]; then
    echo "ERROR: split produced no parts" >&2
    exit 2
fi

# oras matches credentials by registry host, but an OCP pull secret carries a
# plain "quay.io" entry for Red Hat's registry while the CI bot account -- the
# only one allowed to push -- lives under "quay.io/<org>", the same shape
# pull-vast-artifact.sh reads. Handing the secret to oras unchanged made it
# authenticate as Red Hat, and the push failed with 401 Unauthorized
# (run 48509759423). The host entry is rewritten from the namespace-scoped one,
# falling back to QUAY_USER/QUAY_PASSWORD when the config has no entry.
auth=()
if [[ -n "${REGISTRY_CONFIG:-}" || ( -n "${QUAY_USER:-}" && -n "${QUAY_PASSWORD:-}" ) ]]; then
    _auth_file="$(mktemp)"
    trap 'rm -f "${_auth_file:-}"' EXIT
    python3 - "${REGISTRY_CONFIG:-}" "$_auth_file" "$@" <<'PY'
import base64, json, os, sys

cfg, out, refs = sys.argv[1], sys.argv[2], sys.argv[3:]
try:
    auths = dict(json.load(open(cfg)).get("auths") or {})
except Exception:
    auths = {}


def credential(host, repo):
    for key in (f"{host}/{repo.split('/')[0]}", host):
        entry = auths.get(key) or {}
        if entry.get("auth"):
            return entry["auth"]
        if entry.get("username") and entry.get("password"):
            return base64.b64encode(f"{entry['username']}:{entry['password']}".encode()).decode()
    user, password = os.environ.get("QUAY_USER", ""), os.environ.get("QUAY_PASSWORD", "")
    if user and password:
        return base64.b64encode(f"{user}:{password}".encode()).decode()
    return None


for ref in refs:
    if "/" not in ref:
        continue
    host, repo = ref.split("/", 1)
    found = credential(host, repo.split(":", 1)[0])
    if found:
        auths[host] = {"auth": found}

with open(out, "w") as handle:
    json.dump({"auths": auths}, handle)
os.chmod(out, 0o600)
PY
    auth=(--registry-config "$_auth_file")
fi

cd "$work"
for ref in "$@"; do
    [[ -n "$ref" ]] || continue
    args=()
    for part in "$name".part-*; do args+=("$part:$part_type"); done
    oras push "${auth[@]}" "$ref" \
        --annotation "osac.vast.captured=$captured" \
        --annotation "osac.vast.license-expires=$expires" \
        --annotation "osac.vast.part-name=$name" \
        --annotation "osac.vast.part-count=$count" \
        --annotation "osac.vast.part-size=$part_size" \
        --annotation "osac.vast.full-size=$full_size" \
        --annotation "osac.vast.full-sha256=$full" \
        "${extra_annotation[@]}" \
        --artifact-type application/vnd.osac.vast-golden.v1 \
        "${args[@]}" "$name.meta:application/vnd.osac.vast-golden.meta"
    echo "published $ref ($count part(s) of $PART_SIZE + meta)"
done
