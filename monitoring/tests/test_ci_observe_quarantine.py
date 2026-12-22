"""The quarantine trends: each quarantined test with its pass rate, and when it can leave the list.

What these pin: a pass rate that is only the passes (an older reader dropped the failures of a quarantined E2E test) is
never shown, the verdict is the stated rule and nothing else, an entry of a suite ci-observe does not store is "not
tracked" and not "no data", and a list that cannot be read is a note in a 200.
"""

from __future__ import annotations

import time
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

NOW = datetime(2026, 12, 19, 12, 0, 0, tzinfo=UTC)
VMAAS = "tests/e2e/vmaas/sanity/test_name_uniqueness.py::TestNames::test_duplicate"
VMAAS_KEY = "tests.e2e.vmaas.sanity.test_name_uniqueness::TestNames::test_duplicate"
GINKGO = "Billing delivery regressions rejects Create after deactivation"

LIST = f"""
version: 1
tests:
  - suite: e2e
    test: "{VMAAS}"
    ticket: OSAC-8180
    owner: wg-vmaas
    since: 2026-12-01
  - suite: it-fulfillment-service
    test: "{GINKGO}"
    ticket: OSAC-8705
    owner: wg-metering
    since: 2026-12-10
  - suite: go-unit:fulfillment-service
    test: "TestSomething"
    ticket: OSAC-9000
    owner: wg-core
    since: 2026-12-15
"""


def iso(days_ago: float) -> str:
    return (NOW - timedelta(days=days_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


class Store:
    """A trends.db with the runs a test of these tests needs."""

    now = NOW  # the clock the runs are dated by; a test that reads the real clock sets it

    def __init__(self, trends, path):
        self.path = str(path)
        self.conn = trends.open_trends_db(self.path)
        self.run = 1000

    def add(self, *, key="", test_id="", suite_key="vmaas", days_ago=1.0, passed=True, trigger="pr", version=5, run=None):
        stamp = (self.now - timedelta(days=days_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")
        if run is None:
            self.run += 1
        run = run or self.run
        self.run = max(self.run, run)
        self.conn.execute(
            "INSERT INTO test_runs (day, repo, workflow, suite, test_id, source_sha, run_id, created_at, duration_s,"
            " passed, suite_key, test_key, trigger, pr, message) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (stamp[:10], "osac", "E2E", "s", test_id or key, "a" * 40, run, stamp, 1.0,
             1 if passed else 0, suite_key, key, trigger, "", ""),
        )
        self.conn.execute(
            "INSERT OR REPLACE INTO run_fetches (run_id, day, state, reason, version, checked_at, finished_at)"
            " VALUES (?,?,?,?,?,?,?)",
            (run, stamp[:10], "parsed", "", version, stamp, stamp),
        )
        self.conn.commit()


@pytest.fixture
def store(trends, quarantine, tmp_path):
    quarantine.reset_caches()
    yield Store(trends, tmp_path / "trends.db")
    quarantine.reset_caches()


def document(quarantine, store, text=LIST, **params):
    quarantine.reset_caches()
    return quarantine.quarantine_document(
        store.path, {k: [str(v)] for k, v in params.items()}, now=NOW, fetch=lambda _url: text
    )


def entry_of(doc, suite):
    return next(e for e in doc["entries"] if e["suite"] == suite)


# --- the list -----------------------------------------------------------------------------------------------------------


def test_the_entries_of_the_list_are_read_with_their_dates(quarantine) -> None:
    entries, notes = quarantine.parse_entries(LIST)
    assert notes == [] and [e["suite"] for e in entries] == ["e2e", "it-fulfillment-service", "go-unit:fulfillment-service"]
    assert entries[0]["ticket"] == "OSAC-8180" and entries[0]["since"].isoformat() == "2026-12-01"


@pytest.mark.parametrize(
    ("text", "note"),
    [
        ("tests: [oops", "not valid YAML"),
        ("version: 1\ntests: 5\n", "no `tests` list"),
        ("- a\n- b\n", "no `tests` list"),
    ],
)
def test_a_list_that_cannot_be_used_is_refused_with_the_reason(quarantine, text: str, note: str) -> None:
    with pytest.raises(quarantine.ListError, match=note.replace("`", ".")):
        quarantine.parse_entries(text)


def test_an_entry_without_a_suite_or_a_test_is_skipped_with_a_note(quarantine) -> None:
    entries, notes = quarantine.parse_entries("version: 1\ntests:\n  - {suite: e2e}\n  - 3\n  - {suite: e2e, test: t}\n")
    assert [e["test"] for e in entries] == ["t"] and len(notes) == 2


def test_only_a_github_address_is_fetched(quarantine) -> None:
    with pytest.raises(ValueError, match="GitHub"):
        quarantine.fetch_list("https://example.com/quarantine.yml")
    with pytest.raises(ValueError, match="GitHub"):
        quarantine.fetch_list("file:///etc/passwd")


# --- the verdict --------------------------------------------------------------------------------------------------------


def test_a_test_that_never_failed_in_enough_runs_can_leave_the_list(quarantine, store) -> None:
    for index in range(25):
        store.add(key=VMAAS_KEY, days_ago=0.1 + index * 0.25)  # all inside the last week: the default window
    row = entry_of(document(quarantine, store), "e2e")
    assert quarantine.DEFAULT_QUIET_DAYS == 7 and row["verdict_text"].endswith("over 7 days: it can leave the list")
    assert (row["verdict"], row["runs_7d"], row["failures_7d"], row["pass_rate_7d"]) == ("ready", 25, 0, 100.0)
    assert "can leave the list" in row["verdict_text"] and row["runs_not_counted"] == 0
    assert row["name"] == "test_name_uniqueness::TestNames::test_duplicate" and row["age_days"] == 18


def test_one_failure_in_the_quiet_window_keeps_it_on_the_list(quarantine, store) -> None:
    for index in range(30):
        store.add(key=VMAAS_KEY, days_ago=0.2 + index * 0.4, passed=index != 3)
    row = entry_of(document(quarantine, store), "e2e")
    assert row["verdict"] == "failing" and row["failures_14d"] == 1 and row["pass_rate_14d"] < 100
    assert row["last_failure"] == iso(0.2 + 3 * 0.4) and row["runs_since_failure"] == 3


def test_an_old_failure_outside_the_quiet_window_does_not_block_it(quarantine, store) -> None:
    store.add(key=VMAAS_KEY, days_ago=12, passed=False)  # inside the 14 days, outside the quiet week
    for index in range(22):
        store.add(key=VMAAS_KEY, days_ago=0.1 + index * 0.3)
    row = entry_of(document(quarantine, store), "e2e")
    assert row["verdict"] == "ready" and row["failures_30d"] == 1 and row["failures_7d"] == 0
    assert row["failures_14d"] == 1 and row["pass_rate_30d"] < 100 and row["runs_since_failure"] == 22
    assert entry_of(document(quarantine, store, quiet_days=14), "e2e")["verdict"] == "failing", "a longer quiet window sees it"


def test_too_few_runs_is_not_enough_to_say_anything(quarantine, store) -> None:
    for index in range(5):
        store.add(key=VMAAS_KEY, days_ago=0.5 + index)
    row = entry_of(document(quarantine, store), "e2e")
    assert row["verdict"] == "few_runs" and "Only 5 runs" in row["verdict_text"] and "20 needed" in row["verdict_text"]
    assert entry_of(document(quarantine, store, min_runs=5), "e2e")["verdict"] == "ready", "the rule is a parameter"
    assert entry_of(document(quarantine, store, min_runs=5, quiet_days=2), "e2e")["verdict"] == "few_runs"


def test_a_test_with_no_run_at_all_is_no_data(quarantine, store) -> None:
    row = entry_of(document(quarantine, store), "e2e")
    assert row["verdict"] == "no_data" and row["runs_30d"] == 0 and row["pass_rate_30d"] is None and row["last_pass"] == ""


# --- what is counted ----------------------------------------------------------------------------------------------------


def test_the_runs_an_older_reader_stored_are_not_counted_for_an_e2e_test_and_are_said(quarantine, store) -> None:
    """Version 4 dropped the failures of a quarantined E2E test, so its runs hold only passes: counted, they would
    make the test look 100% green."""
    for index in range(25):
        store.add(key=VMAAS_KEY, days_ago=3 + index * 0.4, version=4)
    store.add(key=VMAAS_KEY, days_ago=0.5, version=5)
    row = entry_of(document(quarantine, store), "e2e")
    assert row["runs_30d"] == 1 and row["runs_not_counted"] == 25
    assert row["verdict"] == "few_runs", "25 old passes are not evidence"


def test_a_ginkgo_spec_counts_every_run_whatever_the_reader_and_matches_the_names_of_the_gate(quarantine, store) -> None:
    name = f"[It] {GINKGO} [area:billing, slow]"
    for index in range(22):
        store.add(test_id=f"Fulfillment Suite::{name}", suite_key="it-fulfillment", days_ago=0.3 + index * 0.5, version=3)
    store.add(test_id=f"Fulfillment Suite::{name}", suite_key="it-fulfillment", days_ago=0.1, passed=False)
    store.add(test_id=f"Operator Suite::[It] {GINKGO}", suite_key="it-operator", days_ago=0.1, passed=False)
    # a spec of this suite whose text only contains the entry's text is another test
    store.add(test_id=f"Fulfillment Suite::[It] {GINKGO} again and again", suite_key="it-fulfillment", days_ago=0.1, passed=False)
    row = entry_of(document(quarantine, store), "it-fulfillment-service")
    assert (row["runs_14d"], row["failures_14d"], row["runs_not_counted"]) == (23, 1, 0)
    assert row["verdict"] == "failing", "a spec of another suite with the same text is not this entry"


def test_a_wildcard_entry_matches_by_the_gates_rule(quarantine, store) -> None:
    text = 'version: 1\ntests:\n  - {suite: e2e, test: "tests/e2e/vmaas/sanity/test_name_uniqueness.py::*", ticket: OSAC-1, owner: wg-vmaas, since: 2026-12-01}\n'
    store.add(key=VMAAS_KEY, days_ago=1)
    store.add(key="tests.e2e.vmaas.sanity.test_name_uniqueness::TestNames::test_other[param]", days_ago=1, passed=False)
    store.add(key="tests.e2e.vmaas.sanity.test_other::T::test_x", days_ago=1)
    row = entry_of(document(quarantine, store, text), "e2e")
    assert (row["runs_30d"], row["failures_30d"]) == (2, 1)
    assert quarantine.node_id("tests.e2e.a.test_x::T::test_y[p]") == "tests/e2e/a/test_x.py::T::test_y[p]"


def test_a_go_unit_entry_is_not_tracked_and_not_no_data(quarantine, store) -> None:
    row = entry_of(document(quarantine, store), "go-unit:fulfillment-service")
    assert row["verdict"] == "untracked" and "not stored" in row["verdict_text"] and row["runs_30d"] is None


def test_the_runs_on_main_are_counted_apart(quarantine, store) -> None:
    store.add(key=VMAAS_KEY, trigger="scheduled", days_ago=1)
    store.add(key=VMAAS_KEY, trigger="merge_queue", days_ago=2, passed=False)
    store.add(key=VMAAS_KEY, trigger="pr", days_ago=3)
    store.add(key=VMAAS_KEY, trigger="flake", days_ago=4)
    row = entry_of(document(quarantine, store), "e2e")
    assert (row["runs_30d"], row["main_runs_30d"], row["main_failures_30d"]) == (4, 2, 1)


def test_the_summary_counts_the_verdicts(quarantine, store) -> None:
    summary = document(quarantine, store)["summary"][0]
    assert summary == {"tests": 3, "ready": 0, "failing": 0, "few_runs": 0, "no_data": 2, "untracked": 1}


def test_the_reader_version_the_page_waits_for_is_the_one_that_stores_the_failures(quarantine, trends) -> None:
    assert quarantine.E2E_READER_VERSION == trends.PARSED_CURRENT_FROM


# --- degrading ----------------------------------------------------------------------------------------------------------


def test_an_unreadable_list_is_a_note_and_no_rows(quarantine, store) -> None:
    quarantine.reset_caches()

    def refused(_url):
        raise OSError("refused")

    doc = quarantine.quarantine_document(store.path, {}, now=NOW, fetch=refused)
    assert doc["entries"] == [] and any("could not be read" in n for n in doc["notes"])


def test_the_last_good_list_is_kept_when_a_later_read_fails(quarantine, store, monkeypatch) -> None:
    document(quarantine, store)
    monkeypatch.setattr(quarantine, "LIST_TTL_SECONDS", 0.0)

    def refused(_url):
        raise OSError("refused")

    doc = quarantine.quarantine_document(store.path, {"min_runs": ["19"]}, now=NOW, fetch=refused)
    assert len(doc["entries"]) == 3 and any("last list that was read" in n for n in doc["notes"])


def test_a_missing_store_still_lists_the_entries_with_a_note(quarantine, tmp_path) -> None:
    quarantine.reset_caches()
    doc = quarantine.quarantine_document(str(tmp_path / "none.db"), {}, now=NOW, fetch=lambda _u: LIST)
    assert len(doc["entries"]) == 3 and any("no per-test rollup" in n for n in doc["notes"])


def test_the_parameters_are_bounded(quarantine, store) -> None:
    assert document(quarantine, store, min_runs=0, quiet_days=99)["criteria"]["min_runs"] == 1
    assert document(quarantine, store, min_runs="x", quiet_days=99)["criteria"] == {
        "min_runs": 20, "quiet_days": 30, "rule": "ready: at least 20 runs in the last 30 days and none of them failed",
    }


def test_the_exporter_serves_it_from_its_own_trends_file(quarantine, exporter, store, monkeypatch) -> None:
    store.now = datetime.now(UTC)  # the exporter reads the real clock: the runs are dated by it, not by a fixed day
    for index in range(3):
        store.add(key=VMAAS_KEY, days_ago=1 + index)
    quarantine.reset_caches()
    quarantine.LIST_CACHE.get(lambda _url: LIST, time.time())  # primed: the test makes no request
    monkeypatch.setattr(exporter, "CIOBS_TRENDS_FILE", Path(store.path).name, raising=False)
    doc = exporter.get_ci_observe_quarantine_json({})
    assert [e["suite"] for e in doc["entries"]] == ["e2e", "it-fulfillment-service", "go-unit:fulfillment-service"]
    assert entry_of(doc, "e2e")["runs_30d"] == 3, "it read the database the exporter is configured with"
    quarantine.reset_caches()


# --- what a reply of the list may do to the list that is kept -------------------------------------------------------------


def test_a_reply_that_does_not_pass_the_checks_never_replaces_the_list_that_is_kept(quarantine, store, monkeypatch) -> None:
    document(quarantine, store)
    monkeypatch.setattr(quarantine, "LIST_TTL_SECONDS", 0.0)
    for broken in ("tests: [oops", "- a\n- b\n", "version: 1\ntests: 5\n"):
        doc = quarantine.quarantine_document(store.path, {}, now=NOW, fetch=lambda _u, text=broken: text)
        assert len(doc["entries"]) == 3, broken
        assert any("not usable" in n and "last list that was read" in n for n in doc["notes"]), broken


def test_a_reply_that_passes_replaces_the_list_even_when_it_is_empty(quarantine, store, monkeypatch) -> None:
    document(quarantine, store)
    monkeypatch.setattr(quarantine, "LIST_TTL_SECONDS", 0.0)
    one = 'version: 1\ntests:\n  - {suite: e2e, test: "t.py::a", ticket: OSAC-1, owner: wg-core, since: 2026-12-01}\n'
    assert len(quarantine.quarantine_document(store.path, {"min_runs": ["3"]}, now=NOW, fetch=lambda _u: one)["entries"]) == 1
    empty = quarantine.quarantine_document(store.path, {"min_runs": ["4"]}, now=NOW, fetch=lambda _u: "version: 1\n")
    assert empty["entries"] == [] and empty["notes"] == []


def test_the_notes_are_also_served_as_rows_for_the_notes_table(quarantine, store) -> None:
    text = "version: 1\ntests:\n  - {suite: e2e}\n"
    doc = document(quarantine, store, text)
    assert doc["notes"] and doc["note_rows"] == [{"note": n} for n in doc["notes"]]
    assert document(quarantine, store)["note_rows"] == []
    quarantine.reset_caches()  # a list within its five minutes is not fetched again
    broken = quarantine.quarantine_document(store.path, {"min_runs": ["3"]}, now=NOW, fetch=lambda _u: "tests: [oops")
    assert broken["note_rows"] and broken["note_rows"][0]["note"] == broken["notes"][0]


def test_a_list_that_was_never_read_and_is_broken_gives_no_entries_and_says_why(quarantine, store) -> None:
    quarantine.reset_caches()
    doc = quarantine.quarantine_document(store.path, {}, now=NOW, fetch=lambda _u: "tests: [oops")
    assert doc["entries"] == [] and any("not usable" in n and "not valid YAML" in n for n in doc["notes"])


# --- what is a run, and what is tracked ---------------------------------------------------------------------------------


def test_a_run_is_one_result_however_many_rows_it_has_and_one_failed_row_fails_it(quarantine, store) -> None:
    """A reference test is run by two suites of one run: two rows, one run."""
    store.add(key=VMAAS_KEY, suite_key="vmaas", run=7001, days_ago=1)
    store.add(key=VMAAS_KEY, suite_key="bmaas", run=7001, days_ago=1)
    store.add(key=VMAAS_KEY, suite_key="vmaas", run=7002, days_ago=2)
    store.add(key=VMAAS_KEY, suite_key="bmaas", run=7002, days_ago=2, passed=False)
    row = entry_of(document(quarantine, store), "e2e")
    assert (row["runs_30d"], row["failures_30d"], row["pass_rate_30d"]) == (2, 1, 50.0)
    assert row["runs_since_failure"] == 1 and row["main_runs_30d"] == 0


def test_a_suite_that_is_not_stored_is_not_tracked_even_when_the_store_cannot_be_read(quarantine, tmp_path) -> None:
    quarantine.reset_caches()
    doc = quarantine.quarantine_document(str(tmp_path / "none.db"), {}, now=NOW, fetch=lambda _u: LIST)
    assert entry_of(doc, "go-unit:fulfillment-service")["verdict"] == "untracked"
    assert entry_of(doc, "e2e")["verdict"] == "no_data" and entry_of(doc, "it-fulfillment-service")["verdict"] == "no_data"
    assert doc["summary"][0]["untracked"] == 1
    corrupt = tmp_path / "bad.db"
    corrupt.write_bytes(b"not a database at all, just text" * 10)
    quarantine.reset_caches()
    doc = quarantine.quarantine_document(str(corrupt), {}, now=NOW, fetch=lambda _u: LIST)
    assert entry_of(doc, "go-unit:fulfillment-service")["verdict"] == "untracked"


# --- a refused address is asked once a minute, not for every refresh -----------------------------------------------------


class Fetches:
    def __init__(self, *replies):
        self.replies, self.calls = list(replies), 0

    def __call__(self, _url):
        self.calls += 1
        reply = self.replies.pop(0) if len(self.replies) > 1 else self.replies[0]
        if isinstance(reply, Exception):
            raise reply
        return reply


def test_after_a_failed_read_nothing_is_fetched_again_until_the_retry_time(quarantine) -> None:
    cache = quarantine._ListCache()
    fetch = Fetches(OSError("refused"))
    assert cache.get(fetch, 1000.0) == (None, ["the quarantine list could not be read (OSError)"])
    for later in (1001.0, 1030.0, 1059.0):
        assert cache.get(fetch, later)[0] is None and fetch.calls == 1, "no second request inside the minute"
    cache.get(fetch, 1000.0 + quarantine.LIST_RETRY_SECONDS)
    assert fetch.calls == 2, "asked again when the time is up"


def test_while_retrying_the_last_good_list_is_shown_with_the_failure_and_a_good_reply_ends_it(quarantine, monkeypatch) -> None:
    monkeypatch.setattr(quarantine, "LIST_TTL_SECONDS", 10.0)
    cache = quarantine._ListCache()
    good = 'version: 1\ntests:\n  - {suite: e2e, test: "t.py::a", ticket: OSAC-1, owner: wg-core, since: 2026-12-01}\n'
    fetch = Fetches(good, OSError("refused"), "version: 1\n")
    entries, _ = cache.get(fetch, 1000.0)
    assert len(entries) == 1
    entries, notes = cache.get(fetch, 1020.0)  # the list is stale, the read fails
    assert len(entries) == 1 and "showing the last list that was read" in notes[0] and fetch.calls == 2
    entries, notes = cache.get(fetch, 1040.0)  # inside the retry minute: no request, same answer
    assert len(entries) == 1 and "showing the last list" in notes[0] and fetch.calls == 2
    entries, notes = cache.get(fetch, 1081.0)  # time is up: a valid empty list replaces it and ends the failure
    assert entries == [] and notes == [] and fetch.calls == 3
    assert cache.get(fetch, 1082.0) == ([], []) and fetch.calls == 3, "and it is kept for its minutes"


def test_the_last_three_days_have_a_pass_rate_of_their_own(quarantine, store) -> None:
    store.add(key=VMAAS_KEY, days_ago=0.5)
    store.add(key=VMAAS_KEY, days_ago=1.5, passed=False)
    store.add(key=VMAAS_KEY, days_ago=2.5)
    store.add(key=VMAAS_KEY, days_ago=4.0, passed=False)  # older than three days: in the week, not in the three days
    row = entry_of(document(quarantine, store), "e2e")
    assert (row["runs_3d"], row["failures_3d"], row["pass_rate_3d"]) == (3, 1, 66.7)
    assert (row["runs_7d"], row["failures_7d"], row["pass_rate_7d"]) == (4, 2, 50.0)
    assert set(quarantine.FIELDS) <= set(row), "every field of the API is on every row"


def test_a_test_that_did_not_run_in_the_last_three_days_has_no_rate_for_them(quarantine, store) -> None:
    store.add(key=VMAAS_KEY, days_ago=5)
    row = entry_of(document(quarantine, store), "e2e")
    assert (row["runs_3d"], row["failures_3d"], row["pass_rate_3d"]) == (0, 0, None)
    assert row["runs_7d"] == 1
    untracked = entry_of(document(quarantine, store), "go-unit:fulfillment-service")
    assert untracked["runs_3d"] is None and untracked["pass_rate_3d"] is None and set(quarantine.FIELDS) <= set(untracked)
