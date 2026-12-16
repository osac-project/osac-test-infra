#!/usr/bin/env bash
# Bootstrap an ephemeral Assisted cluster flavor EC2 box.
#
# Runs as root at the top of the box job, before anything that needs the
# tooling. Installs packages and pinned tool versions (checksum-verified),
# initializes cluster-tool with a fresh client keypair, points chrony at the
# Assisted source network, and enables libvirtd/haproxy.
set -euxo pipefail

[[ "${EUID}" -eq 0 ]] || { echo "::error::This script must run as root." >&2; exit 1; }

OC_VERSION=4.22.9
OC_SHA256=76e22160684a4313daec380437abf54a029bddc3249a824928a84379069840d1
HELM_VERSION=3.21.2
HELM_SHA256=0a745198de24545d0055cd8414bc8d2ba10363ef5f5d38369ea1b399671cc083
YQ_VERSION=4.47.1
YQ_SHA256=0fb28c6680193c41b364193d0c0fc4a03177aecde51cfc04d506b1517158c2fb
KIND_VERSION=0.23.0
KIND_SHA256=1d86e3069ffbe3da9f1a918618aecbc778e00c75f838882d0dfa2d363bc4a68c
TERRAFORM_VERSION=1.9.2
TERRAFORM_SHA256=d5f5aaba0f8ebff88ef0b23935872e154e2abf3172596261be834605ba3ba714

# --- System packages ---
dnf install -y \
  git make jq unzip python3 python3-pip \
  podman libvirt-daemon libvirt-client libguestfs guestfs-tools qemu-img \
  chrony haproxy dnsmasq \
  openssh-clients policycoreutils net-tools iproute

curl --retry 5 --retry-delay 2 -Lsf -o /tmp/oc-kubectl.tar.gz \
  "https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/${OC_VERSION}/openshift-client-linux.tar.gz"
echo "${OC_SHA256}  /tmp/oc-kubectl.tar.gz" | sha256sum -c -
tar xz --no-same-owner -C /usr/local/bin oc kubectl < /tmp/oc-kubectl.tar.gz
rm -f /tmp/oc-kubectl.tar.gz

curl --retry 5 --retry-delay 2 -Lsf -o /tmp/helm.tgz \
  "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz"
echo "${HELM_SHA256}  /tmp/helm.tgz" | sha256sum -c -
tar xzf /tmp/helm.tgz -C /tmp linux-amd64/helm
install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm
rm -rf /tmp/linux-amd64 /tmp/helm.tgz

curl --retry 5 --retry-delay 2 -Lsf -o /usr/local/bin/yq \
  "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_amd64"
echo "${YQ_SHA256}  /usr/local/bin/yq" | sha256sum -c -
chmod 0755 /usr/local/bin/yq

curl --retry 5 --retry-delay 2 -Lsf -o /usr/local/bin/kind \
  "https://kind.sigs.k8s.io/dl/v${KIND_VERSION}/kind-linux-amd64"
echo "${KIND_SHA256}  /usr/local/bin/kind" | sha256sum -c -
chmod 0755 /usr/local/bin/kind

python3 -m pip install --ignore-installed strato-skipper==2.0.2

curl --retry 5 --retry-delay 2 -Lsf -o /tmp/terraform.zip \
  "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
echo "${TERRAFORM_SHA256}  /tmp/terraform.zip" | sha256sum -c -
unzip -o /tmp/terraform.zip -d /usr/local/bin terraform
rm -f /tmp/terraform.zip
chmod 0755 /usr/local/bin/terraform

for f in /usr/local/bin/oc /usr/local/bin/kubectl /usr/local/bin/helm /usr/local/bin/yq /usr/local/bin/kind /usr/local/bin/terraform; do
  restorecon -F "$f" || true
done

# --- cluster-tool (pinned tag + commit, fresh client keypair) ---
# v1.0.2 is the tag matching the Assisted flavor capture's pinned ref.
CLUSTER_TOOL_TAG=v1.0.2
CLUSTER_TOOL_SHA=8d3be5059469ec8c6e6d5b224a53eea3864ecdb0
git clone --quiet --depth 1 --branch "${CLUSTER_TOOL_TAG}" \
  https://github.com/osac-project/cluster-tool.git /tmp/cluster-tool-src
[[ "$(git -C /tmp/cluster-tool-src rev-parse HEAD)" == "${CLUSTER_TOOL_SHA}" ]] || {
  echo "::error::cluster-tool tag ${CLUSTER_TOOL_TAG} did not resolve to the expected commit ${CLUSTER_TOOL_SHA}" >&2
  exit 1
}

# v1.0.2's _setup_server hard-fails when `setsebool` is unavailable
# (e.g. SELinux disabled or policycoreutils-python-utils missing).
# Relax just that one call; keep every other setup command fatal.
# Upstream fix: osac-project/cluster-tool#52 — drop this patch and bump
# CLUSTER_TOOL_TAG once a tag carrying it is cut.
install -m 0755 /tmp/cluster-tool-src/cluster-tool /usr/local/bin/cluster-tool
rm -rf /tmp/cluster-tool-src
python3 - <<'PYEOF'
from pathlib import Path
script = Path("/usr/local/bin/cluster-tool")
content = script.read_text()
old = '    env.run("setsebool -P haproxy_connect_any 1")'
new = '    env.run("setsebool -P haproxy_connect_any 1 || true")'
if content.count(old) == 1:
    script.write_text(content.replace(old, new, 1))
elif content.count(new) == 1:
    pass
else:
    raise SystemExit("Could not locate the setsebool call in cluster-tool v1.0.2")
PYEOF

# v1.0.2's capture step polls `virsh domstate` for 5 minutes (150 x 2s)
# before declaring the VM unstoppable; the SNO source node does not
# always power off that fast (observed three times in a row with the
# current assisted installer images), and the flavor is etcd-prepped for
# a clean boot either way. Give it 10 minutes instead.
# Upstream fix: osac-project/cluster-tool#54 — drop this patch and bump
# CLUSTER_TOOL_TAG once a tag carrying it is cut.
python3 - <<'PYEOF'
from pathlib import Path
script = Path("/usr/local/bin/cluster-tool")
content = script.read_text()
old = "    for _ in range(150):"
new = "    for _ in range(300):"
old_msg = '        sys.exit("VM did not shut down in 5 minutes")'
new_msg = '        sys.exit("VM did not shut down in 10 minutes")'
if content.count(old) == 1 and content.count(old_msg) == 1:
    content = content.replace(old, new, 1).replace(old_msg, new_msg, 1)
    script.write_text(content)
elif content.count(new) == 1 and content.count(new_msg) == 1:
    pass
else:
    raise SystemExit("Could not locate the capture shutdown loop in cluster-tool v1.0.2")
PYEOF
restorecon -F /usr/local/bin/cluster-tool || true
cluster-tool connect local --host local --data-path /var/lib/cluster-tool
cluster-tool setup client

# --- NTP: serve the Assisted source network ---
# local stratum 8 gives chronyd an immediate valid local source so a
# fresh box reports "Leap status: Normal" without waiting for external
# sync (matches the fleet NTP layout used by the persistent runners).
if ! grep -q '^[[:space:]]*local[[:space:]]\+stratum' /etc/chrony.conf; then
  printf '\nlocal stratum 8\nmanual\n' >> /etc/chrony.conf
fi
if ! grep -q '^[[:space:]]*allow[[:space:]]\+192.168.127' /etc/chrony.conf; then
  printf '\n# Assisted source cluster network\nallow 192.168.127.0/24\n' >> /etc/chrony.conf
fi
systemctl enable --now chronyd
systemctl restart chronyd
# Wait for chronyd to report a valid (Normal) leap state.
for ((attempt = 1; attempt <= 30; attempt++)); do
  if chronyc tracking | grep -Eq 'Leap status[[:space:]]*:[[:space:]]*Normal'; then
    break
  fi
  sleep 5
done
chronyc tracking | grep -E 'Leap status'

# --- HAProxy (SNO clone boot requires a running instance) ---
# cluster-tool manages clone backends in this file and rewrites it
# on first boot; the base layout makes the strip/scan work.
if ! grep -q 'default_backend api-' /etc/haproxy/haproxy.cfg 2>/dev/null; then
  install -m 0644 infra/assisted/haproxy-base.cfg /etc/haproxy/haproxy.cfg
fi
setsebool -P haproxy_connect_any 1 || echo "::warning::setsebool unavailable or failed; SNO proxying may need manual fix"
systemctl enable --now haproxy

# --- libvirt and SELinux ---
systemctl enable --now libvirtd
restorecon -R /var/log/ovn 2>/dev/null || true
mkdir -p /var/lib/libvirt/images
