#!/usr/bin/env bash
# Shared functions for CaaS agent flow logic.
# Sourced by setup-caas.sh (production) and setup-caas-test.sh (tests).

# Resolve the Kubernetes namespace where agents should be created.
# Reads CAAS_AGENT_FLOW and CAAS_CLUSTER_ORDER_NAMESPACE from the
# caller's environment.
# Returns: prints the namespace name; exits 1 if cluster-namespace
# mode is selected but CAAS_CLUSTER_ORDER_NAMESPACE is unset.
resolve_agent_namespace() {
    local flow="${CAAS_AGENT_FLOW:-hot-pool}"
    if [[ "${flow}" == "cluster-namespace" ]]; then
        if [[ -z "${CAAS_CLUSTER_ORDER_NAMESPACE:-}" ]]; then
            return 1
        fi
        echo "${CAAS_CLUSTER_ORDER_NAMESPACE}"
    else
        echo "hardware-inventory"
    fi
}

# Whether agents should be approved by test-infra (hot-pool) or left
# for osac ci_create (cluster-namespace).
# Returns: 0 (true) if agents should be approved, 1 otherwise.
should_approve_agents() {
    local flow="${CAAS_AGENT_FLOW:-hot-pool}"
    [[ "${flow}" != "cluster-namespace" ]]
}

# Validate CAAS_AGENT_FLOW against the known allowlist.
# Returns: 0 on valid, 1 on invalid.
validate_agent_flow() {
    local flow="${CAAS_AGENT_FLOW:-hot-pool}"
    case "${flow}" in
        hot-pool|cluster-namespace) return 0 ;;
        *) return 1 ;;
    esac
}

# Parse the current bridge master from `ip -o link show` output.
veth_current_master() {
    local link_info="$1"
    awk '{
        for (field = 1; field < NF; field++) {
            if ($field == "master") {
                print $(field + 1)
                exit
            }
        }
    }' <<<"$link_info"
}

# Refuse a CaaS attach if the switch-facing veth still belongs to the BMaaS
# fabric. Once destroy-fabric removes that bridge, normal CaaS repair can run.
caas_veth_is_safe_to_attach() {
    local veth="$1" link_info="$2" current_master
    current_master="$(veth_current_master "$link_info")"
    case "$current_master" in
        br-bmaas1|br-bmaas2)
            echo "ERROR: ${veth} is attached to ${current_master}; tear down the BMaaS fabric before CaaS setup." >&2
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

# Refuse a BMaaS attach if the switch-facing veth still belongs to a live CaaS
# bridge. Check every uplink under the host lock before moving any of them.
bmaas_veth_is_safe_to_attach() {
    local veth="$1" link_info="$2" current_master
    current_master="$(veth_current_master "$link_info")"
    case "$current_master" in
        br-host1|br-host2)
            echo "ERROR: ${veth} is attached to ${current_master}; tear down CaaS before preparing BMaaS host bridges." >&2
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}
