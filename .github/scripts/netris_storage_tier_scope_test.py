#!/usr/bin/env python3
"""Keeps the VAST storage tier out of the regular VMaaS suite.

setup-storage used to publish OSAC_STORAGE_TIER=vast-nfs into .env.infra. run-tests
loads .env.infra as well, so every VM of the regular VMaaS suite booted from VAST
NFS: a 20 GiB copy each through the appliance, on the disk the SNO's etcd shares.
The CNV controllers lost their leases 14-18 times and the boot disks never
imported (OSAC-8073, run 48310673102). setup-storage publishes the VAST tiers under
their own names, and only test-vmaas-storage maps them onto OSAC_STORAGE_TIER.

Run: python3 -I .github/scripts/netris_storage_tier_scope_test.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SETUP = ROOT / "infra/netris/roles/setup_osac_storage/tasks/main.yml"
MAKEFILE = ROOT / "Makefile"


def target(name: str) -> str:
    text = MAKEFILE.read_text()
    match = re.search(rf"^{re.escape(name)}:.*?(?=^\S)", text, re.M | re.S)
    assert match, f"no {name} target"
    return match.group(0)


class StorageTierScopeTest(unittest.TestCase):
    def test_setup_storage_does_not_publish_the_shared_tier(self) -> None:
        lines = [line for line in SETUP.read_text().splitlines() if line.strip().startswith("line:")]
        for line in lines:
            self.assertNotIn("OSAC_STORAGE_TIER=", line, "run-tests would put every VM on VAST")
            self.assertNotIn("OSAC_STORAGE_BLOCK_TIER=", line)
        self.assertTrue(any("OSAC_VAST_NFS_TIER=" in line for line in lines))

    def test_only_the_storage_suite_maps_the_vast_tier(self) -> None:
        self.assertIn('OSAC_STORAGE_TIER="$${OSAC_VAST_NFS_TIER:?', target("test-vmaas-storage"))
        self.assertNotIn("OSAC_VAST_NFS_TIER", target("test-vmaas"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
