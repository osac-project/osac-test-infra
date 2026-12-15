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
# EC2 tracks capacity per instance type per Availability Zone, and a subnet
# lives in one AZ. SUBNET_ID may list several subnets (one per AZ); on
# InsufficientInstanceCapacity (or a type the subnet's AZ doesn't offer) this
# tries the same type in the next subnet, and only when every subnet refused
# it does it move on to the next type: INSTANCE_TYPE first, then each
# FALLBACK_INSTANCE_TYPES entry in order. If every type is out of capacity in
# every subnet it waits CAPACITY_RETRY_WAIT_SECONDS and tries again, up to
# CAPACITY_RETRY_ROUNDS rounds -- AWS's own first advice for this error is to
# wait a few minutes and retry.
#
# The account also has a vCPU quota per region, shared by every metal type
# and every concurrent run. When a launch would go over it (VcpuLimitExceeded
# or InstanceLimitExceeded) this waits QUOTA_RETRY_WAIT_SECONDS and tries
# again, for up to QUOTA_WAIT_SECONDS in all: the quota frees up as other
# runs finish. It does not try the fallback types then, because they share
# the quota and are bigger.
#
# Both limits are per region, so before waiting it tries up to three fallback
# regions (FALLBACK_REGIONS), each with its own AMI, subnet, security group
# and key pair from FALLBACK_REGION_CONFIGS. A pass tries every region in
# order; it waits only when every region refused. A fallback region with no
# config is skipped, and one that fails for any other reason (a missing AMI,
# no permission) is dropped for the rest of the run, so a region that is not
# set up cannot break runs. A subnet that fails for any other reason is
# dropped by itself; when a region has no subnet left it is dropped too, and
# in the caller's own region the run fails.
#
# Required env vars:
#   AMI_ID              AMI to launch (stock, no pre-baked tooling for now --
#                        AMI-baking is deferred to a possible follow-up.
#                        Confirmed working against a Rocky Linux 9.6 AMI in
#                        a real end-to-end acceptance run.)
#   INSTANCE_TYPE        e.g. c5n.metal
#   SUBNET_ID            existing subnet to launch into, or several
#                        (comma- or space-separated), tried in order; use
#                        one per AZ, all in the security group's VPC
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
#                        are recycled from a shared pool, so a shared cache
#                        can hold another run's key under the same IP. The
#                        per-run file is primed by this script with the
#                        host key generated below and injected into the
#                        instance via user-data (an authenticated EC2 API
#                        channel), so trust never depends on what the
#                        network presents at first contact. teardown.sh
#                        removes it.
#
# Optional env vars:
#   AWS_REGION           the caller's region, tried first (default
#                        AWS_DEFAULT_REGION; one of the two is required)
#   FALLBACK_REGIONS     space-separated regions tried after it, in order
#                        (default "us-east-2 us-west-2 us-west-1"); at most
#                        four regions are used in all
#   FALLBACK_REGION_CONFIGS  JSON object keyed by region (an entry may also be
#                        a JSON string holding the object), each with ami_id,
#                        subnet_id (one subnet, a comma-separated list or a
#                        JSON array, as for SUBNET_ID), security_group_id
#                        and optional ec2_key_pair, e.g.
#                        {"us-east-2": {"ami_id": "ami-...", "subnet_id":
#                        ["subnet-a...", "subnet-b..."], "security_group_id":
#                        "sg-...", "ec2_key_pair": "..."}}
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
#   CAPACITY_RETRY_ROUNDS  rounds over every type in every subnet (default 3)
#   CAPACITY_RETRY_WAIT_SECONDS  wait between rounds (default 300)
#   QUOTA_WAIT_SECONDS   longest total wait for vCPU quota (default 3600).
#                        The provision job's 120-minute timeout leaves room
#                        for this, the default 10 minutes of capacity waits
#                        and a normal boot.
#   QUOTA_RETRY_WAIT_SECONDS  wait between quota retries (default 60)
#   ROOT_VOLUME_IOPS / ROOT_VOLUME_THROUGHPUT  gp3 IOPS (3000-16000) and MB/s
#                        (125-1000); empty keeps AWS's gp3 baseline (3000 /
#                        125). The VAST storage runs set them: every lab disk
#                        shares this volume, and at the baseline the
#                        appliance's clustered-DB copy outlasted VAST's own
#                        10-minute wait (NO_NFS_EXPORT) and the SNO's etcd
#                        timed out under the boot-disk imports.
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
#   region        emitted once RunInstances returns an id: where the
#                 instance runs, which teardown.sh must use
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
PRIMARY_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
FALLBACK_REGIONS="${FALLBACK_REGIONS-us-east-2 us-west-2 us-west-1}"
FALLBACK_REGION_CONFIGS="${FALLBACK_REGION_CONFIGS:-}"
MAX_REGIONS=4
if [ -z "$PRIMARY_REGION" ]; then
    echo -e "${RED}${BOLD}ERROR: AWS_REGION or AWS_DEFAULT_REGION is required.${RESET}" >&2
    exit 1
fi
if [ -n "$FALLBACK_REGION_CONFIGS" ] && ! jq -e 'type == "object"' <<< "$FALLBACK_REGION_CONFIGS" > /dev/null 2>&1; then
    echo -e "${RED}${BOLD}ERROR: FALLBACK_REGION_CONFIGS is not a JSON object.${RESET}" >&2
    exit 1
fi
# Vault may hold a region's entry as a JSON string rather than an object.
if [ -n "$FALLBACK_REGION_CONFIGS" ]; then
    FALLBACK_REGION_CONFIGS=$(jq -c 'map_values(if type == "string" then (try fromjson catch .) else . end)' \
        <<< "$FALLBACK_REGION_CONFIGS")
fi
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
ROOT_VOLUME_IOPS="${ROOT_VOLUME_IOPS:-}"
ROOT_VOLUME_THROUGHPUT="${ROOT_VOLUME_THROUGHPUT:-}"
ROOT_VOLUME_PERF=""
if [ -n "$ROOT_VOLUME_IOPS" ]; then
    if [[ ! "$ROOT_VOLUME_IOPS" =~ ^[0-9]+$ ]] || (( ROOT_VOLUME_IOPS < 3000 || ROOT_VOLUME_IOPS > 16000 )); then
        echo -e "${RED}${BOLD}ERROR: ROOT_VOLUME_IOPS '${ROOT_VOLUME_IOPS}' must be 3000-16000 for gp3.${RESET}" >&2
        exit 1
    fi
    ROOT_VOLUME_PERF+=",\"Iops\":${ROOT_VOLUME_IOPS}"
fi
if [ -n "$ROOT_VOLUME_THROUGHPUT" ]; then
    if [[ ! "$ROOT_VOLUME_THROUGHPUT" =~ ^[0-9]+$ ]] || (( ROOT_VOLUME_THROUGHPUT < 125 || ROOT_VOLUME_THROUGHPUT > 1000 )); then
        echo -e "${RED}${BOLD}ERROR: ROOT_VOLUME_THROUGHPUT '${ROOT_VOLUME_THROUGHPUT}' must be 125-1000 MB/s for gp3.${RESET}" >&2
        exit 1
    fi
    ROOT_VOLUME_PERF+=",\"Throughput\":${ROOT_VOLUME_THROUGHPUT}"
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
HOST_KEY_DIR=$(mktemp -d)
# Ephemeral SSH host key for this run, generated on the orchestrator and
# injected into the instance via user-data (cloud-config write_files).
# Trust never depends on the first network contact: the instance is
# configured with exactly this key before it serves any SSH connection,
# and $KNOWN_HOSTS_FILE is primed with it below.
ssh-keygen -q -t ed25519 -N '' -f "${HOST_KEY_DIR}/host_key" -C "assisted-ephemeral-${RUN_ID}"
trap 'rm -f "$USER_DATA_FILE" "$RUN_INSTANCES_OUTPUT" "$DESCRIBE_IMAGES_OUTPUT"; rm -rf "$HOST_KEY_DIR"' EXIT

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
write_files:
  - path: /etc/ssh/ssh_host_ed25519_key
    permissions: '0600'
    owner: root:root
    content: |
$(sed 's/^/      /' "${HOST_KEY_DIR}/host_key")
  - path: /etc/ssh/ssh_host_ed25519_key.pub
    permissions: '0644'
    owner: root:root
    content: |
      $(cat "${HOST_KEY_DIR}/host_key.pub")
runcmd:
  - |
    mkdir -p /root/.ssh
    echo "${ORCHESTRATOR_PUBKEY}" >> /root/.ssh/authorized_keys
    chmod 700 /root/.ssh
    chmod 600 /root/.ssh/authorized_keys
    rm -f /etc/ssh/ssh_host_ecdsa_key /etc/ssh/ssh_host_ecdsa_key.pub \
          /etc/ssh/ssh_host_rsa_key /etc/ssh/ssh_host_rsa_key \
          /etc/ssh/ssh_host_dsa_key /etc/ssh/ssh_host_dsa_key.pub
    restorecon -R /etc/ssh 2>/dev/null || true
    systemctl restart sshd || systemctl restart ssh || systemctl try-restart ssh.socket
EOF

# Splits a subnet list (comma- and/or space-separated) into a
# space-separated one.
subnet_list() {
    local list
    list=$(tr ',' ' ' <<< "$1" | xargs)
    printf '%s' "$list"
}

# Regions to launch in, in order. The first is the caller's region with
# AMI_ID, SUBNET_ID, SECURITY_GROUP_ID and EC2_KEY_PAIR. Each fallback region
# needs its own entry in FALLBACK_REGION_CONFIGS; a region without one is
# skipped. REGION_SUBNETS holds each region's subnets, space-separated.
REGIONS=("$PRIMARY_REGION")
REGION_AMI=("$AMI_ID")
REGION_SUBNETS=("$(subnet_list "$SUBNET_ID")")
if [ -z "${REGION_SUBNETS[0]}" ]; then
    echo -e "${RED}${BOLD}ERROR: SUBNET_ID names no subnet.${RESET}" >&2
    exit 1
fi
REGION_SG=("$SECURITY_GROUP_ID")
REGION_KEY=("${EC2_KEY_PAIR:-}")
for region in $FALLBACK_REGIONS; do
    if [ "${#REGIONS[@]}" -ge "$MAX_REGIONS" ]; then
        echo -e "${YELLOW}Using at most ${MAX_REGIONS} regions; ignoring ${region}.${RESET}" >&2
        continue
    fi
    if [[ " ${REGIONS[*]} " == *" ${region} "* ]]; then
        continue
    fi
    if [ -z "$FALLBACK_REGION_CONFIGS" ] \
        || ! jq -e --arg r "$region" \
            '.[$r] | (.ami_id // "") != "" and ((.subnet_id // "") | if type == "array" then join(",") else . end) != "" and (.security_group_id // "") != ""' \
            <<< "$FALLBACK_REGION_CONFIGS" > /dev/null; then
        echo -e "${YELLOW}No launch config for fallback region ${region}; skipping it.${RESET}" >&2
        continue
    fi
    REGIONS+=("$region")
    REGION_AMI+=("$(jq -r --arg r "$region" '.[$r].ami_id' <<< "$FALLBACK_REGION_CONFIGS")")
    REGION_SUBNETS+=("$(subnet_list "$(jq -r --arg r "$region" '.[$r].subnet_id | if type == "array" then join(",") else . end' <<< "$FALLBACK_REGION_CONFIGS")")")
    REGION_SG+=("$(jq -r --arg r "$region" '.[$r].security_group_id' <<< "$FALLBACK_REGION_CONFIGS")")
    REGION_KEY+=("$(jq -r --arg r "$region" '.[$r].ec2_key_pair // ""' <<< "$FALLBACK_REGION_CONFIGS")")
done
# Vault masks each secret value as a whole, not the ids inside it (one fallback
# JSON, or a comma-separated subnet list). Mask every id on its own before any
# of them reaches the public log.
for i in "${!REGIONS[@]}"; do
    for id in ${REGION_SUBNETS[$i]} "${REGION_AMI[$i]}" "${REGION_SG[$i]}" "${REGION_KEY[$i]}"; do
        if [ -n "$id" ]; then echo "::add-mask::${id}"; fi
    done
done
for i in "${!REGIONS[@]}"; do
    read -ra _subnets <<< "${REGION_SUBNETS[$i]}"
    echo -e "${GREEN}Region ${REGIONS[$i]}: ${#_subnets[@]} subnet(s), in order: ${REGION_SUBNETS[$i]}${RESET}"
done
REGION_ROOT_DEVICE=()
REGION_DROPPED=()

# Prints why a fallback region is dropped and marks it. The caller's own
# region is never dropped: a setup error there fails the run, as before.
drop_region() {
    local i="$1" reason="$2"
    if [ "$i" -eq 0 ]; then
        echo -e "${RED}${BOLD}ERROR: ${reason}${RESET}" >&2
        exit 1
    fi
    echo -e "${YELLOW}Dropping fallback region ${REGIONS[$i]}: ${reason}${RESET}" >&2
    REGION_DROPPED[$i]=1
}

# Removes subnet $2 from region $1 after a setup error. Returns 1 when the
# region has no subnet left, which drops it (or, for the caller's region,
# fails the run).
drop_subnet() {
    local i="$1" subnet="$2" kept="" s
    for s in ${REGION_SUBNETS[$i]}; do
        [ "$s" = "$subnet" ] || kept="${kept:+$kept }$s"
    done
    REGION_SUBNETS[$i]="$kept"
    if [ -z "$kept" ]; then
        drop_region "$i" "RunInstances failed in every subnet of ${REGIONS[$i]}."
        return 1
    fi
    echo -e "${YELLOW}Dropping subnet ${subnet} in ${REGIONS[$i]}; trying the others.${RESET}" >&2
}

# Looks up the AMI's root device name in region $1 once. Returns 1 if the
# region was dropped.
region_root_device() {
    local i="$1" name
    [ -n "${REGION_ROOT_DEVICE[$i]:-}" ] && return 0
    if ! aws ec2 describe-images \
            --region "${REGIONS[$i]}" \
            --image-ids "${REGION_AMI[$i]}" \
            --query 'Images[0].RootDeviceName' \
            --output text \
            > "$DESCRIBE_IMAGES_OUTPUT" 2>&1; then
        cat "$DESCRIBE_IMAGES_OUTPUT" >&2
        drop_region "$i" "describe-images failed for the AMI in ${REGIONS[$i]}."
        return 1
    fi
    name=$(cat "$DESCRIBE_IMAGES_OUTPUT")
    if [ -z "$name" ] || [ "$name" = "None" ]; then
        drop_region "$i" "could not determine the AMI's root device name in ${REGIONS[$i]}."
        return 1
    fi
    REGION_ROOT_DEVICE[$i]="$name"
}

# Launches type $2 in subnet $3 of region $1. Returns 0 on launch, 2 when the
# type has no capacity in (or isn't offered by) the subnet's AZ, 3 when the
# launch would go over the account's quota in that region, 4 when the region
# was dropped and 5 when only the subnet was dropped.
launch_instance() {
    local i="$1" instance_type="$2" subnet="$3"
    local region="${REGIONS[$i]}" key="${REGION_KEY[$i]}"
    region_root_device "$i" || return 4
    echo -e "${GREEN}Launching ${instance_type} in ${region}, subnet ${subnet} (root volume: ${ROOT_VOLUME_SIZE_GB}GB gp3, ${ROOT_VOLUME_IOPS:-3000} IOPS, ${ROOT_VOLUME_THROUGHPUT:-125} MB/s on ${REGION_ROOT_DEVICE[$i]})...${RESET}"
    if aws ec2 run-instances \
        --region "$region" \
        --image-id "${REGION_AMI[$i]}" \
        --instance-type "$instance_type" \
        --subnet-id "$subnet" \
        --security-group-ids "${REGION_SG[$i]}" \
        --user-data "file://${USER_DATA_FILE}" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${INSTANCE_NAME}},{Key=osac-ephemeral,Value=true},{Key=osac-run-id,Value=${RUN_ID}}]" \
        --block-device-mappings "[{\"DeviceName\":\"${REGION_ROOT_DEVICE[$i]}\",\"Ebs\":{\"VolumeSize\":${ROOT_VOLUME_SIZE_GB},\"VolumeType\":\"gp3\"${ROOT_VOLUME_PERF},\"DeleteOnTermination\":true}}]" \
        ${key:+--key-name "$key"} \
        --count 1 \
        --output json \
        > "$RUN_INSTANCES_OUTPUT" 2>&1; then
        return 0
    fi
    if grep -q -E "InsufficientInstanceCapacity|Unsupported" "$RUN_INSTANCES_OUTPUT"; then
        echo -e "${YELLOW}No ${instance_type} capacity in the AZ of ${region} subnet ${subnet}:${RESET}" >&2
        cat "$RUN_INSTANCES_OUTPUT" >&2
        return 2
    fi
    if grep -q -E "VcpuLimitExceeded|InstanceLimitExceeded" "$RUN_INSTANCES_OUTPUT"; then
        echo -e "${YELLOW}Launching ${instance_type} in ${region} would go over the account's quota there:${RESET}" >&2
        cat "$RUN_INSTANCES_OUTPUT" >&2
        return 3
    fi
    cat "$RUN_INSTANCES_OUTPUT" >&2
    drop_subnet "$i" "$subnet" || return 4
    return 5
}

# Each pass tries every region in order. In a region it tries each type in
# every subnet before the next type: "no capacity" moves on to the next
# subnet, then the next type, and "over quota" moves on to the next region:
# the quota covers every AZ, and the other types share it and are bigger. Only when every region has
# refused does it wait, for quota (QUOTA_RETRY_WAIT_SECONDS, up to
# QUOTA_WAIT_SECONDS in all) if any region was over quota, otherwise for
# capacity (CAPACITY_RETRY_WAIT_SECONDS, up to CAPACITY_RETRY_ROUNDS passes).
LAUNCHED_TYPE=""
LAUNCHED_REGION=""
QUOTA_WAITED=0
round=1
while [ "$round" -le "$CAPACITY_RETRY_ROUNDS" ]; do
    over_quota=false
    for i in "${!REGIONS[@]}"; do
        [ -z "${REGION_DROPPED[$i]:-}" ] || continue
        for instance_type in "${INSTANCE_TYPES[@]}"; do
            for subnet in ${REGION_SUBNETS[$i]}; do
                status=0
                launch_instance "$i" "$instance_type" "$subnet" || status=$?
                case "$status" in
                    0)
                        LAUNCHED_TYPE="$instance_type"
                        LAUNCHED_REGION="${REGIONS[$i]}"
                        break 4
                        ;;
                    2 | 5) ;;
                    3)
                        over_quota=true
                        break 2
                        ;;
                    4) break 2 ;;
                    *) exit 1 ;;
                esac
            done
        done
    done
    if [ "$over_quota" = true ]; then
        if [ "$QUOTA_WAITED" -ge "$QUOTA_WAIT_SECONDS" ]; then
            echo -e "${RED}${BOLD}ERROR: still no room in any region (${REGIONS[*]}) after waiting ${QUOTA_WAITED}s for vCPU quota.${RESET}" >&2
            exit 1
        fi
        echo -e "${YELLOW}No room in any region; over the account's vCPU quota (waited ${QUOTA_WAITED}s of ${QUOTA_WAIT_SECONDS}s). Other runs free it as they finish; retrying in ${QUOTA_RETRY_WAIT_SECONDS}s...${RESET}" >&2
        sleep "$QUOTA_RETRY_WAIT_SECONDS"
        QUOTA_WAITED=$((QUOTA_WAITED + QUOTA_RETRY_WAIT_SECONDS))
        continue
    fi
    if [ "$round" -lt "$CAPACITY_RETRY_ROUNDS" ]; then
        echo -e "${YELLOW}No capacity for any of ${INSTANCE_TYPES[*]} in any subnet of any region (round ${round}/${CAPACITY_RETRY_ROUNDS}); retrying in ${CAPACITY_RETRY_WAIT_SECONDS}s...${RESET}" >&2
        sleep "$CAPACITY_RETRY_WAIT_SECONDS"
    fi
    round=$((round + 1))
done
if [ -z "$LAUNCHED_TYPE" ]; then
    echo -e "${RED}${BOLD}ERROR: InsufficientInstanceCapacity for every type (${INSTANCE_TYPES[*]}) in every subnet of every region (${REGIONS[*]}) after ${CAPACITY_RETRY_ROUNDS} rounds.${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}Launched instance type: ${LAUNCHED_TYPE} in ${LAUNCHED_REGION}${RESET}"
emit_output region "$LAUNCHED_REGION"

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
        --region "$LAUNCHED_REGION" \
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
    --region "$LAUNCHED_REGION" \
    --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' \
    --output text)
if [ -z "$PUBLIC_IP" ] || [ "$PUBLIC_IP" = "None" ]; then
    echo -e "${RED}${BOLD}ERROR: instance has no public IP${RESET}" >&2
    exit 1
fi
echo -e "${GREEN}Public IP: ${PUBLIC_IP}${RESET}"
emit_output public-ip "$PUBLIC_IP"

# Pin the ephemeral host key created above before any network contact:
# the line is written from local key material, not from the wire.
printf '%s ssh-ed25519 %s assisted-ephemeral-%s\n' "$PUBLIC_IP" "$(awk '{print $2}' "${HOST_KEY_DIR}/host_key.pub")" "$RUN_ID" > "$KNOWN_HOSTS_FILE"
chmod 600 "$KNOWN_HOSTS_FILE"

echo -e "${GREEN}Waiting for SSH to accept connections (timeout ${SSH_TIMEOUT_SECONDS}s)...${RESET}"
ELAPSED=0
POLL_INTERVAL=10
until ssh -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=yes \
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
        -o StrictHostKeyChecking=yes \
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
