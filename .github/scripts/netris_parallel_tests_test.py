#!/usr/bin/env python3
"""How many pytest workers the Netris make targets start.

Run: python3 -I .github/scripts/netris_parallel_tests_test.py
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def workers(target: str) -> list[int]:
    """The -n value of every pytest command of the make target."""
    recipe = subprocess.run(["make", "-n", target], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return [int(count) for count in re.findall(r"uv run pytest .*? -n (\d+) ", recipe)]


class WorkersTest(unittest.TestCase):
    def test_sanity_runs_one_worker_per_bare_metal_host(self) -> None:
        # Three of its tests hold a host, and the Netris lab has three.
        self.assertEqual(workers("test-bmaas-sanity"), [3])

    def test_networking_stays_serial(self) -> None:
        # One ordered module that holds all three hosts at once.
        self.assertEqual(workers("test-bmaas"), [0])


if __name__ == "__main__":
    unittest.main()
