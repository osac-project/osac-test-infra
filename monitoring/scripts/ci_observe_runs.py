"""The runs half of ci-observe: /api/ci-observe/runs, the E2E run list with a
per-run capture verdict.

The workflow exporter knows every E2E run (SQLite job history, 30 days) and,
since the capture registry landed, every capture that arrived (SQLite
`captures`). Both answers are one SQL statement joined on the GitHub run id
that the capture id embeds, so this endpoint never calls Tempo: its
tag-values scan took 21-29s for a 7-day window against 17ms for Prometheus
label values, and the three stores disagreed by a handful of captures.

`not collected` is the only verdict that blames CI, so it needs every one of
these: the run finished, at least 15 minutes have passed, the registry has a
complete and fresh answer, that answer is newer than the run, and the run is
inside the registry's coverage. Anything else is `unknown` with a reason.
There is no exception path that produces `not collected`.

The registry itself is polled by the exporter every 60 seconds (see
CaptureRegistry in workflow-exporter.py); this module only reads it.
"""

from __future__ import annotations

import json
import re
import sqlite3
from concurrent.futures import Future
from contextlib import closing
from datetime import UTC, datetime, timedelta
from threading import Lock
from urllib.parse import quote

from ci_observe_phases import canonical_test_key
from ci_observe_run_evidence import BoundedCache
from ci_observe_selection import CORE_SUITES, selection_label

# A GitHub repository name. The filter is read-only and parameterized, but a
# value that cannot be a repository should not silently match everything.
REPO_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")

# A failed-step search text. It is matched as a substring, case-insensitively,
# against the stored step, so keep it short and plain: letters, digits, spaces
# and the punctuation step names use.
FAILED_STEP_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._()/-]{0,79}$")

# The suites the run table can filter on. Each suite maps to the exact
# workflow names that belong to it (see the exporter's
# CI_OBSERVE_SUITE_WORKFLOWS); the stored name is not a substring match, so
# "VMaaS" cannot fold Production Install or Chart Packaging Smoke into vmaas.
# The it-* entries are the osac mono-repo Tests workflow's integration legs
# (see ci_observe_phases.IT_SUITE_WORKFLOWS) and the flake campaigns'
# repetitions of them (IT_FLAKE_SUITE_WORKFLOWS).
SUITES = {"core", "vmaas", "caas", "bmaas", "it-fulfillment", "it-operator", "it-bmf", "it-caas",
          "netris", "stretched"}

# The stored conclusions the page can filter on. A timed-out run is grouped
# into failure by CI_OBSERVE_RUN_CONCLUSION, so "failure" is its filter.
RESULTS = {"success", "failure", "cancelled", "skipped"}

# A run that ended seconds ago may still have its capture in flight: the
# action posts telemetry after the deploy and again in verify, and the OTLP
# batch can lag the run's completion. Until this has passed, a missing
# capture proves nothing.
JUST_ENDED_SECONDS = 15 * 60

# Values of `status` that mean the run is over. `conclusion` is set on every
# finished run, so it is the primary signal; these cover rows stored before
# a conclusion was recorded.
FINISHED_STATUSES = {
    "completed", "success", "failure", "cancelled", "skipped", "timed_out",
    "action_required", "neutral", "stale",
}

# The registry's coverage is aggregate across its sources; when it has no
# answer this is the reason shown per run.
NO_ANSWER = "the capture registry has no complete answer yet"


def attach_tracked_failures(db_path: str, rows: list[dict], suite: str, tests: tuple[str, ...]) -> bool:
    """Attach stored failures for the requested test keys to this suite's run rows."""
    if not rows or not tests:
        return True
    by_run = {(row["repo"], str(row["run_id"])): row for row in rows}
    days = [row["created_at"][:10] for row in rows]
    keys = ",".join("?" for _ in tests)
    try:
        with closing(sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2)) as conn:
            failures = conn.execute(
                "SELECT DISTINCT repo, run_id, test_key, COALESCE(message, ''), created_at FROM test_runs"
                f" WHERE test_key IN ({keys}) AND day BETWEEN ? AND ? AND suite_key = ? AND passed = 0"
                " ORDER BY test_key, message",
                (*tests, min(days), max(days), suite),
            ).fetchall()
    except sqlite3.Error:
        return False
    for repo, run_id, key, message, created_at in failures:
        if (row := by_run.get((repo, str(run_id)))) is not None:
            row.setdefault("tracked_failures", []).append({
                "test_key": key, "message": message, "created_at": created_at,
            })
    return True


class CIObserveRuns:
    """The /api/ci-observe/runs endpoint, held by WorkflowExporter as
    self._runs. The exporter provides the SQLite run page (joined to the
    capture registry) and the registry itself; this class applies the
    verdict."""

    DEFAULT_DAYS = 30
    MAX_DAYS = 30
    DEFAULT_LIMIT = 200
    MAX_LIMIT = 2000

    def __init__(self, exporter):
        self.exporter = exporter
        self._execution_pages = BoundedCache(max_entries=12)
        self._execution_lock = Lock()
        self._execution_reads: dict[tuple, Future[dict]] = {}

    @property
    def registry(self):
        """The capture registry, read fresh on each request so a test or a
        restart cannot leave a stale object behind."""
        return getattr(self.exporter, "_captures", None)

    # -- public ------------------------------------------------------------
    def get_json(self, params):
        """The /api/ci-observe/runs document.

        Query params: days -- how many days of runs to list (default 30,
        clamped to 1..30); limit -- how many runs to list (default 200,
        clamped to 1..2000); before -- the id of the last run on the previous
        page (keyset paging); run -- an exact run id, which ignores the
        window; repo, suite, result, failed_step -- optional filters. repo,
        suite and failed_step narrow the rows, result filters the grouped
        conclusion, so a run with one failed suite is not listed as a
        success. failed_step is a case-insensitive substring of the stored
        failed step. An unknown filter value is ignored with a note, never an
        error.

        Returns days, window_from, window_to, source, runs, truncated, shown,
        total, counts, next_before and notes. shown is the number of rows on
        this page; total is how many runs match the window. Every run row
        carries capture_state ("capture", "not collected" or "unknown"),
        capture_ids, capture_id (the first one),
        capture_reason (empty unless unknown), identity_source, started_at,
        finished_at, pr_number (digits, for the Pull requests link) and
        details_url (the run page, or the GitHub run when no capture exists).
        failure_reason ("test", "infra" or "gate"), failure_area ("test",
        "setup", "gate" or "") and failed_step (the full stored text) say why
        a failed run has no test data. failed_step_name is the exact step the
        first failed entry names, or "" for a pass or a cancelled run with no
        step. requested_selections lists cached GitHub job-start inputs by
        suite and attempt. These describe requested tests; captured selection
        remains authoritative. An empty list supplies no requested-selection evidence.

        view=executions returns the latest attempt of one core suite per
        run. Repeated test parameters select exact test keys for the run's
        tracked_failures, which have no attempt number. view=execution-groups
        lists selection groups across the requested core suites. Both views
        require ISO start and end (start inclusive, end exclusive), at
        most 30 days apart.
        """
        now = datetime.now(UTC)
        view = params.get("view", [""])[0]
        if view in {"executions", "execution-groups"}:
            return self._executions(params, now, groups=view == "execution-groups")
        days = self._int_param(params, "days", self.DEFAULT_DAYS, 1, self.MAX_DAYS)
        limit = self._int_param(params, "limit", self.DEFAULT_LIMIT, 1, self.MAX_LIMIT)
        before = (params.get("before", [""])[0] or "").strip()
        run_id = (params.get("run", [""])[0] or "").strip()
        repo = (params.get("repo", [""])[0] or "").strip()
        suite = (params.get("suite", [""])[0] or "").strip().lower()
        result = (params.get("result", [""])[0] or "").strip().lower()
        failed_step = (params.get("failed_step", [""])[0] or "").strip()
        notes = []
        # The dashboard's All option sends the literal value "all", so one
        # variable definition always has a value to format.
        if repo.lower() == "all":
            repo = ""
        if suite == "all":
            suite = ""
        if result == "all":
            result = ""
        if failed_step.lower() == "all":
            failed_step = ""
        if repo and not REPO_NAME_RE.match(repo):
            notes.append(f"repository {repo!r} is not a repository name; the filter was ignored")
            repo = ""
        if suite and suite not in SUITES:
            notes.append(f"suite {suite!r} is not a known suite; the filter was ignored")
            suite = ""
        if result and result not in RESULTS:
            notes.append(f"result {result!r} is not a stored conclusion; the filter was ignored")
            result = ""
        if failed_step and not FAILED_STEP_RE.match(failed_step):
            notes.append(
                f"failed step {failed_step!r} is not a short plain search text; "
                "the filter was ignored"
            )
            failed_step = ""
        if before and not before.isdigit():
            notes.append(
                f"before={before!r} is not a run id; the page starts from the "
                "newest run"
            )
            before = ""
        # An end moves the window into the past: a date (2026-11-07) or an
        # ISO moment. Anything else is a note and the window still ends now,
        # the same rule the insight pages' end follows.
        end_text = (params.get("end", [""])[0] or "").strip()
        end = None
        if end_text:
            end = self._parse_end(end_text)
            if end is None:
                notes.append(f"end={end_text!r} is neither a date nor a past moment; the window ends now")
            elif end > now:
                notes.append(f"end={end_text!r} is in the future; the window ends now")
                end = None

        # An explicit but empty run= is the Find box with nothing typed. It
        # must answer "no rows", not fall back to the whole window.
        blank_run_lookup = "run" in params and not run_id
        if blank_run_lookup:
            page = {
                "rows": [],
                "matched": 0,
                "truncated": False,
                "window_from": self._iso(now - timedelta(days=days)),
                "window_to": self._iso(now),
            }
        else:
            page = self.exporter.get_ci_observe_run_page(
                days=days, limit=limit, before=before, run_id=run_id,
                repo=repo, suite=suite, result=result, failed_step=failed_step,
                end=end,
            )
        if page.get("selection_note"):
            notes.append(page["selection_note"])
        source = self._source(now)
        # The cards count the whole window, not the returned page. A run
        # lookup counts only the runs it returns. The window the cards count
        # ends at the end parameter when one was given, so the cards and the
        # rows always describe the same window.
        counts = self._verdict_counts(
            end or now, days if not run_id else None, source, page["rows"],
            repo=repo, suite=suite, result=result, failed_step=failed_step,
            end=end,
        )
        counts["returned"] = len(page["rows"])
        counts["matched"] = page["matched"]
        doc = {
            "days": days,
            "window_from": page["window_from"],
            "window_to": page["window_to"],
            "source": source,
            "runs": [],
            "truncated": page["truncated"],
            "shown": len(page["rows"]),
            "total": page["matched"],
            "counts": counts,
            "next_before": None,
            "notes": notes,
        }
        if page["truncated"] and page["rows"]:
            doc["next_before"] = page["rows"][-1]["id"]
            doc["notes"].append(
                f"this page is capped at {limit} runs; {page['matched']} match the "
                "window. Pass before=<next_before> for the next page."
            )
        if blank_run_lookup:
            doc["notes"].append(
                "the Find box is empty; enter a run id, or clear it to see the window"
            )
        elif not page["rows"] and run_id:
            doc["notes"].append(f"the job history has no run with id {run_id}")
        elif not page["rows"]:
            doc["notes"].append(
                f"the job history has no E2E runs on or after {doc['window_from']}"
            )
        if source["state"] != "ok":
            doc["notes"].append(self._source_note(source))

        for run in page["rows"]:
            ended = self._ended(run)
            finished = self._finished(run) if ended else None
            state, reason = self._state(run, ended, finished, source, now)
            capture_ids = run["capture_ids"]
            started_at_ms = self._epoch_ms(run.get("created_at"))
            done_at_ms = self._epoch_ms(finished) or int(now.timestamp() * 1000)
            capture_id = capture_ids[0] if capture_ids else ""
            doc["runs"].append(
                run | {
                    # The Capture dashboard links with an explicit window, so
                    # both ends are named: the run's creation is the earliest
                    # bound that contains the capture, its last update the
                    # finish. started_at is created_at under the name the
                    # dashboard reads.
                    "started_at": run.get("created_at", ""),
                    # Grafana data links take epoch milliseconds: a 20-char
                    # "...Z" value is not a format its URL parser accepts, so
                    # the range would be ignored. An unfinished run still
                    # needs a `to`, and now is the honest end.
                    "started_at_ms": started_at_ms,
                    "done_at_ms": done_at_ms,
                    "finished": ended,
                    "finished_at": self._iso(finished),
                    "capture_state": state,
                    "capture_id": capture_id,
                    "capture_reason": reason,
                    # A PR cell opens the Pull requests page. The number is
                    # stored as "#123" for display; the page wants the digits.
                    "pr_number": str(run.get("pr") or "").lstrip("#"),
                    # A recorded run opens the run page. A run with no
                    # recording has no capture page, so its GitHub run is the
                    # honest destination instead of an empty dashboard.
                    "details_url": self._details_url(run, capture_id, started_at_ms, done_at_ms),
                    # The failed run's error lines in Loki, when the
                    # artifact-log rollup indexed its bundle: the honest
                    # "what did its logs say" link. An empty string when the
                    # rollup has not recorded the run, because a link to
                    # nothing is a lie.
                    "logs_url": self._logs_url(run),
                }
            )
        return doc

    def _executions(self, params: dict[str, list[str]], now: datetime, *, groups: bool) -> dict:
        start = self._parse_time(params.get("start", [""])[0])
        end = self._parse_time(params.get("end", [""])[0])
        repo = params.get("repo", [""])[0]
        suites = sorted(set(params.get("suite", [])))
        tests = params.get("test", [])
        notes = []
        if not start or not end or not timedelta(0) < end - start <= timedelta(days=self.MAX_DAYS):
            notes.append("enter an ISO start and end up to 30 days apart")
        if set(suites) - CORE_SUITES or (not groups and len(suites) != 1):
            notes.append("choose a core E2E suite")
        if repo and not REPO_NAME_RE.fullmatch(repo):
            notes.append("enter a repository name or all")
        if len(tests) > 32 or any(not test.strip() or len(test) > 512 for test in tests):
            notes.append("enter up to 32 test keys of 512 characters each")
        if notes:
            return {"runs": [], "groups": [], "truncated": False, "tracked_failures_available": False, "notes": notes}

        # Round up both bounds to match the job store's whole-second timestamps.
        start, end = (
            stamp.astimezone(UTC).replace(microsecond=0) + timedelta(seconds=bool(stamp.microsecond))
            for stamp in (start, end)
        )
        tests = tuple(sorted({canonical_test_key(test) for test in tests}))
        repo = "" if repo == "all" else repo
        limit = self._int_param(params, "limit", self.MAX_LIMIT, 1, self.MAX_LIMIT)
        if not groups:
            return self._execution_page(start, end, repo, suites[0], tests, limit, now)
        pages = {suite: self._execution_page(start, end, repo, suite, tests, limit, now) for suite in suites}
        return {
            "groups": [
                {"suite": suite, "selection": selection}
                for suite, page in pages.items() if not page["truncated"]
                for selection in sorted({row["selection"] for row in page["runs"]})
            ],
            "truncated": any(page["truncated"] for page in pages.values()),
            "notes": sorted({note for page in pages.values() for note in page["notes"]}),
        }

    def _execution_page(
        self, start: datetime, end: datetime, repo: str, suite: str,
        tests: tuple[str, ...], limit: int, now: datetime,
    ) -> dict:
        # Group discovery and display filters share the same run snapshot.
        cache_key = (repo, suite, tests, limit)
        window_from, window_to = self._iso(start), self._iso(end)
        read_key = (*cache_key, window_from, window_to)
        with self._execution_lock:
            cached = self._execution_pages.get(cache_key)
            if cached and cached["window_from"] == window_from and cached["window_to"] == window_to:
                return cached
            if (cached and not cached["truncated"]
                    and cached["window_from"] <= window_from and window_to <= cached["window_to"]):
                rows = [row for row in cached["runs"] if window_from <= row["created_at"] < window_to]
                return cached | {"runs": rows, "window_from": window_from, "window_to": window_to}
            pending = self._execution_reads.get(read_key)
            leader = pending is None
            if pending is None:
                pending = self._execution_reads[read_key] = Future()
        if not leader:
            return pending.result()

        try:
            doc, cacheable = self._read_execution_page(start, end, repo, suite, tests, limit, now)
            if cacheable:
                self._execution_pages.put(cache_key, doc, ttl=60)
            pending.set_result(doc)
            return doc
        except BaseException as error:
            pending.set_exception(error)
            raise
        finally:
            with self._execution_lock:
                del self._execution_reads[read_key]

    def _read_execution_page(
        self, start: datetime, end: datetime, repo: str, suite: str,
        tests: tuple[str, ...], limit: int, now: datetime,
    ) -> tuple[dict, bool]:
        notes = []
        page = self.exporter.get_ci_observe_run_page(
            days=self.MAX_DAYS, limit=limit, repo=repo, suite=suite, start=start, end=end, failure_tests=tests,
        )
        if page["truncated"]:
            notes.append(f"{page['matched']} executions match this window; narrow the time range to see all of them")
        if page.get("selection_note"):
            notes.append(page["selection_note"])
        if not page["tracked_failures_available"]:
            notes.append("the tracked test results could not be read")
        fields = (
            "id", "repo", "workflow", "conclusion", "status", "created_at", "duration_s", "url",
            "failed_step", "failed_step_name", "trigger", "pr", "branch", "run_attempt", "tracked_failures",
        )
        rows = []
        for row in page["rows"]:
            finished = self._finished(row) if self._ended(row) else None
            rows.append({key: row[key] for key in fields if key in row} | {
                "selection": selection_label(row, suite),
                "finished_at": self._iso(finished),
                "details_url": self._details_url(
                    row, next(iter(row["capture_ids"]), ""), self._epoch_ms(row["created_at"]),
                    self._epoch_ms(finished) or self._epoch_ms(now),
                ),
            })
        doc = {
            "runs": rows, "window_from": self._iso(start), "window_to": self._iso(end), "notes": notes,
            "truncated": page["truncated"], "tracked_failures_available": page["tracked_failures_available"],
        }
        return doc, page["tracked_failures_available"] and not page.get("selection_note")

    def _logs_url(self, run):
        """A Grafana Explore link to the run's indexed artifact lines, or ""
        when the rollup has not recorded the run. The rollup's table is the
        record of what was indexed; asking Loki here would make every run
        row a query."""
        run_id = str(run.get("run_id") or "")
        if not run_id or not self.exporter:
            return ""
        if not self.exporter._logs_indexed(run_id):
            return ""
        # The run is structured metadata on the lines (the rollup keeps the
        # stream labels few), so it is a filter after the selector; the
        # rollup stamps every line inside the run, so the run's own time
        # range, with two hours of slack, shows them all.
        query = '{source="artifact"} | run_id="%s"' % run_id
        # The datasource by its provisioned uid (datasources.yml): a name
        # that is not one opens Explore on "data source not found".
        state = {"datasource": "ci-observe-logs", "queries": [{"expr": query, "refId": "A"}]}
        started, ended = self._parse_time(run.get("created_at")), self._parse_time(run.get("updated_at"))
        if started and ended:
            state["range"] = {"from": str(int((started - timedelta(hours=2)).timestamp() * 1000)),
                              "to": str(int((ended + timedelta(hours=2)).timestamp() * 1000))}
        return "/explore?orgId=1&left=" + quote(json.dumps(state), safe="")

    @staticmethod
    def _details_url(run, capture_id, started_at_ms, done_at_ms):
        if not capture_id:
            return run.get("url") or ""
        query = f"?orgId=1&var-capture_id={quote(capture_id, safe='')}"
        if started_at_ms and done_at_ms:
            query += f"&from={started_at_ms}&to={done_at_ms}"
        return "/d/ci-observe-runs/ci-observe-e28094-e2e-run" + query

    def _verdict_counts(
        self, now, days, source, rows=None, repo="", suite="", result="",
        failed_step: str = "", end=None,
    ):
        """{"capture": n, "not collected": n, "unknown": n} over the window.

        `days` is None when the caller already has the rows (a run lookup).
        The rules are `_state` and nothing else, so the cards and the table
        can never disagree about a run. `end` moves the window's end into
        the past, the same move the page call's makes.
        """
        if days is not None:
            rows = self.exporter.get_ci_observe_run_window(
                days=days, repo=repo, suite=suite, result=result,
                failed_step=failed_step, end=end,
            )
        totals = {"capture": 0, "not collected": 0, "unknown": 0}
        for run in rows or []:
            ended = self._ended(run)
            finished = self._finished(run) if ended else None
            state, _ = self._state(run, ended, finished, source, now)
            totals[state] = totals.get(state, 0) + 1
        return totals

    def capture_ids_by_run(self, days=DEFAULT_DAYS):
        """{run id: [capture id, ...]} from the registry, for the Pull
        requests read side.

        Read-only SQLite. A missing entry means the registry has no capture
        for that run in the window, or that the registry could not answer; it
        is not a claim that the run had none.
        """
        registry = self.registry
        if registry is None:
            return {}
        return registry.capture_ids_by_run(days=days)

    def verdict(self, run, now=None):
        """("capture" | "not collected" | "unknown", reason) for one run.

        The Pull requests page uses the same rules as the run list: a missing
        capture is only 'not collected' when the registry has a complete,
        fresh answer that covers the run. Everything else is unknown with a
        reason, so the page never blames CI for an unproven absence.
        """
        now = now or datetime.now(UTC)
        ended = self._ended(run)
        finished = self._finished(run) if ended else None
        return self._state(run, ended, finished, self._source(now), now)

    def parse_capture_id(self, capture_id):
        """The capture id's suite, run and attempt, or None for a junk id.

        The Pull requests page needs the suite and attempt to pick its own
        capture; the parser stays on the capture registry.
        """
        registry = self.registry
        if registry is None:
            return None
        return registry.parse_capture_id(capture_id)

    # -- the verdict -------------------------------------------------------
    def _state(self, run, ended, finished, source, now):
        """("capture" | "not collected" | "unknown", reason).

        The checks run in this order, so a data gap is never mistaken for a
        CI failure:
        capture -> the run has not finished -> the run just ended -> the
        registry has no answer -> that answer predates the run -> the answer
        is stale -> the run predates coverage -> not collected.
        """
        if run["capture_ids"]:
            return "capture", ""
        if not ended:
            return "unknown", "the run has not finished"
        if finished is None:
            return "unknown", "the run has no finish time, so its capture window cannot be judged"
        if now - finished < timedelta(seconds=JUST_ENDED_SECONDS):
            return "unknown", "the run just ended; telemetry may still be arriving"
        last_ok = self._parse_time(source["last_ok_at"])
        if last_ok is None:
            return "unknown", NO_ANSWER
        if finished > last_ok:
            return "unknown", (
                "no complete discovery since "
                f"{source['last_ok_at']}; the run finished after it"
            )
        coverage_from = self._parse_time(source["coverage_from"])
        if coverage_from is None:
            return "unknown", "the capture registry has no coverage window yet"
        if now - last_ok > timedelta(seconds=self._stale_seconds(source)):
            return "unknown", (
                "the capture registry's last complete answer is "
                f"{source['last_ok_at']}; it is stale"
            )
        created = self._parse_time(run.get("created_at"))
        if created is None:
            return "unknown", "the run has no created_at, so its capture window cannot be judged"
        if created < coverage_from:
            return "unknown", "the run predates capture coverage"
        return "not collected", ""

    def _source(self, now):
        registry = self.registry
        if registry is None:
            return {
                "state": "unknown",
                "last_ok_at": "",
                "coverage_from": "",
                "captures": 0,
                "rejected": {"count": 0, "ids": []},
                "sources": [],
            }
        return registry.source_summary(now)

    def _stale_seconds(self, source):
        registry = self.registry
        return getattr(registry, "STALE_SECONDS", 900)

    @staticmethod
    def _source_note(source):
        if source["state"] == "unknown":
            return (
                "the capture registry has no complete answer from any source; "
                "every run without a capture is reported as unknown, never as "
                "not collected"
            )
        failed = [
            row for row in source.get("sources", []) if row.get("last_error")
        ]
        if failed:
            detail = "; ".join(
                f"{row['source']}: {row['last_error']}" for row in failed
            )
            return (
                f"the capture registry's last answer is partial ({detail}); a "
                "missing capture is reported as unknown, not as not collected"
            )
        return (
            "the capture registry's last answer is partial or stale; a missing "
            "capture is reported as unknown, not as not collected"
        )

    @staticmethod
    def _ended(run):
        """True once GitHub finished the run.

        A stored row has `conclusion` only once GitHub finished the run. A
        row without one may still be queued or in progress, so it is not
        judgeable: reporting `not collected` for a running run would blame CI
        for a capture that cannot exist yet.
        """
        conclusion = (run.get("conclusion") or "").strip()
        status = (run.get("status") or "").strip().lower()
        return bool(conclusion) or status in FINISHED_STATUSES

    @staticmethod
    def _finished(run):
        """The run's finish time, or None when the row has none."""
        return CIObserveRuns._parse_time(run.get("updated_at"))

    @staticmethod
    def _parse_time(value):
        if not value:
            return None
        try:
            parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        except ValueError:
            return None
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=UTC)

    @staticmethod
    def _parse_end(value):
        """A window end from a date (2026-11-07) or an ISO moment, or None.
        A bare date means that day's start, so 'the runs of the week ending
        Nov 7' covers Nov 7 itself."""
        if not value:
            return None
        try:
            return datetime.strptime(value, "%Y-%m-%d").replace(tzinfo=UTC)
        except ValueError:
            pass
        try:
            parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
            return parsed if parsed.tzinfo else parsed.replace(tzinfo=UTC)
        except ValueError:
            return None

    @staticmethod
    def _iso(value):
        return value.strftime("%Y-%m-%dT%H:%M:%SZ") if value else ""

    @classmethod
    def _epoch_ms(cls, value):
        """Unix milliseconds for a timestamp, or None. Grafana links use it."""
        parsed = value if isinstance(value, datetime) else cls._parse_time(value)
        return int(parsed.timestamp() * 1000) if parsed else None

    @staticmethod
    def _int_param(params, name, default, low, high):
        try:
            value = int(params.get(name, [""])[0] or default)
        except (TypeError, ValueError):
            value = default
        return max(low, min(value, high))
