#!/usr/bin/env bash
#
# Tear down containerlab topology, br-mgmt bridge, and clean up
# inventory ConfigMap.
# Idempotent — safe to re-run.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."

# Serialize teardown with deploy and CaaS host-bridge changes.
# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
acquire_agentless_host_lock

# Restore host bridge state on normal teardown and on earlier exits. Preserve
# the original failure status if fallback restoration also fails.
HOST_BRIDGE_RESTORE_DONE=0
HOST_BRIDGE_LOCK_RELEASED=0
restore_host_bridge_state() {
    if [[ "$EUID" -eq 0 ]]; then
        "${SCRIPT_DIR}/prepare-host-bridges.sh" restore
        return $?
    fi
    # The scoped runner can invoke only the root-owned restore command. Release
    # its lock descriptor so that privileged helper can reacquire the same lock.
    if [[ "$HOST_BRIDGE_LOCK_RELEASED" -ne 1 ]]; then
        unset OSAC_AGENTLESS_HOST_LOCK_HELD
        if ! flock --unlock 9; then
            echo "ERROR: could not release the host lock for privileged bridge restore." >&2
            return 1
        fi
        HOST_BRIDGE_LOCK_RELEASED=1
    fi
    if ! sudo -n /usr/local/sbin/osac-host-bridge-restore; then
        echo "ERROR: the scoped runner could not restore host bridge state; rerun machine-init.sh runner-user." >&2
        return 1
    fi
}

restore_host_bridge_on_exit() {
    local original_status=$? restore_status=0
    trap - EXIT
    trap '' HUP INT TERM
    if [[ "$HOST_BRIDGE_RESTORE_DONE" -ne 1 ]]; then
        restore_host_bridge_state || restore_status=$?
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
    # shellcheck source=/dev/null
    source "${INFRA_DIR}/.mgmt-network"
    export KUBECONFIG
    oc delete configmap agentless-net-inventory -n "$OSAC_NAMESPACE" --ignore-not-found 2>/dev/null || true
    info "Cleaned up inventory ConfigMap"
fi

if restore_host_bridge_state; then
    HOST_BRIDGE_RESTORE_DONE=1
else
    restore_status=$?
    exit "$restore_status"
fi

info "destroy-fabric complete."
