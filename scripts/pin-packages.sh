#!/usr/bin/env bash
# pin-packages.sh -- hold libvirt and crun at versions the cluster-tool VMs and the E2E containers work with.
#
# A fresh CentOS Stream 10 host installs whatever the repository has today. Two of those packages broke every E2E job
# on the first hosts built this way; the older fleet only avoids them because nobody has run "dnf update" on it.
#
#   libvirt 12.9+  writes the per-network dnsmasq files (<net>.hostsfile, <net>.addnhosts) with mode 0600 root:root.
#                  dnsmasq drops to the "dnsmasq" user and logs "cannot read ...hostsfile: Permission denied", so the
#                  DHCP reservation of a cluster clone is ignored: the VM gets a pool address instead of the reserved
#                  .10, cluster-tool waits for SSH on .10 and every job fails at "Boot cluster clone" ("SSH not
#                  available after 5 minutes"). 12.8 and earlier write 0644. Checked with 12.8 (works), 12.10 (fails).
#   crun 1.31      "crun: the seccomp filter does not fit in a pipe" for any container started with --cap-drop all,
#                  e.g. the nginx virtual-media cache of setup-sushy-tools.sh, so the caas and bmaas jobs fail at
#                  "Setup virtual BareMetalHosts". 1.28 (what the fleet runs) works, checked with podman 6.2.0.
#
# Downgrades the packages to the versions below when something newer is installed, restarts libvirtd, and version-locks
# them so a later "dnf update" cannot bring the problems back. Remove a pin once a fixed release is available.
set -euo pipefail
LIBVIRT_VERSION="${LIBVIRT_VERSION:-12.8.0-1.el10}"
CRUN_VERSION="${CRUN_VERSION:-1.28-1.el10}"

command -v rpm &>/dev/null || { echo "not an rpm based host; nothing to pin"; exit 0; }
dnf -y install python3-dnf-plugin-versionlock

pin() { # pin <probe package> <version-release> <package-glob>
    local probe=$1 want=$2 glob=$3 cur
    rpm -q "${probe}" &>/dev/null || { echo "${probe} not installed; nothing to pin"; return 0; }
    cur=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "${probe}")
    if [[ "${cur}" != "${want}" ]]; then
        echo "==> ${glob} ${cur} -> ${want}"
        # shellcheck disable=SC2046
        dnf -y downgrade $(rpm -qa "${glob}" --qf '%{NAME}\n' | sort -u | sed "s/\$/-${want}/")
        CHANGED=1
    fi
    dnf -q versionlock delete "${glob}" &>/dev/null || true
    # shellcheck disable=SC2046
    dnf -q versionlock add $(rpm -qa "${glob}")
    echo "${glob} pinned at $(rpm -q --qf '%{VERSION}-%{RELEASE}' "${probe}")"
}

CHANGED=0
pin libvirt-daemon-driver-network "${LIBVIRT_VERSION}" 'libvirt*'
pin crun "${CRUN_VERSION}" crun
if [[ "${CHANGED}" == 1 ]] && systemctl is-active --quiet libvirtd; then
    systemctl restart libvirtd
fi
