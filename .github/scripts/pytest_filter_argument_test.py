"""A pytest -k expression with spaces reaches pytest as one argument, in every workflow that takes a test filter.

`-k "a or b"` is one argument. Built as the string `-k a or b` and expanded unquoted it is four words: pytest reads
`or` and `b` as paths, and the run of 2026-12-20 (five VMaaS full installs of about 40 minutes) collected nothing and
exited with code 5. The filter is an array in every workflow, as the marker already was.
Run: python3 -I .github/scripts/pytest_filter_argument_test.py
"""

from __future__ import annotations

import re
import subprocess
import sys
import textwrap
import unittest
from pathlib import Path

GITHUB = Path(__file__).resolve().parents[1]
# FILTER_ARGS=(), the `if` that fills it, and the line that hands it to pytest
BUILD = re.compile(r"^( *)FILTER_ARGS=\(\)\n(?:.*\n)*?\1fi\n", re.M)
# the line that starts the real pytest command, after the filter is built (comments start with #)
PYTEST_LINE = re.compile(r"^[ \t]+pytest\b[^\n]*$", re.M)
QUOTED_ARRAY = '"${FILTER_ARGS[@]}"'
STRING_FORM = re.compile(r'FILTER_ARGS="|\$\{FILTER_ARGS\}|(?<!")\$\{FILTER_ARGS\[@\]\}')


def workflows() -> list[Path]:
    return sorted(
        p for p in (GITHUB / "workflows").glob("*.yml") if "FILTER_ARGS" in p.read_text()
    )


class FilterArgument(unittest.TestCase):
    def test_the_workflows_that_take_a_filter_are_found(self) -> None:
        names = {p.name for p in workflows()}
        self.assertTrue(
            {"e2e-vmaas-full-install.yml", "e2e-vmaas.yml", "e2e-caas-full-install.yml", "e2e-bmaas-full-install.yml"} <= names,
            names,
        )

    def test_no_workflow_builds_the_filter_as_a_string_or_expands_it_unquoted(self) -> None:
        for path in workflows():
            self.assertIsNone(STRING_FORM.search(path.read_text()), f"{path.name} builds FILTER_ARGS as a string")

    def test_a_compound_filter_is_one_argument_after_the_flag(self) -> None:
        for path in workflows():
            text = path.read_text()
            builds = list(BUILD.finditer(text))
            self.assertTrue(builds, path.name)
            for build in builds:
                snippet = textwrap.dedent(build.group(0))
                script = (
                    "set -eu\n"
                    'pytest() { for a in "$@"; do printf "<%s>" "$a"; done; }\n'
                    + snippet
                    + 'pytest tests/e2e/ "${FILTER_ARGS[@]}"\n'
                )
                shown = subprocess.run(
                    ["bash", "-c", script],
                    env={"TEST_FILTER": "test_a or test_b and not test_c", "PATH": "/usr/bin:/bin"},
                    capture_output=True, text=True, check=True,
                ).stdout
                self.assertEqual(shown, "<tests/e2e/><-k><test_a or test_b and not test_c>", path.name)
                empty = subprocess.run(
                    ["bash", "-c", script], env={"TEST_FILTER": "", "PATH": "/usr/bin:/bin"},
                    capture_output=True, text=True, check=True,
                ).stdout
                self.assertEqual(empty, "<tests/e2e/>", "no filter: nothing is added")

    def test_the_real_pytest_call_after_each_build_receives_the_quoted_array(self) -> None:
        for path in workflows():
            text = path.read_text()
            for build in BUILD.finditer(text):
                call = PYTEST_LINE.search(text, build.end())
                self.assertIsNotNone(call, f"{path.name}: no pytest call after the filter is built")
                self.assertIn(QUOTED_ARRAY, call.group(0), f"{path.name}: pytest is not given {QUOTED_ARRAY}")

    def test_the_string_form_is_what_the_check_rejects(self) -> None:
        self.assertIsNotNone(STRING_FORM.search('FILTER_ARGS="-k ${TEST_FILTER}"'))
        self.assertIsNotNone(STRING_FORM.search("pytest ${TEST_ARGS} ${FILTER_ARGS} --junitxml"))
        self.assertIsNotNone(STRING_FORM.search("pytest ${TEST_ARGS} ${FILTER_ARGS[@]} --junitxml"))
        self.assertIsNone(STRING_FORM.search('pytest ${TEST_ARGS} "${FILTER_ARGS[@]}" --junitxml'))


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
