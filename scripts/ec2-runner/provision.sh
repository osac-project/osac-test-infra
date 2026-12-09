#!/bin/bash

# provision.sh -- Launch an ephemeral EC2 bare-metal instance for OSAC e2e CI.
#
# Part of the on-demand ephemeral EC2 runner flow. Runs from the
# osac-ci-orchestrator self-hosted runner. Launches the instance, injects the
# orchestrator's SSH public key via cloud-init user-data, waits for the
# instance to reach a healthy running state, and confirms SSH readiness with
# trust-on-first-use host-key checking (no pre-shared host key exists for a
# box that didn't exist a minute ago).
#
# EC2 tracks capacity per instance type per Availability Zone. On
# InsufficientInstanceCapacity (or a type the subnet's AZ doesn't offer) this
# tries INSTANCE_TYPE and then each FALLBACK_INSTANCE_TYPES entry in order, in
# the same subnet; if every type is out of capacity it waits
# CAPACITY_RETRY_WAIT_SECONDS and tries the whole list again, up to
# CAPACITY_RETRY_ROUNDS rounds -- AWS's own first advice for this error is to
# wait a few minutes and retry.
#
# The account also has a vCPU quota per region, shared by every metal type
# and every concurrent run. When a launch would go over it (VcpuLimitExceeded
# or InstanceLimitExceeded) this waits QUOTA_RETRY_WAIT_SECONDS and tries
# again, for up to QUOTA_WAIT_SECONDS in all: the quota frees up as other
# runs finish. It does not try the fallback types then, because they share
# the quota and are bigger. Any other RunInstances error fails at once.
# This needs no IAM permission beyond RunInstances and no subnet in another
# AZ. Launching across AZs (EC2 Fleet over one subnet per AZ) is the next step
# if capacity errors persist, at the cost of AWS-side setup.
#
# Required env vars:
#   AMI_ID              AMI to launch (stock, no pre-baked tooling for now --
#                        AMI-baking is deferred to a possible follow-up.
#                        Confirmed working against a Rocky Linux 9.6 AMI in
#                        a real end-to-end acceptance run.)
#   INSTANCE_TYPE        e.g. c5n.metal
#   SUBNET_ID            existing subnet to launch into
#   SECURITY_GROUP_ID    existing security group (must allow SSH from the
#                        orchestrator's egress)
#   RUN_ID               unique per-run identifier (e.g. GitHub Actions run id
#                        plus run attempt -- must be unique per attempt, not
#                        just per run, so a re-run after a failed teardown
#                        doesn't collide with a still-registered runner from
#                        the previous attempt)
#   ORCHESTRATOR_PUBKEY_PATH  path to the orchestrator's SSH public key file
#   SSH_KEY_PATH         path to the orchestrator's SSH private key file --
#                        kept as an explicit input rather than derived from
#                        ORCHESTRATOR_PUBKEY_PATH, matching how
#                        verify-and-register.sh/start-runner.sh take it, so
#                        the two can't silently diverge
#   KNOWN_HOSTS_FILE     a run-specific (not the orchestrator's shared
#                        ~/.ssh/known_hosts) known_hosts path. EC2 public IPs
#                        are recycled from a shared pool, and a previous
#                        ephemeral instance's host key could already be
#                        cached under the same IP in a shared file --
#                        accept-new only auto-trusts genuinely new hosts, so
#                        a stale cached entry causes a confusing connection
#                        timeout. A fresh per-run file sidesteps this
#                        entirely (nothing stale can be in a file that never
#                        existed before this run) and avoids concurrent runs
#                        racing on the same file. teardown.sh removes it.
#
# Optional env vars:
#   AWS_REGION           defaults to the AWS CLI's configured region
#   SSH_USER             login user (default: root -- confirmed working
#                         against the real AMI used in end-to-end testing;
#                         override if a different AMI is used)
#   BOOT_TIMEOUT_SECONDS timeout waiting for instance-status=ok (default 1800,
#                         generous -- a real c5n.metal launch measured ~150s to
#                         reach instance-status=ok/system-status=ok; adjust
#                         once more real-world data exists)
#   SSH_TIMEOUT_SECONDS  timeout waiting for SSH to accept connections (default 600)
#   FALLBACK_INSTANCE_TYPES  space-separated metal types tried, in order, after
#                        INSTANCE_TYPE runs out of capacity (default
#                        "c5.metal c6i.metal m5.metal": each has at least
#                        c5n.metal's 72 vCPU and 192 GiB, which the labs are
#                        sized for). Set it to "" to try INSTANCE_TYPE only.
#                        A type equal to INSTANCE_TYPE is skipped.
#   CAPACITY_RETRY_ROUNDS  rounds over the whole type list (default 3)
#   CAPACITY_RETRY_WAIT_SECONDS  wait between rounds (default 300)
#   QUOTA_WAIT_SECONDS   longest total wait for vCPU quota (default 3600).
#                        The provision job's 120-minute timeout leaves room
#                        for this, the default 10 minutes of capacity waits
#                        and a normal boot.
#   QUOTA_RETRY_WAIT_SECONDS  wait between quota retries (default 60)
#   ROOT_VOLUME_SIZE_GB  root EBS volume size in GB (default 500). The CaaS/
#                        Netris flow alone needs a one-time ~60GB OCP
#                        snapshot download (infra/netris/README.md) plus a
#                        ~3GB Netris container/cloud-image cache, on top of
#                        whatever headroom the lab's own qcow2 overlay disks
#                        need -- confirmed too small the hard way: a real run
#                        exhausted a stock AMI's default (single-digit-GB)
#                        root volume and failed with "No space left on
#                        device" partway through image caching, well before
#                        even reaching the 60GB snapshot download.
#
# Outputs (written to $GITHUB_OUTPUT if set, always echoed to stdout, each
# emitted as soon as it's known -- not only on full success, so teardown.sh
# can still find and terminate the instance if this script fails partway
# through, e.g. an SSH timeout after the instance is already running):
#   ssh-user      emitted immediately (known before any AWS call)
#   instance-id   emitted once RunInstances returns an id
#   public-ip     emitted once the instance reports one

set -euo pipefail

RESET="\e[0m"
BOLD="\e[1m"
GREEN="\e[32m"
RED="\e[31m"
YELLOW="\e[33m"

: "${AMI_ID:?AMI_ID is required}"
: "${INSTANCE_TYPE:?INSTANCE_TYPE is required}"
: "${SUBNET_ID:?SUBNET_ID is required}"
: "${SECURITY_GROUP_ID:?SECURITY_GROUP_ID is required}"
: "${RUN_ID:?RUN_ID is required}"
: "${KNOWN_HOSTS_FILE:?KNOWN_HOSTS_FILE is required}"
: "${ORCHESTRATOR_PUBKEY_PATH:?ORCHESTRATOR_PUBKEY_PATH is required}"
: "${SSH_KEY_PATH:?SSH_KEY_PATH is required}"

SSH_USER="${SSH_USER:-root}"
BOOT_TIMEOUT_SECONDS="${BOOT_TIMEOUT_SECONDS:-1800}"
SSH_TIMEOUT_SECONDS="${SSH_TIMEOUT_SECONDS:-600}"
FALLBACK_INSTANCE_TYPES="${FALLBACK_INSTANCE_TYPES-c5.metal c6i.metal m5.metal}"
CAPACITY_RETRY_ROUNDS="${CAPACITY_RETRY_ROUNDS:-3}"
CAPACITY_RETRY_WAIT_SECONDS="${CAPACITY_RETRY_WAIT_SECONDS:-300}"
QUOTA_WAIT_SECONDS="${QUOTA_WAIT_SECONDS:-3600}"
QUOTA_RETRY_WAIT_SECONDS="${QUOTA_RETRY_WAIT_SECONDS:-60}"
for var in CAPACITY_RETRY_ROUNDS CAPACITY_RETRY_WAIT_SECONDS QUOTA_WAIT_SECONDS QUOTA_RETRY_WAIT_SECONDS; do
    if [[ ! "${!var}" =~ ^[0-9]+$ ]] || { [ "$var" = CAPACITY_RETRY_ROUNDS ] && [ "${!var}" -lt 1 ]; }; then
        echo -e "${RED}${BOLD}ERROR: ${var} '${!var}' is not a valid count.${RESET}" >&2
        exit 1
    fi
done
INSTANCE_TYPES=("$INSTANCE_TYPE")
for fallback_type in $FALLBACK_INSTANCE_TYPES; do
    [ "$fallback_type" = "$INSTANCE_TYPE" ] || INSTANCE_TYPES+=("$fallback_type")
done
ROOT_VOLUME_SIZE_GB="${ROOT_VOLUME_SIZE_GB:-500}"
if [[ ! "$ROOT_VOLUME_SIZE_GB" =~ ^[1-9][0-9]*$ ]]; then
    echo -e "${RED}${BOLD}ERROR: ROOT_VOLUME_SIZE_GB '${ROOT_VOLUME_SIZE_GB}' is not a positive integer.${RESET}" >&2
    exit 1
fi
INSTANCE_NAME="osac-ephemeral-${RUN_ID}"

# Emits an output as soon as its value is known, not just on full success --
# teardown.sh (if: always()) needs instance-id to clean up a real, billed
# instance even when this script exits 1 partway through (e.g. SSH never
# comes up). Writing it only at the end left every post-launch failure path
# with no instance-id in $GITHUB_OUTPUT, so teardown.sh saw an empty
# INSTANCE_ID, logged "nothing to terminate", and exited 0 -- reporting a
# clean run while the instance kept running indefinitely.
emit_output() {
    local name="$1" value="$2"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        printf '%s=%s\n' "${name}" "${value}" >> "$GITHUB_OUTPUT"
    fi
    printf '%s=%s\n' "${name}" "${value}"
}

emit_output ssh-user "$SSH_USER"

if [ ! -f "$ORCHESTRATOR_PUBKEY_PATH" ]; then
    echo -e "${RED}${BOLD}ERROR: orchestrator public key not found at ${ORCHESTRATOR_PUBKEY_PATH}${RESET}" >&2
    exit 1
fi
ORCHESTRATOR_PUBKEY=$(cat "$ORCHESTRATOR_PUBKEY_PATH")

echo -e "${BOLD}Provisioning ephemeral EC2 runner${RESET}"
echo -e "${GREEN}Instance name: ${INSTANCE_NAME}${RESET}"
echo -e "${GREEN}AMI: ${AMI_ID}  Types, in order: ${INSTANCE_TYPES[*]}${RESET}"

USER_DATA_FILE=$(mktemp)
RUN_INSTANCES_OUTPUT=$(mktemp)
DESCRIBE_IMAGES_OUTPUT=$(mktemp)
trap 'rm -f "$USER_DATA_FILE" "$RUN_INSTANCES_OUTPUT" "$DESCRIBE_IMAGES_OUTPUT"' EXIT

# Both the top-level ssh_authorized_keys directive and the runcmd write are
# intentionally redundant, not a leftover: which one actually lands the key
# in root's authorized_keys is distro/AMI-specific cloud-init behavior we
# don't want to depend on guessing correctly for every future AMI. Appending
# the same key twice is harmless (duplicate authorized_keys lines are
# ignored). Do not "simplify" this to one mechanism without testing against
# whatever AMI is in use at the time.
cat > "$USER_DATA_FILE" <<EOF
#cloud-config
disable_root: false
ssh_authorized_keys:
  - ${ORCHESTRATOR_PUBKEY}
runcmd:
  - |
    mkdir -p /root/.ssh
    echo "${ORCHESTRATOR_PUBKEY}" >> /root/.ssh/authorized_keys
    chmod 700 /root/.ssh
    chmod 600 /root/.ssh/authorized_keys
EOF

if ! aws ec2 describe-images \
        --image-ids "$AMI_ID" \
        --query 'Images[0].RootDeviceName' \
        --output text \
        > "$DESCRIBE_IMAGES_OUTPUT" 2>&1; then
    echo -e "${RED}${BOLD}ERROR: describe-images failed for AMI ${AMI_ID}:${RESET}" >&2
    cat "$DESCRIBE_IMAGES_OUTPUT" >&2
    exit 1
fi
ROOT_DEVICE_NAME=$(cat "$DESCRIBE_IMAGES_OUTPUT")
if [ -z "$ROOT_DEVICE_NAME" ] || [ "$ROOT_DEVICE_NAME" = "None" ]; then
    echo -e "${RED}${BOLD}ERROR: could not determine root device name for AMI ${AMI_ID}${RESET}" >&2
    exit 1
fi

# Returns 0 on launch, 2 when the type has no capacity in (or isn't offered
# by) the subnet's AZ, 3 when the launch would go over the account's quota,
# and 1 on any other error.
launch_instance() {
    local instance_type="$1"
    echo -e "${GREEN}Launching ${instance_type} (root volume: ${ROOT_VOLUME_SIZE_GB}GB on ${ROOT_DEVICE_NAME})...${RESET}"
    if aws ec2 run-instances \
        --image-id "$AMI_ID" \
        --instance-type "$instance_type" \
        --subnet-id "$SUBNET_ID" \
        --security-group-ids "$SECURITY_GROUP_ID" \
        --user-data "file://${USER_DATA_FILE}" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${INSTANCE_NAME}},{Key=osac-ephemeral,Value=true},{Key=osac-run-id,Value=${RUN_ID}}]" \
        --block-device-mappings "[{\"DeviceName\":\"${ROOT_DEVICE_NAME}\",\"Ebs\":{\"VolumeSize\":${ROOT_VOLUME_SIZE_GB},\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}]" \
        ${EC2_KEY_PAIR:+--key-name "$EC2_KEY_PAIR"} \
        --count 1 \
        --output json \
        > "$RUN_INSTANCES_OUTPUT" 2>&1; then
        return 0
    fi
    if grep -q -E "InsufficientInstanceCapacity|Unsupported" "$RUN_INSTANCES_OUTPUT"; then
        echo -e "${YELLOW}No ${instance_type} capacity in this AZ:${RESET}" >&2
        cat "$RUN_INSTANCES_OUTPUT" >&2
        return 2
    fi
    if grep -q -E "VcpuLimitExceeded|InstanceLimitExceeded" "$RUN_INSTANCES_OUTPUT"; then
        echo -e "${YELLOW}Launching ${instance_type} would go over the account's quota:${RESET}" >&2
        cat "$RUN_INSTANCES_OUTPUT" >&2
        return 3
    fi
    echo -e "${RED}${BOLD}ERROR: RunInstances failed:${RESET}" >&2
    cat "$RUN_INSTANCES_OUTPUT" >&2
    return 1
}

LAUNCHED_TYPE=""
QUOTA_WAITED=0
round=1
while [ "$round" -le "$CAPACITY_RETRY_ROUNDS" ]; do
    over_quota=false
    for instance_type in "${INSTANCE_TYPES[@]}"; do
        status=0
        launch_instance "$instance_type" || status=$?
        if [ "$status" -eq 0 ]; then
            LAUNCHED_TYPE="$instance_type"
            break 2
        fi
        if [ "$status" -eq 3 ]; then
            over_quota=true
            break
        fi
        [ "$status" -eq 2 ] || exit 1
    done
    if [ "$over_quota" = true ]; then
        if [ "$QUOTA_WAITED" -ge "$QUOTA_WAIT_SECONDS" ]; then
            echo -e "${RED}${BOLD}ERROR: still over the account's vCPU quota after waiting ${QUOTA_WAITED}s; too many instances are running in this region.${RESET}" >&2
            exit 1
        fi
        echo -e "${YELLOW}Over the account's vCPU quota (waited ${QUOTA_WAITED}s of ${QUOTA_WAIT_SECONDS}s); other runs free it as they finish, retrying in ${QUOTA_RETRY_WAIT_SECONDS}s...${RESET}" >&2
        sleep "$QUOTA_RETRY_WAIT_SECONDS"
        QUOTA_WAITED=$((QUOTA_WAITED + QUOTA_RETRY_WAIT_SECONDS))
        continue
    fi
    if [ "$round" -lt "$CAPACITY_RETRY_ROUNDS" ]; then
        echo -e "${YELLOW}No capacity for any of ${INSTANCE_TYPES[*]} (round ${round}/${CAPACITY_RETRY_ROUNDS}); retrying in ${CAPACITY_RETRY_WAIT_SECONDS}s...${RESET}" >&2
        sleep "$CAPACITY_RETRY_WAIT_SECONDS"
    fi
    round=$((round + 1))
done
if [ -z "$LAUNCHED_TYPE" ]; then
    echo -e "${RED}${BOLD}ERROR: InsufficientInstanceCapacity for every type (${INSTANCE_TYPES[*]}) after ${CAPACITY_RETRY_ROUNDS} rounds in this AZ.${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}Launched instance type: ${LAUNCHED_TYPE}${RESET}"

INSTANCE_ID=$(jq -r '.Instances[0].InstanceId' "$RUN_INSTANCES_OUTPUT")
if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "null" ]; then
    echo -e "${RED}${BOLD}ERROR: could not determine instance id from RunInstances output${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}Launched ${INSTANCE_ID}${RESET}"
emit_output instance-id "$INSTANCE_ID"

echo -e "${GREEN}Waiting for instance status checks to pass (timeout ${BOOT_TIMEOUT_SECONDS}s)...${RESET}"
ELAPSED=0
POLL_INTERVAL=15
while true; do
    read -r INSTANCE_STATUS SYSTEM_STATUS <<< "$(aws ec2 describe-instance-status \
        --instance-ids "$INSTANCE_ID" \
        --query 'InstanceStatuses[0].[InstanceStatus.Status,SystemStatus.Status]' \
        --output text 2>/dev/null || echo "None None")"

    if [ "$INSTANCE_STATUS" = "ok" ] && [ "$SYSTEM_STATUS" = "ok" ]; then
        echo -e "${GREEN}Instance status checks passed.${RESET}"
        break
    fi

    if [ "$ELAPSED" -ge "$BOOT_TIMEOUT_SECONDS" ]; then
        echo -e "${RED}${BOLD}ERROR: timed out after ${BOOT_TIMEOUT_SECONDS}s waiting for instance status checks${RESET}" >&2
        exit 1
    fi

    sleep "$POLL_INTERVAL"
    ELAPSED=$((ELAPSED + POLL_INTERVAL))
done

PUBLIC_IP=$(aws ec2 describe-instances \
    --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' \
    --output text)
if [ -z "$PUBLIC_IP" ] || [ "$PUBLIC_IP" = "None" ]; then
    echo -e "${RED}${BOLD}ERROR: instance has no public IP${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}Public IP: ${PUBLIC_IP}${RESET}"
emit_output public-ip "$PUBLIC_IP"

echo -e "${GREEN}Waiting for SSH to accept connections (timeout ${SSH_TIMEOUT_SECONDS}s)...${RESET}"
ELAPSED=0
POLL_INTERVAL=10
until ssh -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE}" \
        -o BatchMode=yes \
        -o ConnectTimeout=5 \
        "${SSH_USER}@${PUBLIC_IP}" true 2>/dev/null; do
    if [ "$ELAPSED" -ge "$SSH_TIMEOUT_SECONDS" ]; then
        echo -e "${RED}${BOLD}ERROR: timed out after ${SSH_TIMEOUT_SECONDS}s waiting for SSH${RESET}" >&2
        echo -e "${YELLOW}Instance ${INSTANCE_ID} is still running -- teardown.sh must still be called.${RESET}" >&2
        exit 1
    fi
    sleep "$POLL_INTERVAL"
    ELAPSED=$((ELAPSED + POLL_INTERVAL))
done

echo -e "${GREEN}SSH ready.${RESET}"

# Requesting a bigger EBS volume above doesn't guarantee the root filesystem
# actually grows to fill it -- that depends on the AMI's own cloud-init
# growpart/resizefs config running on first boot. Verify it here, right
# after SSH comes up, rather than finding out ~5 minutes into a later,
# disk-hungry step the way the original "No space left on device" failure
# was discovered -- failing fast here costs one SSH round trip instead of
# another wasted partial CaaS/Netris run.
echo -e "${GREEN}Verifying root filesystem grew to the requested volume size...${RESET}"
ROOT_FS_SIZE_GB=$(ssh -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE}" \
        -o BatchMode=yes \
        -o ConnectTimeout=5 \
        "${SSH_USER}@${PUBLIC_IP}" "df --output=size -B G / | tail -n1 | tr -dc '0-9'" 2>/dev/null) || ROOT_FS_SIZE_GB=""
MIN_EXPECTED_GB=$((ROOT_VOLUME_SIZE_GB * 80 / 100))
if [ -z "$ROOT_FS_SIZE_GB" ] || [ "$ROOT_FS_SIZE_GB" -lt "$MIN_EXPECTED_GB" ]; then
    echo -e "${RED}${BOLD}ERROR: root filesystem is only ${ROOT_FS_SIZE_GB:-unknown}GB, expected at least ${MIN_EXPECTED_GB}GB (requested a ${ROOT_VOLUME_SIZE_GB}GB volume).${RESET}" >&2
    echo -e "${YELLOW}The AMI likely doesn't auto-grow its root partition on boot (no cloud-init growpart/resizefs). Instance ${INSTANCE_ID} is still running -- teardown.sh must still be called.${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}Root filesystem: ${ROOT_FS_SIZE_GB}GB.${RESET}"

echo -e "${GREEN}${BOLD}Provisioning complete.${RESET}"
