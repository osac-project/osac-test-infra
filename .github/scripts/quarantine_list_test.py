"""Checks of quarantine/quarantine.yml, the list of flaky OSAC tests that osac's CI fetches from this repository.

osac's gate (.github/scripts/quarantine_gate.py in that repository) refuses a list that does not validate and then
quarantines nothing, so a mistake here silently turns the quarantine off. This test is the same schema, run on every
pull request that changes the list. Run: python3 -I .github/scripts/quarantine_list_test.py
"""

from __future__ import annotations

import datetime
import re
import sys
import unittest
from pathlib import Path

import yaml

LIST = Path(__file__).resolve().parents[2] / "quarantine" / "quarantine.yml"
REQUIRED = ("suite", "test", "ticket", "owner", "since")
SUITE = re.compile(r"^(go-unit:[A-Za-z0-9_./-]+|it-[a-z-]+|e2e)$")
TICKET = re.compile(r"^OSAC-\d+$")


def problems(document: object, today: datetime.date | None = None) -> list[str]:
    """Everything wrong with a loaded list; empty when it is valid."""
    today = today or datetime.date.today()
    if not isinstance(document, dict) or document.get("version") != 1:
        return ["the list must be a mapping with `version: 1`"]
    tests = document.get("tests") or []
    if not isinstance(tests, list):
        return ["`tests` must be a list"]
    found: list[str] = []
    seen: set[tuple[str, str]] = set()
    for index, item in enumerate(tests, 1):
        where = f"tests[{index}]"
        if not isinstance(item, dict):
            found.append(f"{where} must be a mapping")
            continue
        unknown = set(item) - {*REQUIRED, "reason"}
        if unknown:
            found.append(f"{where} has unknown keys: {', '.join(sorted(unknown))}")
        missing = [key for key in REQUIRED if not item.get(key)]
        if missing:
            found.append(f"{where} is missing: {', '.join(missing)}")
            continue
        if not SUITE.match(str(item["suite"])):
            found.append(f"{where} suite {item['suite']!r} is not go-unit:<dir>, it-<suite> or e2e")
        if not TICKET.match(str(item["ticket"])):
            found.append(f"{where} ticket must look like OSAC-1234, got {item['ticket']!r}")
        since = item["since"]
        if isinstance(since, str):
            try:
                since = datetime.date.fromisoformat(since)
            except ValueError:
                since = None
        if not isinstance(since, datetime.date):
            found.append(f"{where} since must be a YYYY-MM-DD date")
        elif since > today:
            found.append(f"{where} since is in the future")
        key = (str(item["suite"]), str(item["test"]))
        if key in seen:
            found.append(f"{where} repeats suite {key[0]!r} test {key[1]!r}")
        seen.add(key)
    return found


def entry(**changes: object) -> dict:
    return {"suite": "e2e", "test": "tests/e2e/a.py::test_x", "ticket": "OSAC-1", "owner": "team-a", "since": "2026-12-01", **changes}


class QuarantineList(unittest.TestCase):
    def test_the_checked_in_list_is_valid(self) -> None:
        self.assertEqual(problems(yaml.safe_load(LIST.read_text())), [])

    def test_a_good_entry_passes(self) -> None:
        self.assertEqual(problems({"version": 1, "tests": [entry(reason="flaky")]}), [])
        self.assertEqual(problems({"version": 1, "tests": []}), [])

    def test_each_mistake_is_found(self) -> None:
        today = datetime.date(2026, 12, 17)
        cases = {
            "version": ({"version": 2, "tests": []}, "version: 1"),
            "list": ({"version": 1, "tests": "x"}, "must be a list"),
            "missing": ({"version": 1, "tests": [{"suite": "e2e"}]}, "missing"),
            "ticket": ({"version": 1, "tests": [entry(ticket="1234")]}, "OSAC-1234"),
            "suite": ({"version": 1, "tests": [entry(suite="caas")]}, "suite"),
            "date": ({"version": 1, "tests": [entry(since="12/01/2026")]}, "YYYY-MM-DD"),
            "future": ({"version": 1, "tests": [entry(since="2027-01-01")]}, "future"),
            "unknown": ({"version": 1, "tests": [entry(extra=1)]}, "unknown keys"),
            "repeat": ({"version": 1, "tests": [entry(), entry()]}, "repeats"),
        }
        for name, (document, expected) in cases.items():
            with self.subTest(name):
                self.assertTrue(any(expected in line for line in problems(document, today)), problems(document, today))

    def test_the_suite_ids_osac_uses_are_accepted(self) -> None:
        for suite in ("go-unit:fulfillment-service", "go-unit:osac-metering/adapters", "it-caas", "it-osac-operator", "e2e"):
            with self.subTest(suite):
                self.assertEqual(problems({"version": 1, "tests": [entry(suite=suite)]}), [])


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
