#!/usr/bin/env bash
# Tests provision.sh's handling of RunInstances errors with stubbed aws, ssh and sleep.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/../../scripts/ec2-runner/provision.sh"

WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK}"' EXIT
mkdir -p "${WORK}/bin"

# run-instances answers come from STUB_ANSWERS, one per call: "ok", "quota",
# "capacity" or "other".
cat > "${WORK}/bin/aws" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  describe-images) echo /dev/sda1 ;;
  run-instances)
    type=""
    while [ $# -gt 0 ]; do
      [ "$1" = --instance-type ] && type="$2"
      shift
    done
    n=$(($(wc -l < "${STUB_LOG}") + 1))
    answer=$(sed -n "${n}p" "${STUB_ANSWERS}")
    echo "run-instances ${type}" >> "${STUB_LOG}"
    case "${answer}" in
      ok) echo '{"Instances":[{"InstanceId":"i-0123"}]}' ;;
      quota)
        echo "An error occurred (VcpuLimitExceeded) when calling the RunInstances operation: over the vCPU limit" >&2
        exit 254 ;;
      capacity)
        echo "An error occurred (InsufficientInstanceCapacity) when calling the RunInstances operation" >&2
        exit 254 ;;
      *)
        echo "An error occurred (UnauthorizedOperation) when calling the RunInstances operation" >&2
        exit 254 ;;
    esac ;;
  describe-instance-status) echo "ok ok" ;;
  describe-instances) echo 192.0.2.10 ;;
esac
STUB
cat > "${WORK}/bin/ssh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *df*) echo 500 ;;
esac
STUB
cat > "${WORK}/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $1" >> "${STUB_SLEEPS}"
STUB
chmod +x "${WORK}/bin/"*
touch "${WORK}/key" "${WORK}/key.pub"

failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# run_case <name> <answers...>: runs provision.sh; sets RC, OUT, LAUNCHES, SLEEPS.
run_case() {
  local name="$1"
  shift
  local dir="${WORK}/${name}"
  mkdir -p "${dir}"
  printf '%s\n' "$@" > "${dir}/answers"
  : > "${dir}/launches"
  : > "${dir}/sleeps"
  RC=0
  PATH="${WORK}/bin:${PATH}" \
    STUB_ANSWERS="${dir}/answers" STUB_LOG="${dir}/launches" STUB_SLEEPS="${dir}/sleeps" \
    AMI_ID=ami-test INSTANCE_TYPE=c5n.metal SUBNET_ID=subnet-test SECURITY_GROUP_ID=sg-test \
    RUN_ID="test-${name}" KNOWN_HOSTS_FILE="${dir}/known_hosts" \
    ORCHESTRATOR_PUBKEY_PATH="${WORK}/key.pub" SSH_KEY_PATH="${WORK}/key" \
    QUOTA_WAIT_SECONDS=180 QUOTA_RETRY_WAIT_SECONDS=60 \
    GITHUB_OUTPUT="" \
    bash "${SCRIPT}" > "${dir}/out" 2>&1 || RC=$?
  OUT="$(cat "${dir}/out")"
  LAUNCHES="$(cat "${dir}/launches")"
  SLEEPS="$(grep -c '^sleep 60$' "${dir}/sleeps" || true)"
}

# Over quota twice, then a launch: it waits and retries the first type only.
run_case quota-then-ok quota quota ok
[ "${RC}" -eq 0 ] || fail "quota-then-ok: exit ${RC}: ${OUT}"
[ "$(echo "${LAUNCHES}" | sort -u)" = "run-instances c5n.metal" ] \
  || fail "quota-then-ok: tried other types: ${LAUNCHES}"
[ "$(echo "${LAUNCHES}" | wc -l)" -eq 3 ] || fail "quota-then-ok: expected 3 launches, got: ${LAUNCHES}"
[ "${SLEEPS}" -eq 2 ] || fail "quota-then-ok: expected 2 quota waits, got ${SLEEPS}"
grep -q 'instance-id=i-0123' <<< "${OUT}" || fail "quota-then-ok: no instance-id output"

# Still over quota after QUOTA_WAIT_SECONDS: it gives up with a clear message.
run_case quota-forever quota quota quota quota quota quota
[ "${RC}" -eq 1 ] || fail "quota-forever: expected exit 1, got ${RC}"
grep -q "still over the account's vCPU quota after waiting 180s" <<< "${OUT}" \
  || fail "quota-forever: missing give-up message: ${OUT}"
[ "$(echo "${LAUNCHES}" | wc -l)" -eq 4 ] || fail "quota-forever: expected 4 launches, got: ${LAUNCHES}"

# No capacity for the first type, over quota on the second: the quota wait
# starts over from the first type.
run_case capacity-then-quota capacity quota ok
[ "${RC}" -eq 0 ] || fail "capacity-then-quota: exit ${RC}: ${OUT}"
[ "${LAUNCHES}" = "$(printf 'run-instances c5n.metal\nrun-instances c5.metal\nrun-instances c5n.metal')" ] \
  || fail "capacity-then-quota: unexpected launches: ${LAUNCHES}"

# Any other error still fails at once, with no wait.
run_case other-error other
[ "${RC}" -eq 1 ] || fail "other-error: expected exit 1, got ${RC}"
[ "${SLEEPS}" -eq 0 ] || fail "other-error: waited ${SLEEPS} times"
[ "$(echo "${LAUNCHES}" | wc -l)" -eq 1 ] || fail "other-error: expected 1 launch, got: ${LAUNCHES}"

if [ "${failures}" -ne 0 ]; then
  echo "${failures} provision.sh quota test(s) failed" >&2
  exit 1
fi
echo "provision.sh quota tests passed"
