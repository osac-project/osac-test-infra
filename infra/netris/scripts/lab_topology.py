#!/usr/bin/env python3
"""Validate how many devices a Netris lab is built from, and their size.

    LAB_SPINES=1 LAB_LEAVES=1 lab_topology.py [--deploy-suite S] [--test-suite S]

Each count has its own environment variable: LAB_SPINES, LAB_LEAVES,
LAB_GENERAL_SOFTGATES, LAB_SNAT_SOFTGATES, LAB_SERVERS and LAB_OOB. So does each
size: LAB_<VM>_MEMORY_GB and LAB_<VM>_VCPU, for SWITCH, SOFTGATE, OCP and HOST.
An unset or empty one keeps its value from netris-lab/topology-defaults.json.
This file is the only place with the rules. The Netris workflows run it before
they rent a server and the Makefile runs it before it changes the host. It
prints the resulting topology, or every broken rule and exits 1. Only the
standard library: the CI orchestrator runs it.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from collections.abc import Mapping
from pathlib import Path

DEFAULTS_FILE = Path(__file__).resolve().parent.parent / "netris-lab" / "topology-defaults.json"

# (allowed values, why). README "Lab topology" repeats this table.
LIMITS: dict[str, tuple[range | tuple[int, ...], str]] = {
    "spines": (range(1, 3), "a leaf has room for the uplinks of two spines (swp49, swp50); swp51 belongs to the ISP"),
    "leaves": ((1, 2, 4), "a server uses a pair of leaves, or the only leaf"),
    "general_softgates": (range(1, 4), "general softgates carry DNAT and ExternalIPs"),
    "snat_softgates": (range(1, 4), "snat softgates carry all SNAT, which the OCP node needs to pull images"),
    "servers": (range(1, 17), "server 0 is the OCP node; host names and addresses are defined up to 16"),
    "oob": ((0, 1), "1 adds the out-of-band leaf switches, 0 leaves them out"),
    "switch_memory_gb": (range(2, 17), "each Cumulus switch"),
    "softgate_memory_gb": (range(2, 17), "each softgate"),
    "ocp_memory_gb": (range(32, 129), "the OCP node, with OSAC and the VMs of the VMaaS tests"),
    "host_memory_gb": (range(4, 33), "each bare metal host; the BMI type gets the same size"),
    "switch_vcpu": (range(1, 9), "each Cumulus switch"),
    "softgate_vcpu": (range(1, 9), "each softgate"),
    "ocp_vcpu": (range(8, 65), "the OCP node, with OSAC and the VMs of the VMaaS tests"),
    "host_vcpu": (range(2, 17), "each bare metal host; the BMI type gets the same size"),
}
MAX_SOFTGATES = 4  # one ISP port each, on the four lanes of swp51 of ns-leaf-0

# Servers a suite needs, the OCP node included.
SUITE_SERVERS: dict[str, tuple[int, str]] = {
    "vmaas": (1, "its VMs run on the OCP node"),
    "vmaas-sanity": (1, "its VMs run on the OCP node"),
    "vmaas-sanity-regression": (1, "its VMs run on the OCP node"),
    "stretched": (2, "one bare metal host"),
    "bmaas-sanity": (4, "three tests can run at once, each on its own bare metal host"),
    "bmaas-sanity-regression": (4, "the sanity tests hold three bare metal hosts at once"),
    "bmaas": (4, "its networking tests hold three bare metal hosts at once"),
    "caas": (2, "one cluster worker"),
    "caas-sanity": (4, "two clusters at once, one of them scales to two workers"),
    "caas-sanity-regression": (6, "three clusters at once hold up to five bare metal hosts"),
    "caas_vm_networking": (1, "its VMs run on the OCP node"),
    "maas": (3, "two cluster workers"),
    "full": (4, "it runs the CaaS and BMaaS suites, on up to three hosts"),
}


def load_defaults() -> dict[str, int]:
    return json.loads(DEFAULTS_FILE.read_text(encoding="utf-8"))


def variable(key: str) -> str:
    return f"LAB_{key.upper()}"


def read(environ: Mapping[str, str]) -> tuple[dict[str, int], list[str]]:
    """The topology the environment asks for, and the values that are not numbers."""
    topology, errors = load_defaults(), []
    for key in topology:
        value = environ.get(variable(key), "").strip()
        if value.isascii() and value.isdigit():
            topology[key] = int(value)
        elif value:
            errors.append(f"{variable(key)}={value}: not a number")
    return topology, errors


def check(topology: dict[str, int], deploy_suite: str = "", test_suite: str = "") -> list[str]:
    """Every rule the topology breaks."""
    errors = []
    for key, (allowed, why) in LIMITS.items():
        if topology[key] not in allowed:
            choices = f"{allowed[0]}-{allowed[-1]}" if len(allowed) > 4 else ", ".join(map(str, allowed))
            errors.append(f"{variable(key)}={topology[key]}: must be one of {choices} ({why})")
    softgates = topology["general_softgates"] + topology["snat_softgates"]
    if softgates > MAX_SOFTGATES:
        errors.append(f"{softgates} softgates: at most {MAX_SOFTGATES} in total, one ISP port each")
    pairs = max(topology["leaves"] // 2, 1)
    if topology["servers"] % pairs:
        errors.append(
            f"LAB_SERVERS={topology['servers']} with LAB_LEAVES={topology['leaves']}: "
            f"the servers must divide evenly over the {pairs} leaf pairs"
        )
    # A test suite can need fewer hosts than its deploy suite (bmaas-sanity on bmaas).
    suite = test_suite if test_suite in SUITE_SERVERS else deploy_suite
    if suite in SUITE_SERVERS and topology["servers"] < SUITE_SERVERS[suite][0]:
        needed, why = SUITE_SERVERS[suite]
        errors.append(
            f"LAB_SERVERS={topology['servers']}: suite {suite} needs at least {needed} ({why}, plus the OCP node)"
        )
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate the Netris lab topology.")
    parser.add_argument("--deploy-suite", default="")
    parser.add_argument("--test-suite", default="")
    args = parser.parse_args(argv)
    topology, errors = read(os.environ)
    errors = errors or check(topology, args.deploy_suite, args.test_suite)
    if errors:
        print("Invalid Netris lab topology:", *(f"  - {error}" for error in errors), sep="\n", file=sys.stderr)
        return 1
    if args.deploy_suite in ("caas", "maas"):  # the Makefile has their default host size
        for key in ("host_memory_gb", "host_vcpu"):
            if not os.environ.get(variable(key), "").strip():
                del topology[key]
    print("Netris lab topology:", " ".join(f"{variable(key)}={value}" for key, value in topology.items()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
