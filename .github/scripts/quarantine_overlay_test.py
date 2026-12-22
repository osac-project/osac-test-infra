"""Whatever copies the tests of osac into a checkout of this repository brings the quarantine gate along.

osac's E2E tests (tests/e2e/core/quarantine.py) quarantine a listed test only when .github/scripts/quarantine_gate.py of
osac is next to them. The full-install workflows overlay `tests/` of osac onto their own checkout: with `tests/` alone the
gate is missing, a listed test that fails fails the run, and nothing says why (the scheduled VMaaS run of 2026-12-19).

Every file of .github that copies `tests/` of the osac clone must widen the sparse checkout to the scripts directory and
copy the script, only when the clone has it (an older release branch may not). A new workflow that copies the tests is
found here by its text, so it cannot forget the script. Run: python3 -I .github/scripts/quarantine_overlay_test.py
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

GITHUB = Path(__file__).resolve().parents[1]
COPY_TESTS = re.compile(r'^\s*cp -r "\$OSAC_CLONE_DIR/tests" \./tests\s*$', re.M)
SPARSE = re.compile(r"sparse-checkout set (?P<dirs>[^\n]+)")
GATE_COPY = re.compile(
    r'if \[ -f "\$OSAC_CLONE_DIR/\.github/scripts/quarantine_gate\.py" \]; then\s+'
    r"mkdir -p \.github/scripts\s+"
    r'cp "\$OSAC_CLONE_DIR/\.github/scripts/quarantine_gate\.py" \.github/scripts/quarantine_gate\.py\s+fi'
)


def overlays() -> list[Path]:
    return sorted(
        path
        for path in GITHUB.rglob("*.yml")
        if "scripts" not in path.relative_to(GITHUB).parts[:1] and COPY_TESTS.search(path.read_text())
    )


class QuarantineOverlay(unittest.TestCase):
    def test_the_five_places_that_copy_the_tests_are_found(self) -> None:
        names = {str(path.relative_to(GITHUB)) for path in overlays()}
        self.assertEqual(
            names,
            {
                "workflows/e2e-vmaas-full-install.yml",
                "workflows/e2e-caas-full-install.yml",
                "workflows/e2e-bmaas-full-install.yml",
                "workflows/e2e-full-regression.yml",
                "actions/pick-release-line-refs/action.yml",
            },
        )

    def test_each_widens_the_sparse_checkout_to_the_scripts(self) -> None:
        for path in overlays():
            text = path.read_text()
            found = [m["dirs"].split() for m in SPARSE.finditer(text)]
            self.assertTrue(found, path)
            for dirs in found:
                self.assertIn(".github/scripts", dirs, f"{path.name} would not have the script in its clone")
                self.assertIn("tests", dirs, path.name)

    def test_each_copies_the_gate_after_the_tests_and_only_when_the_clone_has_it(self) -> None:
        for path in overlays():
            text = path.read_text()
            copy = COPY_TESTS.search(text)
            gate = GATE_COPY.search(text, copy.end())
            self.assertIsNotNone(gate, f"{path.name} copies tests/ and not quarantine_gate.py")
            self.assertEqual(text[copy.end() : gate.start()].strip().count("cp "), 0, "the gate follows the tests")

    def test_a_copy_that_forgets_the_gate_is_found(self) -> None:
        forgetful = 'cp -r "$OSAC_CLONE_DIR/tests" ./tests\necho done\n'
        self.assertIsNotNone(COPY_TESTS.search(forgetful))
        self.assertIsNone(GATE_COPY.search(forgetful, COPY_TESTS.search(forgetful).end()))


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
