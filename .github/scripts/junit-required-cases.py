#!/usr/bin/env python3
"""Enforce required test cases in a pytest JUnit report.

A scheduled full-install run can be silently empty: a suite's discovery
hook can skip or deselect its selected cases -- including when its own
discovery reads fail -- so pytest exits 0 and the test step reports
PASSED without having tested anything. Skipped cases are then invisible
in every green-run channel: the failure-summary grep matches only
error/panic/fatal patterns, AI diagnosis and Slack fire only on failure,
and a deselected case leaves no JUnit entry at all.

This gate reads the fresh JUnit report instead:

  * every test case whose classname matches a required pattern must be
    recorded as passed -- a <skipped>, <failure> or <error> case fails
    the gate with its reason;
  * every pattern must match at least one case -- a suite that was
    deselected, not collected, or lost its tests leaves no matching
    entry, which fails the gate.

Inputs (environment):
  JUNIT_PATH              path to the pytest --junitxml report
  REQUIRED_TEST_PATTERNS  regex patterns over JUnit classnames,
                          separated by commas or newlines
  GITHUB_STEP_SUMMARY     optional; when set, a per-case status table is
                          appended so even manual (ungated) runs show
                          their required-case trail on the run page

Exit code 0 only when every required case passed; a missing or
unparsable report, an invalid pattern, or any violation above exits 1
with one line per violation.

Run directly:
  JUNIT_PATH=... REQUIRED_TEST_PATTERNS='tests\\.e2e\\.storage\\.regression' \
    python3 .github/scripts/junit-required-cases.py

Stdlib only, consistent with the other .github/scripts helpers.
"""
from __future__ import annotations

import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

_NON_PASSED_TAGS = ("failure", "error", "skipped")


class Violation(Exception):
    """One reason the gate fails. Message is user-facing; keep it secret-free."""


def parse_patterns(raw: str) -> list[str]:
    """Split the comma/newline-separated pattern list, dropping empties."""
    return [chunk.strip() for chunk in re.split(r"[,\n]", raw or "") if chunk.strip()]


def case_status(case: ET.Element) -> tuple[str, str]:
    """(status, reason) of one <testcase>: passed, skipped, failure or error.

    Pytest records a clean pass as a <testcase> with no result child; the
    reason is the child's message attribute, falling back to its text.
    """
    for tag in _NON_PASSED_TAGS:
        element = case.find(tag)
        if element is not None:
            reason = element.get("message") or (element.text or "").strip() or tag
            return tag, reason.strip()
    return "passed", ""


def load_cases(junit_path: Path) -> list[tuple[str, str, str, str]]:
    """Every (classname, name, status, reason) in the report.

    Raises Violation for a missing or unparsable report: the gate cannot
    confirm required cases ran, so it must fail, not guess.
    """
    if not junit_path.is_file():
        raise Violation(f"JUnit report not found at {junit_path} -- the test step produced no report")
    try:
        root = ET.parse(junit_path).getroot()
    except ET.ParseError as exc:
        raise Violation(f"junit.xml at {junit_path} failed to parse: {exc}") from exc
    cases = []
    for case in root.iter("testcase"):
        classname = case.get("classname", "")
        name = case.get("name", "")
        status, reason = case_status(case)
        cases.append((classname, name, status, reason))
    return cases


def compile_patterns(patterns: list[str]) -> list[tuple[str, re.Pattern[str]]]:
    """Compile each pattern, failing loudly on a misconfigured regex."""
    compiled = []
    for raw in patterns:
        try:
            compiled.append((raw, re.compile(raw)))
        except re.error as exc:
            raise Violation(f"invalid required test pattern {raw!r}: {exc}") from exc
    return compiled


def summary_table(pattern: str, cases: list[tuple[str, str, str, str]]) -> str:
    """The run-page table for one pattern: every matching case, pass or not."""
    lines = [
        f"### Required test cases — `{pattern}`",
        "",
        "| Test case | Status | Reason |",
        "|---|---|---|",
    ]
    for classname, name, status, reason in cases:
        full_name = f"{classname}::{name}" if classname else name
        reason_text = reason.replace("\n", " ") if reason else "—"
        lines.append(f"| `{full_name}` | {status} | {reason_text} |")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:  # noqa: ARG001 - env-driven
    junit_path = Path(os.environ.get("JUNIT_PATH", ""))
    raw_patterns = os.environ.get("REQUIRED_TEST_PATTERNS", "")
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "")

    try:
        patterns = compile_patterns(parse_patterns(raw_patterns))
        if not patterns:
            raise Violation("REQUIRED_TEST_PATTERNS is empty -- nothing to enforce")
        cases = load_cases(junit_path)
    except Violation as exc:
        print(f"::error::{exc}")
        return 1

    exit_code = 0
    for raw, compiled in patterns:
        matching = [case for case in cases if compiled.search(case[0]) or compiled.search(case[1])]
        if not matching:
            print(
                f"::error::required test pattern `{raw}` matched no test case in "
                f"{junit_path} -- the suite was deselected, not collected, or its tests are gone"
            )
            exit_code = 1
            continue
        for classname, name, status, reason in matching:
            if status == "passed":
                print(f"required case `{classname}::{name}` passed")
            else:
                print(f"::error::required case `{classname}::{name}` did not pass: {status} ({reason})")
                exit_code = 1
        if summary_path:
            with open(summary_path, "a", encoding="utf-8") as handle:
                handle.write(summary_table(raw, matching) + "\n\n")

    if exit_code == 0:
        print(f"All required test cases passed ({len(patterns)} pattern(s) checked).")
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
