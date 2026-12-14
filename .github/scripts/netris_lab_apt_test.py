#!/usr/bin/env python3
"""Guards the lab's apt installs against the lock race that failed every Netris
lab on 2026-12-08.

cloud-init's package install and apt-daily timers take /var/lib/apt/lists/lock
right after first boot, and with the mirror fallback in place they can hold it
for minutes. The ISP server's FRR install retried 20 times into that lock and
every lab failed at "Deploy Netris lab" (runs 48113601990, 48113683336).

Two properties keep it from coming back:
  * apt is told to wait for the lock itself (DPkg::Lock::Timeout), instead of
    relying on the play's retries to outlast the holder;
  * the timers that take the lock on a fresh guest are stopped and disabled
    before the install.

Run: python3 -I .github/scripts/netris_lab_apt_test.py
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ISP = ROOT / "infra/netris/netris-lab/roles/connectivity/tasks/isp_server.yml"


class NetrisLabAptTest(unittest.TestCase):
    def setUp(self) -> None:
        self.text = ISP.read_text()
        # Comments above the task discuss apt-get, and the pkill that stops the
        # boot-time update matches on its command line; only real invocations count.
        self.lines = [line for line in self.text.splitlines() if not line.strip().startswith("#")]

    def apt_offset(self) -> int:
        """Position of the first real apt-get, in the comment-free line list."""
        return next(i for i, line in enumerate(self.lines) if line.strip().startswith("apt-get "))

    def test_every_apt_get_waits_for_the_lock(self) -> None:
        apt_lines = [
            line.strip()
            for line in self.lines
            if line.strip().startswith("apt-get ") and ("install" in line or "update" in line)
        ]
        self.assertTrue(apt_lines, "no apt-get invocation found; did the FRR task move?")
        for line in apt_lines:
            self.assertIn(
                "DPkg::Lock::Timeout", line, f"apt-get without a lock timeout fails the whole lab on contention: {line}"
            )

    def test_lock_taking_timers_are_stopped_first(self) -> None:
        for unit in ("apt-daily.service", "apt-daily-upgrade.service", "unattended-upgrades.service"):
            self.assertIn(unit, self.text, f"{unit} must be stopped before the install")
        # and the timers must not come back mid-install
        self.assertIn("apt-daily.timer", self.text)
        self.assertIn("apt-daily-upgrade.timer", self.text)

    def test_the_stop_is_before_the_first_apt_get(self) -> None:
        stop = next(i for i, line in enumerate(self.lines) if "apt-daily.service" in line)
        self.assertLess(stop, self.apt_offset(), "the timers are stopped after apt runs, which races again")


if __name__ == "__main__":
    unittest.main(verbosity=2)
