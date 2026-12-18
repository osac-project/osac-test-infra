#!/usr/bin/env bash
# Create the Assisted source cluster and capture it as a local flavor.
# Runs as root on the ephemeral EC2 box.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

: "${CLUSTER_TOPOLOGY:?CLUSTER_TOPOLOGY is required}"
: "${OPENSHIFT_VERSION:?OPENSHIFT_VERSION is required}"
: "${FLAVOR_NAME:?FLAVOR_NAME is required}"
: "${PULL_SECRET_FILE:?PULL_SECRET_FILE is required}"

# The Assisted helper must run as root and validates the run's identity.
if [[ "${EUID}" -ne 0 ]]; then
  echo "::error::This script must run as root." >&2
  exit 1
fi

export REGISTRY_AUTH_FILE="${PULL_SECRET_FILE}"

# The helper signs into the Assisted source VMs with the cluster-tool key;
# load it into a short-lived agent for the duration of this run.
if [[ ! -s /root/.config/cluster-tool/cluster-tool.key ]]; then
  echo "::error::cluster-tool SSH key is missing." >&2
  exit 1
fi
eval "$(ssh-agent -s)"
trap 'kill "$SSH_AGENT_PID" 2>/dev/null || true' EXIT
ssh-add -q /root/.config/cluster-tool/cluster-tool.key

# The helper loads the cluster-tool SSH key itself into a short-lived agent.
"${SCRIPT_DIR}/../../scripts/osac-assisted-cluster-flavor" create \
  "${CLUSTER_TOPOLOGY}" \
  "${OPENSHIFT_VERSION}" \
  "${FLAVOR_NAME}" \
  "${GITHUB_RUN_ID}" \
  "${GITHUB_RUN_ATTEMPT}" \
  "${PULL_SECRET_FILE}"

{
  echo "### Captured local cluster flavor"
  echo
  echo "- Topology: ${CLUSTER_TOPOLOGY}"
  echo "- Flavor: ${FLAVOR_NAME}"
  echo "- Source cluster: created by Assisted Test Infra"
  echo "- This workflow keeps the captured flavor on the runner."
} >> "${GITHUB_STEP_SUMMARY}"
