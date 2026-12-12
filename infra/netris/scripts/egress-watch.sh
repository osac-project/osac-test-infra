#!/usr/bin/env bash
# Samples outbound DNS and TCP from every hop of the Netris lab's egress path, so
# an artifact shows *when* name resolution broke and *at which hop*, not just
# that it was broken by gather time.
#
#   host        the EC2/lab hypervisor
#   mgmt-server 192.168.16.1: gateway and resolver for br-mgmt (the appliance)
#   isp-server  upstream of the softgates: where fabric traffic leaves the lab
#   sno         the OCP node behind the Netris SNAT
#   appliance   the VAST guest, once it exists
#
# Each hop sends one real DNS query (A github.com) to each resolver over UDP and
# over TCP, and opens one TCP connection to an external address. Every check has
# a hard deadline, so a dead hop costs seconds and the next sample still runs.
# Results are one line per check: "<utc> <hop> <check> <target> ok|FAIL <ms>".
#
# Usage:
#   egress-watch.sh start <log> [interval-seconds]   sample in the background
#   egress-watch.sh once  <log>                      one sample, appended
#   egress-watch.sh stop                             stop the background sampler
set -uo pipefail

UNIT=osac-egress-watch
SELF="$(readlink -f "$0")"
SNO_KEY="${EGRESS_WATCH_SNO_KEY:-/var/cache/netris-lab/cluster-flavors/sno-4-22/crypto/cluster-tool.key}"
SNO_HOST="${EGRESS_WATCH_SNO_HOST:-198.51.100.2}"
VAST_KEY="${EGRESS_WATCH_VAST_KEY:-/root/.ssh/lab-vast}"
VAST_HOST="${EGRESS_WATCH_VAST_HOST:-192.168.16.60}"
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o BatchMode=yes -o LogLevel=ERROR)

# Runs on every hop through `bash -s`: only bash builtins, timeout, dd and wc,
# which RHCOS, Ubuntu and the appliance all have (RHCOS has no dig).
# Arguments: <hop> <tcp-target ip:port> <resolver>...
# shellcheck disable=SC2016
PROBE='
hop=$1 tcp_target=$2; shift 2
q="\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06github\x03com\x00\x00\x01\x00\x01"
ms() { echo $(( ($(date +%s%N) - $1) / 1000000 )); }
report() { echo "$(date -u +%H:%M:%S) $hop $1 $2 $3 $4"; }
for r in "$@"; do
  t=$(date +%s%N)
  n=$(timeout 3 bash -c "exec 3<>/dev/udp/$r/53; printf \"$q\" >&3; dd bs=512 count=1 <&3 2>/dev/null | wc -c" 2>/dev/null)
  [ "${n:-0}" -gt 12 ] && s=ok || s=FAIL
  report dns-udp "$r" "$s" "$(ms "$t")"
  t=$(date +%s%N)
  n=$(timeout 3 bash -c "exec 3<>/dev/tcp/$r/53; printf \"\x00\x1c$q\" >&3; dd bs=512 count=1 <&3 2>/dev/null | wc -c" 2>/dev/null)
  [ "${n:-0}" -gt 14 ] && s=ok || s=FAIL
  report dns-tcp "$r" "$s" "$(ms "$t")"
done
t=$(date +%s%N)
timeout 3 bash -c "exec 3<>/dev/tcp/${tcp_target%:*}/${tcp_target#*:}" 2>/dev/null && s=ok || s=FAIL
report tcp-connect "$tcp_target" "$s" "$(ms "$t")"
ct=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo -)
ctmax=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo -)
report state conntrack "$ct/$ctmax" "load=$(cut -d" " -f1-3 /proc/loadavg | tr " " /)" -
'

remote() {
    # remote <label> <ssh destination> [ssh options...] -- <probe args...>
    local hop=$1 dest=$2 out
    shift 2
    local opts=()
    while [ "$1" != "--" ]; do opts+=("$1"); shift; done
    shift
    if ! out=$(timeout 40 ssh "${SSH_OPTS[@]}" "${opts[@]}" "$dest" bash -s -- "$hop" "$@" <<<"$PROBE" 2>&1); then
        [ -n "$out" ] || out="$(date -u +%H:%M:%S) $hop ssh $dest FAIL -"
    fi
    printf '%s\n' "$out"
}

sample() {
    echo "== $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    local host_resolvers
    host_resolvers=$(awk '/^nameserver/ && $2 !~ /^127\./ {print $2}' /etc/resolv.conf | tr '\n' ' ')
    # shellcheck disable=SC2086
    bash -s -- host 1.1.1.1:443 8.8.8.8 $host_resolvers <<<"$PROBE" 2>&1
    # Every lab disk (SNO, appliance, golden) shares the host's root volume.
    # Cumulative counters: busy_ms between two samples over the interval is the
    # volume's utilisation; wait_ms/ops is the average I/O latency.
    awk -v t="$(date -u +%H:%M:%S)" '$3 ~ /^(nvme[0-9]+n1|xvd[a-z]|sd[a-z])$/ {
        print t, "host disk", $3, "reads=" $4, "rsect=" $6, "writes=" $8, "wsect=" $10, "busy_ms=" $13, "wait_ms=" $14
    }' /proc/diskstats
    remote mgmt-server root@192.168.122.10 -- 1.1.1.1:443 8.8.8.8
    remote isp-server root@192.168.122.15 -- 1.1.1.1:443 8.8.8.8
    if [ -r "$SNO_KEY" ]; then
        remote sno "core@$SNO_HOST" -i "$SNO_KEY" -- 1.1.1.1:443 8.8.8.8 192.168.16.1 192.168.40.2
    fi
    if [ -r "$VAST_KEY" ] && virsh -q list --name 2>/dev/null | grep -q '^vast'; then
        remote appliance "centos@$VAST_HOST" -i "$VAST_KEY" -- 1.1.1.1:443 8.8.8.8 192.168.16.1
    fi
    # Host-side NAT for the lab: libvirt's masquerade is the last hop out.
    nft list table ip libvirt_network 2>/dev/null | grep -E 'masquerade' | sed 's/^\s*/   nft: /'
}

case "${1:-}" in
    start)
        # readlink -f prints nothing while the parent is missing: create it first.
        mkdir -p "$(dirname "${2:?log path}")"
        log=$(readlink -f "$2")
        interval=${3:-30}
        systemctl stop "$UNIT" 2>/dev/null || true
        systemctl reset-failed "$UNIT" 2>/dev/null || true
        systemd-run --unit="$UNIT" --collect --quiet \
            bash -c "while :; do '$SELF' once '$log'; sleep $interval; done"
        echo "egress watch running as $UNIT, every ${interval}s, into $log"
        ;;
    once)
        log=${2:?log path}
        mkdir -p "$(dirname "$log")"
        sample >>"$log" 2>&1
        ;;
    stop)
        systemctl stop "$UNIT" 2>/dev/null || true
        ;;
    *)
        echo "usage: $0 start <log> [interval] | once <log> | stop" >&2
        exit 2
        ;;
esac
