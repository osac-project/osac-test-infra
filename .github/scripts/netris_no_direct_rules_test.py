#!/usr/bin/env python3
"""Keeps firewalld direct rules out of the Netris backend.

On an nftables-backend firewalld, the first runtime direct rule flushes every
built-in iptables table (firewall/core/fw_direct.py: add_rule schedules
flush_direct_backends while no direct rule exists yet), and once any exists, a
reload does the same. deploy-infra puts the lab's MASQUERADE for its public
ranges in iptables, so that flush cut the ISP server, and every fabric host
behind it, off the internet: in OSAC-8073 the storage endpoint's isolation
rules were direct rules, and the SNO's DNS died minutes into deploy-storage.

Host rules go in iptables; direct rules may only be removed (a cleanup of
earlier deploys), never added.

Run: python3 -I .github/scripts/netris_no_direct_rules_test.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NETRIS = ROOT / "infra/netris"
ADDS = re.compile(r"--direct\s+--(add-rule|add-chain|add-passthrough|passthrough)\b")
ISOLATION = NETRIS / "roles/lab_vast_storage/tasks/tenant_isolation.yml"


def sources() -> list[Path]:
    paths: list[Path] = []
    for pattern in ("**/*.yml", "**/*.yaml", "**/*.sh", "**/*.j2", "**/Makefile"):
        paths.extend(p for p in NETRIS.glob(pattern) if "vendor" not in p.parts)
    return paths


class NoDirectRulesTest(unittest.TestCase):
    def test_nothing_adds_a_direct_rule(self) -> None:
        offenders = [
            f"{path.relative_to(ROOT)}:{n}"
            for path in sources()
            for n, line in enumerate(path.read_text(errors="replace").splitlines(), 1)
            if ADDS.search(line) and not line.lstrip().startswith("#")
        ]
        self.assertEqual(offenders, [], "a firewalld direct rule flushes the lab's iptables masquerade")

    def test_isolation_uses_iptables(self) -> None:
        text = ISOLATION.read_text()
        self.assertIn('iptables -A "$chain" -j DROP', text)
        self.assertIn("iptables -t nat -C POSTROUTING", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
