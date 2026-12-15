#!/usr/bin/env bash
#
# Create the shared pool required by the BMaaS installation tenant, then wait
# for its default network. The BMI flow is a later PR; this prepares only the
# networking prerequisites for that flow.
#
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."
OSAC_NAMESPACE="${OSAC_NAMESPACE:-osac-e2e-ci}"
OSAC_TENANT="${OSAC_TENANT:-osac-e2e-ci}"
POOL_NAME="${AGENTLESS_NET_BOOTSTRAP_POOL_NAME:-agentless-network-bootstrap}"
REQUESTED_POOL_CIDR="${AGENTLESS_NET_BOOTSTRAP_POOL_CIDR:-}"

info() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ "${DEPLOY_SUITE:-}" == "bmaas" ]] \
    || die "prepare-bmaas-networking is only valid for DEPLOY_SUITE=bmaas."

# Use the kubeconfig recorded for the SNO this workflow has just deployed.
# shellcheck source=use-kubeconfig.sh
source "${SCRIPT_DIR}/use-kubeconfig.sh"
use_kubeconfig "${INFRA_DIR}/.mgmt-network"
require_recorded_cluster

for tool in curl grpcurl jq python3 oc; do
    command -v "$tool" >/dev/null 2>&1 || die "Required networking tool '${tool}' is missing."
done
[[ "$OSAC_TENANT" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || die "OSAC_TENANT must be a Kubernetes-style name."
[[ "$POOL_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || die "AGENTLESS_NET_BOOTSTRAP_POOL_NAME must be a Kubernetes-style name."

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
AUTH_CONFIG="${TMP_DIR}/curl-auth.conf"
FULFILLMENT_CA_FILE="${TMP_DIR}/fulfillment-ingress-ca.crt"

# Trust the OpenShift default ingress CA and verify the Fulfillment route before
# creating a token; do not send the service-account credential to an untrusted host.
if ! KUBECONFIG="$KUBECONFIG" oc get configmap default-ingress-cert \
    -n openshift-config-managed -o json \
    | jq -er '.data["ca-bundle.crt"] | select(type == "string" and length > 0)' \
        >"$FULFILLMENT_CA_FILE"; then
    die "Could not read the OpenShift default ingress CA bundle."
fi
chmod 0600 "$FULFILLMENT_CA_FILE"

FULFILLMENT_HOST=""
for ((attempt = 1; attempt <= 60; attempt++)); do
    FULFILLMENT_HOST="$(KUBECONFIG="$KUBECONFIG" oc get route fulfillment-internal-api \
        -n "$OSAC_NAMESPACE" -o jsonpath='{.status.ingress[0].host}' 2>/dev/null || true)"
    [[ -n "$FULFILLMENT_HOST" ]] && break
    sleep 5
done
[[ -n "$FULFILLMENT_HOST" ]] \
    || die "The Fulfillment internal API route did not become available in ${OSAC_NAMESPACE}."
API_BASE="https://${FULFILLMENT_HOST}/api/private/v1"
tls_status="$(curl --disable --cacert "$FULFILLMENT_CA_FILE" --connect-timeout 5 --max-time 10 \
    --silent --show-error --output /dev/null --write-out '%{http_code}' \
    "${API_BASE}/external_ip_pools")" \
    || die "TLS verification failed for the Fulfillment internal API route."
[[ "$tls_status" != 000 ]] || die "The Fulfillment API route returned no HTTP response."

api_token="$(KUBECONFIG="$KUBECONFIG" oc create token admin -n "$OSAC_NAMESPACE" --duration=1h)" \
    || die "Could not create a short-lived token for the private Fulfillment API."
printf 'header = "Authorization: Bearer %s"\n' "$api_token" >"$AUTH_CONFIG"
chmod 0600 "$AUTH_CONFIG"

# Return the HTTP status and write each response to a private temporary file.
api_request() {
    local method="$1" path="$2" response_file="$3" body="${4:-}"
    # --disable must be first so a runner's .curlrc cannot weaken TLS checks.
    local -a args=(--disable --config "$AUTH_CONFIG" --cacert "$FULFILLMENT_CA_FILE"
        --connect-timeout 5 --max-time 30 --silent --show-error
        --output "$response_file" --write-out '%{http_code}' --request "$method"
        --header 'Accept: application/json')
    if [[ -n "$body" ]]; then
        args+=(--header 'Content-Type: application/json' --data-binary "$body")
    fi
    curl "${args[@]}" "${API_BASE}${path}"
}

# Fresh installs return an empty pool list without the REST gateway's zero-valued
# total field. Seed tenant quotas through the private API before onboarding starts.
seed_tenant_network_quotas() {
    local quota_name dimension value matches count create_body
    local -a quotas=(
        "bmaas-network-vnets|network.virtual_networks|20"
        "bmaas-network-subnets|network.subnets|20"
        "bmaas-network-security-groups|network.security_groups|20"
        "bmaas-network-nat-gateways|network.nat_gateways|5"
        "bmaas-network-external-ips|network.external_ips|20"
    )
    local quota_list_file="${TMP_DIR}/quota-limits.json"

    if ! grpcurl -cacert "$FULFILLMENT_CA_FILE" -H "Authorization: Bearer ${api_token}" \
        -format json -d '{}' "${FULFILLMENT_HOST}:443" osac.private.v1.QuotaLimits/List \
        >"$quota_list_file"; then
        die "Could not list tenant quota limits from the private Fulfillment API."
    fi

    for entry in "${quotas[@]}"; do
        IFS='|' read -r quota_name dimension value <<<"$entry"
        matches="$(jq -c --arg name "$quota_name" --arg tenant "$OSAC_TENANT" \
            '[.items[]? | select(.metadata.name == $name and .metadata.tenant == $tenant)]' \
            "$quota_list_file")" \
            || die "Could not find the existing quota named ${quota_name}."
        count="$(jq -er 'length' <<<"$matches")" \
            || die "Could not count existing quota entries for ${quota_name}."
        case "$count" in
            1)
                if ! jq -e --arg dimension "$dimension" --argjson value "$value" \
                    '.[0].spec.scope == "QUOTA_SCOPE_TENANT" and
                     .[0].spec.dimension == $dimension and .[0].spec.value == $value' \
                    <<<"$matches" >/dev/null; then
                    die "Existing tenant quota ${quota_name} has a different scope, dimension, or limit."
                fi
                info "Tenant quota ${dimension} is already set to ${value}."
                ;;
            0)
                create_body="$(jq -cn --arg name "$quota_name" --arg tenant "$OSAC_TENANT" \
                    --arg dimension "$dimension" --argjson value "$value" \
                    '{object:{metadata:{name:$name,tenant:$tenant},spec:{scope:"QUOTA_SCOPE_TENANT",dimension:$dimension,value:$value}}}')" \
                    || die "Could not prepare the tenant quota request for ${dimension}."
                if ! grpcurl -cacert "$FULFILLMENT_CA_FILE" -H "Authorization: Bearer ${api_token}" \
                    -format json -d "$create_body" "${FULFILLMENT_HOST}:443" \
                    osac.private.v1.QuotaLimits/Create >/dev/null; then
                    die "Could not create tenant quota ${dimension} for ${OSAC_TENANT}."
                fi
                info "Created tenant quota ${dimension} with limit ${value}."
                ;;
            *)
                die "Found ${count} tenant quotas named ${quota_name}; refusing ambiguous limits."
                ;;
        esac
    done
    unset api_token
}

# Reuse an existing pool by name, or choose a non-overlapping /24 from the
# reserved benchmarking range. An explicit CIDR can be supplied for a lab.
info "Checking for the shared BMaaS bootstrap ExternalIPPool..."
# Fetch bounded pages into a private file until every pool reported by the API
# is collected. Keeping the combined list on disk avoids shell argument and
# environment size limits as the number of pools grows.
POOL_ITEMS_FILE="${TMP_DIR}/external-ip-pools-all.json"
printf '[]\n' >"$POOL_ITEMS_FILE"
POOL_TOTAL=""
pool_offset=0
pool_page=0
while :; do
    pool_page=$((pool_page + 1))
    ((pool_page <= 1000)) || die "ExternalIPPool list exceeded the 1000-page safety bound."
    POOL_LIST_FILE="${TMP_DIR}/external-ip-pools-${pool_page}.json"
    http_code="$(api_request GET "/external_ip_pools?limit=100&offset=${pool_offset}" "$POOL_LIST_FILE")" \
        || die "Could not list ExternalIPPools at offset ${pool_offset}."
    [[ "$http_code" == 200 ]] \
        || die "ExternalIPPool lookup at offset ${pool_offset} returned HTTP ${http_code}."
    page_count="$(jq -er '.items // [] | select(type == "array") | length' "$POOL_LIST_FILE")" \
        || die "Fulfillment returned an invalid ExternalIPPool page."
    # An empty first page means there are no pools; the gateway can omit total=0.
    page_total="$(jq -er 'if has("total") then (.total | numbers) else
        ((.items // []) | if length == 0 then 0 else error("missing total for non-empty page") end) end' \
        "$POOL_LIST_FILE")" \
        || die "Fulfillment omitted the ExternalIPPool total for a non-empty page."
    if [[ -z "$POOL_TOTAL" ]]; then
        POOL_TOTAL="$page_total"
    elif [[ "$POOL_TOTAL" != "$page_total" ]]; then
        die "ExternalIPPool total changed while paging the list."
    fi
    ((page_count > 0 || pool_offset >= POOL_TOTAL)) \
        || die "ExternalIPPool page at offset ${pool_offset} was empty before total ${POOL_TOTAL}."
    merged_pool_file="${TMP_DIR}/external-ip-pools-merged.json"
    jq -s '.[0] + .[1].items' "$POOL_ITEMS_FILE" "$POOL_LIST_FILE" >"$merged_pool_file" \
        || die "Could not add ExternalIPPool page ${pool_page} to the collected list."
    mv "$merged_pool_file" "$POOL_ITEMS_FILE" \
        || die "Could not publish the collected ExternalIPPool page ${pool_page}."
    pool_offset=$((pool_offset + page_count))
    ((pool_offset >= POOL_TOTAL)) && break
done
[[ "$pool_offset" == "$POOL_TOTAL" ]] \
    || die "Collected ${pool_offset} ExternalIPPools, but the API reports ${POOL_TOTAL}."
POOL_COUNT="$(jq -er --arg name "$POOL_NAME" '[.[] | select(.metadata.name == $name)] | length' "$POOL_ITEMS_FILE")"
((POOL_COUNT <= 1)) || die "More than one pool is named ${POOL_NAME}."

# Validate an explicit override before either the reuse or create path. Ignore
# the named pool itself here so a matching existing CIDR can be reused below.
VALIDATED_REQUESTED_POOL_CIDR=""
if [[ -n "$REQUESTED_POOL_CIDR" ]]; then
    if ! VALIDATED_REQUESTED_POOL_CIDR="$(python3 - "$REQUESTED_POOL_CIDR" "$POOL_NAME" "$POOL_ITEMS_FILE" <<'PY'
import ipaddress
import json
import sys

# Require a canonical IPv4 /24 and reject overlaps with every other pool before
# reusing or creating the named shared bootstrap pool.
requested, pool_name, pool_items_file = sys.argv[1:]
try:
    candidate = ipaddress.ip_network(requested, strict=True)
except ValueError as error:
    raise SystemExit(f"AGENTLESS_NET_BOOTSTRAP_POOL_CIDR is invalid: {error}") from error
if not isinstance(candidate, ipaddress.IPv4Network) or candidate.prefixlen != 24:
    raise SystemExit("AGENTLESS_NET_BOOTSTRAP_POOL_CIDR must be an IPv4 /24")
with open(pool_items_file, encoding="utf-8") as pool_file:
    pools = json.load(pool_file)
for pool in pools:
    if pool.get("metadata", {}).get("name") == pool_name:
        continue
    cidrs = pool.get("spec", {}).get("cidrs")
    if not isinstance(cidrs, list):
        name = pool.get("metadata", {}).get("name", "unknown")
        raise SystemExit(f"ExternalIPPool {name} has no valid CIDR list")
    for value in cidrs:
        existing = ipaddress.ip_network(value, strict=True)
        if candidate.version == existing.version and candidate.overlaps(existing):
            raise SystemExit(
                f"requested CIDR {candidate} overlaps ExternalIPPool "
                f"{pool.get('metadata', {}).get('name', 'unknown')} ({value})"
            )
print(candidate)
PY
    )"; then
        die "Could not validate the requested bootstrap pool CIDR."
    fi
fi

if ((POOL_COUNT == 1)); then
    jq -e --arg name "$POOL_NAME" '
        [.[] | select(.metadata.name == $name)] as $matches |
        ($matches | length == 1) and
        $matches[0].metadata.tenant == "shared" and
        ($matches[0].spec.cidrs | type == "array" and length == 1) and
        ($matches[0].spec.ipFamily == "IP_FAMILY_IPV4" or
         $matches[0].spec.ipFamily == "IPv4" or
         $matches[0].spec.ip_family == "IP_FAMILY_IPV4")' "$POOL_ITEMS_FILE" >/dev/null \
        || die "Existing pool ${POOL_NAME} is not a single-CIDR shared IPv4 pool."
    POOL_CIDR="$(jq -er --arg name "$POOL_NAME" '[.[] | select(.metadata.name == $name)][0].spec.cidrs[0]' "$POOL_ITEMS_FILE")"
    POOL_ID="$(jq -er --arg name "$POOL_NAME" '[.[] | select(.metadata.name == $name)][0].id' "$POOL_ITEMS_FILE")"
    if [[ -n "$VALIDATED_REQUESTED_POOL_CIDR" && "$POOL_CIDR" != "$VALIDATED_REQUESTED_POOL_CIDR" ]]; then
        die "Existing pool ${POOL_NAME} uses ${POOL_CIDR}, not the requested ${VALIDATED_REQUESTED_POOL_CIDR}."
    fi
else
    if [[ -n "$VALIDATED_REQUESTED_POOL_CIDR" ]]; then
        POOL_CIDR="$VALIDATED_REQUESTED_POOL_CIDR"
    elif ! POOL_CIDR="$(python3 - "$POOL_ITEMS_FILE" <<'PY'
import ipaddress
import json
import sys

# Reserve all existing pool ranges before choosing the lab's /24.
reserved = []
with open(sys.argv[1], encoding="utf-8") as pool_file:
    pools = json.load(pool_file)
for pool in pools:
    cidrs = pool.get("spec", {}).get("cidrs")
    if not isinstance(cidrs, list):
        raise SystemExit(
            f"ExternalIPPool {pool.get('metadata', {}).get('name', 'unknown')} has no valid CIDR list"
        )
    for value in cidrs:
        existing = ipaddress.ip_network(value, strict=True)
        if existing.version == 4:
            reserved.append(existing)

candidate = next(
    (network for network in ipaddress.ip_network("198.18.0.0/15").subnets(new_prefix=24)
     if not any(network.overlaps(existing) for existing in reserved)),
    None,
)
if candidate is None:
    raise SystemExit("No unused /24 remains in the reserved 198.18.0.0/15 range")
print(candidate)
PY
    )"; then
        die "Could not select a non-overlapping bootstrap pool CIDR."
    fi

    POOL_CREATE_BODY="$(jq -cn --arg name "$POOL_NAME" --arg cidr "$POOL_CIDR" \
        '{metadata:{name:$name,tenant:"shared"},spec:{cidrs:[$cidr],ipFamily:"IP_FAMILY_IPV4"}}')"
    POOL_CREATE_FILE="${TMP_DIR}/external-ip-pool-create.json"
    http_code="$(api_request POST /external_ip_pools "$POOL_CREATE_FILE" "$POOL_CREATE_BODY")" \
        || die "Could not create shared ExternalIPPool ${POOL_NAME}."
    [[ "$http_code" == 200 || "$http_code" == 201 ]] \
        || die "ExternalIPPool creation returned HTTP ${http_code}."
    POOL_ID="$(jq -er '.id // .object.id' "$POOL_CREATE_FILE")" \
        || die "ExternalIPPool creation returned no resource ID."
fi
[[ "$POOL_ID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || die "ExternalIPPool lookup returned an invalid resource ID."

# A pool that exists but is still provisioning cannot unblock tenant onboarding.
info "Waiting for shared pool ${POOL_NAME} (${POOL_CIDR}) to become Ready..."
POOL_READY=false
for ((attempt = 1; attempt <= 60; attempt++)); do
    POOL_STATUS_FILE="${TMP_DIR}/external-ip-pool-status.json"
    http_code="$(api_request GET "/external_ip_pools/${POOL_ID}" "$POOL_STATUS_FILE")" \
        || die "Could not read ExternalIPPool ${POOL_ID} status."
    case "$http_code" in
        200)
            pool_state="$(jq -r '.status.state // .object.status.state // ""' "$POOL_STATUS_FILE")"
            case "$pool_state" in
                EXTERNAL_IP_POOL_STATE_READY|Ready) POOL_READY=true; break ;;
                EXTERNAL_IP_POOL_STATE_FAILED|EXTERNAL_IP_POOL_STATE_DELETE_FAILED)
                    die "ExternalIPPool ${POOL_ID} entered failure state ${pool_state}." ;;
            esac
            ;;
        408|429|5??)
            if ((attempt % 6 == 0)); then
                info "ExternalIPPool status returned transient HTTP ${http_code}; retrying."
            fi
            sleep 10
            continue
            ;;
        4??)
            die "ExternalIPPool ${POOL_ID} status lookup returned non-retryable HTTP ${http_code}." ;;
        *)
            die "ExternalIPPool ${POOL_ID} status lookup returned unexpected HTTP ${http_code}." ;;
    esac
    if ((attempt % 6 == 0)); then
        info "ExternalIPPool is still provisioning (attempt ${attempt}/60)."
    fi
    sleep 10
done
[[ "$POOL_READY" == true ]] || die "Timed out waiting for ExternalIPPool ${POOL_ID} to become Ready."

# The BMaaS profile may not have created the E2E tenant yet. Seed its limits
# before creating or checking it, so first-run networking is not rejected at quota zero.
seed_tenant_network_quotas

# Create the tenant only when missing, then wait for OSAC's explicit default-network readiness condition.
TENANT_FILE="${TMP_DIR}/tenant.json"
http_code="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_FILE")" \
    || die "Could not look up tenant ${OSAC_TENANT}."
if [[ "$http_code" == 404 ]]; then
    TENANT_CREATE_BODY="$(jq -cn --arg name "$OSAC_TENANT" '{metadata:{name:$name}}')"
    http_code="$(api_request POST /tenants "${TMP_DIR}/tenant-create.json" "$TENANT_CREATE_BODY")" \
        || die "Could not create tenant ${OSAC_TENANT}."
    [[ "$http_code" == 200 || "$http_code" == 201 || "$http_code" == 409 ]] \
        || die "Tenant creation returned HTTP ${http_code}."
fi

info "Waiting for tenant ${OSAC_TENANT} DefaultNetworkingReady..."
TENANT_READY=false
for ((attempt = 1; attempt <= 180; attempt++)); do
    http_code="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_FILE")" \
        || die "Could not read tenant ${OSAC_TENANT} status."
    [[ "$http_code" == 200 ]] || die "Tenant status lookup returned HTTP ${http_code}."
    if jq -e 'any((.status.conditions // .object.status.conditions // [])[]?;
        .type == "TENANT_CONDITION_TYPE_DEFAULT_NETWORKING_READY" and
        .status == "CONDITION_STATUS_TRUE")' "$TENANT_FILE" >/dev/null; then
        TENANT_READY=true
        break
    fi
    tenant_condition="$(jq -c '[(.status.conditions // .object.status.conditions // [])[] |
        select(.type == "TENANT_CONDITION_TYPE_DEFAULT_NETWORKING_READY")] | last // {}' "$TENANT_FILE")"
    tenant_state="$(jq -r '.status.state // .object.status.state // ""' "$TENANT_FILE")"
    tenant_reason="$(jq -r '.reason // ""' <<<"$tenant_condition")"
    tenant_message="$(jq -r '.message // ""' <<<"$tenant_condition")"
    if [[ "$tenant_state" == TENANT_STATE_FAILED || "$tenant_reason" == ResourceFailed ]]; then
        die "Tenant ${OSAC_TENANT} default networking failed: ${tenant_message:-${tenant_state}}."
    fi
    if ((attempt % 6 == 0)); then
        info "Tenant default networking is still pending: ${tenant_message:-${tenant_reason:-waiting for OSAC}}."
    fi
    sleep 10
done
[[ "$TENANT_READY" == true ]] \
    || die "Timed out waiting for tenant ${OSAC_TENANT} DefaultNetworkingReady."
info "BMaaS default networking is ready: ${POOL_CIDR} is shared and tenant ${OSAC_TENANT} is Ready."
