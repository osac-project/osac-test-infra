#!/usr/bin/env python3
"""Delete OSAC-owned objects left on the lab VAST appliance by a previous install.

OSAC's tenant onboarding creates VAST tenants, VIP pools, logins, view policies,
views, quotas and block volumes on the appliance. OSAC removes them only when a
tenant or backend is deleted through OSAC; ``destroy-ocp`` deletes the cluster
instead, so they stay on the appliance. A new install registers a new backend
and gives each tenant a new UID, so every reset adds another set of managers,
roles and views, and the old VM-disk data is never reclaimed.

This removes only objects that follow OSAC's naming: tenants that own an
``lp-<tenant>`` local provider, an ``osac-<tenant>-vippool`` pool or an
``/osac-<tenant>-`` view, and the ``osac-``/``osac-csi-`` objects. It never
touches the ``default`` tenant or the lab's own objects (``lab`` tenant,
``lab-pool``, ``lab-policy``, ``/lab-storage``, the root view). Safe to run
repeatedly. It deletes tenant data: point it only at the lab appliance.
"""

from __future__ import annotations

import argparse
import base64
import json
import ssl
import sys
import time
import urllib.error
import urllib.request
from typing import Any

PROTECTED_TENANTS = {"default", "lab"}
PROTECTED_POOLS = {"lab-pool"}
PROTECTED_POLICIES = {"default", "lab-policy", "s3_default_policy"}
PROTECTED_VIEW_PATHS = {"/", "/lab-storage"}
LOCAL_PROVIDER_PREFIX = "lp-"
VIP_POOL_SUFFIX = "-vippool"


class Client:
    def __init__(self, host: str, user: str, password: str) -> None:
        self.base = f"https://{host}/api/latest"
        token = base64.b64encode(f"{user}:{password}".encode()).decode()
        self.auth = f"Basic {token}"
        # The lab appliance uses a self-signed certificate.
        self.context = ssl.create_default_context()
        self.context.check_hostname = False
        self.context.verify_mode = ssl.CERT_NONE

    def request(self, method: str, path: str, body: Any | None = None) -> Any:
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.base + path, data=data, method=method)
        request.add_header("Authorization", self.auth)
        if body is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, context=self.context, timeout=60) as response:
                payload = response.read()
        except urllib.error.HTTPError as error:
            if method == "DELETE" and error.code == 404:
                return {}
            raise RuntimeError(f"{method} {path} failed: HTTP {error.code} {error.read()[:300]!r}") from error
        return json.loads(payload) if payload.strip() else {}

    def exists(self, path: str) -> bool:
        try:
            self.request("GET", path)
        except RuntimeError as error:
            if "HTTP 404" in str(error):
                return False
            raise
        return True

    def items(self, path: str) -> list[dict[str, Any]]:
        result = self.request("GET", path)
        if isinstance(result, dict):
            result = result.get("results", [])
        if not isinstance(result, list):
            raise RuntimeError(f"GET {path} returned no list")
        return result


def osac_tenant_ids(client: Client) -> dict[int, str]:
    """Return {id: name} for the tenants OSAC onboarded."""
    names: set[str] = set()
    for provider in client.items("/localproviders/"):
        name = str(provider.get("name", ""))
        if name.startswith(LOCAL_PROVIDER_PREFIX):
            names.add(name[len(LOCAL_PROVIDER_PREFIX) :])
    for pool in client.items("/vippools/"):
        name = str(pool.get("name", ""))
        if name.startswith("osac-") and name.endswith(VIP_POOL_SUFFIX):
            names.add(name[len("osac-") : -len(VIP_POOL_SUFFIX)])
    tenants = {int(t["id"]): str(t["name"]) for t in client.items("/tenants/")}
    view_tenants = {int(v["tenant_id"]) for v in client.items("/views/") if str(v.get("path", "")).startswith("/osac-")}
    return {
        tenant_id: name
        for tenant_id, name in tenants.items()
        if name not in PROTECTED_TENANTS and (name in names or tenant_id in view_tenants)
    }


def delete_tenant(client: Client, tenant_id: int, path: str, attempts: int = 6, task_timeout: int = 600) -> bool:
    """Delete a tenant and return True once it is gone.

    A force delete starts an asynchronous VAST task (``force_delete_tenant``)
    and the tenant stays visible until it completes. A delete issued right
    after its views and pools were removed does not always start a task, so
    retry until the tenant is really gone.
    """
    for _ in range(attempts):
        try:
            response = client.request("DELETE", path)
        except RuntimeError as error:
            print(f"  tenant delete refused, retrying: {error}", file=sys.stderr)
            response = {}
        task = response.get("async_task") if isinstance(response, dict) else None
        if task and task.get("id") is not None:
            deadline = time.monotonic() + task_timeout
            while time.monotonic() < deadline:
                state = str(client.request("GET", f"/vtasks/{task['id']}/").get("state", ""))
                if state in {"COMPLETED", "FAILED"}:
                    break
                time.sleep(5)
        for _ in range(6):
            if not client.exists(f"/tenants/{tenant_id}/"):
                return True
            time.sleep(5)
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host", required=True, help="VAST management address of the lab appliance")
    parser.add_argument("--user", default="admin")
    parser.add_argument("--password", required=True)
    parser.add_argument("--dry-run", action="store_true", help="list what would be deleted")
    args = parser.parse_args()

    client = Client(args.host, args.user, args.password)
    tenants = osac_tenant_ids(client)
    deleted = 0
    errors: list[str] = []

    def delete(path: str, label: str) -> None:
        nonlocal deleted
        print(f"{'would delete' if args.dry_run else 'delete'} {path} ({label})")
        deleted += 1
        if args.dry_run:
            return
        try:
            client.request("DELETE", path)
        except RuntimeError as error:
            errors.append(str(error))

    views = [
        v
        for v in client.items("/views/")
        if int(v.get("tenant_id") or 0) in tenants and str(v.get("path", "")) not in PROTECTED_VIEW_PATHS
    ]
    view_ids = {int(v["id"]) for v in views}

    # Delete in dependency order. Block volumes live in a view's subsystem, and
    # quotas sit on view paths, so both go before the views; views go deepest
    # first; the tenant goes last, before its local provider.
    for volume in client.items("/volumes/"):
        if int(volume.get("view_id") or 0) in view_ids:
            delete(f"/volumes/{volume['id']}/", str(volume.get("name")))

    for quota in client.items("/quotas/"):
        if int(quota.get("tenant_id") or 0) in tenants or str(quota.get("path", "")).startswith("/osac-"):
            delete(f"/quotas/{quota['id']}/", str(quota.get("path")))

    for view in sorted(views, key=lambda v: str(v["path"]).count("/"), reverse=True):
        delete(f"/views/{view['id']}/", str(view["path"]))

    for policy in client.items("/viewpolicies/"):
        name = str(policy.get("name", ""))
        if name not in PROTECTED_POLICIES and int(policy.get("tenant_id") or 0) in tenants:
            delete(f"/viewpolicies/{policy['id']}/", name)

    for policy in client.items("/qospolicies/"):
        if int(policy.get("tenant_id") or 0) in tenants:
            delete(f"/qospolicies/{policy['id']}/", str(policy.get("name")))

    for manager in client.items("/managers/"):
        username = str(manager.get("username", ""))
        if username.startswith("osac-"):
            delete(f"/managers/{manager['id']}/", username)

    for role in client.items("/roles/"):
        name = str(role.get("name", ""))
        if name.startswith("osac-csi-"):
            delete(f"/roles/{role['id']}/", name)

    for pool in client.items("/vippools/"):
        name = str(pool.get("name", ""))
        if name not in PROTECTED_POOLS and name.startswith("osac-") and name.endswith(VIP_POOL_SUFFIX):
            delete(f"/vippools/{pool['id']}/", name)

    gone: set[str] = set()
    for tenant_id, name in sorted(tenants.items()):
        path = f"/tenants/{tenant_id}/?force_remove=true"
        print(f"{'would delete' if args.dry_run else 'delete'} {path} ({name})")
        deleted += 1
        if args.dry_run:
            continue
        if delete_tenant(client, tenant_id, path):
            gone.add(name)
        else:
            errors.append(f"tenant {name} ({tenant_id}) still exists after the delete")

    # A local provider can only go once its tenant is gone (VAST answers 409
    # while the tenant exists). That also covers a provider left behind by an
    # earlier, interrupted sweep, whose tenant no longer exists.
    remaining = {str(t["name"]) for t in client.items("/tenants/")}
    for provider in client.items("/localproviders/"):
        name = str(provider.get("name", ""))
        if not name.startswith(LOCAL_PROVIDER_PREFIX):
            continue
        tenant = name[len(LOCAL_PROVIDER_PREFIX) :]
        if tenant in PROTECTED_TENANTS:
            continue
        if tenant in gone or tenant not in remaining or (args.dry_run and tenant in tenants.values()):
            delete(f"/localproviders/{provider['id']}/", name)

    print(f"VAST OSAC orphan sweep: {deleted} object(s){' (dry run)' if args.dry_run else ''}")
    for error in errors:
        print(f"ERROR: {error}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
