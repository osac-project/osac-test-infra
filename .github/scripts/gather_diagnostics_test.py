#!/usr/bin/env python3
"""Guards for the diagnostics that explain two OSAC-8073 failures.

Both failures were diagnosable only by argument, because the gather did not
collect the evidence:

  * the fulfillment pods restarted after liveness probe failures, and nothing
    captured the cluster resolver (openshift-dns) or a timed DNS lookup from a
    pod, which is where the probe's own resolution happens;
  * the golden build died waiting on the appliance (NO_NFS_EXPORT) and nothing
    captured the appliance's journal or the host firewall, the two places its
    reason lives.

These assertions keep those artifacts in the bundle. They check structure, not
content, so they are cheap enough for the script-tests job.

Run: python3 -I .github/scripts/gather_diagnostics_test.py
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
MGMT_GATHER = ROOT / "infra/netris/roles/gather-mgmt-cluster/tasks/main.yml"
LAB_GATHER = ROOT / "scripts/gather-osac-logs.sh"


class GatherDiagnosticsTest(unittest.TestCase):
    def test_management_gather_includes_the_cluster_resolver(self) -> None:
        text = MGMT_GATHER.read_text()
        self.assertIn("openshift-dns'", text, "openshift-dns must be inspected: the restarts were probe/DNS shaped")
        self.assertIn("openshift-dns-operator'", text)

    def test_management_gather_takes_a_timed_dns_probe(self) -> None:
        plays = yaml.safe_load(MGMT_GATHER.read_text())
        names = [task.get("name", "") for task in plays if isinstance(task, dict)]
        self.assertTrue(
            any("DNS resolution probe" in name for name in names),
            "no timed DNS probe task: a probe failure cannot be told apart from a slow resolver",
        )
        text = MGMT_GATHER.read_text()
        for needle in ("dns-probe.txt", "_grpc_config.localhost", "elapsed_ms", "getent hosts"):
            self.assertIn(needle, text)

    def test_lab_gather_captures_the_appliance_and_its_reason(self) -> None:
        text = LAB_GATHER.read_text()
        # Without it, a deploy that never reaches READY is unexplained.
        self.assertIn("appliance-journal.txt", text)
        self.assertIn("OSAC_STORAGE_SSH_HOST", text)
        self.assertIn("appliance-log-inventory.txt", text)

    def test_appliance_capture_survives_a_failed_deploy(self) -> None:
        """A failed deploy-storage leaves no .env.infra -- the very case we collect."""
        text = LAB_GATHER.read_text()
        ssh_section = text[text.index("The appliance itself") :]
        self.assertIn("OSAC_STORAGE_SSH_HOST:=", ssh_section, "no fallback: the capture needs .env.infra, which a failed deploy has none of")
        self.assertIn("OSAC_STORAGE_SSH_IDENTITY:=", ssh_section)
        self.assertIn("192.168.16.60", ssh_section)

    def test_lab_gather_captures_the_host_firewall(self) -> None:
        text = LAB_GATHER.read_text()
        for needle in ("host-firewall-direct.txt", "host-nft-ruleset.txt", "firewall-cmd --direct --get-all-rules"):
            self.assertIn(needle, text, "the host firewall is edited during deploy-storage and must be captured")


if __name__ == "__main__":
    unittest.main(verbosity=2)
