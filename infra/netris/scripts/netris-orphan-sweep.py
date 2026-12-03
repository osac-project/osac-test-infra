#!/usr/bin/env python3
"""Delete OSAC-owned Netris objects left behind by a previous OSAC install.

OSAC creates its tenant VPCs, subnets, NAT gateways and the lab ExternalIPPool
allocation in the Netris controller, not on the OCP cluster. ``destroy-ocp``
therefore leaves them behind, and a later install fails to create the same
ExternalIPPool CIDR with "Please choose a non-overlapping IP prefix".

This removes only objects whose names use the OSAC prefixes. It never touches
the system objects (Default), the management VPC (ocp-sno, bm-provisioning) or
anything whose name does not match. Safe to run repeatedly.
"""

from __future__ import annotations

import argparse
import configparser
import http.cookiejar
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
from typing import Any

OSAC_PREFIXES = ("osac-natgw-", "osac-sn-", "osac-vn-", "osac-pool-", "osac-eip-")
PROTECTED_NAMES = {"Default", "ocp-sno", "bm-provisioning"}


def netris_controller_url() -> str:
    """Return the Netris controller URL from the host's K3s service."""
    env = dict(os.environ)
    # The playbook exports the OCP kubeconfig, which no longer exists after
    # destroy-ocp reset the cluster. The Netris controller is the host's K3s.
    env["KUBECONFIG"] = os.environ.get("NETRIS_K3S_KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")
    port = subprocess.check_output(
        [
            "kubectl",
            "get",
            "svc",
            "traefik",
            "-n",
            "kube-system",
            "-o",
            'jsonpath={.spec.ports[?(@.name=="web")].nodePort}',
        ],
        env=env,
        text=True,
    ).strip()
    if not port:
        raise SystemExit("Could not discover the Netris controller NodePort")
    return f"http://localhost:{port}"


class Client:
    def __init__(self, url: str, password: str) -> None:
        self.url = url.rstrip("/")
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))
        self.request("POST", "/api/auth", {"user": "netris", "password": password, "auth_scheme_id": 1})

    def request(self, method: str, path: str, body: Any | None = None) -> Any:
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.url + path, data=data, method=method)
        if body is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with self.opener.open(request, timeout=30) as response:
                payload = response.read()
        except urllib.error.HTTPError as error:
            raise SystemExit(f"{method} {path} failed: HTTP {error.code} {error.read()[:200]!r}") from error
        return json.loads(payload or b"{}")

    def items(self, path: str) -> list[dict[str, Any]]:
        result = self.request("GET", path)
        data = result.get("data")
        if not isinstance(data, list):
            raise SystemExit(f"GET {path} returned no data list")
        return data


def is_osac(name: str) -> bool:
    return bool(name) and name not in PROTECTED_NAMES and name.startswith(OSAC_PREFIXES)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", default="config", help="netris backend config (INI) with netris_password")
    parser.add_argument("--controller-url", default="", help="override the discovered Netris controller URL")
    parser.add_argument("--dry-run", action="store_true", help="list what would be deleted")
    parser.add_argument(
        "--preserve-external-ip-pool",
        action="store_true",
        help="keep osac-pool-* (the lab ExternalIPPool) for a test reset",
    )
    args = parser.parse_args()

    # The config file is optional: the inventory documents NETRIS_PASSWORD as its
    # fallback, so a missing file (or a file without [default]) is not an error.
    config = configparser.ConfigParser()
    config.read(args.config)
    password = ""
    if config.has_section("default"):
        password = config["default"].get("netris_password", "")
    password = password or os.environ.get("NETRIS_PASSWORD", "")
    if not password:
        raise SystemExit(f"No netris_password in {args.config} or NETRIS_PASSWORD")

    client = Client(args.controller_url or netris_controller_url(), password)

    # Delete in dependency order: NAT -> vnet -> IPAM subnet -> allocation -> VPC.
    steps = [
        ("/api/v2/nat", "/api/v2/nat/{id}"),
        ("/api/v2/vnet", "/api/v2/vnet/{id}"),
        ("/api/v2/ipam/subnets", "/api/v2/ipam/subnet/{id}"),
        ("/api/v2/ipam", "/api/v2/ipam/allocation/{id}"),
    ]
    deleted = 0

    def delete(delete_path: str, item: dict[str, Any]) -> None:
        nonlocal deleted
        name = str(item.get("name", ""))
        identifier = item.get("id")
        if identifier is None or not is_osac(name):
            return
        if args.preserve_external_ip_pool and name.startswith("osac-pool-"):
            return
        print(f"{'would delete' if args.dry_run else 'delete'} {delete_path.format(id=identifier)} ({name})")
        if not args.dry_run:
            client.request("DELETE", delete_path.format(id=identifier))
        deleted += 1

    for list_path, delete_path in steps:
        for item in client.items(list_path):
            delete(delete_path, item)

    # A VPC also owns an allocation that the global IPAM list does not show;
    # it is visible only through filterByVpc. Remove it before the VPC, or the
    # VPC delete fails with 400 (allocation still attached).
    for vpc in client.items("/api/v2/vpc"):
        if not is_osac(str(vpc.get("name", ""))):
            continue
        vpc_id = vpc.get("id")
        if vpc_id is None:
            continue
        for allocation in client.items(f"/api/v2/ipam?filterByVpc={vpc_id}"):
            delete("/api/v2/ipam/allocation/{id}", allocation)
        delete("/api/v2/vpc/{id}", vpc)

    print(f"Netris OSAC orphan sweep: {deleted} object(s){' (dry run)' if args.dry_run else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
