#!/usr/bin/env bash
#
# Remove the BMI and the virtual BMH created by this run.
# Host bridges and the containerlab topology belong to deploy-fabric.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${INFRA_DIR}/../.." && pwd)"
STATE_FILE="${INFRA_DIR}/.bmaas-proof.json"
OSAC_NAMESPACE="${OSAC_NAMESPACE:-osac-e2e-ci}"
BMH_NAMESPACE="${BMH_NAMESPACE:-host-inventory}"
CLONE_NAME="${MGMT_CLONE_NAME:-agentless-lab-mgmt}"
INVENTORY_FILE="${HOME}/virtual-bmh-inventory-${CLONE_NAME}.json"
PENDING_BMH_FILE="${HOME}/virtual-bmh-bmh-delete-${CLONE_NAME}.txt"

# A live delete needs the lab that recorded these objects. An inherited
# KUBECONFIG must not select a different cluster.
if [[ -f "$STATE_FILE" || -f "$INVENTORY_FILE" || -f "$PENDING_BMH_FILE" || -n "${BMH_NAME:-}" ]]; then
    if [[ ! -f "${INFRA_DIR}/.mgmt-network" ]]; then
        echo "ERROR: refusing to delete; the lab kubeconfig was not recorded" >&2
        exit 1
    fi
    # shellcheck source=use-kubeconfig.sh
    source "${SCRIPT_DIR}/use-kubeconfig.sh"
    use_kubeconfig "${INFRA_DIR}/.mgmt-network"
    require_recorded_cluster
fi

info() { echo "==> $*"; }

# A delete with --wait=false leaves the object Terminating. Ironic cannot
# drop its finalizer once the backing VM is gone, so clear it explicitly.
# NotFound means the host is already gone.
strip_bmh_finalizers() {
    local name="$1"
    local status=0
    local output
    output="$(oc -n "$BMH_NAMESPACE" patch baremetalhost "$name" --type merge -p '{"metadata":{"finalizers":null}}' 2>&1)" || status=$?
    if [[ "$status" -eq 0 ]] || grep -q 'NotFound' <<<"$output"; then
        return 0
    fi
    echo "ERROR: failed to strip finalizers from BareMetalHost ${name}" >&2
    printf '%s\n' "$output" >&2
    cleanup_failed=1
    return 1
}

# Give the baremetal-operator time to deprovision. Strip finalizers only
# when the host is still present after that wait.
delete_bmh() {
    local name="$1"
    if ! oc -n "$BMH_NAMESPACE" delete baremetalhost "$name" --ignore-not-found --wait=false; then
        echo "ERROR: failed to delete BareMetalHost ${name}; keeping its finalizers" >&2
        cleanup_failed=1
        return 1
    fi
    if oc -n "$BMH_NAMESPACE" wait --for=delete "baremetalhost/${name}" --timeout=120s >/dev/null 2>&1; then
        return 0
    fi
    echo "BareMetalHost ${name} was still present after 120s; stripping finalizers" >&2
    strip_bmh_finalizers "$name"
}

name_in_list() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        if [[ "$item" == "$needle" ]]; then
            return 0
        fi
    done
    return 1
}

write_pending_bmh_names() {
    local tmp
    tmp="$(mktemp)"
    if [[ $# -gt 0 ]]; then
        # This function runs under "if", so a failed printf does not abort.
        # Leave the previous pending file in place until the new one is complete.
        if ! printf '%s\n' "$@" >"$tmp"; then
            rm -f "$tmp"
            echo "ERROR: failed to record BareMetalHost names for a later delete" >&2
            cleanup_failed=1
            return 1
        fi
    fi
    if ! mv "$tmp" "$PENDING_BMH_FILE"; then
        rm -f "$tmp"
        echo "ERROR: failed to record BareMetalHost names for a later delete" >&2
        cleanup_failed=1
        return 1
    fi
    if [[ ! -s "$PENDING_BMH_FILE" ]]; then
        rm -f "$PENDING_BMH_FILE"
    fi
}

persist_failed_bmh_names() {
    if [[ ${#FAILED_BMH_NAMES[@]} -eq 0 ]]; then
        write_pending_bmh_names
    else
        write_pending_bmh_names "${FAILED_BMH_NAMES[@]}"
    fi
}

remember_bmh_failure() {
    local name="$1"
    if [[ ${#FAILED_BMH_NAMES[@]} -eq 0 ]] || ! name_in_list "$name" "${FAILED_BMH_NAMES[@]}"; then
        FAILED_BMH_NAMES+=("$name")
    fi
}

forget_bmh_failure() {
    local name="$1"
    local item
    local kept=()
    if [[ ${#FAILED_BMH_NAMES[@]} -eq 0 ]]; then
        return 0
    fi
    for item in "${FAILED_BMH_NAMES[@]}"; do
        if [[ "$item" != "$name" ]]; then
            kept+=("$item")
        fi
    done
    FAILED_BMH_NAMES=()
    if [[ ${#kept[@]} -gt 0 ]]; then
        FAILED_BMH_NAMES=("${kept[@]}")
    fi
}

attempt_bmh_delete() {
    local name="$1"
    if [[ ${#ATTEMPTED_BMH_NAMES[@]} -gt 0 ]] && name_in_list "$name" "${ATTEMPTED_BMH_NAMES[@]}"; then
        return 0
    fi
    ATTEMPTED_BMH_NAMES+=("$name")
    info "Deleting BareMetalHost ${name}"
    if delete_bmh "$name"; then
        forget_bmh_failure "$name"
    else
        remember_bmh_failure "$name"
    fi
}

cleanup_failed=0
if [[ -f "$STATE_FILE" ]]; then
    info "Deleting the proof BMI and its network"
    if ! python3 "${SCRIPT_DIR}/prove_bmi.py" --delete --namespace "$OSAC_NAMESPACE" --state-file "$STATE_FILE"; then
        echo "ERROR: proof resource deletion failed; ${STATE_FILE} was kept for a retry" >&2
        cleanup_failed=1
    fi
fi

INVENTORY_NAMES=()
inventory_unreadable=0
if [[ -f "$INVENTORY_FILE" ]]; then
    if ! inventory_text=$(python3 -c 'import json,sys; print("\n".join(h["name"] for h in json.load(open(sys.argv[1])).get("hosts", [])))' "$INVENTORY_FILE"); then
        echo "ERROR: failed to read virtual BMH inventory ${INVENTORY_FILE}" >&2
        cleanup_failed=1
        inventory_unreadable=1
    elif [[ -n "$inventory_text" ]]; then
        mapfile -t INVENTORY_NAMES <<< "$inventory_text"
    fi
fi
PENDING_NAMES=()
if [[ -f "$PENDING_BMH_FILE" ]]; then
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then
            PENDING_NAMES+=("$line")
        fi
    done <"$PENDING_BMH_FILE"
fi
FAILED_BMH_NAMES=()
ATTEMPTED_BMH_NAMES=()
if [[ ${#PENDING_NAMES[@]} -gt 0 ]]; then
    for name in "${PENDING_NAMES[@]}"; do
        attempt_bmh_delete "$name"
    done
fi
if [[ "$inventory_unreadable" -eq 0 && ${#INVENTORY_NAMES[@]} -gt 0 ]]; then
    for name in "${INVENTORY_NAMES[@]}"; do
        attempt_bmh_delete "$name"
    done
    # Record a failed BMH delete before the VM helper drops that inventory entry.
    if persist_failed_bmh_names; then
        info "Deleting the virtual BMH VM recorded for ${CLONE_NAME}"
        if ! python3 "${REPO_ROOT}/.github/scripts/manage-virtual-bmh-vms.py" delete \
            --inventory-file "$INVENTORY_FILE" "${INVENTORY_NAMES[@]}"; then
            echo "ERROR: virtual BMH VM deletion failed" >&2
            cleanup_failed=1
        fi
    else
        echo "ERROR: keeping ${INVENTORY_FILE}; the failed BareMetalHost names were not recorded" >&2
    fi
elif ! persist_failed_bmh_names; then
    echo "ERROR: failed to update ${PENDING_BMH_FILE}" >&2
fi
if [[ -n "${BMH_NAME:-}" ]]; then
    info "Deleting BareMetalHost ${BMH_NAME}"
    if delete_bmh "$BMH_NAME"; then
        forget_bmh_failure "$BMH_NAME"
    else
        remember_bmh_failure "$BMH_NAME"
    fi
    persist_failed_bmh_names
fi

env_file="${INFRA_DIR}/.env.infra"
if [[ "$cleanup_failed" -eq 0 && -f "$env_file" ]]; then
    env_tmp="$(mktemp)"
    grep_status=0
    grep -v -E '^(OSAC_BMI_NETWORK_INTERFACE|OSAC_BMI_INSTANCE_TYPE|OSAC_BMH_SSH_HOSTS|OSAC_BMI_USER_DATA_FILE)=' "$env_file" >"$env_tmp" || grep_status=$?
    if [[ "$grep_status" -gt 1 ]]; then
        echo "ERROR: failed to update ${env_file}" >&2
        rm -f "$env_tmp"
        cleanup_failed=1
    else
        mv "$env_tmp" "$env_file"
    fi
fi
if [[ "$cleanup_failed" -ne 0 ]]; then
    exit 1
fi
info "destroy-bmaas complete"
