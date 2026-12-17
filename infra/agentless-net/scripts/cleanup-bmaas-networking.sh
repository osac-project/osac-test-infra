#!/usr/bin/env bash
#
# Retire lab-owned BMaaS networking while the fabric net-node is still up, then
# remove the provider-state marker. destroy-fabric calls this before Containerlab
# teardown so AAP can finish deleting tenant networking.
#
# Best-effort and idempotent: a missing cluster, token, or tenant is a warning,
# not a hard failure, so plain fabric-only cleanup still works.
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
warn() { printf 'WARN: %s\n' "$*" >&2; }

[[ "${DEPLOY_SUITE:-}" == "bmaas" ]] || {
    info "Skipping BMaaS networking cleanup for DEPLOY_SUITE=${DEPLOY_SUITE:-caas}."
    exit 0
}

if [[ ! -f "${INFRA_DIR}/.mgmt-network" ]]; then
    warn "No recorded management cluster; retiring only what is already gone."
    exit 0
fi

# shellcheck source=use-kubeconfig.sh
source "${SCRIPT_DIR}/use-kubeconfig.sh"
use_kubeconfig "${INFRA_DIR}/.mgmt-network" || {
    warn "Could not resolve the recorded kubeconfig; skipping BMaaS networking cleanup."
    exit 0
}
if ! require_recorded_cluster; then
    warn "Recorded management cluster is unavailable; skipping BMaaS networking cleanup."
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
AUTH_CONFIG="${TMP_DIR}/curl-auth.conf"
FULFILLMENT_CA_FILE="${TMP_DIR}/fulfillment-osac-ca.pem"

if ! KUBECONFIG="$KUBECONFIG" oc get configmap ca-bundle \
    -n "$OSAC_NAMESPACE" -o json \
    | jq -er '.data["bundle.pem"] | select(type == "string" and length > 0)' \
        >"$FULFILLMENT_CA_FILE"; then
    warn "Could not read the OSAC Fulfillment CA bundle; skipping API cleanup."
else
    chmod 0600 "$FULFILLMENT_CA_FILE"
    FULFILLMENT_HOST="$(KUBECONFIG="$KUBECONFIG" oc get route fulfillment-internal-api \
        -n "$OSAC_NAMESPACE" -o jsonpath='{.status.ingress[0].host}' 2>/dev/null || true)"
    if [[ -z "$FULFILLMENT_HOST" ]]; then
        warn "Fulfillment route is unavailable; skipping API cleanup."
    elif ! docker inspect "$NET_NODE_CONTAINER" >/dev/null 2>&1; then
        warn "Net-node is already gone; AAP cannot finish tenant networking deletes."
    else
        api_token="$(KUBECONFIG="$KUBECONFIG" oc create token admin -n "$OSAC_NAMESPACE" --duration=30m)" \
            || {
                warn "Could not mint a Fulfillment token; skipping API cleanup."
                api_token=""
            }
        if [[ -n "$api_token" ]]; then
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

            TENANT_FILE="${TMP_DIR}/tenant.json"
            http_code="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_FILE" || true)"
            if [[ "$http_code" == 200 ]]; then
                TENANT_ID="$(jq -er '.object.metadata.id // .metadata.id // .object.id // .id // empty' \
                    "$TENANT_FILE" 2>/dev/null || true)"
                if [[ -z "$TENANT_ID" ]]; then
                    TENANT_ID="$OSAC_TENANT"
                fi
                info "Deleting lab tenant ${OSAC_TENANT} while the fabric net-node is available..."
                delete_code="$(api_request DELETE "/tenants/${TENANT_ID}" "${TMP_DIR}/tenant-delete.json" || true)"
                case "$delete_code" in
                    200|204|404) info "Tenant delete accepted (HTTP ${delete_code})." ;;
                    *) warn "Tenant delete returned HTTP ${delete_code}; continuing teardown." ;;
                esac
                for ((attempt = 1; attempt <= 36; attempt++)); do
                    http_code="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_FILE" || true)"
                    [[ "$http_code" == 404 ]] && break
                    sleep 5
                done
                if [[ "$http_code" != 404 ]]; then
                    warn "Tenant ${OSAC_TENANT} is still present after delete attempts; continuing."
                fi
            elif [[ "$http_code" == 404 ]]; then
                info "Lab tenant ${OSAC_TENANT} is already absent."
            else
                warn "Tenant lookup returned HTTP ${http_code}; continuing teardown."
            fi

            POOL_FILTER="this.metadata.name == \"${POOL_NAME}\""
            POOL_FILTER_ENCODED="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' \
                "$POOL_FILTER" 2>/dev/null || true)"
            if [[ -n "$POOL_FILTER_ENCODED" ]]; then
                POOL_LIST_FILE="${TMP_DIR}/pools.json"
                http_code="$(api_request GET "/external_ip_pools?filter=${POOL_FILTER_ENCODED}" "$POOL_LIST_FILE" || true)"
                if [[ "$http_code" == 200 ]]; then
                    mapfile -t POOL_IDS < <(jq -r '.items[]?.metadata.id // empty' "$POOL_LIST_FILE" 2>/dev/null || true)
                    for pool_id in "${POOL_IDS[@]:-}"; do
                        [[ -n "$pool_id" ]] || continue
                        info "Deleting bootstrap ExternalIPPool ${pool_id}..."
                        delete_code="$(api_request DELETE "/external_ip_pools/${pool_id}" \
                            "${TMP_DIR}/pool-delete.json" || true)"
                        case "$delete_code" in
                            200|204|404) ;;
                            *) warn "ExternalIPPool delete returned HTTP ${delete_code}." ;;
                        esac
                    done
                fi
            fi
        fi
    fi
fi

if KUBECONFIG="$KUBECONFIG" oc delete configmap "$STATE_CONFIGMAP" \
    -n "$OSAC_NAMESPACE" --ignore-not-found >/dev/null; then
    info "Retired BMaaS provider-state marker ${STATE_CONFIGMAP}."
else
    warn "Could not delete provider-state marker ${STATE_CONFIGMAP}; continuing."
fi
