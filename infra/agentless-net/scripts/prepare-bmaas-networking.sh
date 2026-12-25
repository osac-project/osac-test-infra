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

# The fabric deploy calls this read-only mode before Containerlab can change
# the topology. Normal invocation takes the shared host lock and does prep.
PREFLIGHT_ONLY=false
case "${1:-}" in
    "") ;;
    --check-reuse) PREFLIGHT_ONLY=true ;;
    *) die "Usage: ${BASH_SOURCE[0]} [--check-reuse]" ;;
esac

[[ "${DEPLOY_SUITE:-}" == "bmaas" ]] \
    || die "prepare-bmaas-networking is only valid for DEPLOY_SUITE=bmaas."

# Use the kubeconfig recorded for the SNO this workflow has just deployed.
# shellcheck source=use-kubeconfig.sh
source "${SCRIPT_DIR}/use-kubeconfig.sh"
use_kubeconfig "${INFRA_DIR}/.mgmt-network"
require_recorded_cluster

if [[ "$PREFLIGHT_ONLY" != true ]]; then
    # Keep topology teardown/deploy out of the interval between checking and
    # recording the net-node that owns the BMaaS provider state.
    # shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
    source "${SCRIPT_DIR}/host-bridge-lock.sh"
    acquire_agentless_host_lock || die "Could not acquire the AgentlessNet host lock."
fi

required_tools=(curl jq python3 oc)
if [[ "$PREFLIGHT_ONLY" != true ]]; then
    required_tools+=(docker grpcurl)
fi
for tool in "${required_tools[@]}"; do
    command -v "$tool" >/dev/null 2>&1 || die "Required networking tool '${tool}' is missing."
done
[[ "$OSAC_TENANT" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || die "OSAC_TENANT must be a Kubernetes-style name."
[[ "$POOL_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || die "AGENTLESS_NET_BOOTSTRAP_POOL_NAME must be a Kubernetes-style name."

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
AUTH_CONFIG="${TMP_DIR}/curl-auth.conf"
FULFILLMENT_CA_FILE="${TMP_DIR}/fulfillment-osac-ca.pem"
UPSTREAM_ROUTER_CONTAINER="clab-agentless-net-lab-upstream-router"
UPSTREAM_ROUTER_INTERFACE="eth1"
UPSTREAM_NET_NODE_ADDRESS="10.253.0.1"
NET_NODE_CONTAINER="clab-agentless-net-lab-net-node"
STATE_CONFIGMAP="agentless-net-bmaas-network-state"
NET_NODE_CONTAINER_ID=""
if command -v docker >/dev/null 2>&1 \
    && NET_NODE_CONTAINER_ID="$(docker inspect --format '{{.Id}}' "$NET_NODE_CONTAINER" 2>/dev/null)"; then
    [[ "$NET_NODE_CONTAINER_ID" =~ ^[[:xdigit:]]{64}$ ]] \
        || die "Could not read the AgentlessNet net-node container ID."
elif [[ "$PREFLIGHT_ONLY" != true ]]; then
    die "The AgentlessNet net-node container is unavailable."
fi

# Fulfillment routes use the OSAC CA published by trust-manager. Verify the
# route against that bundle before sending a short-lived service-account token.
if ! KUBECONFIG="$KUBECONFIG" oc get configmap ca-bundle \
    -n "$OSAC_NAMESPACE" -o json \
    | jq -er '.data["bundle.pem"] | select(type == "string" and length > 0)' \
        >"$FULFILLMENT_CA_FILE"; then
    die "Could not read the OSAC Fulfillment CA bundle."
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

# AAP stores tenant provider state on the net-node. Keep its container identity
# in the management cluster so a later run cannot mistake stale Ready API
# resources for a working fabric after Containerlab replaced that node.
load_bmaas_state_marker() {
    STATE_MARKER_JSON="$(KUBECONFIG="$KUBECONFIG" oc get configmap "$STATE_CONFIGMAP" \
        -n "$OSAC_NAMESPACE" --ignore-not-found -o json)" \
        || die "Could not read the BMaaS provider-state marker."
    if [[ -z "$STATE_MARKER_JSON" ]]; then
        STATE_MARKER_EXISTS=false
        return
    fi
    STATE_MARKER_NAME="$(jq -r '.metadata.name // ""' <<<"$STATE_MARKER_JSON")" \
        || die "The BMaaS provider-state marker is not valid JSON."
    if [[ -z "$STATE_MARKER_NAME" ]]; then
        case "$STATE_MARKER_JSON" in
            '{}'|null) STATE_MARKER_EXISTS=false ;;
            *) die "The BMaaS provider-state lookup returned an object without a ConfigMap name." ;;
        esac
    elif [[ "$STATE_MARKER_NAME" == "$STATE_CONFIGMAP" ]]; then
        STATE_MARKER_EXISTS=true
    else
        die "The BMaaS provider-state lookup returned an unexpected ConfigMap."
    fi
}

patch_bmaas_state_marker() {
    local patch="$1"
    KUBECONFIG="$KUBECONFIG" oc patch configmap "$STATE_CONFIGMAP" \
        -n "$OSAC_NAMESPACE" --type=merge -p "$patch" >/dev/null \
        || die "Could not update the BMaaS provider-state marker."
    load_bmaas_state_marker
    [[ "$STATE_MARKER_EXISTS" == true ]] \
        || die "The BMaaS provider-state marker disappeared after its update."
}

# Use DNS-safe names for the global defaults that apply before any tenant exists.
quota_default_name() {
    python3 -c 'import re, sys
dimension = sys.argv[1].lower()
base = re.sub(r"[^a-z0-9]+", "-", dimension).strip("-")[:54].rstrip("-")
print(f"limit-{base}" if base else "limit")' "$1"
}

seed_quota_defaults() {
    local dimension value name list_request existing_id request count
    local quota_list_file="${TMP_DIR}/quota-default-list.json"
    local -a dimensions=(
        network.virtual_networks
        network.subnets
        network.security_groups
        network.nat_gateways
        network.external_ips
    )
    value="${OSAC_E2E_QUOTA_DEFAULT:-10000}"
    [[ "$value" =~ ^[0-9]+$ ]] || die "OSAC_E2E_QUOTA_DEFAULT must be a non-negative integer."

    # Bound every private quota RPC so a stalled Fulfillment endpoint fails this step promptly.
    for dimension in "${dimensions[@]}"; do
        list_request="$(jq -cn --arg dimension "$dimension" \
            '{filter: ("this.spec.dimension == \"" + $dimension + "\"")}')" \
            || die "Could not prepare a default quota lookup for ${dimension}."
        if ! grpcurl -cacert "$FULFILLMENT_CA_FILE" \
            -H "Authorization: Bearer ${api_token}" -connect-timeout 5 -max-time 30 \
            -format json -format-error \
            -d "$list_request" "${FULFILLMENT_HOST}:443" \
            osac.private.v1.QuotaDefaultLimits/List >"$quota_list_file"; then
            die "Could not list default quota limits for ${dimension}."
        fi
        count="$(jq -er --arg dimension "$dimension" \
            '[.items[]? | select(.spec.dimension == $dimension)] | length' "$quota_list_file")" \
            || die "Could not count default quota rows for ${dimension}."
        ((count <= 1)) || die "Found ${count} default quota rows for ${dimension}; refusing ambiguous defaults."
        existing_id="$(jq -r --arg dimension "$dimension" \
            '[.items[]? | select(.spec.dimension == $dimension)][0].id // empty' "$quota_list_file")" \
            || die "Could not read the default quota ID for ${dimension}."
        if [[ -n "$existing_id" ]]; then
            request="$(jq -cn --arg id "$existing_id" --arg value "$value" \
                '{object:{id:$id,spec:{value:$value}},updateMask:{paths:["spec.value"]}}')" \
                || die "Could not prepare a default quota update for ${dimension}."
            if ! grpcurl -cacert "$FULFILLMENT_CA_FILE" \
                -H "Authorization: Bearer ${api_token}" -connect-timeout 5 -max-time 30 \
                -format json -format-error \
                -d "$request" "${FULFILLMENT_HOST}:443" \
                osac.private.v1.QuotaDefaultLimits/Update >/dev/null; then
                die "Could not update the default quota for ${dimension}."
            fi
        else
            name="$(quota_default_name "$dimension")" \
                || die "Could not make a valid default quota name for ${dimension}."
            request="$(jq -cn --arg name "$name" --arg dimension "$dimension" --arg value "$value" \
                '{object:{metadata:{name:$name},spec:{dimension:$dimension,value:$value}}}')" \
                || die "Could not prepare a default quota create for ${dimension}."
            if ! grpcurl -cacert "$FULFILLMENT_CA_FILE" \
                -H "Authorization: Bearer ${api_token}" -connect-timeout 5 -max-time 30 \
                -format json -format-error \
                -d "$request" "${FULFILLMENT_HOST}:443" \
                osac.private.v1.QuotaDefaultLimits/Create >/dev/null; then
                die "Could not create the default quota for ${dimension}."
            fi
        fi
        info "Quota default ${dimension} is set to ${value}."
    done
    unset api_token
}

# iproute2 prints a /32 destination as a bare host. Normalize both sides so a
# working single-address return route is not rejected.
route_destination_matches() {
    python3 - "$1" "$2" <<'PY'
import ipaddress
import sys

printed, expected = sys.argv[1:]
try:
    printed_net = ipaddress.ip_network(printed, strict=False)
    expected_net = ipaddress.ip_network(expected, strict=False)
except ValueError:
    raise SystemExit(1)
raise SystemExit(0 if printed_net == expected_net else 1)
PY
}

# The shared pool's return traffic must reach the net-node, which applies the
# default NAT gateway rules for tenant ExternalIPs.
ensure_upstream_pool_return_route() {
    local cidr="$1" route_output route_counts matches lines dest
    docker inspect "$UPSTREAM_ROUTER_CONTAINER" >/dev/null 2>&1 \
        || die "The Containerlab upstream router is unavailable for the pool return route."
    route_output="$(docker exec "$UPSTREAM_ROUTER_CONTAINER" ip -4 route show exact "$cidr")" \
        || die "Could not inspect the upstream route for ExternalIPPool ${cidr}."
    if [[ -z "$route_output" ]]; then
        docker exec "$UPSTREAM_ROUTER_CONTAINER" ip -4 route replace "$cidr" \
            via "$UPSTREAM_NET_NODE_ADDRESS" dev "$UPSTREAM_ROUTER_INTERFACE" \
            || die "Could not add the return route for ExternalIPPool ${cidr}."
        route_output="$(docker exec "$UPSTREAM_ROUTER_CONTAINER" ip -4 route show exact "$cidr")" \
            || die "Could not verify the upstream return route for ExternalIPPool ${cidr}."
    fi
    route_counts="$(
        matches=0
        lines=0
        while read -r dest via_kw next_hop dev_kw interface rest; do
            [[ -n "$dest" ]] || continue
            lines=$((lines + 1))
            if route_destination_matches "$dest" "$cidr" \
                && [[ "$via_kw" == "via" && "$next_hop" == "$UPSTREAM_NET_NODE_ADDRESS" \
                    && "$dev_kw" == "dev" && "$interface" == "$UPSTREAM_ROUTER_INTERFACE" ]]; then
                matches=$((matches + 1))
            fi
        done <<<"$route_output"
        printf '%d %d\n' "$matches" "$lines"
    )" || die "Could not parse the upstream return route for ExternalIPPool ${cidr}."
    read -r matches lines <<<"$route_counts"
    [[ "$matches" == 1 && "$lines" == 1 ]] \
        || die "The upstream route for ${cidr} does not return through ${UPSTREAM_NET_NODE_ADDRESS} on ${UPSTREAM_ROUTER_INTERFACE}."
    info "Upstream router returns ${cidr} through the AgentlessNet net-node."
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

# Refuse untracked pool or tenant reuse: without a matching marker, the Ready
# API state may belong to a net-node whose provider routes and SQLite database
# were erased when Containerlab recreated it.
TENANT_PRECHECK_FILE="${TMP_DIR}/tenant-precheck.json"
TENANT_PRECHECK_HTTP_CODE="$(api_request GET "/tenants/${OSAC_TENANT}" "$TENANT_PRECHECK_FILE")" \
    || die "Could not check existing tenant ${OSAC_TENANT} before pool reuse."
case "$TENANT_PRECHECK_HTTP_CODE" in
    200|404) ;;
    *) die "Tenant precheck returned HTTP ${TENANT_PRECHECK_HTTP_CODE}." ;;
esac
RECORDED_POOL_ID=""
RECORDED_POOL_CIDR=""
NEED_CREATE_STATE_MARKER=false
load_bmaas_state_marker
if [[ "$STATE_MARKER_EXISTS" == true ]]; then
    STATE_MARKER_NODE_ID="$(jq -r '.data["net-node-container-id"] // ""' <<<"$STATE_MARKER_JSON")"
    STATE_MARKER_TENANT="$(jq -r '.data.tenant // ""' <<<"$STATE_MARKER_JSON")"
    STATE_MARKER_POOL_NAME="$(jq -r '.data["bootstrap-pool-name"] // ""' <<<"$STATE_MARKER_JSON")"
    STATE_MARKER_STATUS="$(jq -r '.data.state // ""' <<<"$STATE_MARKER_JSON")"
    [[ "$STATE_MARKER_NODE_ID" == "$NET_NODE_CONTAINER_ID" ]] \
        || die "Refusing to reuse ${POOL_NAME} and tenant ${OSAC_TENANT}: BMaaS provider state belongs to a different net-node container. This disposable lab binds provider state to the live net-node; destroy the management cluster (or provision a fresh SNO) before retrying. Resetting the tenant or pool alone cannot clear the stored container-ID mismatch."
    [[ "$STATE_MARKER_TENANT" == "$OSAC_TENANT" && "$STATE_MARKER_POOL_NAME" == "$POOL_NAME" ]] \
        || die "The saved BMaaS provider-state marker belongs to a different tenant or bootstrap pool."
    [[ "$STATE_MARKER_STATUS" == preparing || "$STATE_MARKER_STATUS" == ready ]] \
        || die "The BMaaS provider-state marker has an unknown state '${STATE_MARKER_STATUS}'."
    if [[ "$STATE_MARKER_STATUS" == ready && ( "$POOL_COUNT" != 1 || "$TENANT_PRECHECK_HTTP_CODE" != 200 ) ]]; then
        die "The completed BMaaS provider-state marker no longer matches the tenant and bootstrap pool."
    fi
    RECORDED_POOL_ID="$(jq -r '.data["bootstrap-pool-id"] // ""' <<<"$STATE_MARKER_JSON")"
    RECORDED_POOL_CIDR="$(jq -r '.data["bootstrap-pool-cidr"] // ""' <<<"$STATE_MARKER_JSON")"
    if [[ -n "$RECORDED_POOL_ID" && "$POOL_COUNT" == 0 ]]; then
        die "The BMaaS provider-state marker references bootstrap pool ${RECORDED_POOL_ID}, but that pool is missing."
    fi
    if [[ ( -n "$RECORDED_POOL_ID" && -z "$RECORDED_POOL_CIDR" ) ||
        ( -z "$RECORDED_POOL_ID" && -n "$RECORDED_POOL_CIDR" ) ]]; then
        die "The BMaaS provider-state marker has an incomplete bootstrap pool identity."
    fi
    if [[ "$STATE_MARKER_STATUS" == ready && -z "$RECORDED_POOL_ID" ]]; then
        die "The completed BMaaS provider-state marker is missing its bootstrap pool identity."
    fi
else
    if ((POOL_COUNT > 0)) || [[ "$TENANT_PRECHECK_HTTP_CODE" == 200 ]]; then
        die "Refusing to reuse an existing BMaaS pool or tenant without a provider-state marker; its net-node routes may have been lost. Destroy the management cluster (or provision a fresh SNO) before retrying. Resetting the tenant or pool alone is not a confirmed recovery for this disposable lab."
    fi
    NEED_CREATE_STATE_MARKER=true
fi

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

# This check runs before Containerlab deploy. It reads existing pool, tenant,
# and marker state, then exits without creating a marker or changing resources.
if [[ "$PREFLIGHT_ONLY" == true ]]; then
    info "BMaaS provider-state reuse check passed; the fabric can be deployed safely."
    exit 0
fi

# Validate user input before creating a marker, but record ownership before the
# first pool or tenant mutation so retries can identify partial provisioning.
if [[ "$NEED_CREATE_STATE_MARKER" == true ]]; then
    KUBECONFIG="$KUBECONFIG" oc create configmap "$STATE_CONFIGMAP" -n "$OSAC_NAMESPACE" \
        --from-literal="net-node-container-id=${NET_NODE_CONTAINER_ID}" \
        --from-literal="tenant=${OSAC_TENANT}" \
        --from-literal="bootstrap-pool-name=${POOL_NAME}" \
        --from-literal=state=preparing >/dev/null \
        || die "Could not record which net-node owns the new BMaaS provider state."
    load_bmaas_state_marker
    [[ "$STATE_MARKER_EXISTS" == true ]] \
        || die "The BMaaS provider-state marker was not created."
    STATE_MARKER_STATUS=preparing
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

# Persist the exact bootstrap pool identity so a retry cannot silently switch
# the pool underneath an already-ready tenant.
if [[ -n "$RECORDED_POOL_ID" || -n "$RECORDED_POOL_CIDR" ]]; then
    [[ "$RECORDED_POOL_ID" == "$POOL_ID" && "$RECORDED_POOL_CIDR" == "$POOL_CIDR" ]] \
        || die "The BMaaS provider-state marker records a different bootstrap pool ID or CIDR."
elif [[ "$STATE_MARKER_STATUS" == ready ]]; then
    die "The completed BMaaS provider-state marker is missing its bootstrap pool identity."
else
    state_patch="$(jq -cn --arg pool_id "$POOL_ID" --arg pool_cidr "$POOL_CIDR" \
        '{data:{"bootstrap-pool-id":$pool_id,"bootstrap-pool-cidr":$pool_cidr}}')"
    patch_bmaas_state_marker "$state_patch"
fi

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
ensure_upstream_pool_return_route "$POOL_CIDR"

# Global defaults are created before the installation tenant so its first
# VirtualNetwork, Subnet, SecurityGroup and NATGateway do not see a zero quota.
seed_quota_defaults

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

# Follow the tenant's default NATGateway ExternalIP reference. Looking up by
# ExternalIP name "default-nat" is ambiguous when another project reuses it.
DEFAULT_NAT_GATEWAY_FILTER="this.metadata.tenant == \"${OSAC_TENANT}\" && this.metadata.name == \"default\""
DEFAULT_NAT_GATEWAY_FILTER_ENCODED="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' \
    "$DEFAULT_NAT_GATEWAY_FILTER")" \
    || die "Could not encode the default NATGateway lookup filter."
DEFAULT_NAT_GATEWAY_FILE="${TMP_DIR}/default-nat-gateway.json"
http_code="$(api_request GET "/nat_gateways?filter=${DEFAULT_NAT_GATEWAY_FILTER_ENCODED}" "$DEFAULT_NAT_GATEWAY_FILE")" \
    || die "Could not look up tenant ${OSAC_TENANT} default NATGateway."
[[ "$http_code" == 200 ]] \
    || die "Default NATGateway lookup returned HTTP ${http_code}."
jq -e '.items | type == "array" and length == 1' "$DEFAULT_NAT_GATEWAY_FILE" >/dev/null \
    || die "Tenant ${OSAC_TENANT} does not have exactly one default NATGateway."
DEFAULT_EXTERNAL_IP_ID="$(jq -er '.items[0].spec.external_ip.id // .items[0].spec.externalIp.id // empty' \
    "$DEFAULT_NAT_GATEWAY_FILE")" \
    || die "Tenant ${OSAC_TENANT} default NATGateway has no ExternalIP reference."
[[ "$DEFAULT_EXTERNAL_IP_ID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || die "Tenant ${OSAC_TENANT} default NATGateway returned an invalid ExternalIP ID."
DEFAULT_EXTERNAL_IP_FILE="${TMP_DIR}/default-nat-external-ip.json"
http_code="$(api_request GET "/external_ips/${DEFAULT_EXTERNAL_IP_ID}" "$DEFAULT_EXTERNAL_IP_FILE")" \
    || die "Could not read ExternalIP ${DEFAULT_EXTERNAL_IP_ID} for tenant ${OSAC_TENANT}."
[[ "$http_code" == 200 ]] \
    || die "Default NAT ExternalIP lookup returned HTTP ${http_code}."
DEFAULT_EXTERNAL_IP_STATE="$(jq -r '.object.status.state // .status.state // ""' "$DEFAULT_EXTERNAL_IP_FILE")"
[[ "$DEFAULT_EXTERNAL_IP_STATE" == EXTERNAL_IP_STATE_ALLOCATED || "$DEFAULT_EXTERNAL_IP_STATE" == ALLOCATED ]] \
    || die "Tenant ${OSAC_TENANT} default NAT ExternalIP is not allocated (state ${DEFAULT_EXTERNAL_IP_STATE:-missing})."
DEFAULT_EXTERNAL_IP="$(jq -er '.object.status.address // .status.address | select(type == "string" and length > 0)' \
    "$DEFAULT_EXTERNAL_IP_FILE")" \
    || die "Tenant ${OSAC_TENANT} default NAT ExternalIP has no allocated address."
DEFAULT_EXTERNAL_IP="$(python3 -c 'import ipaddress, sys
address = ipaddress.ip_address(sys.argv[1])
if address.version != 4:
    raise SystemExit("the default NAT ExternalIP must be IPv4")
print(address)' "$DEFAULT_EXTERNAL_IP")" \
    || die "Tenant ${OSAC_TENANT} default NAT ExternalIP address is invalid."
ACTUAL_POOL_ID="$(jq -er '.object.spec.pool.id // .spec.pool.id // .object.status.pool // .status.pool // empty' \
    "$DEFAULT_EXTERNAL_IP_FILE")" \
    || die "Tenant ${OSAC_TENANT} default NAT ExternalIP has no pool ID."
[[ "$ACTUAL_POOL_ID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || die "Tenant ${OSAC_TENANT} default NAT ExternalIP returned an invalid pool ID."
ACTUAL_POOL_FILE="${TMP_DIR}/default-nat-external-ip-pool.json"
http_code="$(api_request GET "/external_ip_pools/${ACTUAL_POOL_ID}" "$ACTUAL_POOL_FILE")" \
    || die "Could not read the pool used by tenant ${OSAC_TENANT} default NAT ExternalIP."
[[ "$http_code" == 200 ]] \
    || die "The default NAT ExternalIP pool lookup returned HTTP ${http_code}."
ACTUAL_POOL_STATE="$(jq -r '.object.status.state // .status.state // ""' "$ACTUAL_POOL_FILE")"
[[ "$ACTUAL_POOL_STATE" == EXTERNAL_IP_POOL_STATE_READY || "$ACTUAL_POOL_STATE" == Ready ]] \
    || die "The default NAT ExternalIP pool is not Ready (state ${ACTUAL_POOL_STATE:-missing})."
ACTUAL_POOL_CIDR="$(python3 - "$ACTUAL_POOL_FILE" "$DEFAULT_EXTERNAL_IP" <<'PY'
import ipaddress
import json
import sys

pool_response_file, address_text = sys.argv[1:]
with open(pool_response_file, encoding="utf-8") as source:
    response = json.load(source)
pool = response.get("object", response)
address = ipaddress.ip_address(address_text)
cidrs = pool.get("spec", {}).get("cidrs")
if not isinstance(cidrs, list):
    raise SystemExit("the selected ExternalIPPool has no CIDR list")
matches = [
    str(network)
    for network in (ipaddress.ip_network(cidr, strict=True) for cidr in cidrs)
    if address in network
]
if len(matches) != 1:
    raise SystemExit(f"the default NAT ExternalIP matches {len(matches)} pool CIDRs")
print(matches[0])
PY
)" || die "Could not find the pool CIDR containing the tenant's default NAT ExternalIP."
ensure_upstream_pool_return_route "$ACTUAL_POOL_CIDR"

# A Ready tenant is insufficient if a recreated net-node lost AAP's provider
# route. Confirm the actual ExternalIP /32 remains in FRR before accepting reuse.
DEFAULT_EXTERNAL_IP_ROUTE_JSON="$(docker exec "$NET_NODE_CONTAINER_ID" vtysh \
    -c "show ip route ${DEFAULT_EXTERNAL_IP}/32 json")" \
    || die "Could not inspect the net-node route for default NAT ExternalIP ${DEFAULT_EXTERNAL_IP}."
jq -e --arg prefix "${DEFAULT_EXTERNAL_IP}/32" \
    '[.. | objects | select(.prefix == $prefix and .protocol == "static" and
        .selected == true and .installed == true)] | length > 0' \
    <<<"$DEFAULT_EXTERNAL_IP_ROUTE_JSON" >/dev/null \
    || die "Tenant ${OSAC_TENANT} reports Ready, but FRR has no selected, installed static route for ${DEFAULT_EXTERNAL_IP}/32; refusing to reuse stale BMaaS provider state."

# Record the actual pool and address only after both the upstream return route
# and the provider's /32 route have been verified on this net-node.
state_patch="$(jq -cn --arg state ready --arg external_ip "$DEFAULT_EXTERNAL_IP" \
    --arg actual_pool_id "$ACTUAL_POOL_ID" --arg actual_pool_cidr "$ACTUAL_POOL_CIDR" \
    '{data:{state:$state,"default-nat-external-ip":$external_ip,
      "default-nat-pool-id":$actual_pool_id,"default-nat-pool-cidr":$actual_pool_cidr}}')"
patch_bmaas_state_marker "$state_patch"
info "BMaaS default networking is ready: tenant ${OSAC_TENANT} uses pool ${ACTUAL_POOL_CIDR}, its return route is installed, and net-node has the provider /32 route."
