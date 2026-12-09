#!/usr/bin/python3
"""Repair known transient control-plane stalls during an Assisted compact boot.

The parent is the root-owned compact-boot helper. All API calls use the new
clone's kubeconfig, and every mutation is limited to that disposable clone.
"""

from __future__ import annotations

import base64
import ipaddress
import json
import os
import re
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path


def fail(message):
    raise SystemExit(message)


if len(sys.argv) != 5 or os.geteuid() != 0:
    fail("Usage (as root): assisted-compact-watchdog.py CLONE SOURCE_PREFIX BOOT_PID BOOT_STARTED")
clone, source_prefix, boot_pid_text, boot_started_text = sys.argv[1:]
if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,29}[a-z0-9])?", clone):
    fail("Invalid clone ID")
if not re.fullmatch(r"test-infra-cluster-[a-f0-9]{8}", source_prefix):
    fail("Invalid Assisted source prefix")
if not boot_pid_text.isdecimal() or int(boot_pid_text) < 2:
    fail("Invalid boot process ID")
boot_pid = int(boot_pid_text)
try:
    boot_started = datetime.fromisoformat(boot_started_text.replace("Z", "+00:00"))
    if boot_started.tzinfo is None:
        raise ValueError("Boot time must include a timezone")
except ValueError:
    fail("Invalid boot start time")
clone_dir = Path("/var/lib/libvirt/images") / clone
kubeconfig = clone_dir / "clone.kubeconfig"
running = True
restarted_ovn = set()
cleared_mcd = set()
removed_source_controller = set()
etcd_operator_restart_pending = False
etcd_endpoint_target = None


def stop(_signum, _frame):
    global running
    running = False


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def boot_alive():
    try:
        os.kill(boot_pid, 0)
        return True
    except ProcessLookupError:
        return False


def oc(*args):
    command = ["/usr/local/bin/oc", "--kubeconfig", str(kubeconfig),
               "--request-timeout=8s", *args]
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=12)
    except (OSError, subprocess.TimeoutExpired):
        return None


def get_json(*args):
    result = oc("get", *args, "-o", "json")
    if result is None or result.returncode != 0:
        return None
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return None


def age_seconds(timestamp):
    if not timestamp:
        return 0
    try:
        created = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
        return (datetime.now(timezone.utc) - created).total_seconds()
    except ValueError:
        return 0


def created_during_boot(timestamp):
    if not timestamp:
        return False
    try:
        return datetime.fromisoformat(timestamp.replace("Z", "+00:00")) > boot_started
    except ValueError:
        return False


def expected_source_node(name):
    return bool(re.fullmatch(re.escape(source_prefix) + r"-master-0-[012]", name))


def csr_is_expected(csr):
    spec = csr.get("spec") or {}
    if (csr.get("status") or {}).get("conditions"):
        return False
    signer = spec.get("signerName")
    username = spec.get("username")
    try:
        request = base64.b64decode(spec.get("request", ""), validate=True)
        parsed = subprocess.run(
            ["/usr/bin/openssl", "req", "-noout", "-subject", "-nameopt", "RFC2253"],
            input=request, capture_output=True, timeout=5)
    except (ValueError, OSError, subprocess.TimeoutExpired):
        return False
    if parsed.returncode != 0:
        return False
    subject = parsed.stdout.decode(errors="replace").strip().removeprefix("subject=")
    common_names = re.findall(r"(?:^|,)CN=([^,]+)", subject)
    organizations = re.findall(r"(?:^|,)O=([^,]+)", subject)
    if len(common_names) != 1 or len(organizations) != 1:
        return False
    cn, organization = common_names[0], organizations[0]
    if signer == "kubernetes.io/kubelet-serving":
        node = cn.removeprefix("system:node:")
        if (cn != f"system:node:{node}" or not expected_source_node(node) or
                organization != "system:nodes" or username != f"system:node:{node}"):
            return False
        try:
            details = subprocess.run(
                ["/usr/bin/openssl", "req", "-noout", "-text"],
                input=request, capture_output=True, timeout=5,
            )
        except (OSError, subprocess.TimeoutExpired):
            return False
        if details.returncode != 0:
            return False
        san = re.search(
            r"(?m)^\s+X509v3 Subject Alternative Name:\s*\n\s+([^\n]+)$",
            details.stdout.decode(errors="replace"),
        )
        if san is None:
            return False
        suffix = int(node[-1])
        expected_sans = {f"DNS:{node}", f"IP Address:192.168.127.{10 + suffix}"}
        return {entry.strip() for entry in san.group(1).split(",")} == expected_sans
    if signer == "kubernetes.io/kube-apiserver-client-kubelet":
        node = cn.removeprefix("system:node:")
        return (cn == f"system:node:{node}" and expected_source_node(node) and
                organization == "system:nodes" and username ==
                "system:serviceaccount:openshift-machine-config-operator:node-bootstrapper")
    if signer == "kubernetes.io/kube-apiserver-client":
        node = cn.removeprefix("system:ovn-node:")
        return (cn == f"system:ovn-node:{node}" and expected_source_node(node) and
                organization == "system:ovn-nodes" and username == f"system:node:{node}")
    return False


def approve_expected_csrs():
    csrs = get_json("csr")
    if csrs is None:
        return
    for csr in csrs.get("items", []):
        name = (csr.get("metadata") or {}).get("name", "")
        if not re.fullmatch(r"csr-[a-z0-9]+", name) or not csr_is_expected(csr):
            continue
        result = oc("adm", "certificate", "approve", name)
        if result is not None and result.returncode == 0:
            print(f"Approved expected compact node CSR {name}", flush=True)


def ready_containers(pod):
    statuses = (pod.get("status") or {}).get("containerStatuses") or []
    return bool(statuses) and all(status.get("ready") for status in statuses)


def repair_ovn_and_controller():
    ovn = get_json("pods", "-n", "openshift-ovn-kubernetes")
    mco = get_json("pods", "-n", "openshift-machine-config-operator")
    etcd = get_json("pods", "-n", "openshift-etcd")
    if ovn is None or mco is None:
        return
    ovn_pods = [pod for pod in ovn.get("items", [])
                if pod.get("metadata", {}).get("name", "").startswith("ovnkube-node-")]
    for pod in ovn_pods:
        metadata, spec = pod.get("metadata") or {}, pod.get("spec") or {}
        name = metadata.get("name", "")
        if (expected_source_node(spec.get("nodeName", "")) and
                age_seconds(metadata.get("deletionTimestamp")) > 35):
            result = oc("delete", "pod", name, "-n", "openshift-ovn-kubernetes",
                        "--force", "--grace-period=0", "--wait=false")
            if result is not None and result.returncode == 0:
                print(f"Removed stale source OVN pod {name}", flush=True)

    # Snapshot pods can report Ready from their old status. Count only pods
    # created during this boot when deciding whether a controller can move.
    ready_ovn = sum(
        1 for pod in ovn_pods
        if not (pod.get("metadata") or {}).get("deletionTimestamp") and ready_containers(pod)
        and created_during_boot((pod.get("metadata") or {}).get("creationTimestamp"))
    )
    for pod in mco.get("items", []):
        metadata, spec = pod.get("metadata") or {}, pod.get("spec") or {}
        name, node = metadata.get("name", ""), spec.get("nodeName", "")
        if (name.startswith("machine-config-controller-") and expected_source_node(node)
                and not ready_containers(pod) and age_seconds(metadata.get("creationTimestamp")) > 90
                and ready_ovn >= 2 and name not in removed_source_controller):
            result = oc("delete", "pod", name, "-n", "openshift-machine-config-operator",
                        "--force", "--grace-period=0", "--wait=false")
            if result is not None and result.returncode == 0:
                removed_source_controller.add(name)
                print(f"Replaced stale source MCO controller {name}", flush=True)
    pending = [(pod, "openshift-machine-config-operator") for pod in mco.get("items", [])
               if pod.get("metadata", {}).get("name", "").startswith(
                   ("machine-config-controller-", "machine-config-operator-"))]
    if etcd is not None:
        pending.extend((pod, "openshift-etcd") for pod in etcd.get("items", [])
                       if pod.get("metadata", {}).get("name", "").startswith("installer-"))
    # The kube-controller-manager and scheduler installers can hit the same
    # stale OVN sandbox failure as MCO and etcd installers during compact boot.
    for namespace in ("openshift-kube-controller-manager", "openshift-kube-scheduler"):
        operator_pods = get_json("pods", "-n", namespace)
        if operator_pods is not None:
            pending.extend(
                (pod, namespace)
                for pod in operator_pods.get("items", [])
                if pod.get("metadata", {}).get("name", "").startswith("installer-")
            )
    for pod, namespace in pending:
        metadata, spec, status = pod.get("metadata") or {}, pod.get("spec") or {}, pod.get("status") or {}
        name, node = metadata.get("name", ""), spec.get("nodeName", "")
        if (not re.fullmatch(r"master-0-[012]", node) or ready_containers(pod) or
                age_seconds(metadata.get("creationTimestamp")) < 90 or node in restarted_ovn or
                status.get("phase") != "Pending"):
            continue
        events = get_json("events", "-n", namespace,
                          "--field-selector", f"involvedObject.name={name}")
        if events is None or not any(
                "ovn-cni-server.sock: connect: connection refused" in event.get("message", "") or
                "timed out waiting for OVS port binding" in event.get("message", "")
                for event in events.get("items", [])):
            continue
        for ovn_pod in ovn_pods:
            if ((ovn_pod.get("spec") or {}).get("nodeName") == node and
                    ready_containers(ovn_pod)):
                ovn_name = ovn_pod["metadata"]["name"]
                result = oc("delete", "pod", ovn_name, "-n", "openshift-ovn-kubernetes",
                            "--wait=false")
                if result is not None and result.returncode == 0:
                    restarted_ovn.add(node)
                    print(f"Restarted OVN on {node} after CNI failure", flush=True)
                break


def clear_transient_mcd_errors():
    nodes = get_json("nodes")
    if nodes is None:
        return
    for node in nodes.get("items", []):
        metadata = node.get("metadata") or {}
        name = metadata.get("name", "")
        if not re.fullmatch(r"master-0-[012]", name) or name in cleared_mcd:
            continue
        for _ in range(3):
            metadata = node.get("metadata") or {}
            annotations = metadata.get("annotations") or {}
            reason = annotations.get("machineconfiguration.openshift.io/reason", "")
            ready = any(condition.get("type") == "Ready" and condition.get("status") == "True"
                        for condition in (node.get("status") or {}).get("conditions") or [])
            current_config = annotations.get("machineconfiguration.openshift.io/currentConfig")
            version = metadata.get("resourceVersion")
            if not (ready and version and age_seconds(metadata.get("creationTimestamp")) > 60 and
                    annotations.get("machineconfiguration.openshift.io/state") == "Degraded" and
                    current_config and current_config ==
                    annotations.get("machineconfiguration.openshift.io/desiredConfig") and
                    reason.startswith("failed to set annotations on node:") and
                    ("Timeout" in reason or "connection reset by peer" in reason)):
                break
            patch = [
                {"op": "test", "path": "/metadata/resourceVersion", "value": version},
                {"op": "replace", "path": "/metadata/annotations/machineconfiguration.openshift.io~1state",
                 "value": "Done"},
                {"op": "remove", "path": "/metadata/annotations/machineconfiguration.openshift.io~1reason"},
            ]
            result = oc("patch", "node", name, "--type=json", "-p", json.dumps(patch))
            if result is not None and result.returncode == 0:
                cleared_mcd.add(name)
                print(f"Cleared transient MCD API error on {name}", flush=True)
                break
            # A changed resourceVersion can mean a new MCD failure. Re-read
            # every condition before trying another patch.
            node = get_json("node", name)
            if node is None:
                break


def restart_etcd_operator_if_confirmed():
    """Restart only after the expected endpoint map is visible to the API."""
    global etcd_operator_restart_pending, etcd_endpoint_target
    if etcd_endpoint_target is None:
        return False
    current = get_json("cm", "etcd-endpoints", "-n", "openshift-etcd")
    if current is None:
        return True
    if (current.get("data") or {}) != etcd_endpoint_target:
        etcd_operator_restart_pending = False
        return False
    etcd_operator_restart_pending = True
    result = oc("rollout", "restart", "deployment/etcd-operator", "-n",
                "openshift-etcd-operator")
    if result is not None and result.returncode == 0:
        etcd_operator_restart_pending = False
        etcd_endpoint_target = None
        print("Restarted etcd operator to load clone member IPs", flush=True)
    return True


def repair_etcd_endpoints():
    """Replace captured member IPs once the clone nodes are Ready."""
    global etcd_endpoint_target
    # A patch whose response was lost can commit on a later tick. This gate
    # also retries a failed restart without requiring the nodes to be Ready.
    if restart_etcd_operator_if_confirmed():
        return
    nodes = get_json("nodes")
    if nodes is None:
        return
    items = nodes.get("items") or []
    if len(items) != 3:
        return
    clone_ips = {}
    for node in items:
        name = (node.get("metadata") or {}).get("name", "")
        status = node.get("status") or {}
        if (not re.fullmatch(r"master-0-[012]", name) or
                not any(condition.get("type") == "Ready" and condition.get("status") == "True"
                        for condition in status.get("conditions") or [])):
            return
        addresses = [entry.get("address", "") for entry in status.get("addresses") or []
                     if entry.get("type") == "InternalIP"]
        if len(addresses) != 1:
            return
        try:
            address = ipaddress.IPv4Address(addresses[0])
        except ipaddress.AddressValueError:
            return
        if address.is_loopback or address.is_link_local or address.is_multicast:
            return
        clone_ips[name] = str(address)
    if (set(clone_ips) != {f"master-0-{index}" for index in range(3)} or
            len(set(clone_ips.values())) != 3):
        return
    old_to_new = {f"192.168.127.{10 + index}": clone_ips[f"master-0-{index}"]
                  for index in range(3)}
    if set(old_to_new) & set(clone_ips.values()):
        return
    configmap = get_json("cm", "etcd-endpoints", "-n", "openshift-etcd")
    if configmap is None:
        return
    data = configmap.get("data") or {}
    if len(data) != 3 or len(set(data.values())) != 3:
        return
    if set(data.values()) == set(old_to_new):
        updated = {key: old_to_new[value] for key, value in data.items()}
        result = oc("patch", "cm", "etcd-endpoints", "-n", "openshift-etcd",
                    "--type=merge", "-p", json.dumps({"data": updated}))
        etcd_endpoint_target = updated
        if result is not None and result.returncode == 0:
            print("Replaced captured etcd member IPs with clone node IPs", flush=True)
        # Successful and ambiguous results use the same read-back gate.
        # Keep the target for later ticks if the API has not committed yet.
        restart_etcd_operator_if_confirmed()


# The pinned compact-boot path can spend up to 40 minutes in its etcd, API, and
# machine-config install-readiness gate after cloning and Recert. Keep recovery
# active through setup and that full gate, with a short margin before the parent
# exits.
deadline = time.monotonic() + 70 * 60
while running and boot_alive() and time.monotonic() < deadline:
    if (clone_dir.is_dir() and not clone_dir.is_symlink() and clone_dir.stat().st_uid == 0
            and kubeconfig.is_file() and not kubeconfig.is_symlink()
            and kubeconfig.stat().st_uid == 0):
        approve_expected_csrs()
        repair_ovn_and_controller()
        repair_etcd_endpoints()
        clear_transient_mcd_errors()
    time.sleep(15)
