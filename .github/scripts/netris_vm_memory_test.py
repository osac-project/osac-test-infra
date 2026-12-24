#!/usr/bin/env python3
"""Tests for infra/netris/scripts/vm_memory.py, the peak memory recorder of the lab VMs."""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "infra/netris/scripts/vm_memory.py"
MIB = 1024  # virsh reports KiB


def domain(name: str, maximum: int, available: int | None = None, usable: int | None = None, at: int = 0) -> str:
    """One VM of `virsh domstats --balloon`; at is when the guest last reported (0: not given)."""
    lines = [f"Domain: '{name}'", f"  balloon.maximum={maximum * MIB}"]
    if available is not None:
        # unused leaves out the page cache, which the guest can hand out again.
        lines += [f"  balloon.unused={10 * MIB}", f"  balloon.available={available * MIB}"]
        lines += [f"  balloon.usable={usable * MIB}"]
    if at:
        lines += [f"  balloon.last-update={at}"]
    return "\n".join(lines) + "\n"


class RecorderTest(unittest.TestCase):
    def record(self, *samples: str) -> tuple[list[list[str]], str]:
        """Run the recorder over these `virsh domstats` outputs; its table rows and the virsh calls."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for number, sample in enumerate(samples):
                (root / f"sample-{number}").write_text(sample, encoding="utf-8")
            virsh = root / "virsh"
            virsh.write_text(
                f"""#!/bin/sh
echo "$*" >> {root}/calls
[ "$2" = broken ] && exit 1
[ "$1" = domstats ] || exit 0
n=$(cat {root}/n 2>/dev/null || echo 0); echo $((n + 1)) > {root}/n
[ -s {root}/sample-$n ] && cat {root}/sample-$n || exit 1
""",
                encoding="utf-8",
            )
            virsh.chmod(virsh.stat().st_mode | stat.S_IXUSR)
            out = root / "peaks.tsv"
            for _ in range(2):  # a restarted recorder keeps the peaks it had
                half = str(len(samples) // 2 or 1)
                subprocess.run(
                    [sys.executable, "-I", str(SCRIPT), str(out), "--interval", "0", "--samples", half],
                    check=True,
                    env={"PATH": f"{root}:{os.environ['PATH']}"},
                )
            rows = [line.split("\t") for line in out.read_text(encoding="utf-8").splitlines()]
            return rows, (root / "calls").read_text(encoding="utf-8")

    def test_keeps_the_highest_use_of_each_vm(self) -> None:
        rows, _ = self.record(
            domain("leaf", 8192, 7900, 5900) + domain("ocp", 65536, 64000, 40000),
            domain("leaf", 8192, 7900, 4900) + domain("ocp", 65536, 64000, 30000),
            domain("leaf", 8192, 7900, 6900) + domain("ocp", 65536, 64000, 50000),
            domain("leaf", 8192, 7900, 5000),  # ocp is off: its peak stays
        )
        self.assertEqual(rows[0][:4], ["vm", "configured_mib", "peak_used_mib", "guest_total_mib"])
        self.assertEqual([row[4] for row in rows], ["reports", "4", "3"])
        self.assertEqual(
            [row[:4] for row in rows[1:]], [["leaf", "8192", "3000", "7900"], ["ocp", "65536", "34000", "64000"]]
        )

    def test_a_vm_without_guest_figures_is_listed_as_unknown(self) -> None:
        rows, _ = self.record(domain("ztp", 8192), domain("ztp", 8192))
        self.assertEqual(rows[1][:4], ["ztp", "8192", "-", "-"])

    def test_a_failing_vm_does_not_hide_the_others(self) -> None:
        both = domain("broken", 4096, 3900, 2900) + domain("leaf", 8192, 7900, 5900)
        rows, _ = self.record(both, both)
        self.assertEqual([(row[0], row[2]) for row in rows[1:]], [("broken", "1000"), ("leaf", "2000")])

    def test_peaks_are_compared_as_numbers(self) -> None:
        rows, _ = self.record(domain("leaf", 8192, 7900, 7000), domain("leaf", 8192, 7900, 4900))
        self.assertEqual(rows[1][2], "3000")

    def test_a_resized_vm_starts_over(self) -> None:
        rows, _ = self.record(domain("ocp", 8192, 7900, 1000), domain("ocp", 65536, 64000, 62000))
        self.assertEqual(rows[1][:5], ["ocp", "65536", "2000", "64000", "1"])

    def test_a_guest_that_stopped_reporting_is_not_counted_again(self) -> None:
        first, second = (domain("leaf", 8192, 7900, 5900, at=at) for at in (100, 130))
        rows, _ = self.record(first, first, first, second)  # restarted between the second and the third
        self.assertEqual(rows[1][4], "2")

    def test_a_failed_sample_does_not_end_the_recording(self) -> None:
        rows, _ = self.record("", domain("leaf", 8192, 7900, 5900))
        self.assertEqual(rows[1][2], "2000")

    def test_asks_each_guest_for_fresh_figures(self) -> None:
        _, calls = self.record(domain("leaf", 8192), domain("leaf", 8192, 7900, 5900))
        self.assertIn("dommemstat leaf --period 10 --live", calls)


if __name__ == "__main__":
    unittest.main()
