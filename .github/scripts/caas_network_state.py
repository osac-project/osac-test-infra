#!/usr/bin/env python3
"""Sample the current CaaS clone from its runner. Only projected fields leave memory."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from collections import Counter
from collections.abc import Callable
from contextlib import suppress
from datetime import datetime, timezone
from ipaddress import ip_address, ip_interface, ip_network
from pathlib import Path
from uuid import UUID

UTC = timezone.utc  # noqa: UP017 -- the runner uses its distribution Python.
VIRSH = ("virsh", "--readonly", "-c", "qemu:///system")
MAX_BYTES = 64 * 1024
MAX_ROWS = 64
MAC = r"(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}"
IFNAME = r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}"
DNS_LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"


class Unavailable(Exception):
    """Only fixed status strings from this exception may be persisted."""


def checked(pattern: str, value: str) -> str:
    if not re.fullmatch(pattern, value):
        raise ValueError
    return value


def limited(rows: list, limit: int = MAX_ROWS) -> list:
    if not isinstance(rows, list):
        raise ValueError
    if len(rows) > limit:
        raise Unavailable("row-limit")
    return rows


def ip(value: str) -> str:
    if "%" in value:
        raise ValueError
    return str(ip_address(value))


def bounds(value: str) -> list[str]:
    if "-" in value:
        first, last = (ip_address(ip(item)) for item in value.split("-"))
        if first.version != last.version or first > last:
            raise ValueError
        return [str(first), str(last)]
    if "%" in value:
        raise ValueError
    network = ip_network(value)
    return [str(network.network_address), str(network.broadcast_address)]


def check_parent(parent: int | None) -> None:
    if parent is not None and os.getppid() != parent:
        # The foreground test shell exited or was cancelled. Discard this sample.
        raise SystemExit


class Snapshot:
    def __init__(self, budget: int, parent: int | None) -> None:
        self.parent = parent
        self.deadline = time.monotonic() + budget
        self.data: dict = {}
        self.status: dict[str, str] = {}
        self.net = "test-infra-net-" + checked(DNS_LABEL, os.environ["CLONE_NAME"])
        self.oc = ("oc", "--kubeconfig", str(Path(os.environ["RUNNER_TEMP"]) / "kubeconfig"), "--request-timeout=2s")

    def read(self, *command: str) -> str:
        check_parent(self.parent)
        seconds = min(3, self.deadline - time.monotonic())
        if seconds < 0.01:
            raise Unavailable("budget-exhausted")
        # Bound the pipe as well as the process. Never spool raw XML, leases,
        # Kubernetes objects or tool errors to a runner file or Actions log.
        with subprocess.Popen(
            ["timeout", "-s", "KILL", f"{seconds:.3f}s", *command],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        ) as child:
            with child.stdout as stream:
                raw = stream.read(MAX_BYTES + 1)
            rc = child.wait()
        if len(raw) > MAX_BYTES:
            raise Unavailable("byte-limit")
        if rc:
            raise Unavailable("timeout" if rc in {-9, 124, 137} else "command-failed")
        return raw.decode()

    def probe(self, key: str, collect: Callable) -> None:
        try:
            self.data[key] = collect()
            self.status[key] = "ok"
        except Unavailable as exc:
            self.status[key] = str(exc)
        except OSError:
            self.status[key] = "unavailable"
        except (ValueError, KeyError, TypeError, IndexError, AttributeError, ET.ParseError):
            self.status[key] = "invalid-or-missing-field"

    def network(self) -> dict:
        root = ET.fromstring(
            self.read(
                *VIRSH,
                "net-dumpxml",
                self.net,
                "--xpath",
                "/network/name | /network/bridge | /network/forward | /network/ip",
                "--wrap",
            )
        )
        if root.findtext("name") != self.net:
            raise ValueError
        cidrs, dhcp, reservations = [], [], []
        for entry in limited(root.findall("ip")):
            addr = ip(entry.attrib["address"])
            mask = entry.get("prefix") or entry.get("netmask")
            cidrs.append(str(ip_network(f"{addr}/{mask}", strict=False)))
            for row in entry.findall("dhcp/range"):
                dhcp.append(bounds(f"{row.attrib['start']}-{row.attrib['end']}"))
            for row in entry.findall("dhcp/host"):
                mac = row.get("mac")
                reservations.append({"ip": ip(row.attrib["ip"]), "mac": checked(MAC, mac).lower() if mac else None})
        bridge_element = root.find("bridge")
        bridge = checked(IFNAME, bridge_element.attrib["name"]) if bridge_element is not None else None
        # A bridge supplied by the host may also carry unrelated networks.
        forward = root.find("forward")
        managed = forward is None or forward.get("mode", "nat") in {"nat", "route", "open"}
        if not cidrs:
            raise Unavailable("no-address-plan")
        return {
            "cidrs": cidrs,
            "bridge": bridge,
            "managed_bridge": managed,
            "dhcp": limited(dhcp),
            "reservations": limited(reservations),
        }

    def leases(self) -> list:
        lines = self.read(*VIRSH, "net-dhcp-leases", self.net).strip().splitlines()
        if len(lines) < 2 or "Expiry Time" not in lines[0] or not re.fullmatch(r"\s*-+\s*", lines[1]):
            raise ValueError
        result = []
        for row in limited(lines[2:]):
            date, hour, mac, protocol, cidr, *_ = row.split()
            if protocol not in {"ipv4", "ipv6"}:
                raise ValueError
            expiry = datetime.strptime(f"{date} {hour}", "%Y-%m-%d %H:%M:%S").replace(tzinfo=UTC)
            result.append(
                {
                    "ip": ip(str(ip_interface(cidr).ip)),
                    "mac": None if mac == "-" else checked(MAC, mac).lower(),
                    # dnsmasq uses epoch zero for a non-expiring lease.
                    "expires_utc": None if expiry.timestamp() == 0 else expiry.isoformat(),
                }
            )
        return result

    def get(self, namespace: str, resource: str, name: str, projection: str, *options: str) -> str:
        return self.read(*self.oc, "get", resource, name, "-n", namespace, "-o", f"jsonpath={projection}", *options)

    def pool(self) -> list:
        rows = self.get("metallb-system", "ipaddresspools.metallb.io", "caas-address-pool", "{.spec.addresses}")
        return [bounds(row) for row in limited(json.loads(rows))]

    def l2(self) -> dict:
        fields = self.get(
            "metallb-system",
            "l2advertisements.metallb.io",
            "caas-l2-advertisement",
            '{.spec.ipAddressPools}{"\\n"}{.spec.interfaces}{"\\n"}'
            '{range .spec.ipAddressPoolSelectors[*]}x{end}{"\\n"}{range .spec.nodeSelectors[*]}x{end}',
        ).split("\n")
        pools, interfaces = (limited(json.loads(field or "[]")) for field in fields[:2])
        return {
            "names_caas_pool": "caas-address-pool" in pools,
            "explicit_pool_count": len(pools),
            "pool_selector_count": len(fields[2]),
            "node_selector_count": len(fields[3]),
            "interfaces": [checked(IFNAME, item) for item in interfaces],
        }

    def services(self) -> list:
        namespaces = self.read(
            *self.oc,
            "get",
            "hostedcontrolplanes.hypershift.openshift.io",
            "-A",
            "-o",
            "jsonpath={.items[*].metadata.namespace}",
        ).split()
        result = []
        for ns in limited(sorted(set(namespaces)), 8):
            checked(DNS_LABEL, ns)
            fields = self.get(
                ns,
                "service",
                "kube-apiserver",
                '{.spec.type}{"\\n"}{.spec.loadBalancerIP}{"\\n"}'
                '{range .status.loadBalancer.ingress[*]}{.ip}{";"}{end}',
                "--ignore-not-found",
            )
            if not fields:
                result.append({"namespace": ns, "type": "absent", "assigned": []})
                continue
            kind, requested, ingress = fields.split("\n")
            entries = limited(ingress.split(";")[:-1])
            if kind not in {"ClusterIP", "NodePort", "LoadBalancer", "ExternalName"}:
                raise ValueError
            result.append(
                {
                    "namespace": ns,
                    "type": kind,
                    "requested": ip(requested) if requested else None,
                    "assigned": [ip(value) for value in entries if value],
                    "ingress_without_ip": entries.count(""),
                }
            )
        return result

    def interfaces(self) -> list:
        ports = self.read(*VIRSH, "net-port-list", self.net, "--uuid").split()
        result = []
        for port in limited(ports, 12):
            root = ET.fromstring(
                self.read(
                    *VIRSH,
                    "net-port-dumpxml",
                    self.net,
                    str(UUID(port)),
                    "--xpath",
                    "/networkport/owner | /networkport/mac",
                    "--wrap",
                )
            )
            domain = checked(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}", root.findtext("owner/name", ""))
            uuid = str(UUID(root.findtext("owner/uuid", "")))
            mac = checked(MAC, root.find("mac").attrib["address"]).lower()
            rows = self.read(*VIRSH, "domiflist", uuid).splitlines()
            for row in rows:
                cols = row.split()
                if len(cols) == 5 and cols[1:3] == ["network", self.net] and cols[4].lower() == mac:
                    result.append({"vm": domain, "mac": mac, "tap": checked(IFNAME, cols[0])})
                    break
            else:
                raise Unavailable("interface-not-matched")
        return result

    def bridge(self) -> str:
        net = self.data.get("network", {})
        if not net.get("managed_bridge") or not net.get("bridge"):
            raise Unavailable("no-clone-bridge")
        return net["bridge"]

    def neighbors(self) -> list:
        rows = json.loads(self.read("ip", "-j", "neighbor", "show", "dev", self.bridge()))
        networks = [ip_network(cidr) for cidr in self.data["network"]["cidrs"]]
        result = []
        for row in limited(rows):
            addr = ip(row["dst"])
            if any(ip_address(addr) in network for network in networks):
                result.append(
                    {
                        "ip": addr,
                        "mac": checked(MAC, row["lladdr"]).lower() if row.get("lladdr") else None,
                        "state": [
                            checked(r"INCOMPLETE|REACHABLE|STALE|DELAY|PROBE|FAILED|NOARP|PERMANENT|NONE", state)
                            for state in row["state"]
                        ],
                    }
                )
        return result

    def forwarding(self) -> list:
        bridge = self.bridge()
        rows = json.loads(self.read("bridge", "-j", "fdb", "show", "br", bridge))
        return [
            {
                "dev": checked(IFNAME, row["ifname"]),
                "mac": checked(MAC, row["mac"]).lower(),
                "state": checked(
                    r"permanent|static|stale|reachable|dynamic|unknown|0(?:x[0-9a-f]{1,4})?",
                    row.get("state", "unknown") or "reachable",
                ),
            }
            for row in limited(rows)
            if bridge in {row.get("master"), row.get("ifname")}
        ]

    def collect(self) -> None:
        # Reserve time for hub reads even if a libvirt port stalls. Conversely,
        # an unavailable API should not consume the bridge/VM observation window.
        deadline = self.deadline
        self.deadline = (time.monotonic() + deadline) / 2
        self.probe("network", self.network)
        self.probe("leases", self.leases)
        self.probe("neighbors", self.neighbors)
        self.probe("forwarding", self.forwarding)
        self.probe("interfaces", self.interfaces)
        self.deadline = deadline
        self.probe("pool", self.pool)
        self.probe("services", self.services)
        self.probe(
            "guest_ingress",
            lambda: bounds(
                self.get(
                    os.environ["OSAC_NAMESPACE"],
                    "configmap",
                    "cluster-fulfillment-ig",
                    "{.data.CI_GUEST_INGRESS_IP_RANGE}",
                )
            ),
        )
        self.probe("l2", self.l2)

    def overlaps(self) -> dict:
        """Inclusive address comparisons. A pool configuration does not allocate a Service VIP."""
        data = self.data
        net = data.get("network", {})
        leases = [
            row["ip"]
            for row in data.get("leases", [])
            if row["expires_utc"] is None or datetime.fromisoformat(row["expires_utc"]).timestamp() > time.time()
        ]
        assigned = {vip for svc in data.get("services", []) for vip in svc["assigned"]}
        result = {}
        for key, source, candidates in (
            ("dhcp_ranges", "network", net.get("dhcp", [])),
            ("reservations", "network", [[r["ip"], r["ip"]] for r in net.get("reservations", [])]),
            ("unexpired_leases", "leases", [[addr, addr] for addr in leases]),
            ("guest_ingress_range", "guest_ingress", [data["guest_ingress"]] if "guest_ingress" in data else []),
        ):
            if source not in data or not data.get("pool"):
                result[key] = "unknown"
                continue
            intersects = any(
                ip_address(lo).version == ip_address(start).version
                and ip_address(lo) <= ip_address(end)
                and ip_address(start) <= ip_address(hi)
                for lo, hi in data["pool"]
                for start, end in candidates
            )
            result[key] = "overlap" if intersects else "none-observed"
        # Two current allocation records for the same IP, not proof of packets
        # from two live endpoints. Table reads are individually timestamp-bounded.
        shared = sorted(assigned.intersection(leases))
        complete = (
            "leases" in data
            and "services" in data
            and not any(svc.get("ingress_without_ip") for svc in data["services"])
        )
        result["assigned_service_vips_also_leased"] = shared if shared or complete else "unknown"
        return result


def capture(directory: Path, phase: str, budget: int, parent: int | None = None) -> None:
    started = datetime.now(UTC).isoformat()
    snap = Snapshot(budget, parent)
    snap.collect()
    record = {
        "phase": phase,
        "started_utc": started,
        "finished_utc": datetime.now(UTC).isoformat(),
        "status": snap.status,
        "data": snap.data,
        "overlap": snap.overlaps(),
        "flavor_selection_digest": None,
    }
    with suppress(OSError), (directory / "selection-digest").open("rb") as stream:
        value = stream.read(73).strip()
        if re.fullmatch(rb"sha256:[a-f0-9]{64}", value):
            record["flavor_selection_digest"] = value.decode("ascii")
    payload = json.dumps(record)
    if len(payload) + 1 > MAX_BYTES:
        payload = json.dumps({"phase": phase, "started_utc": started, "status": "snapshot-size-limit"})
        print("CaaS network snapshot shortened (size limit).", flush=True)
    pending = directory / f"{phase}.tmp"
    pending.write_text(payload + "\n")
    check_parent(parent)
    pending.replace(directory / "snapshots" / f"{phase}.json")
    print(
        f"CaaS network snapshot: {sum(s == 'ok' for s in snap.status.values())}/{len(snap.status)} probes complete.",
        flush=True,
    )


def watch(directory: Path) -> None:
    # The reporter inside Podman creates failures/ as it starts its first
    # failure snapshot. Observe only directory existence; cleanup can race us.
    failures = Path(os.environ["RUNNER_TEMP"]) / "test-output" / "failures"
    observed = failures.is_dir()
    parent = int(sys.argv[2])
    stop = time.monotonic() + 6 * 3600
    next_sample = 0.0
    index = 0
    previous = None
    while os.getppid() == parent and time.monotonic() < stop:
        if not observed and failures.is_dir():
            observed = True
            if previous is not None:
                previous.replace(directory / "snapshots" / "preceding-sample.json")
            capture(directory, "failure-signal", 15, parent)
        if time.monotonic() >= next_sample:
            phase = f"sample-{index % 3}"
            capture(directory, phase, 15, parent)
            previous = directory / "snapshots" / f"{phase}.json"
            index += 1
            next_sample = time.monotonic() + 90
        time.sleep(3)


def summarize(directory: Path) -> None:
    """Only fixed labels and counts of retained samples enter the public summary."""
    labels = {
        "dhcp_ranges": "Pool / DHCP ranges",
        "reservations": "Pool / reservations",
        "unexpired_leases": "Pool / live leases",
        "guest_ingress_range": "Pool / guest ingress range",
        "assigned_service_vips_also_leased": "Assigned Service VIP also leased",
    }
    counts = {key: Counter() for key in labels}
    total = 0
    for phase in (
        "clone",
        "post-infra",
        "sample-0",
        "sample-1",
        "sample-2",
        "preceding-sample",
        "failure-signal",
        "pre-gather",
    ):
        overlap = {}
        try:
            with (directory / "snapshots" / f"{phase}.json").open("rb") as stream:
                raw = stream.read(MAX_BYTES + 1)
            if len(raw) <= MAX_BYTES:
                overlap = json.loads(raw).get("overlap", {})
        except FileNotFoundError:
            continue
        except (OSError, ValueError, AttributeError):
            pass
        total += 1
        for key in labels:
            value = overlap.get(key) if isinstance(overlap, dict) else None
            if key == "assigned_service_vips_also_leased" and isinstance(value, list):
                value = "overlap" if value else "none-observed"
            status = value if value in ("overlap", "none-observed") else "unknown"
            counts[key][status] += 1

    if not total:
        print("CaaS network comparisons unavailable (no retained samples).")
        return
    print(f"CaaS network comparisons across {total} retained samples.\n")
    print("| Comparison | Match | None observed | Unknown |")
    print("|---|---:|---:|---:|")
    for key, label in labels.items():
        count = counts[key]
        print(f"| {label} | {count['overlap']} | {count['none-observed']} | {count['unknown']} |")


def main() -> None:
    os.umask(0o077)
    os.environ.update(LC_ALL="C", TZ="UTC")
    directory = Path(os.environ["RUNNER_TEMP"]) / os.environ["CAAS_NETWORK_SLOT"]
    phase = sys.argv[1]
    if phase == "summary":
        summarize(directory)
    elif phase == "watch":
        watch(directory)
    elif phase in {"clone", "post-infra", "pre-gather"}:
        capture(directory, phase, 6 if phase == "pre-gather" else 15)
    else:
        raise ValueError


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # Exception messages can contain arbitrary probe output.
        print("CaaS network snapshot unavailable.", flush=True)
