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
# with a deploy that is preparing dedicated BMaaS bridges or forwarding rules.
# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
acquire_agentless_host_lock

# Restore host state on normal completion and on earlier exits. The normal path
# runs restoration before printing its completion message; this trap is the
# fallback and preserves the original failure status if restoration also fails.
HOST_BRIDGE_RESTORE_DONE=0
restore_host_bridge_on_exit() {
    local original_status=$? restore_status=0
    trap - EXIT
    trap '' HUP INT TERM
    if [[ "$HOST_BRIDGE_RESTORE_DONE" -ne 1 ]]; then
        "${SCRIPT_DIR}/prepare-host-bridges.sh" restore || restore_status=$?
        if [[ "$restore_status" -ne 0 ]]; then
            echo "ERROR: fallback host bridge restoration failed." >&2
            if [[ "$original_status" -eq 0 ]]; then
                original_status="$restore_status"
            fi
        fi
    fi
    exit "$original_status"
}
trap restore_host_bridge_on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

MGMT_CLONE_NAME="${MGMT_CLONE_NAME:-agentless-lab-mgmt}"
OSAC_NAMESPACE="${OSAC_NAMESPACE:-osac-e2e-ci}"
LAB_NAME="agentless-net-lab"
TOPO_FILE="${INFRA_DIR}/agentless-net-lab.clab.yml"
CONTAINERLAB="${CONTAINERLAB:-containerlab}"

info() { echo "==> $*"; }

# ---------- retire lab networking while the net-node is still available ----------

# BMaaS tenant networking and the provider-state marker must leave before
# Containerlab removes the net-node AAP needs for those deletes.
if [[ "${DEPLOY_SUITE:-}" == "bmaas" ]]; then
    if ! DEPLOY_SUITE=bmaas OSAC_NAMESPACE="$OSAC_NAMESPACE" \
        OSAC_TENANT="${OSAC_TENANT:-osac-e2e-ci}" \
        bash "${SCRIPT_DIR}/cleanup-bmaas-networking.sh"; then
        echo "WARN: BMaaS networking cleanup reported an error; continuing fabric teardown." >&2
    fi
fi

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
        # Marker retirement belongs in cleanup-bmaas-networking.sh; retry here in
        # case the earlier API cleanup path could not reach the cluster.
        if [[ "${DEPLOY_SUITE:-}" == "bmaas" ]]; then
            if oc delete configmap agentless-net-bmaas-network-state \
                -n "$OSAC_NAMESPACE" --ignore-not-found 2>/dev/null; then
                info "Ensured BMaaS provider-state marker is retired"
            else
                echo "WARN: could not remove the BMaaS provider-state marker; continuing." >&2
            fi
        fi
    else
        echo "WARN: the recorded management cluster is unavailable; skipping inventory ConfigMap cleanup." >&2
    fi
fi

if "${SCRIPT_DIR}/prepare-host-bridges.sh" restore; then
    HOST_BRIDGE_RESTORE_DONE=1
else
    restore_status=$?
    exit "$restore_status"
fi

info "destroy-fabric complete."
