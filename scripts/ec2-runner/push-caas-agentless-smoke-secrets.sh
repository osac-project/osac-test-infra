#!/bin/bash

# push-caas-agentless-smoke-secrets.sh -- Stage the smoke run's pull secret and
# AAP license on the freshly-provisioned ephemeral EC2 box over SCP.
#
# The smoke run does no DNS work, so it deliberately does not fetch or stage
# Route 53 credentials. The box itself never talks to Vault; the orchestrator
# fetches the two files and copies them over SSH's data channel, keeping their
# contents out of process arguments.
#
# Required env vars:
#   SSH_KEY_PATH          path to the orchestrator's SSH private key
#   SSH_USER              SSH user on the box (from provision.sh output)
#   PUBLIC_IP             the box's public IP (from provision.sh output)
#   KNOWN_HOSTS_FILE      the run-specific known_hosts path provision.sh used
#   PULL_SECRET_JSON_PATH local path to the fetched pull secret JSON
#   AAP_LICENSE_ZIP_PATH  local path to the decoded AAP license zip

set -euo pipefail

RESET="\e[0m"
BOLD="\e[1m"
GREEN="\e[32m"

: "${SSH_KEY_PATH:?SSH_KEY_PATH is required}"
: "${SSH_USER:?SSH_USER is required}"
: "${PUBLIC_IP:?PUBLIC_IP is required}"
: "${KNOWN_HOSTS_FILE:?KNOWN_HOSTS_FILE is required}"
: "${PULL_SECRET_JSON_PATH:?PULL_SECRET_JSON_PATH is required}"
: "${AAP_LICENSE_ZIP_PATH:?AAP_LICENSE_ZIP_PATH is required}"

REMOTE_STAGING_DIR="${REMOTE_STAGING_DIR:-/root/caas-agentless-smoke-secrets}"
if [[ ! "${REMOTE_STAGING_DIR}" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
    echo "ERROR: REMOTE_STAGING_DIR must be an absolute path without spaces or shell characters." >&2
    exit 1
fi

for file in "${PULL_SECRET_JSON_PATH}" "${AAP_LICENSE_ZIP_PATH}"; do
    if [[ ! -s "${file}" ]]; then
        echo "ERROR: required secret file is missing or empty: ${file}" >&2
        exit 1
    fi
done

ssh_exec() {
    ssh -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE}" \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        "${SSH_USER}@${PUBLIC_IP}" "$@"
}

scp_to_box() {
    scp -p -i "$SSH_KEY_PATH" \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE}" \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        "$1" "${SSH_USER}@${PUBLIC_IP}:$2"
}

echo -e "${BOLD}Staging CaaS Agentless smoke secrets on ${PUBLIC_IP}...${RESET}"

ssh_exec "mkdir -p '${REMOTE_STAGING_DIR}' && chmod 700 '${REMOTE_STAGING_DIR}'"
scp_to_box "${PULL_SECRET_JSON_PATH}" "${REMOTE_STAGING_DIR}/pull-secret.json"
scp_to_box "${AAP_LICENSE_ZIP_PATH}" "${REMOTE_STAGING_DIR}/aap-license.zip"
ssh_exec "chmod 600 '${REMOTE_STAGING_DIR}/pull-secret.json' '${REMOTE_STAGING_DIR}/aap-license.zip' && \
    test -s '${REMOTE_STAGING_DIR}/pull-secret.json' && test -s '${REMOTE_STAGING_DIR}/aap-license.zip'"

echo -e "${GREEN}${BOLD}CaaS Agentless smoke secrets staged at ${REMOTE_STAGING_DIR} on the box.${RESET}"
