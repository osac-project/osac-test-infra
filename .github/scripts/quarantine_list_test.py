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
# The teams that may own a quarantined test: the working groups of the organization, by team name (as in CODEOWNERS and
# the review requests). A new team is added here in the pull request that needs it. Only this test checks it: osac's gate
# reads the owner as text, because a list it refused would quarantine nothing.
OWNERS = frozenset(
    {
        "wg-architecture",
        "wg-bmaas",
        "wg-caas",
        "wg-connectivity",
        "wg-core",
        "wg-e2e",
        "wg-enclave",
        "wg-infra",
        "wg-maas",
        "wg-metering",
        "wg-qe",
        "wg-soln-eng",
        "wg-storage",
        "wg-ui",
        "wg-vmaas",
    }
)


class StrictLoader(yaml.SafeLoader):
    """A safe loader that refuses a key repeated in one mapping: PyYAML keeps the last one without a word, so
    `test: narrow` followed by `test: "*"` would quarantine every spec of the suite. osac's gate refuses such a list too.

    Every original mapping is checked once, merge sources included (`<<: {..}`, `<<: [{..}, {..}]`, `<<: *anchor`), and
    before PyYAML flattens it: flattening moves the merged pairs into the using mapping, and those must never be taken
    for explicit keys (an explicit key may override a merged one)."""

    MERGE = "tag:yaml.org,2002:merge"

    def _check_keys(self, node, validated):  # type: ignore[no-untyped-def]
        if node in validated:
            return
        validated.add(node)
        seen: set = set()
        merged = False
        for key_node, value_node in node.value:
            if key_node.tag == self.MERGE:
                # One merge key per mapping, with a sequence for several sources: PyYAML would merge a second one too,
                # and the later source would silently replace the earlier.
                if merged:
                    raise yaml.YAMLError("the merge key << appears twice in one mapping")
                merged = True
                sources = value_node.value if isinstance(value_node, yaml.SequenceNode) else [value_node]
                for source in sources:
                    if isinstance(source, yaml.MappingNode):
                        self._check_keys(source, validated)
                continue
            key = self.construct_object(key_node, deep=True)
            if key in seen:
                raise yaml.YAMLError(f"the key {key!r} appears twice in one mapping")
            seen.add(key)

    def construct_mapping(self, node, deep=False):  # type: ignore[no-untyped-def]
        self._check_keys(node, self.__dict__.setdefault("_validated_nodes", set()))
        return super().construct_mapping(node, deep)


def load(text: str) -> object:
    return yaml.load(text, Loader=StrictLoader)  # noqa: S506 (a SafeLoader subclass)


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
        if str(item["owner"]) not in OWNERS:
            found.append(f"{where} owner {item['owner']!r} is not a working group team: one of {', '.join(sorted(OWNERS))}")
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
    return {"suite": "e2e", "test": "tests/e2e/a.py::test_x", "ticket": "OSAC-1", "owner": "wg-core", "since": "2026-12-01", **changes}


class QuarantineList(unittest.TestCase):
    def test_the_checked_in_list_is_valid(self) -> None:
        self.assertEqual(problems(load(LIST.read_text())), [])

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
            "owner": ({"version": 1, "tests": [entry(owner="Metering")]}, "not a working group team"),
            "owner team": ({"version": 1, "tests": [entry(owner="team-fulfillment")]}, "not a working group team"),
            "unknown": ({"version": 1, "tests": [entry(extra=1)]}, "unknown keys"),
            "repeat": ({"version": 1, "tests": [entry(), entry()]}, "repeats"),
        }
        for name, (document, expected) in cases.items():
            with self.subTest(name):
                self.assertTrue(any(expected in line for line in problems(document, today)), problems(document, today))

    def test_every_working_group_team_is_an_owner_and_only_by_its_team_name(self) -> None:
        for owner in sorted(OWNERS):
            with self.subTest(owner):
                self.assertTrue(owner.startswith("wg-"))
                self.assertEqual(problems({"version": 1, "tests": [entry(owner=owner)]}), [])
        for owner in ("vmaas", "WG-VMAAS", "wg-vmaas ", "metering", "wg-leads", ""):
            with self.subTest(owner):
                self.assertNotEqual(problems({"version": 1, "tests": [entry(owner=owner or "x")]}), [])

    def test_the_owner_of_every_group_of_the_quarantine_dashboard_can_be_written(self) -> None:
        """The dashboard (monitoring/.../autopilot-quarantine.json) counts the entries by the working group of the owner:
        bmaas, vmaas, core, maas, networking, storage, caas, metering and infra. networking is the wg-connectivity team."""
        teams = {f"wg-{group}" for group in ("bmaas", "vmaas", "core", "maas", "connectivity", "storage", "caas", "metering", "infra")}
        self.assertEqual(teams - OWNERS, set())

    def test_a_repeated_key_is_refused(self) -> None:
        text = "version: 1\ntests:\n  - suite: e2e\n    test: narrow\n    test: '*'\n"
        with self.assertRaises(yaml.YAMLError):
            load(text)

    def test_a_merge_key_is_accepted_and_an_explicit_key_overrides_it(self) -> None:
        text = (
            "version: 1\nbase: &b {suite: e2e, ticket: OSAC-1, owner: a, since: 2026-12-01}\ntests:\n"
            "  - {<<: *b, test: x}\n  - {<<: *b, test: y, owner: override}\n"
        )
        tests = load(text)["tests"]
        self.assertEqual([(t["test"], t["owner"]) for t in tests], [("x", "a"), ("y", "override")])

    def test_a_repeated_key_inside_a_merge_source_is_refused(self) -> None:
        for tests in (
            "  - {<<: {test: narrow, test: '*'}, suite: e2e}\n",
            "  - {<<: [{owner: a}, {owner: b, owner: c}], suite: e2e}\n",
            "  - {<<: &x {test: narrow, test: '*'}, suite: e2e}\n  - {<<: *x, suite: e2e2}\n",
            "  - {<<: {<<: {test: narrow, test: '*'}}, suite: e2e}\n",
        ):
            with self.subTest(tests), self.assertRaises(yaml.YAMLError):
                load("version: 1\ntests:\n" + tests)

    def test_a_second_merge_key_in_one_mapping_is_refused(self) -> None:
        text = "version: 1\ntests:\n  - <<: {test: narrow, suite: e2e}\n    <<: {test: '*'}\n"
        with self.assertRaises(yaml.YAMLError):
            load(text)
        one_key = "version: 1\nbase: &b {test: narrow}\ntests:\n  - <<: [*b, {suite: e2e}]\n    test: '*'\n"
        self.assertEqual(load(one_key)["tests"][0], {"test": "*", "suite": "e2e"})

    def test_a_merge_source_that_merges_another_and_is_reused_with_overrides_is_accepted(self) -> None:
        text = (
            "version: 1\nbase: &a {suite: e2e, ticket: OSAC-1, owner: x, since: 2026-12-01}\n"
            "middle: &b {<<: *a, owner: y}\ntests:\n  - {<<: *b, test: p}\n  - {<<: *b, owner: z, test: q}\n"
            # Sources of a sequence that do not share a key: which of two conflicting sources wins depends on the PyYAML version.
            "  - {<<: [*a, {reason: ra}], test: r}\n  - {<<: [*b, {reason: rb}], test: s}\n"
        )
        tests = load(text)["tests"]
        self.assertEqual([(t["test"], t["owner"]) for t in tests], [("p", "y"), ("q", "z"), ("r", "x"), ("s", "y")])

    def test_a_repeated_explicit_key_next_to_a_merge_key_is_still_refused(self) -> None:
        text = "base: &b {suite: e2e}\ntests:\n  - {<<: *b, test: x, test: y}\n"
        with self.assertRaises(yaml.YAMLError):
            load(text)

    def test_an_impossible_date_is_refused(self) -> None:
        text = "version: 1\ntests:\n  - {suite: e2e, test: a, ticket: OSAC-1, owner: t, since: 2026-13-01}\n"
        with self.assertRaises((yaml.YAMLError, ValueError)):
            load(text)

    def test_the_suite_ids_osac_uses_are_accepted(self) -> None:
        for suite in ("go-unit:fulfillment-service", "go-unit:osac-metering/adapters", "it-caas", "it-osac-operator", "e2e"):
            with self.subTest(suite):
                self.assertEqual(problems({"version": 1, "tests": [entry(suite=suite)]}), [])


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
