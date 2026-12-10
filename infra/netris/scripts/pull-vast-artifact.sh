#!/usr/bin/env bash
# Pull a published VAST artifact (base image, golden image) from the registry.
#
# Two shapes are supported:
#
#   * **parts** -- the artifact carries the disk as several layers
#     (`*.part`, one file per slice, ordered by their image title). Each part is
#     fetched as a *whole blob*, which is the fast path; measured on the runner:
#     a plain GET ran at ~165 MB/s while a range request managed ~11 MB/s per
#     connection. Fetching parts needs no `Range` header at all, and each part is
#     far inside quay's 600 s pre-signed window. A part may be a zstd frame
#     (`*.part.zstd`, what push-golden publishes now): it is decompressed into
#     the assembled file and deleted as it is consumed, so the pulled disk is a
#     plain qcow2 and peak disk stays one image, not two.
#   * **one layer** -- the older single-blob artifact. quay redirects a blob
#     request to its CDN with a URL that expires after 600 s (X-Amz-Expires=600),
#     so a 100 GiB layer cannot be fetched in one request. This path fetches it in
#     `--chunk-size` ranges, asking for a fresh redirect per range, and retries a
#     range on its own. Slower than the parts path -- use it only for artifacts
#     that predate the split.
#
# Either way the result is verified against the layer digest (single layer) or
# the `osac.vast.full-sha256` annotation (parts) before it appears under its real
# name, so a partial download is never mistaken for a good one.
#
#   pull-vast-artifact.sh --ref <host/repo:tag> --dest-dir <dir> \
#     [--registry-config <docker config>] [--media-type <type>]... \
#     [--reassemble-name <name>] [--chunk-size <bytes>] [--parallel <n>]
set -euo pipefail

CHUNK_SIZE="${PULL_CHUNK_SIZE:-$((2 * 1024 * 1024 * 1024))}"
PARALLEL="${PULL_PARALLEL:-4}"
# A blob this small finishes inside one signing window at any sane rate, and one
# connection measured ~2x a chunked pull, so do not chunk what does not need it.
SINGLE_MAX="${PULL_SINGLE_MAX:-$((16 * 1024 * 1024 * 1024))}"
# A large single-layer blob gets one whole-GET attempt before falling back to
# ranges: the base image (24 GB) crosses in ~145 s that way, and if the link is
# slow enough that the request dies at the 600 s window, the ranged path still
# works. Beyond this, do not waste an attempt -- the golden layer is far too big.
WHOLE_TRY_MAX="${PULL_WHOLE_TRY_MAX:-$((32 * 1024 * 1024 * 1024))}"
# https everywhere real; overridable so the pull path can be exercised against a
# local registry in a test.
SCHEME="${PULL_SCHEME:-https}"
REF=""
DEST=""
REGISTRY_CONFIG=""
REASSEMBLE=""
MEDIA_TYPES=()

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ref) REF="${2:?}"; shift 2 ;;
        --dest-dir) DEST="${2:?}"; shift 2 ;;
        --registry-config) REGISTRY_CONFIG="${2:?}"; shift 2 ;;
        --media-type) MEDIA_TYPES+=("${2:?}"); shift 2 ;;
        --reassemble-name) REASSEMBLE="${2:?}"; shift 2 ;;
        --chunk-size) CHUNK_SIZE="${2:?}"; shift 2 ;;
        --parallel) PARALLEL="${2:?}"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "unknown argument: $1" >&2; usage ;;
    esac
done

[[ -n "$REF" && -n "$DEST" ]] || usage
[[ ${#MEDIA_TYPES[@]} -gt 0 ]] || { echo "at least one --media-type is required" >&2; exit 2; }
mkdir -p "$DEST"

_host="${REF%%/*}"
_rest="${REF#*/}"
_repo="${_rest%:*}"
_tag="${_rest##*:}"
[[ "$_tag" != "$_rest" ]] || _tag="latest"
printf 'ref=%s\nhost=%s\nrepo=%s\ntag=%s\n' "$REF" "$_host" "$_repo" "$_tag"

_mb() { echo $(( ${1%.*} / 1024 / 1024 )); }

# Credentials are matched by registry host by most clients, but an OCP pull
# secret also carries a plain "quay.io" entry for Red Hat's registry, while the
# CI bot account lives under "quay.io/<org>". Prefer the namespace-scoped entry.
_basic_auth() {
    local cfg="$1" host="$2" repo="$3"
    [[ -n "$cfg" && -r "$cfg" ]] || return 0
    python3 - "$cfg" "$host" "$repo" <<'PY'
import base64, json, sys
cfg, host, repo = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    auths = json.load(open(cfg)).get("auths", {})
except Exception:
    sys.exit(0)
namespace = f"{host}/{repo.split('/')[0]}"
for key in (namespace, host, *(k for k in auths if k.startswith(host + "/") and k != namespace)):
    entry = auths.get(key) or {}
    if entry.get("auth"):
        print(entry["auth"]); sys.exit(0)
    if entry.get("username"):
        print(base64.b64encode(f"{entry['username']}:{entry['password']}".encode()).decode()); sys.exit(0)
PY
}

AUTH_B64="$(_basic_auth "$REGISTRY_CONFIG" "$_host" "$_repo")"
if [[ -z "$AUTH_B64" && -n "${QUAY_USER:-}" && -n "${QUAY_PASSWORD:-}" ]]; then
    AUTH_B64="$(printf '%s:%s' "$QUAY_USER" "$QUAY_PASSWORD" | base64 -w0)"
fi
[[ -n "$AUTH_B64" ]] || { echo "no credentials for $_host in ${REGISTRY_CONFIG:-<none>}" >&2; exit 1; }

_token() {
    curl -sS -f -H "Authorization: Basic ${AUTH_B64}" \
        "${SCHEME}://${_host}/v2/auth?service=${_host}&scope=repository:${_repo}:pull" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])'
}
export -f _token
export _host _repo AUTH_B64

# Only the redirect target is wanted. -r 0-0 keeps a registry that serves the
# blob directly (no redirect) from sending the whole blob to /dev/null.
_redirect() {
    curl -sS -f -r 0-0 -o /dev/null -w '%{redirect_url}' \
        -H "Authorization: Bearer $(_token)" \
        "${SCHEME}://${_host}/v2/${_repo}/blobs/$1"
}

# Fetch one blob/range, following a CDN redirect when the registry gives one and
# otherwise asking the registry directly (with the bearer token).
_blob_curl() {  # <digest> <out> [extra curl args...]
    local digest="$1" out="$2"; shift 2
    local url; url="$(_redirect "$digest")"
    if [[ -n "$url" ]]; then
        curl -sS -f "$@" -o "$out" "$url"
    else
        curl -sS -f "$@" -o "$out" -H "Authorization: Bearer $(_token)" \
            "${SCHEME}://${_host}/v2/${_repo}/blobs/${digest}"
    fi
}

# A whole blob, no Range header: the fast path. `resume` continues a transfer
# the CDN cut mid-body -- quay's pre-signed URL lives 600 s, and a slow link
# needs longer than that for a multi-GiB part -- from what is already on disk,
# with a fresh redirect because the previous signed URL died. Verification and
# the retry policy stay in _ensure_blob.
_fetch_blob() {  # <digest> <out> [resume]
    local digest="$1" out="$2" resume="${3:-0}"
    if [[ "$resume" == 1 && -s "$out" ]]; then
        _blob_curl "$digest" "$out" -C -
    else
        _blob_curl "$digest" "$out"
    fi
}

# Fetch one blob unless a good copy is already there: size and the layer digest
# must both match. This is what makes an interrupted pull resumable -- a re-run
# keeps the parts that verified and fetches only what is missing or corrupt, so
# a step that times out does not throw away half the artifact.
# The download goes to <out>.partial and is renamed only once it verified, so a
# cancelled pull never leaves a file under the name callers test for.
_ensure_blob() {  # <digest> <size> <out>
    local digest="$1" size="$2" out="$3" tmp="$3.partial" attempt have resume=0
    if [[ -f "$out" && "$(stat -c %s "$out")" == "$size" ]] &&
       _verify "${digest#sha256:}" "$out"; then
        echo "already present: ${out##*/}"
        return 0
    fi
    for attempt in 1 2 3 4 5; do
        if _fetch_blob "$digest" "$tmp" "$resume" &&
           [[ "$(stat -c %s "$tmp" 2>/dev/null)" == "$size" ]] &&
           _verify "${digest#sha256:}" "$tmp"; then
            mv -f "$tmp" "$out"
            return 0
        fi
        have="$(stat -c %s "$tmp" 2>/dev/null || echo 0)"
        if (( have >= size )); then
            # Complete but wrong (or the far end ignored the Range and appended):
            # start over rather than resume onto a bad file.
            rm -f "$tmp"
            have=0
            resume=0
        else
            resume=1
        fi
        echo "${out##*/}: attempt ${attempt} incomplete (${have} of ${size} bytes), resuming" >&2
        sleep $(( attempt * 5 ))
    done
    return 1
}

# One byte range, with a fresh redirect each time (the URL lives 600 s).
_fetch_range() {
    local digest="$1" start="$2" end="$3" out="$4" attempt
    for attempt in 1 2 3 4 5; do
        if _blob_curl "$digest" "$out" -r "${start}-${end}"; then
            return 0
        fi
        echo "range ${out##*/} attempt ${attempt} failed" >&2
        sleep $((attempt * 5))
    done
    return 1
}

# Throughput probe: bytes/second over one request, 15 s at most.
_probe() {  # <digest> [curl args...]
    local digest="$1"; shift
    local url; url="$(_redirect "$digest")"
    if [[ -n "$url" ]]; then
        curl -s -o /dev/null -m 15 "$@" -w '%{speed_download}' "$url" || echo 0
    else
        curl -s -o /dev/null -m 15 "$@" -w '%{speed_download}' \
            -H "Authorization: Bearer $(_token)" \
            "${SCHEME}://${_host}/v2/${_repo}/blobs/${digest}" || echo 0
    fi
}

_verify() {  # <sha256-hex> <file>
    printf '%s  %s\n' "$1" "$2" | sha256sum -c --status -
}

_token >/dev/null  # fail fast on bad credentials
MANIFEST="$(curl -sS -f -H "Authorization: Bearer $(_token)" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    "${SCHEME}://${_host}/v2/${_repo}/manifests/${_tag}")"

# A command substitution, not mapfile < <(...): set -e must see the parser fail.
LAYERS_TXT="$(MANIFEST="$MANIFEST" python3 - "${MEDIA_TYPES[@]}" <<'PY'
import json, os, sys
wanted = set(sys.argv[1:])
for layer in json.loads(os.environ["MANIFEST"]).get("layers", []):
    if layer.get("mediaType") in wanted:
        title = (layer.get("annotations") or {}).get("org.opencontainers.image.title") or layer["digest"].split(":")[1][:16]
        # The title becomes a file name under --dest-dir (and this runs as root):
        # only a plain base name is accepted.
        if not title or "/" in title or title in (".", "..") or "\t" in title or "\n" in title:
            sys.exit(f"refusing layer title {title!r}: not a plain file name")
        print(f"{layer['digest']}\t{layer['size']}\t{title}\t{layer['mediaType']}")
PY
)"
LAYERS=()
[[ -z "$LAYERS_TXT" ]] || mapfile -t LAYERS <<<"$LAYERS_TXT"
[[ ${#LAYERS[@]} -gt 0 ]] || { echo "no layer matched ${MEDIA_TYPES[*]} in $REF" >&2; exit 1; }

_annotation() {  # <key>
    MANIFEST="$MANIFEST" python3 - "$1" <<'PY'
import json, os, sys
print((json.loads(os.environ["MANIFEST"]).get("annotations") or {}).get(sys.argv[1], ""))
PY
}

# Parts are assembled; a small standalone layer (the .meta file) is a whole
# blob; a large single layer is the legacy artifact and must be ranged, because
# one request cannot cross quay's 600 s window.
PART_SET=(); WHOLE_SET=(); RANGED_SET=()
for entry in "${LAYERS[@]}"; do
    IFS=$'\t' read -r digest size title media <<<"$entry"
    if [[ "$media" == *.part || "$media" == *.part.zstd ]]; then
        # 1 when the layer holds a zstd frame rather than raw disk bytes.
        compressed=0
        [[ "$media" == *.zstd ]] && compressed=1
        PART_SET+=("$digest"$'\t'"$size"$'\t'"$title"$'\t'"$compressed")
    elif (( size <= SINGLE_MAX )) || [[ "$title" == *.meta ]]; then
        WHOLE_SET+=("$digest"$'\t'"$size"$'\t'"$title")
    else
        RANGED_SET+=("$digest"$'\t'"$size"$'\t'"$title")
    fi
done

# --- small standalone layers (the .meta file): whole blob ----------------------
# First, so the parts section's early exit for an assembled disk that is
# already present cannot skip a .meta a previous run failed to fetch.
for entry in "${WHOLE_SET[@]}"; do
    IFS=$'\t' read -r digest size title <<<"$entry"
    target="${DEST}/${title}"
    _ensure_blob "$digest" "$size" "$target" ||
        { echo "ERROR: could not fetch $target" >&2; exit 1; }
    echo "pulled: $target ($(numfmt --to=iec "$size"), sha256 ok)"
done

# --- parts: whole-blob GETs, concatenated in title order -----------------------
if [[ ${#PART_SET[@]} -gt 0 ]]; then
    part_name="${REASSEMBLE:-$(_annotation osac.vast.part-name)}"
    [[ -n "$part_name" ]] || part_name="vast_5_4-golden.qcow2"
    if [[ "$part_name" == */* || "$part_name" == . || "$part_name" == .. ]]; then
        echo "refusing part name '${part_name}': not a plain file name" >&2; exit 1
    fi
    final="${DEST}/${part_name}"
    # full-size is the assembled size; the sum of layer sizes is what crosses the
    # wire, and the two differ once the parts are compressed. Older artifacts
    # carry neither annotation and are uncompressed, so the sum is the size.
    full_size="$(_annotation osac.vast.full-size)"
    part_size="$(_annotation osac.vast.part-size)"
    wire=0
    for p in "${PART_SET[@]}"; do IFS=$'\t' read -r _ s _ _ <<<"$p"; wire=$(( wire + s )); done
    total="${full_size:-0}"
    [[ "$total" -gt 0 ]] || total="$wire"

    if [[ -f "$final" && "$(stat -c %s "$final")" == "$total" ]] &&
       want="$(_annotation osac.vast.full-sha256)" && [[ -n "$want" ]] && _verify "$want" "$final"; then
        echo "already present: $final ($(numfmt --to=iec "$total"), sha256 ok)"
        exit 0
    fi

    if [[ "$wire" != "$total" ]]; then
        echo "pulling ${#PART_SET[@]} part(s), $(numfmt --to=iec "$wire") compressed -> $(numfmt --to=iec "$total") on disk, whole-blob GETs ${PARALLEL} at a time"
    else
        echo "pulling ${#PART_SET[@]} part(s), $(numfmt --to=iec "$total") total, whole-blob GETs ${PARALLEL} at a time"
    fi
    started=$(date +%s)
    pids=(); files=()
    declare -A compressed_of=()
    for p in "${PART_SET[@]}"; do
        IFS=$'\t' read -r digest size title compressed <<<"$p"
        out="${DEST}/${title}"
        files+=("$out")
        compressed_of["$out"]="$compressed"
        _ensure_blob "$digest" "$size" "$out" &
        pids+=($!)
        while (( $(jobs -rp | wc -l) >= PARALLEL )); do sleep 1; done
    done
    failed=0
    for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
    (( failed == 0 )) || { echo "a part failed to download; keeping ${#files[@]} partial files" >&2; exit 1; }

    mapfile -t ordered < <(printf '%s\n' "${files[@]}" | sort)
    # Assemble in title order, decompressing each compressed part straight into
    # the output and deleting it as it is consumed: a compressed pull's peak disk
    # is therefore the assembled file plus what is still on the wire, not both
    # whole sets. A part that does not decompress leaves no file behind.
    : > "$final.partial"
    last="${ordered[-1]}"
    for f in "${ordered[@]}"; do
        before=$(stat -c %s "$final.partial")
        if [[ "${compressed_of[$f]}" == 1 ]]; then
            if ! zstd -dc "$f" >> "$final.partial"; then
                echo "ERROR: ${f##*/} did not decompress" >&2
                rm -f "$final.partial"
                exit 1
            fi
        else
            cat "$f" >> "$final.partial"
        fi
        grew=$(( $(stat -c %s "$final.partial") - before ))
        if [[ -n "$part_size" && "$f" != "$last" && "$grew" != "$part_size" ]]; then
            echo "ERROR: ${f##*/} unpacked to ${grew} bytes, expected ${part_size}" >&2
            rm -f "$final.partial"
            exit 1
        fi
        rm -f "$f"
    done
    got="$(stat -c %s "$final.partial")"
    if [[ "$got" != "$total" ]]; then
        echo "ERROR: $part_name is ${got} bytes, expected ${total}" >&2
        exit 1
    fi
    want="$(_annotation osac.vast.full-sha256)"
    if [[ -n "$want" ]]; then
        if ! _verify "$want" "$final.partial"; then
            echo "ERROR: $part_name does not match osac.vast.full-sha256 ($want)" >&2
            exit 1
        fi
    else
        echo "WARNING: artifact carries no osac.vast.full-sha256; size checked only" >&2
    fi
    mv "$final.partial" "$final"
    rm -f "${ordered[@]}"
    elapsed=$(( $(date +%s) - started )); (( elapsed > 0 )) || elapsed=1
    echo "pulled: $final ($(numfmt --to=iec "$total"), sha256 ok, ${elapsed}s, $(_mb "$(( total / elapsed ))") MB/s)"
fi

# --- legacy single-blob disk layer: ranged, with a two-way probe ---------------
for entry in "${RANGED_SET[@]}"; do
    IFS=$'\t' read -r digest size title <<<"$entry"
    target="${DEST}/${title}"
    size_h="$(numfmt --to=iec --suffix=B "$size" 2>/dev/null || echo "$size")"

    if [[ -f "$target" && "$(stat -c %s "$target")" == "$size" ]] &&
       _verify "${digest#sha256:}" "$target"; then
        echo "already present: $target ($size_h)"
        continue
    fi

    # One whole GET first for a blob that might fit the window.
    if (( size <= WHOLE_TRY_MAX )); then
        echo "$title ($size_h): trying one whole GET"
        started=$(date +%s)
        if _fetch_blob "$digest" "$target.partial" &&
           printf '%s  %s\n' "${digest#sha256:}" "$target.partial" | sha256sum -c --status - 2>/dev/null &&
           mv -f "$target.partial" "$target"; then
            elapsed=$(( $(date +%s) - started )); (( elapsed > 0 )) || elapsed=1
            echo "pulled: $target ($size_h, sha256 ok, ${elapsed}s, $(_mb "$(( size / elapsed ))") MB/s)"
            continue
        fi
        echo "$title: whole GET did not finish; falling back to ranges" >&2
        rm -f "$target.partial"
    fi

    chunk_size="$CHUNK_SIZE"
    if (( size <= SINGLE_MAX )); then chunk_size="$size"; fi
    chunks=$(( (size + chunk_size - 1) / chunk_size ))
    echo "pulling $title ($size_h) in ${chunks} chunk(s), up to ${PARALLEL} at a time"

    # Two baselines on the same blob, seconds apart: a whole GET and one range.
    # If the whole GET is much faster, range requests are the limit and the
    # artifact should be published as parts.
    echo "baseline whole-GET (15s): $(_mb "$(_probe "$digest")") MB/s"
    echo "baseline range-GET (15s): $(_mb "$(_probe "$digest" -r 0-$((256 * 1024 * 1024)))") MB/s"

    started=$(date +%s)
    parts="$(mktemp -d "${DEST}/.ranges-XXXXXX")"
    rm -f "$target"
    pids=()
    i=0
    while (( i < chunks )); do
        start=$(( i * chunk_size ))
        end=$(( start + chunk_size - 1 ))
        (( end < size )) || end=$(( size - 1 ))
        _fetch_range "$digest" "$start" "$end" "$(printf '%s/range-%05d' "$parts" "$i")" &
        pids+=($!)
        i=$(( i + 1 ))
        while (( $(jobs -rp | wc -l) >= PARALLEL )); do sleep 1; done
    done
    failed=0
    for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
    (( failed == 0 )) || { echo "a range failed; keeping $parts" >&2; exit 1; }

    : > "${parts}/joined"
    for part in "${parts}"/range-*; do cat "$part" >> "${parts}/joined"; done
    got="$(stat -c %s "${parts}/joined")"
    if [[ "$got" != "$size" ]]; then
        echo "ERROR: $title is ${got} bytes, expected ${size}" >&2
        exit 1
    fi
    _verify "${digest#sha256:}" "${parts}/joined" || {
        echo "ERROR: $title does not match $digest" >&2; exit 1; }
    mv "${parts}/joined" "$target"
    rm -rf "$parts"
    elapsed=$(( $(date +%s) - started )); (( elapsed > 0 )) || elapsed=1
    echo "pulled: $target ($size_h, sha256 ok, ${elapsed}s, $(_mb "$(( size / elapsed ))") MB/s)"
done
