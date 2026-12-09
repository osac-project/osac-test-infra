#!/usr/bin/env bash
# Tests how provision.sh picks a region, instance type and subnet, with stubbed aws, ssh and sleep.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/../../scripts/ec2-runner/provision.sh"

WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK}"' EXIT
mkdir -p "${WORK}/bin"

# run-instances answers come from STUB_ANSWERS, one per call: "ok", "quota",
# "capacity" or "other"; a launch into a subnet listed in STUB_BAD_SUBNETS
# fails as "other" whatever its answer. describe-images fails in the regions
# listed in STUB_BAD_AMI_REGIONS. Every launch logs its subnet to STUB_SUBNETS.
cat > "${WORK}/bin/aws" <<'STUB'
#!/usr/bin/env bash
cmd="$2"
region="" type="" subnet=""
while [ $# -gt 0 ]; do
  case "$1" in
    --region) region="$2" ;;
    --instance-type) type="$2" ;;
    --subnet-id) subnet="$2" ;;
  esac
  shift
done
case "${cmd}" in
  describe-images)
    if [[ " ${STUB_BAD_AMI_REGIONS:-} " == *" ${region} "* ]]; then
      echo "An error occurred (InvalidAMIID.NotFound) when calling the DescribeImages operation" >&2
      exit 254
    fi
    echo /dev/sda1 ;;
  run-instances)
    n=$(($(wc -l < "${STUB_LOG}") + 1))
    answer=$(sed -n "${n}p" "${STUB_ANSWERS}")
    echo "${region} ${type}" >> "${STUB_LOG}"
    echo "${subnet}" >> "${STUB_SUBNETS}"
    [[ " ${STUB_BAD_SUBNETS:-} " == *" ${subnet} "* ]] && answer=other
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

config() {
  local json="{" sep="" region
  for region in "$@"; do
    json+="${sep}\"${region}\":{\"ami_id\":\"ami-${region}\",\"subnet_id\":\"subnet-${region}\",\"security_group_id\":\"sg-${region}\"}"
    sep=","
  done
  echo "${json}}"
}
TWO_FALLBACKS="$(config us-east-2 us-west-2)"

failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# run_case <name> <answers...>: runs provision.sh with CONFIGS as
# FALLBACK_REGION_CONFIGS and SUBNETS (default subnet-test) as SUBNET_ID;
# sets RC, OUT, LAUNCHES (one "region type" per line), LAUNCH_SUBNETS (the
# subnet of each launch, space-separated), QUOTA_WAITS and CAPACITY_WAITS.
CONFIGS=""
run_case() {
  local name="$1"
  shift
  local dir="${WORK}/${name}"
  mkdir -p "${dir}"
  printf '%s\n' "$@" > "${dir}/answers"
  : > "${dir}/launches"
  : > "${dir}/sleeps"
  : > "${dir}/subnets"
  RC=0
  PATH="${WORK}/bin:${PATH}" \
    STUB_ANSWERS="${dir}/answers" STUB_LOG="${dir}/launches" STUB_SLEEPS="${dir}/sleeps" \
    STUB_SUBNETS="${dir}/subnets" \
    AMI_ID=ami-test INSTANCE_TYPE=c5n.metal SUBNET_ID="${SUBNETS:-subnet-test}" SECURITY_GROUP_ID=sg-test \
    AWS_REGION="" AWS_DEFAULT_REGION=us-east-1 FALLBACK_REGION_CONFIGS="${CONFIGS}" \
    RUN_ID="test-${name}" KNOWN_HOSTS_FILE="${dir}/known_hosts" \
    ORCHESTRATOR_PUBKEY_PATH="${WORK}/key.pub" SSH_KEY_PATH="${WORK}/key" \
    QUOTA_WAIT_SECONDS=180 QUOTA_RETRY_WAIT_SECONDS=60 CAPACITY_RETRY_WAIT_SECONDS=300 \
    GITHUB_OUTPUT="" \
    bash "${SCRIPT}" > "${dir}/out" 2>&1 || RC=$?
  OUT="$(cat "${dir}/out")"
  LAUNCHES="$(cat "${dir}/launches")"
  LAUNCH_SUBNETS="$(tr '\n' ' ' < "${dir}/subnets" | xargs)"
  QUOTA_WAITS="$(grep -c '^sleep 60$' "${dir}/sleeps" || true)"
  CAPACITY_WAITS="$(grep -c '^sleep 300$' "${dir}/sleeps" || true)"
}

expect_launches() {
  local name="$1"
  shift
  local want
  want="$(printf '%s\n' "$@")"
  [ "${LAUNCHES}" = "${want}" ] || fail "${name}: launches were:
${LAUNCHES}
want:
${want}"
}

# --- One region (no fallback configs) ---

# Over quota twice, then a launch: it waits and retries the first type only.
run_case quota-then-ok quota quota ok
[ "${RC}" -eq 0 ] || fail "quota-then-ok: exit ${RC}: ${OUT}"
expect_launches quota-then-ok "us-east-1 c5n.metal" "us-east-1 c5n.metal" "us-east-1 c5n.metal"
[ "${QUOTA_WAITS}" -eq 2 ] || fail "quota-then-ok: expected 2 quota waits, got ${QUOTA_WAITS}"
grep -q 'instance-id=i-0123' <<< "${OUT}" || fail "quota-then-ok: no instance-id output"
grep -q 'region=us-east-1' <<< "${OUT}" || fail "quota-then-ok: no region output"
grep -q 'No launch config for fallback region us-east-2' <<< "${OUT}" \
  || fail "quota-then-ok: missing skip message for an unconfigured region"

# Still over quota after QUOTA_WAIT_SECONDS: it gives up with a clear message.
run_case quota-forever quota quota quota quota quota quota
[ "${RC}" -eq 1 ] || fail "quota-forever: expected exit 1, got ${RC}"
grep -q "after waiting 180s for vCPU quota" <<< "${OUT}" \
  || fail "quota-forever: missing give-up message: ${OUT}"
[ "$(echo "${LAUNCHES}" | wc -l)" -eq 4 ] || fail "quota-forever: expected 4 launches, got: ${LAUNCHES}"

# No capacity for the first type, over quota on the second: the quota wait
# starts over from the first type.
run_case capacity-then-quota capacity quota ok
[ "${RC}" -eq 0 ] || fail "capacity-then-quota: exit ${RC}: ${OUT}"
expect_launches capacity-then-quota "us-east-1 c5n.metal" "us-east-1 c5.metal" "us-east-1 c5n.metal"

# Any other error in the caller's region still fails at once, with no wait.
run_case other-error other
[ "${RC}" -eq 1 ] || fail "other-error: expected exit 1, got ${RC}"
[ "${QUOTA_WAITS}${CAPACITY_WAITS}" = "00" ] || fail "other-error: waited"
[ "$(echo "${LAUNCHES}" | wc -l)" -eq 1 ] || fail "other-error: expected 1 launch, got: ${LAUNCHES}"

# --- Fallback regions ---
CONFIGS="${TWO_FALLBACKS}"

# Over quota in the caller's region: it launches in the next region at once.
run_case quota-falls-back quota ok
[ "${RC}" -eq 0 ] || fail "quota-falls-back: exit ${RC}: ${OUT}"
expect_launches quota-falls-back "us-east-1 c5n.metal" "us-east-2 c5n.metal"
[ "${QUOTA_WAITS}" -eq 0 ] || fail "quota-falls-back: waited ${QUOTA_WAITS} times"
grep -q 'region=us-east-2' <<< "${OUT}" || fail "quota-falls-back: region output is not us-east-2"

# Every region over quota: it waits once, then starts again from the first.
run_case all-over-quota quota quota quota ok
[ "${RC}" -eq 0 ] || fail "all-over-quota: exit ${RC}: ${OUT}"
expect_launches all-over-quota "us-east-1 c5n.metal" "us-east-2 c5n.metal" "us-west-2 c5n.metal" "us-east-1 c5n.metal"
[ "${QUOTA_WAITS}" -eq 1 ] || fail "all-over-quota: expected 1 quota wait, got ${QUOTA_WAITS}"

# No capacity for any type in the caller's region: every type there first,
# then the next region.
run_case capacity-falls-back capacity capacity capacity capacity ok
[ "${RC}" -eq 0 ] || fail "capacity-falls-back: exit ${RC}: ${OUT}"
expect_launches capacity-falls-back \
  "us-east-1 c5n.metal" "us-east-1 c5.metal" "us-east-1 c6i.metal" "us-east-1 m5.metal" "us-east-2 c5n.metal"

# A fallback region whose AMI is missing, or that fails for another reason,
# is dropped and the next one is used.
STUB_BAD_AMI_REGIONS=us-east-2 run_case bad-ami-region quota ok
[ "${RC}" -eq 0 ] || fail "bad-ami-region: exit ${RC}: ${OUT}"
expect_launches bad-ami-region "us-east-1 c5n.metal" "us-west-2 c5n.metal"
grep -q 'Dropping fallback region us-east-2' <<< "${OUT}" || fail "bad-ami-region: no drop message"

run_case other-error-in-fallback quota other ok
[ "${RC}" -eq 0 ] || fail "other-error-in-fallback: exit ${RC}: ${OUT}"
expect_launches other-error-in-fallback "us-east-1 c5n.metal" "us-east-2 c5n.metal" "us-west-2 c5n.metal"

# At most four regions are used.
CONFIGS="$(config us-east-2 us-west-2 us-west-1 eu-west-1)"
run_case max-four-regions quota quota quota quota ok
[ "${RC}" -eq 0 ] || fail "max-four-regions: exit ${RC}: ${OUT}"
expect_launches max-four-regions \
  "us-east-1 c5n.metal" "us-east-2 c5n.metal" "us-west-2 c5n.metal" "us-west-1 c5n.metal" "us-east-1 c5n.metal"

# --- Several subnets ---
CONFIGS=""

# No capacity: the same type is tried in every subnet (comma and space
# separators both work) before the next type.
SUBNETS="subnet-a,subnet-b subnet-c" run_case capacity-tries-subnets capacity capacity ok
[ "${RC}" -eq 0 ] || fail "capacity-tries-subnets: exit ${RC}: ${OUT}"
expect_launches capacity-tries-subnets "us-east-1 c5n.metal" "us-east-1 c5n.metal" "us-east-1 c5n.metal"
[ "${LAUNCH_SUBNETS}" = "subnet-a subnet-b subnet-c" ] \
  || fail "capacity-tries-subnets: subnets were ${LAUNCH_SUBNETS}"

SUBNETS="subnet-a,subnet-b" run_case subnets-then-next-type capacity capacity ok
[ "${RC}" -eq 0 ] || fail "subnets-then-next-type: exit ${RC}: ${OUT}"
expect_launches subnets-then-next-type "us-east-1 c5n.metal" "us-east-1 c5n.metal" "us-east-1 c5.metal"
[ "${LAUNCH_SUBNETS}" = "subnet-a subnet-b subnet-a" ] \
  || fail "subnets-then-next-type: subnets were ${LAUNCH_SUBNETS}"

# Over quota: the region's other subnets share the quota, so it moves on to
# the next region at once.
CONFIGS="${TWO_FALLBACKS}"
SUBNETS="subnet-a,subnet-b" run_case quota-skips-subnets quota ok
[ "${RC}" -eq 0 ] || fail "quota-skips-subnets: exit ${RC}: ${OUT}"
expect_launches quota-skips-subnets "us-east-1 c5n.metal" "us-east-2 c5n.metal"
[ "${LAUNCH_SUBNETS}" = "subnet-a subnet-us-east-2" ] \
  || fail "quota-skips-subnets: subnets were ${LAUNCH_SUBNETS}"
CONFIGS=""

# A subnet that fails for another reason is dropped by itself and not tried
# again; the others are still used.
STUB_BAD_SUBNETS=subnet-a SUBNETS="subnet-a,subnet-b" run_case bad-subnet x capacity capacity ok
[ "${RC}" -eq 0 ] || fail "bad-subnet: exit ${RC}: ${OUT}"
[ "${LAUNCH_SUBNETS}" = "subnet-a subnet-b subnet-b subnet-b" ] \
  || fail "bad-subnet: subnets were ${LAUNCH_SUBNETS}"
grep -q 'Dropping subnet subnet-a in us-east-1' <<< "${OUT}" || fail "bad-subnet: no drop message"

# Every subnet of the caller's region failing that way still fails the run.
STUB_BAD_SUBNETS="subnet-a subnet-b" SUBNETS="subnet-a,subnet-b" run_case all-subnets-bad x x
[ "${RC}" -eq 1 ] || fail "all-subnets-bad: expected exit 1, got ${RC}"
[ "${LAUNCH_SUBNETS}" = "subnet-a subnet-b" ] || fail "all-subnets-bad: subnets were ${LAUNCH_SUBNETS}"

# A fallback region can list its subnets as a JSON array.
CONFIGS='{"us-east-2":{"ami_id":"ami-e2","subnet_id":["subnet-e2a","subnet-e2b"],"security_group_id":"sg-e2"}}'
run_case fallback-subnet-array quota capacity ok
[ "${RC}" -eq 0 ] || fail "fallback-subnet-array: exit ${RC}: ${OUT}"
[ "${LAUNCH_SUBNETS}" = "subnet-test subnet-e2a subnet-e2b" ] \
  || fail "fallback-subnet-array: subnets were ${LAUNCH_SUBNETS}"
# Each id inside the fallback JSON is masked, before the region summary shows it.
for id in subnet-e2a subnet-e2b ami-e2 sg-e2; do
  grep -q -F "::add-mask::${id}" <<< "${OUT}" || fail "fallback-subnet-array: ${id} is not masked"
done
grep -q -F '::add-mask::subnet-e2a' <<< "$(sed -n '1,/subnet(s), in order/p' <<< "${OUT}")" \
  || fail "fallback-subnet-array: subnet-e2a is masked only after it is logged"

# A region entry Vault holds as a JSON string works like an object.
CONFIGS='{"us-east-2":"{\"ami_id\":\"ami-e2\",\"subnet_id\":\"subnet-e2s\",\"security_group_id\":\"sg-e2\"}"}'
run_case fallback-string-entry quota ok
[ "${RC}" -eq 0 ] || fail "fallback-string-entry: exit ${RC}: ${OUT}"
[ "${LAUNCH_SUBNETS}" = "subnet-test subnet-e2s" ] \
  || fail "fallback-string-entry: subnets were ${LAUNCH_SUBNETS}"

# A config that is not JSON fails before any launch.
CONFIGS="not json"
run_case bad-config ok
[ "${RC}" -eq 1 ] || fail "bad-config: expected exit 1, got ${RC}"
[ -z "${LAUNCHES}" ] || fail "bad-config: launched: ${LAUNCHES}"

if [ "${failures}" -ne 0 ]; then
  echo "${failures} provision.sh launch test(s) failed" >&2
  exit 1
fi
echo "provision.sh launch tests passed"
