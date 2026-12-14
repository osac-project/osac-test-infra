#!/usr/bin/env bash
#
# Deploy containerlab topology, configure switches, attach mgmt VM
# to the fabric, configure BGP peering.
# Corresponds to setup-lab.sh steps 11-18.
# Idempotent — safe to re-run.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."

# Hold the shared host lock before containerlab changes the topology. The
# bridge helper inherits this lock while it updates bridge and sysctl state.
# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
acquire_agentless_host_lock

# shellcheck source=use-kubeconfig.sh
source "${SCRIPT_DIR}/use-kubeconfig.sh"
use_kubeconfig "${INFRA_DIR}/.mgmt-network"
require_recorded_cluster

OSAC_NAMESPACE="${OSAC_NAMESPACE:-osac-e2e-ci}"

LAB_NAME="agentless-net-lab"
PREFIX="clab-${LAB_NAME}"
CONTAINERLAB="${CONTAINERLAB:-containerlab}"
SWITCHES=("${PREFIX}-leaf-1" "${PREFIX}-leaf-2")
NET_NODE="${PREFIX}-net-node"
UPSTREAM_ROUTER="${PREFIX}-upstream-router"

# BGP peering link (net-node:eth2 <-> upstream-router:eth1)
BGP_NET_NODE_IP="10.253.0.1/30"
BGP_UPSTREAM_IP="10.253.0.2/30"
BGP_NET_NODE_AS=65001
BGP_UPSTREAM_AS=65000

info() { echo "==> $*"; }

# AAP networking jobs read their password-free host inventory from this
# ConfigMap and their SSH private key from the matching Secret. The
# agentless-net-inventory ConfigMap below is only used by this lab's scripts.
configure_aap_network_fulfillment() (
    set -euo pipefail
    umask 077

    local temp_dir secret_json private_key_file public_key_file private_key_b64 public_key
    local key_type key_data secret_patch inventory_json configmap_patch current_configmap
    local switch switch_key_state pending_diff attempt
    local aap_secret_name="network-fulfillment-ig"
    local aap_inventory_key="AGENTLESS_NET_VN_INVENTORY"
    local aap_ssh_key_name="AGENTLESS_NET_SSH_PRIVATE_KEY"
    local switch_key_id="osac_agentless_net_aap"
    local aap_resources_ready=false

    temp_dir="$(mktemp -d)"
    trap 'rm -rf "$temp_dir"' EXIT
    private_key_file="${temp_dir}/agentless-net-aap"
    public_key_file="${private_key_file}.pub"

    # Helm creates the instance-group settings and secrets with the BMaaS profile.
    secret_json=""
    for ((attempt = 1; attempt <= 60; attempt++)); do
        if secret_json="$(oc get secret "$aap_secret_name" -n "$OSAC_NAMESPACE" -o json 2>/dev/null)" \
            && oc get configmap "$aap_secret_name" -n "$OSAC_NAMESPACE" >/dev/null 2>&1; then
            aap_resources_ready=true
            break
        fi
        sleep 5
    done
    [[ "$aap_resources_ready" == true ]] \
        || { echo "ERROR: OSAC did not create network-fulfillment-ig AAP settings and secrets." >&2; exit 1; }

    # Reuse a valid key on redeploy; create one only when the chart's Secret has no key yet.
    private_key_b64="$(jq -r --arg name "$aap_ssh_key_name" '.data[$name] // ""' <<<"$secret_json")"
    if [[ -n "$private_key_b64" ]]; then
        if ! printf '%s' "$private_key_b64" | base64 -d >"$private_key_file" \
            || ! ssh-keygen -y -f "$private_key_file" >"$public_key_file" 2>/dev/null; then
            echo "ERROR: network-fulfillment-ig contains an invalid AgentlessNet SSH key; refusing to replace it." >&2
            exit 1
        fi
        info "Reusing the existing AAP AgentlessNet SSH key."
    else
        info "Creating an SSH key for password-free AAP access to the AgentlessNet network node and switches..."
        ssh-keygen -q -t ed25519 -N '' -C osac-agentless-net-aap -f "$private_key_file"
        chmod 0600 "$private_key_file" "$public_key_file"
        secret_patch="${temp_dir}/network-fulfillment-secret-patch.json"
        jq -n --arg key "$aap_ssh_key_name" --rawfile private_key "$private_key_file" \
            '{data:{($key):($private_key|@base64)}}' >"$secret_patch"
        oc patch secret "$aap_secret_name" -n "$OSAC_NAMESPACE" \
            --type=merge --patch-file="$secret_patch" >/dev/null
        secret_json="$(oc get secret "$aap_secret_name" -n "$OSAC_NAMESPACE" -o json)"
        jq -er --arg key "$aap_ssh_key_name" '.data[$key]' <<<"$secret_json" \
            | base64 -d >"${temp_dir}/verified-private-key"
        cmp -s "$private_key_file" "${temp_dir}/verified-private-key" \
            || { echo "ERROR: network-fulfillment-ig did not retain the AgentlessNet SSH key." >&2; exit 1; }
    fi
    chmod 0600 "$private_key_file" "$public_key_file"
    public_key="$(<"$public_key_file")"
    read -r key_type key_data _ <"$public_key_file" \
        || { echo "ERROR: could not read the generated AAP SSH public key." >&2; exit 1; }

    # Install the public half on the Linux network node; keep the private half in the AAP Secret.
    docker exec "$NET_NODE" sh -c '
        set -eu
        public_key=$1
        mkdir -p /root/.ssh
        chmod 0700 /root/.ssh
        touch /root/.ssh/authorized_keys
        grep -Fqx "$public_key" /root/.ssh/authorized_keys \
            || printf "%s\n" "$public_key" >> /root/.ssh/authorized_keys
        chmod 0600 /root/.ssh/authorized_keys
    ' sh "$public_key"

    # NVUE owns the Cumulus SSH key configuration; writing authorized_keys directly
    # would be lost when a later switch configuration is applied.
    # Remove only this AAP key's pending commands; never discard another operator's
    # candidate changes while recovering from an interrupted deployment.
    discard_aap_switch_key_candidate() {
        local target_switch="$1" candidate_diff="$2" remaining_diff key_diff_pattern
        [[ -n "$candidate_diff" ]] || return 0
        key_diff_pattern="^[+-]?[[:space:]]*nv (set|unset) system aaa user cumulus ssh authorized-key ${switch_key_id}([[:space:]]|$)"
        if grep -E -v -- "$key_diff_pattern" <<<"$candidate_diff" >/dev/null; then
            echo "ERROR: ${target_switch} has unrelated NVUE changes; preserving the candidate configuration." >&2
            return 1
        fi
        docker exec "$target_switch" nv unset system aaa user cumulus ssh authorized-key \
            "$switch_key_id" || return 1
        remaining_diff="$(docker exec "$target_switch" nv config diff --output commands)" || return 1
        [[ -z "$remaining_diff" ]]
    }

    # A failed NVUE set or apply can leave half of the AAP key in the candidate;
    # clear that partial key so this deployment can safely retry.
    rollback_aap_switch_key_update() {
        local target_switch="$1" candidate_diff
        candidate_diff="$(docker exec "$target_switch" nv config diff --output commands)" || return 1
        discard_aap_switch_key_candidate "$target_switch" "$candidate_diff"
    }

    for switch in "${SWITCHES[@]}"; do
        pending_diff="$(docker exec "$switch" nv config diff --output commands)" \
            || { echo "ERROR: could not inspect pending NVUE changes on ${switch}." >&2; exit 1; }
        if [[ -n "$pending_diff" ]]; then
            # A prior interrupted key update may leave only this run-owned key in the candidate.
            if ! discard_aap_switch_key_candidate "$switch" "$pending_diff"; then
                echo "ERROR: could not remove the incomplete AAP key candidate on ${switch}." >&2
                exit 1
            fi
            info "Removed an incomplete AgentlessNet AAP key candidate from ${switch}."
        fi

        switch_key_state="$(docker exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
            || { echo "ERROR: could not inspect the SSH keys on ${switch}." >&2; exit 1; }
        if jq -e --arg id "$switch_key_id" 'has($id)' <<<"$switch_key_state" >/dev/null; then
            jq -e --arg id "$switch_key_id" --arg key "$key_data" --arg type "$key_type" \
                '.[$id].key == $key and .[$id].type == $type' \
                <<<"$switch_key_state" >/dev/null \
                || { echo "ERROR: ${switch} already has a different AAP SSH key with ID ${switch_key_id}; preserving it." >&2; exit 1; }
            continue
        fi

        if ! docker exec "$switch" nv set system aaa user cumulus ssh authorized-key \
            "$switch_key_id" key "$key_data"; then
            rollback_aap_switch_key_update "$switch" \
                || { echo "ERROR: could not clean up the failed AAP key update on ${switch}." >&2; exit 1; }
            echo "ERROR: could not stage the AAP SSH key on ${switch}." >&2
            exit 1
        fi
        if ! docker exec "$switch" nv set system aaa user cumulus ssh authorized-key \
            "$switch_key_id" type "$key_type"; then
            rollback_aap_switch_key_update "$switch" \
                || { echo "ERROR: could not clean up the failed AAP key update on ${switch}." >&2; exit 1; }
            echo "ERROR: could not stage the AAP SSH key type on ${switch}." >&2
            exit 1
        fi
        if ! docker exec "$switch" nv config apply --assume-yes; then
            rollback_aap_switch_key_update "$switch" \
                || { echo "ERROR: could not clean up the failed AAP key update on ${switch}." >&2; exit 1; }
            echo "ERROR: could not apply the AAP SSH key on ${switch}." >&2
            exit 1
        fi
        switch_key_state="$(docker exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)"
        jq -e --arg id "$switch_key_id" --arg key "$key_data" --arg type "$key_type" \
            '.[$id].key == $key and .[$id].type == $type' \
            <<<"$switch_key_state" >/dev/null \
            || { echo "ERROR: ${switch} did not retain the AAP SSH key." >&2; exit 1; }
    done

    # The JSON inventory is valid YAML for Ansible and contains connection details only.
    inventory_json="$(jq -cn \
        --arg node "clab-agentless-net-lab-net-node" --arg node_ip "${MGMT_PREFIX}.30" \
        --arg leaf1 "clab-agentless-net-lab-leaf-1" --arg leaf1_ip "${MGMT_PREFIX}.11" \
        --arg leaf2 "clab-agentless-net-lab-leaf-2" --arg leaf2_ip "${MGMT_PREFIX}.12" '
        {
          all: {
            vars: {ansible_ssh_common_args:"-o StrictHostKeyChecking=accept-new"},
            children: {
              net_nodes: {hosts: {($node): {
                ansible_host:$node_ip, ansible_user:"root", ansible_port:22
              }}},
              switches: {hosts: {
                ($leaf1): {
                  ansible_host:$leaf1_ip, ansible_user:"cumulus",
                  ansible_network_os:"cumulus", trunk_ports:["swp1","swp3","swp4"]
                },
                ($leaf2): {
                  ansible_host:$leaf2_ip, ansible_user:"cumulus",
                  ansible_network_os:"cumulus", trunk_ports:["swp1"]
                }
              }}
            }
          }
        }')" \
        || { echo "ERROR: could not build the password-free AAP inventory." >&2; exit 1; }
    configmap_patch="${temp_dir}/network-fulfillment-configmap-patch.json"
    jq -n --arg key "$aap_inventory_key" --arg value "$inventory_json" \
        '{data:{($key):$value}}' >"$configmap_patch"
    oc patch configmap "$aap_secret_name" -n "$OSAC_NAMESPACE" \
        --type=merge --patch-file="$configmap_patch" >/dev/null
    current_configmap="$(oc get configmap "$aap_secret_name" -n "$OSAC_NAMESPACE" -o json)"
    jq -e --arg key "$aap_inventory_key" --arg expected "$inventory_json" \
        '.data[$key] == $expected' <<<"$current_configmap" >/dev/null \
        || { echo "ERROR: network-fulfillment-ig did not retain the AgentlessNet inventory." >&2; exit 1; }

    # Confirm the worker credential opens SSH to every host named in that inventory.
    for switch in "${SWITCHES[@]}"; do
        local switch_ip
        if [[ "$switch" == *leaf-1 ]]; then
            switch_ip="${MGMT_PREFIX}.11"
        else
            switch_ip="${MGMT_PREFIX}.12"
        fi
        ssh -i "$private_key_file" -o BatchMode=yes -o IdentitiesOnly=yes \
            -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=${temp_dir}/known_hosts" \
            -o ConnectTimeout=5 "cumulus@${switch_ip}" true \
            || { echo "ERROR: the AAP SSH key cannot connect to ${switch}." >&2; exit 1; }
    done
    ssh -i "$private_key_file" -o BatchMode=yes -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=${temp_dir}/known_hosts" \
        -o ConnectTimeout=5 "root@${MGMT_PREFIX}.30" true \
        || { echo "ERROR: the AAP SSH key cannot connect to the AgentlessNet network node." >&2; exit 1; }

    info "AAP network-fulfillment-ig now has a password-free AgentlessNet inventory and working SSH credential."
)

prepare_bridge_pid=""
forward_prepare_signal() {
    local signal="$1" status="$2" child_pid="${prepare_bridge_pid:-$!}"
    local child_signal="$signal"
    # Let the child’s EXIT handler restore any uncommitted host changes before
    # this deploy shell returns its cancellation status. Background shells can
    # inherit SIGINT as ignored, so translate parent Ctrl-C to catchable TERM.
    # Ignore later cancellation signals while waiting for rollback, then exit
    # with the status corresponding to the first signal.
    trap '' HUP INT TERM
    if [[ -n "$child_pid" ]]; then
        if [[ "$signal" == "INT" ]]; then
            child_signal=TERM
        fi
        kill "-${child_signal}" "$child_pid" 2>/dev/null || true
        wait "$child_pid" || true
    fi
    exit "$status"
}

# ---------- deploy containerlab ----------

TOPO_FILE="${INFRA_DIR}/agentless-net-lab.clab.yml"

if docker ps --format '{{.Names}}' | grep -q "^${PREFIX}-leaf-1$"; then
    info "Containerlab already running — skipping deploy"
else
    info "Deploying containerlab topology..."
    sudo MGMT_BRIDGE="$MGMT_BRIDGE" MGMT_CIDR="$MGMT_CIDR" MGMT_GW="$MGMT_GW" MGMT_PREFIX="$MGMT_PREFIX" \
        ${CONTAINERLAB} deploy -t "$TOPO_FILE"
fi

# ---------- wait for switches ----------

wait_for_switch() {
    local sw="$1"
    local elapsed=0
    while ! docker exec "$sw" nv show system 2>/dev/null | grep -q "hostname"; do
        sleep 3; elapsed=$((elapsed + 3))
        [ "$elapsed" -ge 90 ] && break
    done
    local mgmt_ip
    mgmt_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$sw")
    while ! sshpass -p cumulus ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 cumulus@"$mgmt_ip" true &>/dev/null; do
        sleep 3; elapsed=$((elapsed + 3))
        [ "$elapsed" -ge 120 ] && break
    done
}

info "Waiting for Cumulus switches to be ready..."
for sw in "${SWITCHES[@]}"; do
    wait_for_switch "$sw" &
done
wait
info "All switches ready."

# ---------- fix sudo on switches ----------

info "Fixing sudo permissions on switches..."
for sw in "${SWITCHES[@]}"; do
    docker exec "$sw" bash -c \
        "echo 'cumulus ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/cumulus && chmod 440 /etc/sudoers.d/cumulus"
done

# ---------- attach mgmt VM to switch fabric ----------

if ip link show br-mgmt &>/dev/null; then
    info "br-mgmt already exists — skipping"
else
    info "Creating br-mgmt and attaching mgmt VM to switch fabric..."
    sudo ip link add br-mgmt type bridge
    sudo ip link set leaf1-swp4 master br-mgmt
    sudo ip link set br-mgmt up
    virsh attach-interface "$MGMT_VM_NAME" bridge br-mgmt --model virtio --live --persistent
fi

FABRIC_MAC=$(virsh domiflist "$MGMT_VM_NAME" | grep br-mgmt | awk '{print $5}')
MGMT_NODE=$(KUBECONFIG="$KUBECONFIG" oc get nodes -o name | head -1 | cut -d/ -f2)
FABRIC_NIC=$(KUBECONFIG="$KUBECONFIG" oc debug "node/$MGMT_NODE" -- \
    nsenter -t 1 -n ip -o link show 2>&1 | grep "$FABRIC_MAC" | awk -F'[ :]+' '{print $2}')

info "Configuring mgmt VM fabric NIC ($FABRIC_NIC) with net-node as gateway..."
KUBECONFIG="$KUBECONFIG" oc debug "node/$MGMT_NODE" -- \
    nsenter -a -t 1 -- bash -c "
        if nmcli connection show fabric-native &>/dev/null; then
            nmcli connection modify fabric-native \
                ipv4.gateway 10.0.0.30 ipv4.route-metric 10
            nmcli connection up fabric-native 2>/dev/null
        else
            nmcli connection add type ethernet ifname $FABRIC_NIC con-name fabric-native \
                ipv4.method manual ipv4.addresses 10.0.0.10/24 \
                ipv4.gateway 10.0.0.30 ipv4.route-metric 10 \
                ipv6.method disabled
            nmcli connection up fabric-native
        fi
    "
echo "  mgmt VM $FABRIC_NIC = 10.0.0.10/24, gateway 10.0.0.30 (net-node)"

# --ignore-not-found does not hide a missing CRD. The bmaas-ci profile does
# not install MetalLB, so an absent CRD is a skip and any other read error
# still stops the deploy.
if ! crd="$(KUBECONFIG="$KUBECONFIG" oc get crd l2advertisements.metallb.io --ignore-not-found -o name)"; then
    echo "ERROR: failed to read l2advertisements.metallb.io CRD" >&2
    exit 1
fi
if [[ -z "$crd" ]]; then
    advertisement=""
elif ! advertisement="$(KUBECONFIG="$KUBECONFIG" oc get l2advertisement caas-l2-advertisement -n metallb-system --ignore-not-found -o name)"; then
    echo "ERROR: failed to read caas-l2-advertisement" >&2
    exit 1
fi
if [[ -z "$advertisement" && "${DEPLOY_SUITE:-caas}" != "bmaas" ]]; then
    echo "ERROR: caas-l2-advertisement is required for DEPLOY_SUITE=${DEPLOY_SUITE:-caas}" >&2
    exit 1
fi
if [[ -n "$advertisement" ]]; then
    KUBECONFIG="$KUBECONFIG" oc patch l2advertisement caas-l2-advertisement -n metallb-system \
        --type=merge -p "{\"spec\":{\"interfaces\":[\"$FABRIC_NIC\"]}}"
    echo "  L2Advertisement: announcing on $FABRIC_NIC (fabric)"
else
    info "caas-l2-advertisement is absent; skipping the MetalLB patch"
fi

# ---------- configure trunk ports ----------

INVENTORY="${INFRA_DIR}/inventory/inventory.yml"
RESOLVED_INVENTORY=$(mktemp --suffix=.yml)
MGMT_PREFIX="$MGMT_PREFIX" envsubst < "$INVENTORY" > "$RESOLVED_INVENTORY"

info "Configuring trunk ports on switches..."
ansible-playbook \
    -i "$RESOLVED_INVENTORY" \
    "${INFRA_DIR}/playbooks/configure_network.yml"
rm -f "$RESOLVED_INVENTORY"

# ---------- install packages on network node ----------

info "Preparing network node..."
docker exec "$NET_NODE" apk add --no-cache iptables iproute2 python3 openssh frr >/dev/null 2>&1
if [[ "${DEPLOY_SUITE:-}" == "bmaas" ]]; then
    info "Installing dnsmasq and the DHCP supervisor on the network node"
    docker exec "$NET_NODE" apk add --no-cache dnsmasq supervisor
    docker exec "$NET_NODE" sh -ec '
mkdir -p /etc/agentless-net/supervisor.d /var/log/agentless-net
printf "%s\n" "; placeholder so the include glob matches" > /etc/agentless-net/supervisor.d/placeholder.ini
cat > /etc/agentless-net/supervisord.conf <<EOF
[unix_http_server]
file=/run/agentless-net-supervisor.sock

[supervisord]
logfile=/var/log/agentless-net/supervisord.log
pidfile=/run/agentless-net-supervisord.pid
childlogdir=/var/log/agentless-net

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///run/agentless-net-supervisor.sock

[include]
files = /etc/agentless-net/supervisor.d/*.ini
EOF
'
    docker exec -d "$NET_NODE" supervisord -c /etc/agentless-net/supervisord.conf || true
    supervisor_ready=0
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if docker exec "$NET_NODE" supervisorctl -c /etc/agentless-net/supervisord.conf pid | grep -Eq '^[0-9]+$'; then
            supervisor_ready=1
            break
        fi
        sleep 1
    done
    if [[ "$supervisor_ready" -ne 1 ]]; then
        echo "ERROR: AgentlessNet supervisor is not reachable on ${NET_NODE}" >&2
        exit 1
    fi
fi
docker exec "$NET_NODE" ssh-keygen -A >/dev/null 2>&1
docker exec "$NET_NODE" sh -c "echo 'root:root' | chpasswd"
docker exec "$NET_NODE" sh -c "echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config"
docker exec "$NET_NODE" /usr/sbin/sshd
echo "  Installed iptables, iproute2, python3, openssh, frr on net-node"

docker exec "$NET_NODE" ip addr replace 10.0.0.30/24 dev eth1
echo "  net-node:eth1 = 10.0.0.30/24 (native VLAN)"

docker exec "$NET_NODE" iptables -t nat -C POSTROUTING -s 10.0.0.0/24 -o eth2 -j MASQUERADE 2>/dev/null || \
    docker exec "$NET_NODE" iptables -t nat -A POSTROUTING -s 10.0.0.0/24 -o eth2 -j MASQUERADE
echo "  net-node: MASQUERADE 10.0.0.0/24 → eth2"

# ---------- configure BGP peering ----------

info "Configuring BGP peering link..."
docker exec "$NET_NODE" ip addr replace "$BGP_NET_NODE_IP" dev eth2
docker exec "$NET_NODE" ip link set eth2 up
docker exec "$UPSTREAM_ROUTER" ip addr replace "$BGP_UPSTREAM_IP" dev eth1
docker exec "$UPSTREAM_ROUTER" ip link set eth1 up
echo "  net-node:eth2 = ${BGP_NET_NODE_IP}, upstream-router:eth1 = ${BGP_UPSTREAM_IP}"

info "Configuring FRR on net-node (AS ${BGP_NET_NODE_AS})..."
docker exec "$NET_NODE" sh -c "cat > /etc/frr/frr.conf <<EOF
frr defaults traditional
hostname net-node
log syslog informational

router bgp ${BGP_NET_NODE_AS}
 bgp router-id ${BGP_NET_NODE_IP%/*}
 no bgp ebgp-requires-policy
 neighbor ${BGP_UPSTREAM_IP%/*} remote-as ${BGP_UPSTREAM_AS}
 address-family ipv4 unicast
  redistribute static
 exit-address-family
EOF"
docker exec "$NET_NODE" sh -c "sed -i 's/bgpd=no/bgpd=yes/' /etc/frr/daemons"
docker exec "$NET_NODE" sh -c "/usr/lib/frr/frrinit.sh start" 2>/dev/null || true

info "Preparing upstream router..."
docker exec "$UPSTREAM_ROUTER" apk add --no-cache frr iptables >/dev/null 2>&1

info "Configuring FRR on upstream-router (AS ${BGP_UPSTREAM_AS})..."
docker exec "$UPSTREAM_ROUTER" sh -c "cat > /etc/frr/frr.conf <<EOF
frr defaults traditional
hostname upstream-router
log syslog informational

router bgp ${BGP_UPSTREAM_AS}
 bgp router-id ${BGP_UPSTREAM_IP%/*}
 no bgp ebgp-requires-policy
 neighbor ${BGP_NET_NODE_IP%/*} remote-as ${BGP_NET_NODE_AS}
 address-family ipv4 unicast
 exit-address-family
EOF"
docker exec "$UPSTREAM_ROUTER" sh -c "sed -i 's/bgpd=no/bgpd=yes/' /etc/frr/daemons"
docker exec "$UPSTREAM_ROUTER" sh -c "/usr/lib/frr/frrinit.sh start" 2>/dev/null || true

info "Waiting for BGP session to establish (10s)..."
sleep 10

docker exec "$UPSTREAM_ROUTER" sysctl -w net.ipv4.ip_forward=1 >/dev/null
docker exec "$UPSTREAM_ROUTER" iptables -t nat -C POSTROUTING -o eth0 -j MASQUERADE 2>/dev/null || \
    docker exec "$UPSTREAM_ROUTER" iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
docker exec "$NET_NODE" ip route replace default via ${BGP_UPSTREAM_IP%/*} dev eth2
echo "  Lab hack: net-node default route via upstream-router, u/s MASQUERADE → eth0"

ip route replace 192.168.100.0/24 via "${MGMT_PREFIX}.40"
echo "  Added host route 192.168.100.0/24 via ${MGMT_PREFIX}.40 (upstream-router)"

# ---------- create inventory ConfigMap ----------

info "Creating agentless-net inventory ConfigMap..."
RESOLVED_INVENTORY=$(mktemp --suffix=.yml)
MGMT_PREFIX="$MGMT_PREFIX" envsubst < "$INVENTORY" > "$RESOLVED_INVENTORY"
KUBECONFIG="$KUBECONFIG" oc create configmap agentless-net-inventory \
    --from-file=inventory.yml="$RESOLVED_INVENTORY" \
    -n "$OSAC_NAMESPACE" \
    --dry-run=client -o yaml | \
    KUBECONFIG="$KUBECONFIG" oc apply -f -
rm -f "$RESOLVED_INVENTORY"

# BMaaS AAP networking workers read their inventory and SSH key from
# network-fulfillment-ig. Configure that contract only for this BMaaS lab.
if [[ "${DEPLOY_SUITE:-caas}" == "bmaas" ]]; then
    configure_aap_network_fulfillment
fi

# Host bridges are needed by a later virtual BMH step, not by this fabric
# deployment. Prepare them last so an earlier switch, route, or inventory error
# cannot leave the host-wide bridge-netfilter override enabled.
if [[ "${DEPLOY_SUITE:-}" == "bmaas" ]]; then
    info "Preparing host bridges for the BMaaS virtual BMH network..."
    trap 'forward_prepare_signal TERM 143' TERM
    trap 'forward_prepare_signal INT 130' INT
    trap 'forward_prepare_signal HUP 129' HUP
    "${SCRIPT_DIR}/prepare-host-bridges.sh" &
    prepare_bridge_pid=$!
    if wait "$prepare_bridge_pid"; then
        prepare_status=0
    else
        prepare_status=$?
    fi
    prepare_bridge_pid=""
    trap - HUP INT TERM
    if [[ "$prepare_status" -ne 0 ]]; then
        exit "$prepare_status"
    fi
fi

info "deploy-fabric complete."
