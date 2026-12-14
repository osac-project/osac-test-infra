#!/usr/bin/env bash
# Tests for infra/netris/scripts/push-golden.sh with a stubbed oras.
#
# The stub records every argument, so the assertions below check the layer media
# types and the manifest annotations the puller depends on -- the part that a
# typo would break silently until a 49 GiB pull failed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUSH="${SCRIPT_DIR}/../../infra/netris/scripts/push-golden.sh"

WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK}"' EXIT
mkdir -p "${WORK}/bin"

# 6 MiB of one repeated byte: 3 parts of 2 MiB, and compresses to almost nothing.
head -c 6291456 /dev/zero | tr '\0' 'A' > "${WORK}/golden.qcow2"
printf 'captured=2026-12-08T09:44:16-05:00\nlicense_expires=2027-01-04\n' > "${WORK}/golden.qcow2.meta"

cat > "${WORK}/bin/oras" <<'STUB'
#!/usr/bin/env bash
echo "oras $*" >> "${STUB_LOG}"
prev=""
for a in "$@"; do
  case "$a" in *:application/vnd*) echo "layer $a" >> "${STUB_LOG}" ;; esac
  # The script deletes its rewritten config on exit, so keep the copy oras saw.
  [ "$prev" = "--registry-config" ] && cp -f "$a" "${STUB_CONFIG}" 2>/dev/null || true
  prev="$a"
done
STUB
chmod +x "${WORK}/bin/oras"

export PATH="${WORK}/bin:${PATH}"
export STUB_LOG="${WORK}/oras.log"
export STUB_CONFIG="${WORK}/oras-registry-config.json"

run() {
  PART_SIZE=2M PART_COMPRESSION="${1}" bash "${PUSH}" "${WORK}/golden.qcow2" "quay.example/osac/golden:test"
}

run 3
grep -q 'layer .*part-000\.zst:application/vnd\.osac\.vast-golden\.qcow2\.part\.zstd' "${WORK}/oras.log" \
  || { echo "FAIL: compressed layer media type"; cat "${WORK}/oras.log"; exit 1; }
grep -q 'osac.vast.part-compression=zstd' "${WORK}/oras.log" \
  || { echo "FAIL: missing part-compression annotation"; exit 1; }
grep -q 'osac.vast.part-size=2097152' "${WORK}/oras.log" \
  || { echo "FAIL: missing part-size"; exit 1; }
grep -q 'osac.vast.full-size=6291456' "${WORK}/oras.log" \
  || { echo "FAIL: missing full-size"; exit 1; }
grep -q 'osac.vast.part-count=3' "${WORK}/oras.log" \
  || { echo "FAIL: expected 3 parts in part-count"; exit 1; }
[[ "$(grep -c 'layer .*part-[0-9][0-9][0-9]\.zst:' "${WORK}/oras.log")" == 3 ]] \
  || { echo "FAIL: expected 3 compressed parts"; exit 1; }

: > "${WORK}/oras.log"
run off
grep -q 'layer .*part-000:application/vnd\.osac\.vast-golden\.qcow2\.part' "${WORK}/oras.log" \
  || { echo "FAIL: uncompressed layer media type"; cat "${WORK}/oras.log"; exit 1; }
if grep -q 'osac.vast.part-compression' "${WORK}/oras.log"; then
  echo "FAIL: annotation must be absent when compression is off"; exit 1
fi
[[ "$(grep -c 'layer .*part-[0-9][0-9][0-9]:' "${WORK}/oras.log")" == 3 ]] \
  || { echo "FAIL: expected 3 uncompressed parts"; exit 1; }

# build-golden always passes the alias positionally, empty when none is set.
: > "${WORK}/oras.log"
PART_SIZE=2M PART_COMPRESSION=off bash "${PUSH}" "${WORK}/golden.qcow2" "quay.example/osac/golden:test" ""
[[ "$(grep -c '^oras ' "${WORK}/oras.log")" == 1 ]] \
  || { echo "FAIL: an empty ref must be skipped, not pushed"; exit 1; }

# An OCP pull secret carries a plain "quay.io" entry for Red Hat's registry and
# the CI bot account under "quay.io/<org>". oras matches by host alone, so the
# host entry must be rewritten to the namespace-scoped credential, or the push
# authenticates as Red Hat and fails 401 (run 48509759423).
: > "${WORK}/oras.log"
printf '{"auths":{"quay.io":{"auth":"%s"},"quay.io/osac-project":{"auth":"%s"}}}' \
  "$(printf 'redhat-user:redhat-token' | base64 -w0)" \
  "$(printf 'bot:bot-token' | base64 -w0)" > "${WORK}/pull-secret.json"
PART_SIZE=2M PART_COMPRESSION=off REGISTRY_CONFIG="${WORK}/pull-secret.json" \
  bash "${PUSH}" "${WORK}/golden.qcow2" "quay.io/osac-project/golden:test"
grep -q -- '--registry-config' "${WORK}/oras.log" \
  || { echo "FAIL: no rewritten registry config for the push"; exit 1; }
want="$(printf 'bot:bot-token' | base64 -w0)"
got="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["auths"]["quay.io"]["auth"])' "${STUB_CONFIG}")"
[[ "$got" == "$want" ]] \
  || { echo "FAIL: quay.io entry not rewritten from quay.io/osac-project (got $got, want $want)"; exit 1; }

# Without any config, QUAY_USER/QUAY_PASSWORD are the fallback.
: > "${WORK}/oras.log"
rm -f "${STUB_CONFIG}"
env -u REGISTRY_CONFIG QUAY_USER=env-bot QUAY_PASSWORD=env-token \
  PART_SIZE=2M PART_COMPRESSION=off bash "${PUSH}" "${WORK}/golden.qcow2" "quay.io/osac-project/golden:test" >/dev/null
want="$(printf 'env-bot:env-token' | base64 -w0)"
got="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["auths"]["quay.io"]["auth"])' "${STUB_CONFIG}")"
[[ "$got" == "$want" ]] || { echo "FAIL: env credentials were not used"; exit 1; }

echo "push-golden tests passed"
