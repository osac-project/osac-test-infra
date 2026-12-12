#!/usr/bin/env bash
# Resolve KUBECONFIG without letting Make's default hide a recorded path.
#
# Order: an explicit command-line or environment value, then .mgmt-network,
# then the management-clone default. Make exports its ?= default even when
# the caller did not choose one, so that default is not an override.

use_kubeconfig() {
    local recorded="${1:-}"
    local mode="${2:-required}"
    local caller=""
    local recorded_value=""
    if [[ "${OSAC_KUBECONFIG_FROM_CALLER:-}" == "yes" && -n "${KUBECONFIG:-}" ]]; then
        caller="$KUBECONFIG"
    fi
    if [[ -n "$recorded" && -f "$recorded" ]]; then
        # The inherited value must not become the recorded path when the file
        # has no KUBECONFIG line of its own.
        unset KUBECONFIG
        # shellcheck disable=SC1090
        source "$recorded"
        recorded_value="${KUBECONFIG:-}"
    elif [[ -n "$recorded" && "$mode" == "required" ]]; then
        echo "ERROR: ${recorded} does not exist" >&2
        return 1
    fi
    OSAC_RECORDED_KUBECONFIG="$recorded_value"
    export OSAC_RECORDED_KUBECONFIG
    if [[ -n "$caller" ]]; then
        KUBECONFIG="$caller"
    fi
    KUBECONFIG="${KUBECONFIG:-$HOME/.kube/${MGMT_CLONE_NAME:-agentless-lab-mgmt}.kubeconfig}"
    export KUBECONFIG
}

# cluster-tool writes ~/.kube/<clone>.kubeconfig. This backend creates that
# cluster, so a different forwarded path is refused instead of being followed.
require_cluster_tool_kubeconfig() {
    local clone="${1:-${MGMT_CLONE_NAME:-agentless-lab-mgmt}}"
    local expected="${HOME}/.kube/${clone}.kubeconfig"
    if [[ -n "${KUBECONFIG:-}" && "$KUBECONFIG" != "$expected" ]]; then
        echo "ERROR: KUBECONFIG=${KUBECONFIG} is not the cluster-tool kubeconfig ${expected}." >&2
        return 1
    fi
    KUBECONFIG="$expected"
    export KUBECONFIG
}

recorded_kubeconfig_exists() {
    local list="$1"
    local entry
    local -a entries=()
    if [[ -z "$list" ]]; then
        return 1
    fi
    IFS=':' read -r -a entries <<< "$list"
    if [[ "${#entries[@]}" -eq 0 ]]; then
        return 1
    fi
    for entry in "${entries[@]}"; do
        if [[ -z "$entry" || ! -f "$entry" ]]; then
            return 1
        fi
    done
}

require_recorded_cluster() {
    local recorded="${OSAC_RECORDED_KUBECONFIG:-}"
    local recorded_server=""
    local current_server=""
    local clone="${MGMT_CLONE_NAME:-agentless-lab-mgmt}"
    local expected_network="test-infra-net-${clone}"
    local live_cidr=""
    local live_bridge=""
    if ! recorded_kubeconfig_exists "$recorded"; then
        echo "ERROR: refusing to change the cluster; the lab kubeconfig was not recorded" >&2
        return 1
    fi
    # A same-name cluster can reuse its kubeconfig path and API hostname after
    # replacement. Check the recorded network against cluster-tool and libvirt too.
    if [[ -z "${MGMT_CIDR:-}" || -z "${MGMT_BRIDGE:-}" || "${MGMT_LIBVIRT_NET:-}" != "$expected_network" ]]; then
        echo "ERROR: refusing to change the cluster; recorded management network details are incomplete or name a different clone" >&2
        return 1
    fi
    if ! live_cidr="$(cluster-tool list 2>/dev/null | awk -v name="$clone" '$1 == name { print $3; exit }')"; then
        echo "ERROR: refusing to change the cluster; cluster-tool could not read the live management network" >&2
        return 1
    fi
    if [[ -z "$live_cidr" || "$live_cidr" != "$MGMT_CIDR" ]]; then
        echo "ERROR: refusing to change the cluster; recorded CIDR ${MGMT_CIDR} does not match the live CIDR ${live_cidr:-missing}" >&2
        return 1
    fi
    if ! live_bridge="$(virsh net-info "$expected_network" 2>/dev/null | awk '/^Bridge:/ { print $2; exit }')"; then
        echo "ERROR: refusing to change the cluster; libvirt could not read ${expected_network}" >&2
        return 1
    fi
    if [[ -z "$live_bridge" || "$live_bridge" != "$MGMT_BRIDGE" ]]; then
        echo "ERROR: refusing to change the cluster; recorded bridge ${MGMT_BRIDGE} does not match the live bridge ${live_bridge:-missing}" >&2
        return 1
    fi
    recorded_server="$(KUBECONFIG="$recorded" oc config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}')"
    current_server="$(oc config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}')"
    if [[ -z "$recorded_server" || "$recorded_server" != "$current_server" ]]; then
        echo "ERROR: refusing to change the cluster; kubeconfig does not match the recorded lab" >&2
        return 1
    fi
}
