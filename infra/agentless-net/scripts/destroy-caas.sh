#!/usr/bin/env bash
#
# Tear down CaaS VMs, bridges, and agent resources.
# Idempotent — safe to re-run.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."

# CaaS cleanup removes br-host1/br-host2; BMaaS uses separate br-bmaas bridges.
# Hold the common lock while either flow changes host links or firewall state.
# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
acquire_agentless_host_lock

LAB_NAME="agentless-net-lab"
VM_DIR="/var/lib/libvirt/images/${LAB_NAME}"
HOST_VMS=("host-1" "host-2")
HOST_BRIDGES=("br-host1" "br-host2")
AGENT_NAMESPACE="hardware-inventory"

info() { echo "==> $*"; }

# ---------- destroy VMs ----------

for vm in "${HOST_VMS[@]}"; do
    if virsh dominfo "$vm" &>/dev/null; then
        virsh destroy "$vm" 2>/dev/null || true
        virsh undefine "$vm" --remove-all-storage 2>/dev/null || true
        info "Removed VM $vm"
    fi
done

# ---------- destroy bridges ----------

for br in "${HOST_BRIDGES[@]}"; do
    if ip link show "$br" &>/dev/null; then
        # BMaaS AgentlessNet shares these host bridge names. Keep a bridge
        # attached to any interface rather than detaching another live fabric.
        if ! members="$(ip -o link show master "$br" 2>/dev/null)"; then
            echo "WARN: could not inspect ${br} members; preserving the bridge." >&2
            continue
        fi
        if [[ -n "$members" ]]; then
            echo "WARN: preserving ${br}; it still has attached interfaces." >&2
            continue
        fi
    if sudo ip link delete "$br" 2>/dev/null; then
            info "Removed unused bridge $br"
        else
            echo "WARN: could not remove unused bridge ${br}; continuing CaaS cleanup." >&2
        fi
    fi
done

# ---------- clean up VM directory ----------

if [ -d "$VM_DIR" ]; then
    rm -rf "$VM_DIR"
    info "Removed $VM_DIR"
fi

# ---------- clean up agent resources ----------

if [ -f "${INFRA_DIR}/.mgmt-network" ]; then
    # shellcheck source=/dev/null
    source "${INFRA_DIR}/.mgmt-network"
    export KUBECONFIG
    oc delete infraenv --all -n "$AGENT_NAMESPACE" --ignore-not-found 2>/dev/null || true
    oc delete agents --all -n "$AGENT_NAMESPACE" --ignore-not-found 2>/dev/null || true
    info "Cleaned up agent resources"
fi

info "destroy-caas complete."
