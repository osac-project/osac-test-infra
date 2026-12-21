"""Requested E2E selection recorded in GitHub's job-start Inputs block."""

from __future__ import annotations

import json
import re
import sqlite3
from contextlib import closing

import ci_observe_phases as phases

INPUT_FIELDS = ("test-suite", "test-paths", "test-marker", "test-filter")
ANSI_RE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
STAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\S+ ")
CORE_SUITES = {"vmaas", "caas", "bmaas"}


def parse_inputs(text: str) -> dict[str, str | None] | None:
    """Return whitelisted selection inputs, or None for incomplete evidence.

    Only the startup preamble is eligible. A closed Inputs group in a
    bounded prefix remains usable when the rest of the job log is truncated.
    """
    values = {}
    inside = False
    selected_field = False
    for raw in text[: 64 * 1024].splitlines():
        line = STAMP_RE.sub("", ANSI_RE.sub("", raw))
        if line.strip().startswith("##[group]"):
            if inside or line.strip().startswith("##[group]Run "):
                return None
            inside = line.strip().removeprefix("##[group]").strip() == "Inputs"
            continue
        if not inside:
            continue
        if line.strip() == "##[endgroup]":
            required = {"test-suite", "test-marker", "test-filter"}
            if not required.issubset(values) or not (values["test-suite"] or values.get("test-paths")):
                return None
            return {name.replace("-", "_"): values.get(name) for name in INPUT_FIELDS}
        field = re.fullmatch(r"  ([a-zA-Z0-9_-]+): ?(.*)", line)
        if not field:
            if selected_field:
                return None
            continue
        name, value = field.groups()
        selected_field = name in INPUT_FIELDS
        if selected_field:
            if (
                name in values
                or len(value.encode("utf-8")) > 1024
                or "***" in value
                or any(not char.isprintable() for char in value)
            ):
                return None
            values[name] = value
    return None


def selection_label(row: dict, suite: str) -> str:
    """Label captured selection first, then recorded intent for the same attempt."""
    for field in ("captured_selections", "requested_selections"):
        labels = {
            _label(item, requested=field == "requested_selections")
            for item in row.get(field, []) if item["suite"] == suite
        } - {""}
        if labels:
            return next(iter(labels)) if len(labels) == 1 else "Multiple selections"
    return "Unknown selection"


def _label(selection: dict, *, requested: bool) -> str:
    marker = (selection.get("test_marker") or "").strip()
    paths = (selection.get("test_paths") or "").strip()
    suite = (selection.get("test_suite") or "").strip()
    keyword_filter = (selection.get("test_filter") or "").strip()
    if paths not in ("", "none", "unknown", "-") or any(path.endswith(".py") for path in suite.split()):
        return "Selected tests"
    if keyword_filter and (requested or keyword_filter not in ("none", "unknown", "-")):
        return "Selected tests"
    if marker in ("unknown", "-"):
        marker = ""
    if suite in ("", "none", "unknown", "-") and marker in ("", "none"):
        return ""
    terms = set(marker.split(" or "))
    if {"sanity", "regression"} <= terms:
        return "Sanity + regression + serial" if "serial" in terms else "Sanity + regression"
    if marker in ("", "none"):
        for term, label in (("sanity", "Sanity"), ("regression", "Regression"), ("serial", "Serial tests")):
            if re.search(rf"/{term}(/|$)", suite):
                return label
        return "Suite-wide"
    return {
        "sanity": "Sanity", "regression": "Regression", "serial": "Serial tests",
        "not requires_caas and not requires_bmaas": "Excludes CaaS/BMaaS",
    }.get(marker, marker)


def ensure_table(conn: sqlite3.Connection) -> None:
    conn.execute("""
        CREATE TABLE IF NOT EXISTS requested_selections (
            repo TEXT NOT NULL, run_id TEXT NOT NULL, suite TEXT NOT NULL,
            attempt TEXT NOT NULL, job_id TEXT NOT NULL,
            state TEXT NOT NULL, inputs_json TEXT,
            checked_at TEXT NOT NULL, created_at TEXT NOT NULL,
            PRIMARY KEY (repo, run_id, suite, attempt)
        )
    """)
    conn.commit()


def read_selections(db_path: str, rows: list[dict]) -> str:
    """Attach cached intent for the listed jobs' current attempts; return a missing-data note.

    Each row supplies internal _selection_jobs (workflow and attempt pairs).
    Captured selection remains separate and authoritative for execution metadata.
    """
    targets = {}
    for row in rows:
        row["requested_selections"] = []
        jobs = json.loads(row.pop("_selection_jobs"))
        attempts = {}
        for job in jobs:
            suite = phases.suite_key(job["workflow"])
            if suite in CORE_SUITES:
                attempts[suite] = max(attempts.get(suite, 0), int(job["attempt"]))
        for suite, attempt in attempts.items():
            targets[(row["repo"], str(row["run_id"]), suite, str(attempt))] = row
        if "_captured_selections" in row:
            row["captured_selections"] = json.loads(row.pop("_captured_selections"))
    if not targets:
        return ""
    repos = sorted({key[0] for key in targets})
    run_ids = sorted({key[1] for key in targets})
    repo_params = ",".join("?" for _ in repos)
    run_params = ",".join("?" for _ in run_ids)
    try:
        with closing(sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5)) as conn:
            conn.row_factory = sqlite3.Row
            cached = conn.execute(
                "SELECT * FROM requested_selections WHERE state = 'recorded'"
                f" AND repo IN ({repo_params}) AND run_id IN ({run_params}) ORDER BY suite",
                [*repos, *run_ids],
            ).fetchall()
    except sqlite3.Error:
        return "requested selection cache is unreadable or has not been populated; missing selection is unknown"
    for entry in cached:
        key = (entry["repo"], entry["run_id"], entry["suite"], entry["attempt"])
        if key not in targets:
            continue
        targets[key]["requested_selections"].append(
            {
                "suite": entry["suite"],
                "run_attempt": entry["attempt"],
                "job_id": entry["job_id"],
                "source": "github-job-inputs",
                **json.loads(entry["inputs_json"]),
            }
        )
    return ""
