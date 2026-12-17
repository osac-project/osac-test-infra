#!/usr/bin/env bash
#
# Retire lab-owned BMaaS networking while the fabric net-node is still up, then
# remove the provider-state marker. destroy-fabric calls this before Containerlab
# teardown so AAP can finish deleting tenant networking.
#
# The marker is removed only after the lab tenant and bootstrap pool are
# confirmed gone. A partial cleanup exits non-zero so destroy-fabric does not
# remove the net-node and leave state that blocks the next BMaaS deploy.
#
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."
OSAC_NAMESPACE="${OSAC_NAMESPACE:-osac-e2e-ci}"
OSAC_TENANT="${OSAC_TENANT:-osac-e2e-ci}"
POOL_NAME="${AGENTLESS_NET_BOOTSTRAP_POOL_NAME:-agentless-network-bootstrap}"
STATE_CONFIGMAP="agentless-net-bmaas-network-state"
NET_NODE_CONTAINER="clab-agentless-net-lab-net-node"

info() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Distinguish a successful empty lookup from a failed GET. A suppressed oc
# failure must not look like "no marker" during plain destroy-fabric.
load_cleanup_state_marker() {
    local marker_json marker_name
    marker_json="$(KUBECONFIG="$KUBECONFIG" oc get configmap "$STATE_CONFIGMAP" \
        -n "$OSAC_NAMESPACE" --ignore-not-found -o json)" \
        || die "Could not read the BMaaS provider-state marker; refusing to destroy the fabric while marker state is unknown."
    if [[ -z "$marker_json" ]]; then
        MARKER_EXISTS=false
        return
    fi
    marker_name="$(jq -r '.metadata.name // ""' <<<"$marker_json")" \
        || die "The BMaaS provider-state marker is not valid JSON."
    if [[ -z "$marker_name" ]]; then
        case "$marker_json" in
            '{}'|null) MARKER_EXISTS=false ;;
            *) die "The BMaaS provider-state lookup returned an object without a ConfigMap name." ;;
        esac
    elif [[ "$marker_name" == "$STATE_CONFIGMAP" ]]; then
        MARKER_EXISTS=true
    else
        die "The BMaaS provider-state lookup returned an unexpected ConfigMap."
    fi
}

TENANT_ABSENT=false
POOL_ABSENT=false
MARKER_EXISTS=false
NEED_CLEANUP=false

if [[ "${DEPLOY_SUITE:-}" == "bmaas" ]]; then
    NEED_CLEANUP=true
fi

if [[ ! -f "${INFRA_DIR}/.mgmt-network" ]]; then
    if [[ "$NEED_CLEANUP" == true ]]; then
        die "No recorded management cluster; cannot retire BMaaS networking before fabric destroy."
    fi
    info "No recorded management cluster; nothing to clean for BMaaS networking."
    exit 0
fi

# shellcheck source=use-kubeconfig.sh
source "${SCRIPT_DIR}/use-kubeconfig.sh"
use_kubeconfig "${INFRA_DIR}/.mgmt-network" \
    || die "Could not resolve the recorded kubeconfig for BMaaS networking cleanup."

# Probe for leftover BMaaS state before requiring a live cluster match. A plain
# CaaS fabric destroy with no marker should still succeed if the cluster is gone.
if require_recorded_cluster; then
    load_cleanup_state_marker
    if [[ "$MARKER_EXISTS" == true ]]; then
        NEED_CLEANUP=true
    fi
else
    if [[ "$NEED_CLEANUP" == true ]]; then
        die "Recorded management cluster is unavailable for BMaaS networking cleanup."
    fi
    info "Recorded management cluster is unavailable and no BMaaS cleanup was requested."
    exit 0
fi

# Run whenever this is an explicit BMaaS teardown or leftover BMaaS state remains,
# so a plain `make destroy-fabric` cannot leave a blocking marker behind.
if [[ "$NEED_CLEANUP" != true ]]; then
    info "No BMaaS provider-state marker; skipping networking cleanup."
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
AUTH_CONFIG="${TMP_DIR}/curl-auth.conf"
FULFILLMENT_CA_FILE="${TMP_DIR}/fulfillment-osac-ca.pem"

KUBECONFIG="$KUBECONFIG" oc get configmap ca-bundle \
    -n "$OSAC_NAMESPACE" -o json \
    | jq -er '.data["bundle.pem"] | select(type == "string" and length > 0)' \
        >"$FULFILLMENT_CA_FILE" \
    || die "Could not read the OSAC Fulfillment CA bundle for BMaaS networking cleanup."
chmod 0600 "$FULFILLMENT_CA_FILE"

FULFILLMENT_HOST="$(KUBECONFIG="$KUBECONFIG" oc get route fulfillment-internal-api \
    -n "$OSAC_NAMESPACE" -o jsonpath='{.status.ingress[0].host}' 2>/dev/null || true)"
[[ -n "$FULFILLMENT_HOST" ]] \
    || die "Fulfillment route is unavailable; refuse to destroy fabric before BMaaS cleanup."

# Tenant/pool absence checks go through the Fulfillment route, not the net-node.
# Require the net-node only when a remaining resource still needs deletion so a
# repeated teardown can succeed after a prior successful cleanup.
api_token="$(KUBECONFIG="$KUBECONFIG" oc create token admin -n "$OSAC_NAMESPACE" --duration=30m)" \
    || die "Could not mint a Fulfillment token for BMaaS networking cleanup."
printf 'header = "Authorization: Bearer %s"\n' "$api_token" >"$AUTH_CONFIG"
chmod 0600 "$AUTH_CONFIG"
unset api_token
API_BASE="https://${FULFILLMENT_HOST}/api/private/v1"

api_request() {
    local method="$1" path="$2" response_file="$3"
    curl --disable --config "$AUTH_CONFIG" --cacert "$FULFILLMENT_CA_FILE" \
        --connect-timeout 5 --max-time 30 --silent --show-error \
        --output "$response_file" --write-out '%{http_code}' --request "$method" \
        --header 'Accept: application/json' \
        "${API_BASE}${path}"
}

require_net_node_for_delete() {
    docker inspect "$NET_NODE_CONTAINER" >/dev/null 2>&1 \
        || die "Net-node is already gone while lab tenant/pool resources remain; refuse to continue until state is reset manually."
}

TENANT_FILE="${TMP_DIR}/tenant.json"
http_code="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_FILE")" \
    || die "Could not look up tenant ${OSAC_TENANT} during BMaaS cleanup."
case "$http_code" in
    404)
        TENANT_ABSENT=true
        info "Lab tenant ${OSAC_TENANT} is already absent."
        ;;
    200)
        TENANT_ID="$(jq -er '.object.metadata.id // .metadata.id // .object.id // .id // empty' \
            "$TENANT_FILE" 2>/dev/null || true)"
        if [[ -z "$TENANT_ID" ]]; then
            TENANT_ID="$OSAC_TENANT"
        fi
        require_net_node_for_delete
        info "Deleting lab tenant ${OSAC_TENANT} while the fabric net-node is available..."
        delete_code="$(api_request DELETE "/tenants/${TENANT_ID}" "${TMP_DIR}/tenant-delete.json")" \
            || die "Tenant delete request failed for ${OSAC_TENANT}."
        case "$delete_code" in
            200|204|404) info "Tenant delete accepted (HTTP ${delete_code})." ;;
            *) die "Tenant delete returned HTTP ${delete_code}; leaving the provider-state marker in place." ;;
        esac
        for ((attempt = 1; attempt <= 36; attempt++)); do
            http_code="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_FILE")" \
                || die "Could not recheck tenant ${OSAC_TENANT} after delete."
            if [[ "$http_code" == 404 ]]; then
                TENANT_ABSENT=true
                break
            fi
            if [[ "$http_code" != 200 ]]; then
                die "Tenant recheck returned HTTP ${http_code} after delete."
            fi
            sleep 5
        done
        [[ "$TENANT_ABSENT" == true ]] \
            || die "Tenant ${OSAC_TENANT} is still present after delete attempts; leaving the marker in place."
        ;;
    *)
        die "Tenant lookup returned HTTP ${http_code}; leaving the provider-state marker in place."
        ;;
esac

POOL_FILTER="this.metadata.name == \"${POOL_NAME}\""
POOL_FILTER_ENCODED="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' \
    "$POOL_FILTER")" \
    || die "Could not encode the bootstrap pool filter."
POOL_LIST_FILE="${TMP_DIR}/pools.json"
http_code="$(api_request GET "/external_ip_pools?filter=${POOL_FILTER_ENCODED}" "$POOL_LIST_FILE")" \
    || die "Could not list bootstrap ExternalIPPools during cleanup."
[[ "$http_code" == 200 ]] \
    || die "Bootstrap pool lookup returned HTTP ${http_code}."
jq -e '.items | type == "array"' "$POOL_LIST_FILE" >/dev/null \
    || die "Bootstrap pool lookup returned an unparseable pool list."
# Prefer top-level .id (same as prepare-bmaas / setup-caas); fall back to
# metadata.id. An item without either must not look like an absent pool.
jq -e 'all(.items[]; ((.id // .metadata.id // "") | type == "string" and length > 0))' \
    "$POOL_LIST_FILE" >/dev/null \
    || die "Bootstrap pool lookup returned an item without an id."
mapfile -t POOL_IDS < <(jq -r '.items[] | .id // .metadata.id' "$POOL_LIST_FILE")
if [[ "${#POOL_IDS[@]}" -eq 0 ]]; then
    POOL_ABSENT=true
    info "Bootstrap pool ${POOL_NAME} is already absent."
else
    require_net_node_for_delete
    for pool_id in "${POOL_IDS[@]}"; do
        [[ -n "$pool_id" ]] || die "Bootstrap pool lookup produced an empty id."
        info "Deleting bootstrap ExternalIPPool ${pool_id}..."
        delete_code="$(api_request DELETE "/external_ip_pools/${pool_id}" \
            "${TMP_DIR}/pool-delete-${pool_id}.json")" \
            || die "ExternalIPPool delete request failed for ${pool_id}."
        case "$delete_code" in
            200|204|404) ;;
            *) die "ExternalIPPool delete returned HTTP ${delete_code}; leaving the marker in place." ;;
        esac
    done
    for ((attempt = 1; attempt <= 36; attempt++)); do
        http_code="$(api_request GET "/external_ip_pools?filter=${POOL_FILTER_ENCODED}" "$POOL_LIST_FILE")" \
            || die "Could not recheck bootstrap pools after delete."
        [[ "$http_code" == 200 ]] \
            || die "Bootstrap pool recheck returned HTTP ${http_code}."
        jq -e '.items | type == "array"' "$POOL_LIST_FILE" >/dev/null \
            || die "Bootstrap pool recheck returned an unparseable pool list."
        jq -e 'all(.items[]; ((.id // .metadata.id // "") | type == "string" and length > 0))' \
            "$POOL_LIST_FILE" >/dev/null \
            || die "Bootstrap pool recheck returned an item without an id."
        remaining="$(jq -r '.items | length' "$POOL_LIST_FILE")"
        if [[ "$remaining" == 0 ]]; then
            POOL_ABSENT=true
            break
        fi
        sleep 5
    done
    [[ "$POOL_ABSENT" == true ]] \
        || die "Bootstrap pool ${POOL_NAME} is still present after delete attempts; leaving the marker in place."
fi

[[ "$TENANT_ABSENT" == true && "$POOL_ABSENT" == true ]] \
    || die "BMaaS lab resources are not fully cleaned; refusing to retire the provider-state marker."

if KUBECONFIG="$KUBECONFIG" oc delete configmap "$STATE_CONFIGMAP" \
    -n "$OSAC_NAMESPACE" --ignore-not-found >/dev/null; then
    info "Retired BMaaS provider-state marker ${STATE_CONFIGMAP}."
else
    die "Could not delete provider-state marker ${STATE_CONFIGMAP} after lab resources were cleaned."
fi

load_cleanup_state_marker
[[ "$MARKER_EXISTS" == false ]] \
    || die "Provider-state marker ${STATE_CONFIGMAP} is still present after delete."

info "BMaaS networking cleanup complete."
