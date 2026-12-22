"""Add CaaS deletion resources to the OSAC failure snapshot."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from functools import partial
from pathlib import Path
from types import ModuleType
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from tests.e2e.core.failure_snapshot import Window


def pytest_collection_finish() -> None:
    # The overlaid conftest imports the snapshot module when the test ref supports it.
    snapshot = sys.modules.get("tests.e2e.core.failure_snapshot")
    if snapshot and hasattr(snapshot, "SOURCES") and hasattr(snapshot, "_hosted_references"):
        snapshot.SOURCES.register("caas-deletion-resources", partial(_capture, snapshot=snapshot))


def _fields(obj: dict[str, Any], *keys: str) -> dict[str, Any]:
    fields = {key: obj[key] for key in keys if isinstance(obj.get(key), str)}
    if "finalizers" in keys and isinstance(obj.get("finalizers"), list):
        fields["finalizers"] = [name for name in obj["finalizers"] if isinstance(name, str)]
    return fields


def _deletion_state(obj: dict[str, Any]) -> dict[str, Any]:
    """Keep the deletion fields used by the job-wide gather in PR #997."""
    spec = obj.get("spec") or {}
    status = obj.get("status") or {}
    return {
        **_fields(obj, "apiVersion", "kind"),
        "metadata": _fields(obj.get("metadata") or {}, "name", "namespace", "deletionTimestamp", "finalizers"),
        "spec": {
            **_fields(spec, "finalizers"),
            "infrastructureRef": _fields(
                spec.get("infrastructureRef") or {}, "apiVersion", "kind", "name", "namespace"
            ),
        },
        "status": {
            **_fields(status, "phase"),
            "conditions": [
                _fields(condition, "type", "status", "reason", "lastTransitionTime")
                for condition in status.get("conditions") or []
            ],
        },
    }


def _capture(directory: Path, window: Window, *, snapshot: ModuleType) -> None:
    def read(resource: str, *args: str) -> dict[str, Any]:
        try:
            result = subprocess.run(
                ["kubectl", "get", resource, *args, "-o", "json", "--ignore-not-found"],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=window.timeout(5),
                check=True,
            )
            return json.loads(result.stdout) if result.stdout else {}
        except (OSError, subprocess.SubprocessError, ValueError) as exc:
            snapshot.record_error(directory, " ".join((resource, *args)), type(exc).__name__)
            return {}

    namespace = os.environ.get("OSAC_NAMESPACE", "osac-devel")
    orders = read("clusterorders.osac.openshift.io", f"--namespace={namespace}")
    namespaces = set()
    for hosted_namespace, name in snapshot._hosted_references(orders):
        namespaces.update((hosted_namespace, f"{hosted_namespace}-{name}"))
    if not namespaces:
        return

    state = {}
    for target in sorted(namespaces):
        namespace_obj = read(f"namespace/{target}")
        machines = read("machines.cluster.x-k8s.io", f"--namespace={target}")
        agent_machines = read("agentmachines.capi-provider.agent-install.openshift.io", f"--namespace={target}")
        state[target] = {
            "namespace": _deletion_state(namespace_obj) if namespace_obj else None,
            "machines": [_deletion_state(obj) for obj in machines.get("items", [])],
            "agentMachines": [_deletion_state(obj) for obj in agent_machines.get("items", [])],
        }
    snapshot.write_json(directory, "caas-deletion-resources.json", state)
