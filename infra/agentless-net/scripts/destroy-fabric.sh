#!/usr/bin/env bash
#
# Tear down containerlab topology, br-mgmt bridge, and clean up
# inventory ConfigMap.
# Idempotent — safe to re-run.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."

# Acquire the same lock before touching containerlab so teardown cannot race
# with a deploy that is preparing the shared bridges or restoring sysctls.
# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
acquire_agentless_host_lock

# prepare-host-bridges.sh saved the previous values. Restore them even when
# a later teardown step fails. With no saved state the runtime values stay
# as they are, and a second run finds nothing left to restore.
trap '"${SCRIPT_DIR}/prepare-host-bridges.sh" restore' EXIT

MGMT_CLONE_NAME="${MGMT_CLONE_NAME:-agentless-lab-mgmt}"
OSAC_NAMESPACE="${OSAC_NAMESPACE:-osac-e2e-ci}"
LAB_NAME="agentless-net-lab"
TOPO_FILE="${INFRA_DIR}/agentless-net-lab.clab.yml"
CONTAINERLAB="${CONTAINERLAB:-containerlab}"

info() { echo "==> $*"; }

# ---------- destroy containerlab ----------

if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "clab-${LAB_NAME}"; then
    info "Destroying containerlab topology..."
    sudo ${CONTAINERLAB} destroy -t "$TOPO_FILE" 2>/dev/null || true
else
    info "Containerlab not running — skipping"
fi

# ---------- destroy br-mgmt ----------

if ip link show br-mgmt &>/dev/null; then
    ip link del br-mgmt 2>/dev/null || true
    info "Removed bridge br-mgmt"
fi

# ---------- remove host route ----------

ip route del 192.168.100.0/24 2>/dev/null || true

# ---------- clean up inventory ConfigMap ----------

if [ -f "${INFRA_DIR}/.mgmt-network" ]; then
    # shellcheck source=use-kubeconfig.sh
    source "${SCRIPT_DIR}/use-kubeconfig.sh"
    use_kubeconfig "${INFRA_DIR}/.mgmt-network"
    if require_recorded_cluster; then
        if oc delete configmap agentless-net-inventory -n "$OSAC_NAMESPACE" --ignore-not-found 2>/dev/null; then
            info "Cleaned up inventory ConfigMap"
        else
            echo "WARN: could not remove the inventory ConfigMap; continuing fabric teardown." >&2
        fi
    else
        echo "WARN: the recorded management cluster is unavailable; skipping inventory ConfigMap cleanup." >&2
    fi
fi

info "destroy-fabric complete."
