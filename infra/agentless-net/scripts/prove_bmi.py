#!/usr/bin/env python3
"""Create one virtual network, subnet, and BMI, then wait for its DHCP address.

This is the OSAC-6640 proof: one fabric interface, one subnet, one lease.
It does not exercise isolation, security groups, or a second host.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any


PUBLIC_API = "osac.public.v1"
PRIVATE_API = "osac.private.v1"
FABRIC_INTERFACE = "eth9"
DEFAULT_DISK_IMAGE = "oci://quay.io/osac-project/fedora-cloud-bmi:44"
DEFAULT_TEMPLATE = "bm-host-provisioning"
SUBNET_NAME = "bmaas-proof-subnet"
SUBNET_INTENT = "subnet_intent"


def bmi_create_body(
    *,
    name: str,
    tenant: str,
    subnet_id: str,
    catalog_name: str,
    instance_type_name: str,
    disk_image_name: str,
) -> dict[str, Any]:
    return {
        "object": {
            "metadata": {"name": name, "tenant": tenant},
            "spec": {
                "catalog_item": {"name": catalog_name, "shared": False},
                "instance_type": {"name": instance_type_name, "shared": True},
                "disk_image": {"name": disk_image_name, "shared": False},
                "run_strategy": "RUN_STRATEGY_ALWAYS",
                "network_attachments": [
                    {
                        "interface": FABRIC_INTERFACE,
                        "subnet": {"id": subnet_id},
                        "primary": True,
                    }
                ],
            },
        }
    }


def discovered_address(resource: dict[str, Any]) -> str:
    """Return the first non-empty attachment address in a Get response."""
    status = resource.get("status") or {}
    attachments = (
        status.get("network_attachment_statuses")
        or status.get("networkAttachmentStatuses")
        or status.get("network_attachments")
        or status.get("networkAttachments")
        or []
    )
    if isinstance(attachments, dict):
        attachments = list(attachments.values())
    for item in attachments:
        if not isinstance(item, dict):
            continue
        address = item.get("ip_address") or item.get("ipAddress") or ""
        if address:
            return str(address)
    return ""


def state_of(resource: dict[str, Any]) -> str:
    return str((resource.get("status") or {}).get("state") or "")


def is_ready(resource: dict[str, Any]) -> bool:
    """True when a virtual network or subnet is in a *_READY state."""
    state = state_of(resource)
    if "NOT_READY" in state or "FAILED" in state:
        return False
    return state.endswith("_READY")


def is_bmi_running(resource: dict[str, Any]) -> bool:
    """True only for BARE_METAL_INSTANCE_STATE_RUNNING."""
    state = state_of(resource)
    return state.endswith("_RUNNING") and "FAILED" not in state


def is_failed(resource: dict[str, Any]) -> bool:
    return "FAILED" in state_of(resource)


class CallTimeout(RuntimeError):
    """One gRPC call exceeded its own deadline."""


class GrpcError(RuntimeError):
    """A gRPC call failed. `code` is the status name, or empty when grpcurl did not report one."""

    def __init__(self, service: str, detail: str, code: str) -> None:
        super().__init__(f"{service} failed: {detail}")
        self.code = code


_GRPC_CODE = re.compile(r"(?i)\bcode\s*[:=]\s*([A-Za-z_]+)")


def _grpc_code(detail: str) -> str:
    match = _GRPC_CODE.search(detail)
    return match.group(1) if match else ""


_DIAL_TIMEOUT = re.compile(r"(?i)(context deadline exceeded|i/o timeout)")
_PERMANENT_TRANSPORT = re.compile(r"(?i)(certificate|x509|tls:|unauth|permission denied|invalid credentials)")


def _retryable_poll_error(exc: Exception) -> bool:
    """Retry a timeout, UNAVAILABLE, or a dial timeout until the poll deadline."""
    if isinstance(exc, CallTimeout):
        return True
    if not isinstance(exc, GrpcError):
        return False
    if exc.code.lower() == "unavailable":
        return True
    # A status code, a certificate failure, or an authorization failure is permanent.
    if exc.code or _PERMANENT_TRANSPORT.search(str(exc)):
        return False
    return _DIAL_TIMEOUT.search(str(exc)) is not None


def grpcurl_command(
    *,
    address: str,
    token: str,
    ca_file: str,
    service: str,
    data: dict[str, Any] | None = None,
) -> list[str]:
    del token  # passed through OSAC_GRPC_TOKEN so it is not a process argument
    return [
        "grpcurl",
        "-cacert",
        ca_file,
        "-expand-headers",
        "-H",
        "Authorization: Bearer ${OSAC_GRPC_TOKEN}",
        "-d",
        json.dumps(data or {}),
        address,
        service,
    ]


class Api:
    def __init__(self, *, address: str, token: str, ca_file: str, call_timeout: int = 30) -> None:
        self.address = address
        self.token = token
        self.ca_file = ca_file
        self.call_timeout = call_timeout

    def call(
        self,
        service: str,
        data: dict[str, Any] | None = None,
        *,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        command = grpcurl_command(
            address=self.address,
            token=self.token,
            ca_file=self.ca_file,
            service=service,
            data=data,
        )
        limit = self.call_timeout if timeout is None else min(timeout, self.call_timeout)
        if limit <= 0:
            raise CallTimeout(f"{service} timed out after {limit}s")
        timed_out = False
        try:
            completed = subprocess.run(
                command,
                check=False,
                capture_output=True,
                text=True,
                timeout=limit,
                env={**os.environ, "OSAC_GRPC_TOKEN": self.token},
            )
        except subprocess.TimeoutExpired:
            timed_out = True
        if timed_out:
            raise CallTimeout(f"{service} timed out after {limit}s")
        if completed.returncode != 0:
            detail = (completed.stderr or completed.stdout).strip()
            code = _grpc_code(detail)
            if self.token:
                detail = detail.replace(self.token, "[REDACTED]")
            raise GrpcError(service, detail, code)
        if not completed.stdout.strip():
            return {}
        parsed = json.loads(completed.stdout)
        if not isinstance(parsed, dict):
            raise RuntimeError(f"{service} returned {type(parsed).__name__}, expected an object")
        return parsed


def _object_id(response: dict[str, Any], service: str) -> str:
    try:
        return str(response["object"]["id"])
    except KeyError as exc:
        raise RuntimeError(f"{service} did not return an object id") from exc


def _object_name(response: dict[str, Any]) -> str:
    return str(response["object"]["metadata"]["name"])


def _cel_quote(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def _matching_subnet_id(item: dict[str, Any], *, tenant: str, network_id: str) -> str:
    metadata = item.get("metadata") or {}
    spec = item.get("spec") or {}
    # grpcurl 1.9.1 emits the proto JSON name. Keep the proto name for any other client.
    network = spec.get("virtualNetwork") or spec.get("virtual_network") or {}
    if metadata.get("name") != SUBNET_NAME or metadata.get("tenant") != tenant or network.get("id") != network_id:
        return ""
    return str(item.get("id") or "")


def recover_subnet_id(api: Api, state: dict[str, str]) -> str:
    """Return a saved subnet id, or the id created for this tenant and API before the checkpoint finished."""
    saved = state.get("subnet_id", "")
    if saved:
        return saved
    if state.get(SUBNET_INTENT) != SUBNET_NAME:
        return ""
    if state.get("api") != api.address or not state.get("tenant") or not state.get("vnet_id"):
        raise RuntimeError("subnet intent does not belong to this tenant and API")
    response = api.call(
        f"{PUBLIC_API}.Subnets/List",
        {
            "filter": (
                f'this.metadata.name == "{_cel_quote(SUBNET_NAME)}"'
                f' && this.metadata.tenant == "{_cel_quote(state["tenant"])}"'
                f' && this.spec.virtual_network.id == "{_cel_quote(state["vnet_id"])}"'
            )
        },
    )
    items = response.get("items") or []
    if not isinstance(items, list):
        raise RuntimeError("Subnets/List did not return a list")
    if int(response.get("total") or len(items)) > len(items):
        raise RuntimeError("Subnets/List was truncated; refusing to guess the subnet id")
    matches = [found for item in items if isinstance(item, dict) and (found := _matching_subnet_id(item, tenant=state["tenant"], network_id=state["vnet_id"]))]
    if len(matches) > 1:
        raise RuntimeError(f"more than one subnet named {SUBNET_NAME} on {state['vnet_id']}")
    return matches[0] if matches else ""


def _save_state(state_path: Path, state: dict[str, str]) -> None:
    """Replace the checkpoint without truncating the previous ids first."""
    state_path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=f".{state_path.name}.", suffix=".tmp", dir=state_path.parent)
    temporary_path = Path(temporary)
    try:
        with os.fdopen(descriptor, "w") as handle:
            handle.write(json.dumps(state))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary_path, state_path)
    except BaseException:
        temporary_path.unlink(missing_ok=True)
        raise


def _load_state(path: Path) -> dict[str, str]:
    if not path.is_file():
        return {}
    loaded = json.loads(path.read_text() or "{}")
    if not isinstance(loaded, dict):
        raise RuntimeError(f"{path} does not contain an object")
    return {str(key): str(value) for key, value in loaded.items() if value}


_RESOURCE_KEYS = (
    "vnet_id",
    "subnet_id",
    "type_id",
    "disk_image_id",
    "catalog_id",
    "bmi_id",
)


def _bind_identity(state: dict[str, str], state_path: Path, *, tenant: str, api_address: str) -> None:
    """Reject a checkpoint recorded for another tenant or API."""
    recorded_tenant = state.get("tenant", "")
    recorded_api = state.get("api", "")
    has_resources = any(state.get(key) for key in _RESOURCE_KEYS)
    if has_resources and (not recorded_tenant or not recorded_api):
        raise RuntimeError(f"{state_path} has resource ids without a tenant and API identity")
    if recorded_tenant and recorded_tenant != tenant:
        raise RuntimeError(f"{state_path} belongs to tenant {recorded_tenant}, not {tenant}")
    if recorded_api and recorded_api != api_address:
        raise RuntimeError(f"{state_path} belongs to API {recorded_api}, not {api_address}")
    changed = False
    if state.get("tenant") != tenant:
        state["tenant"] = tenant
        changed = True
    if state.get("api") != api_address:
        state["api"] = api_address
        changed = True
    if changed:
        _save_state(state_path, state)


def create_proof(
    api: Api,
    *,
    tenant: str,
    api_address: str,
    disk_image_ref: str,
    template_name: str,
    state_path: Path,
) -> dict[str, str]:
    state = _load_state(state_path)
    _bind_identity(state, state_path, tenant=tenant, api_address=api_address)

    def remember(key: str, value: str) -> None:
        state[key] = value
        _save_state(state_path, state)

    network_id = state.get("vnet_id", "")
    if not network_id:
        network = api.call(
            f"{PUBLIC_API}.VirtualNetworks/Create",
            {"object": {"metadata": {"name": "bmaas-proof", "tenant": tenant}, "spec": {"ipv4_cidr": "10.100.0.0/16"}}},
        )
        network_id = _object_id(network, "VirtualNetworks/Create")
        remember("vnet_id", network_id)
    wait_for_state(
        api,
        f"{PUBLIC_API}.VirtualNetworks/Get",
        network_id,
        timeout_seconds=300,
        interval_seconds=5,
    )
    subnet_id = state.get("subnet_id", "")
    if not subnet_id and state.get(SUBNET_INTENT) == SUBNET_NAME:
        subnet_id = recover_subnet_id(api, state)
        if subnet_id:
            remember("subnet_id", subnet_id)
    if not subnet_id:
        # The intent is durable before the RPC. A retry can find the subnet if this
        # process stops after Create and before the id is saved.
        remember(SUBNET_INTENT, SUBNET_NAME)
        subnet = api.call(
            f"{PUBLIC_API}.Subnets/Create",
            {
                "object": {
                    "metadata": {"name": SUBNET_NAME, "tenant": tenant},
                    "spec": {"virtual_network": {"id": network_id}, "ipv4_cidr": "10.100.1.0/24"},
                }
            },
        )
        subnet_id = _object_id(subnet, "Subnets/Create")
        remember("subnet_id", subnet_id)
    if state.get(SUBNET_INTENT):
        state.pop(SUBNET_INTENT, None)
        _save_state(state_path, state)
    wait_for_state(
        api,
        f"{PUBLIC_API}.Subnets/Get",
        subnet_id,
        timeout_seconds=300,
        interval_seconds=5,
    )
    if not state.get("type_id"):
        instance_type = api.call(
            f"{PRIVATE_API}.BareMetalInstanceTypes/Create",
            {
                "object": {
                    "metadata": {"name": "bmaas-agentless-ci", "tenant": "shared"},
                    "spec": {
                        "hardware": {
                            "cpu": {"cores": 4, "architecture": "amd64", "threads_per_core": 2},
                            "memory": {"total_gb": 8},
                            "network_ports": [
                                {"name": FABRIC_INTERFACE, "role": "fabric", "type": "Ethernet", "speed": "10Gbps"}
                            ],
                        },
                        "host_label_selector": {"match_labels": {"osac.openshift.io/host-type": "agentless-ci"}},
                    },
                }
            },
        )
        remember("type_id", _object_id(instance_type, "BareMetalInstanceTypes/Create"))
        remember("type_name", _object_name(instance_type))
    if not state.get("disk_image_id"):
        disk_image = api.call(
            f"{PUBLIC_API}.DiskImages/Create",
            {
                "object": {
                    "metadata": {"name": "bmaas-proof-image", "tenant": tenant},
                    "spec": {
                        "source_type": "SOURCE_TYPE_REGISTRY",
                        "source_ref": disk_image_ref,
                        "guest_os_family": "GUEST_OS_FAMILY_LINUX",
                        "architecture": ["ARCHITECTURE_AMD64"],
                    },
                }
            },
        )
        remember("disk_image_id", _object_id(disk_image, "DiskImages/Create"))
        remember("disk_image_name", _object_name(disk_image))
    if not state.get("catalog_id"):
        catalog = api.call(
            f"{PUBLIC_API}.BareMetalInstanceCatalogItems/Create",
            {
                "object": {
                    "metadata": {"name": "bmaas-proof", "tenant": tenant},
                    "title": "BMaaS Agentless proof",
                    "description": "One virtual BMH on the Agentless fabric.",
                    "template": {"name": template_name, "shared": True},
                    "published": True,
                }
            },
        )
        remember("catalog_id", _object_id(catalog, "BareMetalInstanceCatalogItems/Create"))
        remember("catalog_name", _object_name(catalog))
    if not state.get("bmi_id"):
        bmi = api.call(
            f"{PUBLIC_API}.BareMetalInstances/Create",
            bmi_create_body(
                name="bmaas-proof",
                tenant=tenant,
                subnet_id=subnet_id,
                catalog_name=state.get("catalog_name", "bmaas-proof"),
                instance_type_name=state.get("type_name", "bmaas-agentless-ci"),
                disk_image_name=state.get("disk_image_name", "bmaas-proof-image"),
            ),
        )
        remember("bmi_id", _object_id(bmi, "BareMetalInstances/Create"))
    return state


def _poll_pause(deadline: float, interval_seconds: int) -> None:
    pause = min(interval_seconds, deadline - time.monotonic())
    if pause > 0:
        time.sleep(pause)


def wait_for_state(api: Api, service: str, resource_id: str, *, timeout_seconds: int, interval_seconds: int) -> None:
    deadline = time.monotonic() + timeout_seconds
    last = ""
    while time.monotonic() < deadline:
        remaining = deadline - time.monotonic()
        try:
            response = api.call(service, {"id": resource_id}, timeout=remaining)
        except (CallTimeout, GrpcError) as exc:
            if not _retryable_poll_error(exc):
                raise
            last = str(exc)
            _poll_pause(deadline, interval_seconds)
            continue
        if time.monotonic() >= deadline:
            break
        resource = response.get("object") or response
        last = state_of(resource)
        if is_ready(resource):
            return
        if is_failed(resource):
            raise RuntimeError(f"{service} {resource_id} entered {last}")
        _poll_pause(deadline, interval_seconds)
    raise TimeoutError(f"{service} {resource_id} did not become ready. Last state: {last}")


def wait_for_address(api: Api, bmi_id: str, *, timeout_seconds: int, interval_seconds: int) -> str:
    deadline = time.monotonic() + timeout_seconds
    last = ""
    while time.monotonic() < deadline:
        remaining = deadline - time.monotonic()
        try:
            response = api.call(f"{PUBLIC_API}.BareMetalInstances/Get", {"id": bmi_id}, timeout=remaining)
        except (CallTimeout, GrpcError) as exc:
            if not _retryable_poll_error(exc):
                raise
            last = str(exc)
            _poll_pause(deadline, interval_seconds)
            continue
        if time.monotonic() >= deadline:
            break
        resource = response.get("object") or response
        last = json.dumps(resource.get("status") or {})
        if is_failed(resource):
            raise RuntimeError(f"BMI {bmi_id} entered {state_of(resource)}. Last status: {last}")
        address = discovered_address(resource)
        if address and is_bmi_running(resource):
            return address
        _poll_pause(deadline, interval_seconds)
    raise TimeoutError(f"BMI {bmi_id} did not become running with an address. Last status: {last}")


def delete_proof(api: Api, state: dict[str, str], state_path: Path | None = None) -> bool:
    """Delete recorded resources. Return False when any deletion fails.

    Each id is removed from the state file as soon as that delete succeeds.
    A later failure must not leave an already-deleted id for the next retry
    to Get instead of Create. Ids whose delete failed stay in the file.
    """
    ok = True
    preserve_network = False
    if not state.get("subnet_id") and state.get(SUBNET_INTENT) == SUBNET_NAME:
        try:
            recovered = recover_subnet_id(api, state)
        except RuntimeError as exc:
            ok = False
            # The subnet may still exist. Deleting the network would drop the
            # only id a later lookup can use to find it.
            preserve_network = True
            print(f"ERROR: failed to reconcile the subnet intent: {exc}", file=sys.stderr)
            recovered = ""
        else:
            if recovered:
                state["subnet_id"] = recovered
                if state_path is not None:
                    _save_state(state_path, state)
    for service, key in (
        (f"{PUBLIC_API}.BareMetalInstances/Delete", "bmi_id"),
        (f"{PUBLIC_API}.BareMetalInstanceCatalogItems/Delete", "catalog_id"),
        (f"{PUBLIC_API}.DiskImages/Delete", "disk_image_id"),
        (f"{PRIVATE_API}.BareMetalInstanceTypes/Delete", "type_id"),
        (f"{PUBLIC_API}.Subnets/Delete", "subnet_id"),
        (f"{PUBLIC_API}.VirtualNetworks/Delete", "vnet_id"),
    ):
        if preserve_network and key == "vnet_id":
            continue
        resource_id = state.get(key, "")
        if not resource_id:
            continue
        try:
            api.call(service, {"id": resource_id})
        except RuntimeError as exc:
            # NotFound means an earlier attempt already removed it. Drop the id
            # so the next proof creates a new resource instead of reusing it.
            already_gone = isinstance(exc, GrpcError) and exc.code.lower().replace("_", "") == "notfound"
            if not already_gone:
                ok = False
                print(f"ERROR: failed to delete {key} {resource_id}: {exc}", file=sys.stderr)
                continue
        print(f"deleted {key} {resource_id}")
        state.pop(key, None)
        if key == "subnet_id":
            state.pop(SUBNET_INTENT, None)
        if state_path is not None:
            _save_state(state_path, state)
    if ok and not state.get("subnet_id"):
        state.pop(SUBNET_INTENT, None)
        if state_path is not None and state_path.is_file():
            _save_state(state_path, state)
    return ok


def _token(namespace: str) -> str:
    completed = subprocess.run(
        ["oc", "create", "token", "-n", namespace, "admin"],
        check=False,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0:
        raise RuntimeError((completed.stderr or completed.stdout).strip())
    token = completed.stdout.strip()
    if not token:
        raise RuntimeError("oc create token returned an empty token")
    return token


def ingress_ca_file(namespace: str) -> str:
    """Return a CA file for the fulfillment route, obtained through the kube API.

    The route certificate is not verified by disabling TLS. The CA is the
    route's own caCertificate when set, otherwise the cluster ingress CA.
    """
    route = subprocess.run(
        ["oc", "get", "route", "fulfillment-internal-api", "-n", namespace, "-o", "json"],
        check=False,
        capture_output=True,
        text=True,
    )
    if route.returncode != 0:
        raise RuntimeError((route.stderr or route.stdout).strip() or "fulfillment-internal-api route is not available")
    tls = (json.loads(route.stdout).get("spec") or {}).get("tls") or {}
    material = str(tls.get("caCertificate") or "").strip()
    if not material:
        secret = subprocess.run(
            [
                "oc",
                "get",
                "secret",
                "router-ca",
                "-n",
                "openshift-ingress-operator",
                "-o",
                r"jsonpath={.data.tls\.crt}",
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        if secret.returncode != 0 or not secret.stdout.strip():
            raise RuntimeError("the ingress CA is not available; refusing an unverified API connection")
        material = base64.b64decode(secret.stdout).decode()
    descriptor, name = tempfile.mkstemp(prefix="osac-ingress-ca-", suffix=".crt")
    os.close(descriptor)
    path = Path(name)
    path.write_text(material if material.endswith("\n") else material + "\n")
    path.chmod(0o600)
    return str(path)


def _api_address(namespace: str) -> str:
    completed = subprocess.run(
        ["oc", "get", "route", "fulfillment-internal-api", "-n", namespace, "-o", "jsonpath={.spec.host}"],
        check=False,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0 or not completed.stdout.strip():
        raise RuntimeError("fulfillment-internal-api route is not available")
    return completed.stdout.strip() + ":443"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--namespace", default=os.environ.get("OSAC_NAMESPACE") or "osac-e2e-ci")
    parser.add_argument("--tenant", default=None)
    parser.add_argument("--disk-image-ref", default=os.environ.get("BMI_DISK_IMAGE_REF", DEFAULT_DISK_IMAGE))
    parser.add_argument("--template", default=os.environ.get("OSAC_BMI_TEMPLATE", DEFAULT_TEMPLATE))
    parser.add_argument("--state-file", required=True)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--timeout-seconds", type=int, default=2700)
    parser.add_argument("--interval-seconds", type=int, default=20)
    args = parser.parse_args(argv)
    state_path = Path(args.state_file)
    if args.delete and not state_path.is_file():
        print(f"no proof state at {state_path}; nothing to delete")
        return 0

    loaded: dict[str, str] | None = None
    if args.delete:
        loaded = _load_state(state_path)
        if not any(loaded.get(key) for key in _RESOURCE_KEYS):
            state_path.unlink()
            print(f"no proof resources in {state_path}; removed the checkpoint")
            return 0

    # Creation uses the namespace when no tenant was given. Deletion uses the
    # tenant stored in the checkpoint, so a later shell without OSAC_TENANT can
    # still remove the resources. An explicit tenant that does not match is rejected.
    env_tenant = os.environ.get("OSAC_TENANT") or ""
    if not args.tenant:
        if env_tenant:
            args.tenant = env_tenant
        elif loaded and loaded.get("tenant"):
            args.tenant = loaded["tenant"]
        else:
            args.tenant = args.namespace

    api = Api(
        address=_api_address(args.namespace),
        token=_token(args.namespace),
        ca_file=ingress_ca_file(args.namespace),
    )
    if args.delete:
        assert loaded is not None
        state = loaded
        _bind_identity(state, state_path, tenant=args.tenant, api_address=api.address)
        if not delete_proof(api, state, state_path):
            return 1
        state_path.unlink()
        return 0

    state = create_proof(
        api,
        tenant=args.tenant,
        api_address=api.address,
        disk_image_ref=args.disk_image_ref,
        template_name=args.template,
        state_path=state_path,
    )
    address = wait_for_address(
        api,
        state["bmi_id"],
        timeout_seconds=args.timeout_seconds,
        interval_seconds=args.interval_seconds,
    )
    state["address"] = address
    _save_state(state_path, state)
    print(f"BMI {state['bmi_id']} is Ready at {address}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
