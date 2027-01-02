#!/usr/bin/env bash
#
# Install prerequisites and cache the SNO snapshot flavor.
# Idempotent — safe to re-run.
#
set -euo pipefail

MGMT_IMAGE="${MGMT_IMAGE:-quay.io/osac-project/cluster-flavors:sno-4-22}"
FLAVOR_NAME="sno-4-22"
CLUSTER_TOOL_VERSION="${CLUSTER_TOOL_VERSION:-v1.0.4}"
HELM_VERSION="3.21.2"
HELM_SHA256="0a745198de24545d0055cd8414bc8d2ba10363ef5f5d38369ea1b399671cc083"
GO_VERSION="1.24.4"
GO_SHA256="77e5da33bb72aeaef1ba4418b6fe511bc4d041873cbf82e5aa6318740df98717"
GRPCURL_VERSION="1.9.4"
GRPCURL_SHA256="97e13d58d2733a0e62cd2571d1d5f0c02823f0d25282f08bddedf1ad9c5d1736"
UV_VERSION="0.13.15"
UV_SHA256="0bfe1e1319fcf977189b2cae1e39de6525f9412714a580b5c6d209d03e7dceab"

info() { echo "==> $*"; }

for tool in curl tar gzip git sha256sum; do
    if ! command -v "$tool" &>/dev/null; then
        info "Installing ${tool}, which is needed to download and unpack lab tools..."
        dnf install -y "$tool"
    fi
done

install_oc_client() {
    if command -v oc &>/dev/null && command -v kubectl &>/dev/null; then
        info "OpenShift client is already installed: $(oc version --client | head -n 1)"
        return
    fi

    info "Installing the OpenShift client and kubectl from the official stable mirror..."
    local temp_dir
    temp_dir="$(mktemp -d)"
    curl -fsSL \
        https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable/openshift-client-linux.tar.gz \
        -o "${temp_dir}/openshift-client-linux.tar.gz"
    tar -xzf "${temp_dir}/openshift-client-linux.tar.gz" -C "$temp_dir" oc kubectl
    install -m 0755 "${temp_dir}/oc" /usr/local/bin/oc
    install -m 0755 "${temp_dir}/kubectl" /usr/local/bin/kubectl
    rm -rf "$temp_dir"
}

install_helm() {
    if command -v helm &>/dev/null && [[ "$(helm version --short 2>&1)" == *"v${HELM_VERSION}"* ]]; then
        info "Helm ${HELM_VERSION} is already installed."
        return
    fi

    info "Installing the pinned Helm ${HELM_VERSION} release..."
    local archive temp_dir
    archive="helm-v${HELM_VERSION}-linux-amd64.tar.gz"
    temp_dir="$(mktemp -d)"
    curl -fsSL "https://get.helm.sh/${archive}" -o "${temp_dir}/${archive}"
    printf '%s  %s\n' "$HELM_SHA256" "${temp_dir}/${archive}" | sha256sum --check --status
    tar -xzf "${temp_dir}/${archive}" -C "$temp_dir"
    install -m 0755 "${temp_dir}/linux-amd64/helm" /usr/local/bin/helm
    rm -rf "$temp_dir"
}

install_cluster_tool() {
    info "Installing cluster-tool ${CLUSTER_TOOL_VERSION} from osac-project/cluster-tool..."
    local temp_dir
    temp_dir="$(mktemp -d)"
    git clone --quiet --depth 1 --branch "$CLUSTER_TOOL_VERSION" \
        https://github.com/osac-project/cluster-tool.git "${temp_dir}/source"
    # cluster-tool is a Python command-line program; compile it before installing
    # so a bad or incomplete checkout cannot be mistaken for a runnable binary.
    python3 -m py_compile "${temp_dir}/source/cluster-tool"
    install -m 0755 "${temp_dir}/source/cluster-tool" /usr/local/bin/cluster-tool
    rm -rf "$temp_dir"
}

install_go() {
    if command -v go &>/dev/null && [[ "$(go version)" == *"go${GO_VERSION}"* ]]; then
        info "Go ${GO_VERSION} is already installed."
        return
    fi

    info "Installing the pinned Go ${GO_VERSION} toolchain..."
    local archive temp_dir
    archive="go${GO_VERSION}.linux-amd64.tar.gz"
    temp_dir="$(mktemp -d)"
    curl -fsSL "https://go.dev/dl/${archive}" -o "${temp_dir}/${archive}"
    printf '%s  %s\n' "$GO_SHA256" "${temp_dir}/${archive}" | sha256sum --check --status
    rm -rf /usr/local/go
    tar -xzf "${temp_dir}/${archive}" -C /usr/local
    ln -sfn /usr/local/go/bin/go /usr/local/bin/go
    ln -sfn /usr/local/go/bin/gofmt /usr/local/bin/gofmt
    rm -rf "$temp_dir"
}

install_grpcurl() {
    if command -v grpcurl &>/dev/null && [[ "$(grpcurl --version 2>&1)" == *"${GRPCURL_VERSION}"* ]]; then
        info "grpcurl ${GRPCURL_VERSION} is already installed."
        return
    fi

    info "Installing the pinned grpcurl ${GRPCURL_VERSION} release..."
    local archive temp_dir
    archive="grpcurl_${GRPCURL_VERSION}_linux_x86_64.tar.gz"
    temp_dir="$(mktemp -d)"
    curl -fsSL "https://github.com/fullstorydev/grpcurl/releases/download/v${GRPCURL_VERSION}/${archive}" \
        -o "${temp_dir}/${archive}"
    printf '%s  %s\n' "$GRPCURL_SHA256" "${temp_dir}/${archive}" | sha256sum --check --status
    tar -xzf "${temp_dir}/${archive}" -C "$temp_dir" grpcurl
    install -m 0755 "${temp_dir}/grpcurl" /usr/local/bin/grpcurl
    rm -rf "$temp_dir"
}

install_uv() {
    if command -v uv &>/dev/null && [[ "$(uv --version)" == "uv ${UV_VERSION}" ]]; then
        info "uv ${UV_VERSION} is already installed."
        return
    fi

    info "Installing the pinned uv ${UV_VERSION} release..."
    local archive temp_dir
    archive="uv-x86_64-unknown-linux-gnu.tar.gz"
    temp_dir="$(mktemp -d)"
    curl -fsSL "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/${archive}" \
        -o "${temp_dir}/${archive}"
    printf '%s  %s\n' "$UV_SHA256" "${temp_dir}/${archive}" | sha256sum --check --status
    tar -xzf "${temp_dir}/${archive}" -C "$temp_dir"
    install -m 0755 "${temp_dir}/uv-x86_64-unknown-linux-gnu/uv" /usr/local/bin/uv
    rm -rf "$temp_dir"
}

# ---------- Docker (needed by containerlab) ----------

if ! command -v docker &>/dev/null; then
    info "Installing Docker..."
    dnf install -y dnf-plugins-core
    dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
    dnf install -y docker-ce docker-ce-cli containerd.io
    systemctl enable --now docker
else
    info "Docker already installed"
fi

# ---------- Containerlab ----------

if ! command -v containerlab &>/dev/null; then
    info "Installing containerlab..."
    bash -c "$(curl -fsSL https://get.containerlab.dev)"
else
    info "Containerlab already installed"
fi

# ---------- KVM / libvirt ----------

if ! command -v virsh &>/dev/null; then
    info "Installing libvirt/KVM..."
    dnf install -y qemu-kvm libvirt virt-install
    systemctl enable --now libvirtd
else
    info "libvirt already installed"
fi

# ---------- OpenShift and Helm clients ----------

# This bootstrap is shared by both AgentlessNet scenarios: each uses oc for
# cluster setup and Helm for OSAC. BMaaS-only build/test tools are gated below.
install_oc_client
install_helm

# ---------- Ansible ----------

if ! command -v ansible-playbook &>/dev/null; then
    info "Installing Ansible..."
    dnf install -y ansible-core
fi

# ---------- Other tools ----------

if ! command -v sshpass &>/dev/null; then
    info "Installing sshpass for the initial Cumulus switch configuration..."
    dnf install -y sshpass
fi

if ! command -v envsubst &>/dev/null; then
    info "Installing gettext to provide envsubst for the switch inventory..."
    dnf install -y gettext
fi

if ! command -v jq &>/dev/null; then
    info "Installing jq for AgentlessNet setup..."
    dnf install -y jq
fi

if ! command -v ip &>/dev/null; then
    info "Installing iproute for AgentlessNet setup..."
    dnf install -y iproute
fi

if ! command -v ssh-keygen &>/dev/null; then
    info "Installing OpenSSH client tools for AAP key setup..."
    dnf install -y openssh-clients
fi

if ! command -v sudo &>/dev/null; then
    info "Installing sudo for cluster-tool client setup..."
    dnf install -y sudo
fi

# ---------- cluster-tool ----------

install_cluster_tool
cluster-tool --help >/dev/null
oc version --client >/dev/null
kubectl version --client >/dev/null
helm version --short >/dev/null
info "Verified the cluster-tool and OpenShift/Helm clients before booting the SNO."

# The BMaaS reference flow uses these additional tools for its networking and
# test helpers. Keep their downloads out of the CaaS setup path.
if [[ "${DEPLOY_SUITE:-caas}" == "bmaas" ]]; then
    install_go
    install_grpcurl
    install_uv
    go version >/dev/null
    grpcurl --version >/dev/null
    uv --version >/dev/null
    info "Verified Go, grpcurl, and uv for the BMaaS AgentlessNet flow."
fi

if ! cluster-tool servers 2>/dev/null | awk 'NR > 2 && $1 == "local" { found = 1 } END { exit !found }'; then
    info "Setting up cluster-tool local server..."
    cluster-tool connect local --host local --data-path /var/lib/cluster-tool
    sudo cluster-tool setup client
else
    info "cluster-tool already configured"
fi

# ---------- Docker iptables workaround ----------
#
# Docker sets the iptables FORWARD chain policy to DROP.
# Libvirt creates NAT rules in nftables, but iptables and nftables are
# evaluated independently — Docker's DROP overrides libvirt's ACCEPT,
# leaving VMs with no internet access.

if iptables -S FORWARD 2>/dev/null | grep -q "\-P FORWARD DROP"; then
    if ! iptables -C FORWARD -s 192.168.0.0/16 -j ACCEPT 2>/dev/null; then
        info "Adding iptables FORWARD rules for libvirt VMs..."
        iptables -I FORWARD -s 192.168.0.0/16 -j ACCEPT
        iptables -I FORWARD -d 192.168.0.0/16 -j ACCEPT
        iptables -I FORWARD -s 10.0.0.0/8 -j ACCEPT
        iptables -I FORWARD -d 10.0.0.0/8 -j ACCEPT
    fi
fi

# Catch missing stock-runner tools here, before the long SNO boot begins.
required_tools=(cluster-tool virsh oc kubectl helm python3 ansible-playbook make podman docker containerlab \
    ssh ssh-keygen sshpass envsubst jq ip awk sed grep sort cut sleep base64 stat tr flock sudo)
if [[ "${DEPLOY_SUITE:-caas}" == "bmaas" ]]; then
    required_tools+=(go grpcurl uv)
fi
for tool in "${required_tools[@]}"; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "ERROR: required lab tool '${tool}' is still missing after setup." >&2
        exit 1
    }
done
info "Verified the tools needed to boot SNO, install BMaaS OSAC, and configure the fabric."

# The snapshot can take a long time to download; do not start it until the
# stock runner has every command the later deployment steps will need.
if cluster-tool flavors 2>/dev/null | grep -q "$FLAVOR_NAME"; then
    info "Snapshot flavor '${FLAVOR_NAME}' already cached"
else
    info "Pulling snapshot flavor '${FLAVOR_NAME}'..."
    cluster-tool pull "$MGMT_IMAGE"
fi

info "setup-infra complete."
