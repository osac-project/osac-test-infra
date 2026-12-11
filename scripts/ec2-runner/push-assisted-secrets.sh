#!/bin/bash

# push-assisted-secrets.sh -- Push the Assisted flavor run's secrets (pull
# secret and AAP license) from the orchestrator to the freshly-provisioned
# ephemeral EC2 box over SCP.
#
# Required env vars:
#   SSH_KEY_PATH          path to the orchestrator's SSH private key
#   SSH_USER              SSH user on the box (from provision.sh output)
#   PUBLIC_IP             the box's public IP (from provision.sh output)
#   KNOWN_HOSTS_FILE      the run-specific known_hosts path provision.sh used
#   PULL_SECRET_JSON_PATH local path to the already-fetched pull secret JSON
#   AAP_LICENSE_ZIP_PATH  local path to the already-fetched, decoded AAP license zip

set -euo pipefail

RESET="\e[0m"
BOLD="\e[1m"
GREEN="\e[32m"
RED="\e[31m"

: "${SSH_KEY_PATH:?SSH_KEY_PATH is required}"
: "${SSH_USER:?SSH_USER is required}"
: "${PUBLIC_IP:?PUBLIC_IP is required}"
: "${KNOWN_HOSTS_FILE:?KNOWN_HOSTS_FILE is required}"
: "${PULL_SECRET_JSON_PATH:?PULL_SECRET_JSON_PATH is required}"
: "${AAP_LICENSE_ZIP_PATH:?AAP_LICENSE_ZIP_PATH is required}"

REMOTE_STAGING_DIR="${REMOTE_STAGING_DIR:-/root/assisted-secrets}"

ssh_exec() {
    ssh -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE}" \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        "${SSH_USER}@${PUBLIC_IP}" "$@"
}

scp_to_box() {
    scp -p -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE}" \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        "$1" "${SSH_USER}@${PUBLIC_IP}:$2"
}

echo -e "${BOLD}Staging Assisted secrets on ${PUBLIC_IP}...${RESET}"

ssh_exec "install -d -o root -g root -m 0700 '${REMOTE_STAGING_DIR}'"
scp_to_box "${PULL_SECRET_JSON_PATH}" "${REMOTE_STAGING_DIR}/pull-secret.json"
scp_to_box "${AAP_LICENSE_ZIP_PATH}" "${REMOTE_STAGING_DIR}/aap-license.zip"
ssh_exec "chmod 0600 '${REMOTE_STAGING_DIR}/pull-secret.json' '${REMOTE_STAGING_DIR}/aap-license.zip'"

echo -e "${GREEN}Secrets staged in ${REMOTE_STAGING_DIR}.${RESET}"
