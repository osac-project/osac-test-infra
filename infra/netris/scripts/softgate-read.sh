#!/usr/bin/env bash
# softgate-read.sh - read-only dump of what the Netris softgates apply now.
#
#   softgate-read.sh <journal window> <journal lines>
#
# For each running ns-softgate-<n> libvirt domain (management address 10.3.3.<n+1>,
# the lab layout), prints a "=== ns-softgate-<n> (<ip>)" header followed by the
# softgate's clock, links, neighbors, BGP sessions, routes, NAT rules, HTTPS conntrack
# entries and the last <journal lines> lines of its Netris agent journal since <journal window> (a journalctl --since
# value such as "-15 min"). Softgates are read in parallel over SSH as root with the
# lab host's key, as setup does. The isp-server (192.168.122.15), the other end of the
# upstream E-BGP sessions, gets a section too. An unreachable softgate is reported in its section
# and does not fail the script. fabric-snapshot.sh runs it at each test failure,
# and gather-infra at the end of the job.
set -uo pipefail

since="${1:?journal window, e.g. -15 min}"
lines="${2:?journal line limit}"
[[ "${lines}" =~ ^[0-9]+$ ]] || { echo "softgate-read: journal line limit must be a number" >&2; exit 2; }

command -v virsh >/dev/null 2>&1 || { echo "softgate-read: virsh is not available" >&2; exit 0; }

work="$(mktemp -d)" || exit 1
trap 'rm -rf -- "${work}"' EXIT

# BGP and interface state, for the softgates and the isp-server. "neighbors" has the reason
# of the last reset of a session that is not Established.
bgp="echo '== links'; ip -br link; ip -br addr
echo '== neighbors'; ip neigh
echo '== bgp summary'; vtysh -c 'show bgp vrf all summary' 2>&1
echo '== bgp neighbors'; vtysh -c 'show bgp vrf all neighbors' 2>&1 | head -600"

# Expanded on the softgate, not here.
remote="date -u +%FT%T.%NZ
${bgp}
echo '== routes'; ip -4 route show table all 2>/dev/null | grep -v '^\(local\|broadcast\)' | head -300
echo '== nat rules'; nft list table ip nat 2>/dev/null || iptables-save -t nat 2>/dev/null
echo '== https conntrack'; conntrack -L -p tcp --dport 443 2>/dev/null | head -300
echo '== netris journal'; journalctl -u 'netris*' --since '${since}' -o short-iso-precise --no-pager 2>/dev/null | tail -${lines}"

# Each read gets its own deadline, below the caller's limit for the whole script: a stuck
# session must not cost the sections of the hosts that answered.
read_deadline="${SOFTGATE_READ_DEADLINE:-60}"

read_host() {
    local name="$1" ip="$2"
    echo "=== ${name} (${ip})"
    timeout "${read_deadline}" ssh -n -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR "root@${ip}" "$3" 2>&1 || echo "softgate-read: ${name} (${ip}) read failed (exit $?)"
}

read_host isp-server 192.168.122.15 "${bgp}
echo '== frr journal'; journalctl -u frr --no-pager -n 200 2>/dev/null" > "${work}/isp-server" &
# The loop reads from a process substitution, not a pipe, so the reads it starts are
# children of this shell and the wait below waits for them.
while read -r name n; do
    read_host "${name}" "10.3.3.$((n + 1))" "${remote}" > "${work}/${name}" &
done < <(virsh list --name 2>/dev/null | sed -n 's/^\(ns-softgate-\([0-9]\+\)\)$/\1 \2/p')
wait
cat "${work}"/* 2>/dev/null | bash "$(dirname "${BASH_SOURCE[0]}")/lab-boot-read.sh" --mask
exit 0
