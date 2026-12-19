"""The quarantine trends of ci-observe: how each quarantined test has been doing, and can it leave the list.

GET /api/ci-observe/quarantine reads the quarantine list of this repository (quarantine/quarantine.yml, main) and, for
each entry, the runs of that test that trends.db stores (the raw per-test rows of ci_observe_trends.py). The tests keep
running while they are quarantined, so every run is a data point: a pass, or a failure the quarantine let through.

What counts, and why it is honest:

- A quarantined E2E test is run as an expected failure. ci_observe_trends.py (reader version 5) stores its failure as a
  failed run and its pass as a pass. A run read by an older reader holds only the passes of such a test, so for an
  entry of the `e2e` suite only runs read by version 5 or later are counted, and the others are named in
  ``runs_not_counted``: a pass rate that shows 100% because the failures were dropped is the one number that must not
  be shown here.
- A quarantined Go integration spec (`it-*`) was always stored as it ran, so every run counts.
- `go-unit:*` suites are not stored by ci-observe at all: those entries are shown as not tracked, never as "no data".

The verdict is a stated rule, not a judgement: an entry is ``ready`` to leave the list when it ran at least ``min_runs``
times in the last ``quiet_days`` days and never failed in them. Both numbers are parameters of the request.

Everything degrades to a note in a 200 (an unreadable list, a missing store), the way ci_observe_history.py does.
"""

from __future__ import annotations

import datetime as dt
import os
import re
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ci_observe_phases as phases  # noqa: E402

LIST_URL = os.getenv(
    "CI_OBSERVE_QUARANTINE_URL",
    "https://raw.githubusercontent.com/osac-project/osac-test-infra/main/quarantine/quarantine.yml",
)
LIST_TTL_SECONDS = 300.0
LIST_RETRY_SECONDS = 60.0  # after a failed read, nothing is fetched again for this long
FETCH_TIMEOUT_SECONDS = 10.0
MAX_LIST_BYTES = 256 * 1024
RESULT_TTL_SECONDS = 60.0

DEFAULT_MIN_RUNS = 20
DEFAULT_QUIET_DAYS = 14
MAX_DAYS = 30
WINDOWS = (3, 7, 14, 30)
# Runs on or for the main branch: the scheduled runs, pushes and the merge queue. A pull request run says less.
MAIN_TRIGGERS = frozenset({"scheduled", "push", "merge_queue"})
# The first reader version that stores the failure of a quarantined E2E test (ci_observe_trends.PARSED_CURRENT_FROM).
E2E_READER_VERSION = 5
SOURCE = (
    "quarantine/quarantine.yml of osac-test-infra (main), and trends.db: the raw per-test rows written by "
    "ci_observe_trends.py"
)

# The osac gate's rules for naming a Ginkgo spec (osac .github/scripts/quarantine_gate.py): "[It] <text> [labels]".
LABELS_SUFFIX = re.compile(r"\s*\[[^\[\]]*\]$")
NODE_PREFIX = re.compile(r"^\[(\w+)\]\s*")

VERDICTS = ("ready", "failing", "few_runs", "no_data", "untracked")
FIELDS = (
    "test", "name", "suite", "ticket", "owner", "since", "age_days", "verdict", "verdict_text",
    "runs_3d", "failures_3d", "pass_rate_3d", "runs_7d", "failures_7d", "pass_rate_7d", "runs_14d", "failures_14d", "pass_rate_14d",
    "runs_30d", "failures_30d", "pass_rate_30d", "main_runs_30d", "main_failures_30d",
    "last_failure", "last_pass", "runs_since_failure", "runs_not_counted",
)


class ListError(ValueError):
    """The text of the list cannot be used: not YAML, or not a list of tests."""


class _ListCache:
    """The entries of the list as last fetched and checked, for a few minutes. A reply that cannot be read or does not
    pass the checks never replaces them: the last good list stays, with a note. After a failed read nothing is fetched
    again for a minute, so a refused address costs one request a minute and not one for every page refresh."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._entries: list[dict] | None = None
        self._notes: list[str] = []
        self._at = 0.0
        self._retry_at = 0.0
        self._problem = ""

    def _failed(self) -> tuple[list[dict] | None, list[str]]:
        if self._entries is not None:
            return self._entries, [f"{self._problem}; showing the last list that was read", *self._notes]
        return None, [self._problem]

    def get(self, fetch, now: float) -> tuple[list[dict] | None, list[str]]:
        """(the entries, notes) or (None, notes saying why there is none)."""
        with self._lock:
            if self._entries is not None and now - self._at < LIST_TTL_SECONDS:
                return self._entries, list(self._notes)
            if now < self._retry_at:
                return self._failed()
            try:
                entries, notes = parse_entries(fetch(LIST_URL))
            except (OSError, ValueError) as exc:
                self._problem = (
                    f"the quarantine list is not usable: {exc}"
                    if isinstance(exc, ListError)
                    else f"the quarantine list could not be read ({type(exc).__name__})"
                )
                self._retry_at = now + LIST_RETRY_SECONDS
                return self._failed()
            self._entries, self._notes, self._at, self._retry_at, self._problem = entries, notes, now, 0.0, ""
            return entries, list(notes)

    def clear(self) -> None:
        with self._lock:
            self._entries, self._notes, self._at, self._retry_at, self._problem = None, [], 0.0, 0.0, ""


LIST_CACHE = _ListCache()


def fetch_list(url: str) -> str:
    """The list over HTTPS. Only the address of this repository's raw file is ever asked."""
    if not url.startswith(("https://raw.githubusercontent.com/", "https://github.com/")):
        raise ValueError("not a GitHub address")
    request = urllib.request.Request(url, headers={"User-Agent": "osac-ci-observe"})  # noqa: S310
    try:
        with urllib.request.urlopen(request, timeout=FETCH_TIMEOUT_SECONDS) as answer:  # noqa: S310
            body = answer.read(MAX_LIST_BYTES + 1)
    except urllib.error.URLError as exc:
        raise OSError(str(exc.reason)) from exc
    if len(body) > MAX_LIST_BYTES:
        raise ValueError("the list is bigger than 256 KiB")
    return body.decode("utf-8")


def parse_entries(text: str) -> tuple[list[dict], list[str]]:
    """(the entries of the list, notes about entries that were skipped). An entry that is not a mapping with a suite
    and a test is skipped with a note. Raises ``ListError`` when the list as a whole cannot be used; the list itself is
    checked by the pull request test of the repository."""
    notes: list[str] = []
    try:
        import yaml
    except ImportError as exc:  # the exporter image has pyyaml (Containerfile.workflow-exporter)
        raise ListError("pyyaml is not installed here") from exc
    try:
        document = yaml.safe_load(text)
    except yaml.YAMLError as exc:
        raise ListError("it is not valid YAML") from exc
    if not isinstance(document, dict) or not isinstance(document.get("tests") or [], list):
        raise ListError("it has no `tests` list")
    entries: list[dict] = []
    for index, item in enumerate(document.get("tests") or [], 1):
        if not isinstance(item, dict) or not item.get("suite") or not item.get("test"):
            notes.append(f"tests[{index}] of the list was skipped: it has no suite or test")
            continue
        since = item.get("since")
        if isinstance(since, str):
            try:
                since = dt.date.fromisoformat(since)
            except ValueError:
                since = None
        entries.append(
            {
                "suite": str(item["suite"]),
                "test": str(item["test"]),
                "ticket": str(item.get("ticket") or ""),
                "owner": str(item.get("owner") or ""),
                "since": since if isinstance(since, dt.date) and not isinstance(since, dt.datetime) else None,
            }
        )
    return entries, notes


def _pattern(test: str) -> re.Pattern[str]:
    """The gate's rule: the name is exact and `*` is the only wildcard."""
    return re.compile(".*".join(re.escape(part) for part in test.split("*")), re.DOTALL)


def _literal_chunk(test: str) -> str:
    return max(test.split("*"), key=len)


def _like(text: str) -> str:
    return "%" + text.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"


def node_id(test_key: str) -> str:
    """The pytest node id of a canonical key ("tests.e2e.a.test_x::T::test_y" -> "tests/e2e/a/test_x.py::T::test_y")."""
    module, sep, rest = (test_key or "").partition("::")
    return f"{module.replace('.', '/')}.py{sep}{rest}"


def name_candidates(case_name: str) -> list[str]:
    """The names a quarantine entry may use for one JUnit case: with or without "[It] " and the trailing labels."""
    names = [case_name, NODE_PREFIX.sub("", case_name, count=1)]
    for name in list(names):
        stripped = LABELS_SUFFIX.sub("", name)
        if stripped != name:
            names.append(stripped)
    return list(dict.fromkeys(names))


def untracked_reason(entry: dict) -> str:
    """Why ci-observe has no history for this entry's suite, or "" when it stores it. Decided by the suite alone, so
    it holds whether or not the store can be read."""
    suite = entry["suite"]
    if suite == "e2e" or suite in phases.IT_JOB_SUITES:
        return ""
    return "go-unit suites are not stored by ci-observe: this test has no history here"


def _rows_for(conn: sqlite3.Connection, entry: dict, since_iso: str) -> list[sqlite3.Row]:
    """The stored runs of one tracked entry in the window. Each row: created_at, passed, trigger, run_id, test_id,
    test_key, version."""
    suite = entry["suite"]
    base = (
        "SELECT t.created_at, t.passed, t.trigger, t.run_id, t.test_id, t.test_key,"
        " COALESCE(f.version, 0) AS version FROM test_runs t LEFT JOIN run_fetches f ON f.run_id = t.run_id"
        " WHERE t.created_at >= ?"
    )
    test = entry["test"]
    if suite == "e2e":
        if "*" not in test:
            return conn.execute(base + " AND t.test_key = ?", (since_iso, phases.canonical_test_key(test))).fetchall()
        rows = conn.execute(base + " AND t.test_key LIKE 'tests.e2e.%'", (since_iso,)).fetchall()
        pattern = _pattern(test)
        return [r for r in rows if pattern.fullmatch(node_id(r["test_key"] or ""))]
    key = phases.IT_JOB_SUITES[suite]
    rows = conn.execute(
        base + " AND t.suite_key = ? AND t.test_id LIKE ? ESCAPE '\\'",
        (since_iso, key, _like(_literal_chunk(test))),
    ).fetchall()
    pattern = _pattern(test)
    kept = []
    for row in rows:
        _, _, name = (row["test_id"] or "").partition("::")
        if any(pattern.fullmatch(candidate) for candidate in name_candidates(name)):
            kept.append(row)
    return kept


def _rate(runs: int, failures: int) -> float | None:
    return round(100.0 * (runs - failures) / runs, 1) if runs else None


def _by_run(rows: list[sqlite3.Row]) -> list[dict]:
    """One result for each run, oldest first: a run is a failure when any of its rows for the test failed. A test run
    by two suites of one run (a reference test) or sharded is several rows of one run, and counting each would make
    one run two."""
    runs: dict[int, dict] = {}
    for row in rows:
        kept = runs.get(row["run_id"])
        if kept is None:
            runs[row["run_id"]] = {
                "run_id": row["run_id"],
                "created_at": row["created_at"],
                "passed": bool(row["passed"]),
                "trigger": row["trigger"] or "",
            }
        else:
            kept["passed"] = kept["passed"] and bool(row["passed"])
            kept["created_at"] = max(kept["created_at"], row["created_at"])
    return sorted(runs.values(), key=lambda r: r["created_at"])


def _evaluate(entry: dict, rows: list[sqlite3.Row], now: dt.datetime, min_runs: int, quiet_days: int) -> dict:
    counted = rows
    not_counted = 0
    if entry["suite"] == "e2e":
        counted = [r for r in rows if r["version"] >= E2E_READER_VERSION]
        not_counted = len({r["run_id"] for r in rows if r["version"] < E2E_READER_VERSION})
    counted = _by_run(counted)
    result: dict = {"runs_not_counted": not_counted}
    for days in WINDOWS:
        edge = (now - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")
        window = [r for r in counted if r["created_at"] >= edge]
        failures = sum(1 for r in window if not r["passed"])
        result[f"runs_{days}d"] = len(window)
        result[f"failures_{days}d"] = failures
        result[f"pass_rate_{days}d"] = _rate(len(window), failures)
    main = [r for r in counted if (r["trigger"] or "") in MAIN_TRIGGERS]
    result["main_runs_30d"] = len(main)
    result["main_failures_30d"] = sum(1 for r in main if not r["passed"])
    failed = [r for r in counted if not r["passed"]]
    passed = [r for r in counted if r["passed"]]
    result["last_failure"] = failed[-1]["created_at"] if failed else ""
    result["last_pass"] = passed[-1]["created_at"] if passed else ""
    last_failure = result["last_failure"]
    result["runs_since_failure"] = sum(1 for r in counted if r["created_at"] > last_failure) if counted else 0
    edge = (now - dt.timedelta(days=quiet_days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    quiet = [r for r in counted if r["created_at"] >= edge]
    quiet_failures = sum(1 for r in quiet if not r["passed"])
    if not counted:
        pending = f" ({not_counted} runs not read by the new reader yet)" if not_counted else ""
        result["verdict"], result["verdict_text"] = "no_data", f"No runs in the last 30 days{pending}"
    elif quiet_failures:
        result["verdict"] = "failing"
        result["verdict_text"] = f"Failed {quiet_failures} of {len(quiet)} runs in the last {quiet_days} days"
    elif len(quiet) < min_runs:
        result["verdict"] = "few_runs"
        result["verdict_text"] = f"Only {len(quiet)} runs in the last {quiet_days} days, {min_runs} needed"
    else:
        result["verdict"] = "ready"
        result["verdict_text"] = f"No failure in {len(quiet)} runs over {quiet_days} days: it can leave the list"
    return result


def _name(entry: dict) -> str:
    if entry["suite"] == "e2e" and "*" not in entry["test"]:
        return phases.describe_test(phases.canonical_test_key(entry["test"]))["name"]
    text = entry["test"]
    return text if len(text) <= 120 else text[:117] + "..."


def _int(params: dict, key: str, default: int, low: int, high: int) -> int:
    values = params.get(key) or []
    try:
        return min(max(int(values[0]), low), high) if values else default
    except (TypeError, ValueError):
        return default


_RESULTS: dict = {}
_RESULTS_LOCK = threading.Lock()


def quarantine_document(trends_db: str, params: dict, now: dt.datetime | None = None, fetch=fetch_list) -> dict:
    """The /api/ci-observe/quarantine document: criteria, a one-row summary and one row for each list entry. A
    result is kept for a minute, as the page refreshes often and each entry is a scan of the stored runs."""
    now = (now or dt.datetime.now(dt.UTC)).replace(microsecond=0)
    min_runs = _int(params, "min_runs", DEFAULT_MIN_RUNS, 1, 1000)
    quiet_days = _int(params, "quiet_days", DEFAULT_QUIET_DAYS, 1, MAX_DAYS)
    cache_key = (trends_db, min_runs, quiet_days, fetch)
    with _RESULTS_LOCK:
        kept = _RESULTS.get(cache_key)
        if kept and time.monotonic() - kept[0] < RESULT_TTL_SECONDS:
            return kept[1]
    document: dict = {
        "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "criteria": {
            "min_runs": min_runs,
            "quiet_days": quiet_days,
            "rule": f"ready: at least {min_runs} runs in the last {quiet_days} days and none of them failed",
        },
        "source": SOURCE,
        "notes": [],
        "summary": [{"tests": 0, **{v: 0 for v in VERDICTS}}],
        "entries": [],
        "note_rows": [],  # the notes again, one object each: the table panel of the page cannot read a list of strings
    }
    entries, notes = LIST_CACHE.get(fetch, time.time())
    document["notes"].extend(notes)
    if entries is None:
        document["note_rows"] = [{"note": n} for n in document["notes"]]
        return document
    if not os.path.exists(trends_db):
        document["notes"].append("no per-test rollup has been written on this machine yet, so there is no history")
        conn = None
    else:
        try:
            conn = sqlite3.connect(f"file:{trends_db}?mode=ro", uri=True, timeout=5)
            conn.row_factory = sqlite3.Row
        except sqlite3.Error as exc:
            document["notes"].append(f"the rollup DB could not be opened: {exc}")
            conn = None
    since_iso = (now - dt.timedelta(days=max(WINDOWS))).strftime("%Y-%m-%dT%H:%M:%SZ")
    try:
        for entry in entries:
            row = {
                "test": entry["test"],
                "name": _name(entry),
                "suite": entry["suite"],
                "ticket": entry["ticket"],
                "owner": entry["owner"],
                "since": entry["since"].isoformat() if entry["since"] else "",
                "age_days": max((now.date() - entry["since"]).days, 0) if entry["since"] else None,
            }
            why = untracked_reason(entry)
            if why:
                row.update({f: None for f in FIELDS if f not in row})
                row.update(verdict="untracked", verdict_text=why, last_failure="", last_pass="", runs_not_counted=0)
            else:
                rows = [] if conn is None else _rows_for_safe(conn, entry, since_iso, document["notes"])
                row.update(_evaluate(entry, rows, now, min_runs, quiet_days))
            document["entries"].append(row)
            document["summary"][0]["tests"] += 1
            document["summary"][0][row["verdict"]] += 1
    finally:
        if conn is not None:
            conn.close()
    document["note_rows"] = [{"note": n} for n in document["notes"]]
    with _RESULTS_LOCK:
        _RESULTS[cache_key] = (time.monotonic(), document)
    return document


def _rows_for_safe(conn, entry, since_iso, notes):
    try:
        return _rows_for(conn, entry, since_iso)
    except sqlite3.Error as exc:
        notes.append(f"the stored runs of one test could not be read: {exc}")
        return []


def reset_caches() -> None:
    """Forget the list and the kept results (for tests)."""
    LIST_CACHE.clear()
    with _RESULTS_LOCK:
        _RESULTS.clear()
