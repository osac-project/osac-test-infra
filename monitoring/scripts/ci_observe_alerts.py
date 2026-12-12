"""The alert episode recorder: every firing of the CI's alerts, on record.

Why this exists: during the December 9-12 CI storm, DiskAlmostFull fired
three times on the monitoring host, each for a 10-20 minute window. A later
investigation queried Prometheus's ALERTS series with a one-hour step and
concluded "no alerts fired" -- a sampling artifact: an alert that lives
twenty minutes disappears from a coarse step. Prometheus only answers what
is firing *now* (its /api/v1/alerts holds the pending and firing alerts,
nothing else), so an alert nobody watched while it burned is gone minutes
later. Current alerts must be recorded as they happen, and the record must
answer windows.

Each run (ci-observe-alerts.timer, about once a minute) reads
{CI_OBSERVE_PROMETHEUS_URL}/api/v1/alerts and appends what it sees to the
alerts_history table in trends.db -- one row per alert *episode*: an alert
that keeps firing (or stays pending) is seen by poll after poll and one row
grows with it; when a poll no longer sees it, the episode is closed by
silence (nothing more is written; a later re-firing carries a new activeAt
and opens a new row).

Honest semantics, because an investigation reads this record as evidence:

- fingerprint: the alertname plus the sorted kept labels (below). It
  matches Prometheus's own identity rule -- every label of the series is
  part of the alert's identity -- restricted to the labels that say what
  fired.
- active_since: Prometheus's activeAt, truncated to seconds, the anchor of
  the episode. The (fingerprint, active_since) pair IS the episode: the
  pair is unique in the table, so a resolved-and-refired alert can never
  extend an old episode. active_since is when Prometheus says the alert
  became active, not when the recorder first saw it -- an anchor the
  episode was later to, honestly.
- seen_until: the last poll that saw the alert alive -- "alive as of", NOT
  the resolve instant. A minutely recorder resolves an episode to within a
  minute; the read side says so instead of guessing. An episode whose
  seen_until equals the recorder's last successful poll is still live.
- state: the last state observed (firing or pending). A pending -> firing
  transition inside one episode updates the field; the episode is one row.
- If the poll cannot be read (Prometheus down, a non-200 answer, a shape
  that is not an alerts document), nothing is written, the pass is not
  recorded, and the script exits non-zero: a failed poll must never look
  like a quiet minute. Episodes are never closed by a failed poll.

Labels: only the ones that identify what fired are kept (KEEP_LABELS); the
scrape's plumbing and per-series noise are dropped from both the row and
the fingerprint.

Pruning matches the ci-observe retention: episodes not seen for
CI_OBSERVE_KEEP_DAYS (90) days are deleted.

Run inside the workflow-exporter container (the ci-observe-alerts systemd
unit, like the spans and logs rollups):

    podman exec workflow-exporter python3 /app/ci_observe_alerts.py
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import re
import sqlite3
import sys
from datetime import UTC, datetime, timedelta

import requests

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ci_observe_phases as phases

logger = logging.getLogger(__name__)

CACHE_DIR = os.getenv("CACHE_DIR", os.path.expanduser("~/.monitoring-server/data"))
TRENDS_DB = os.path.join(CACHE_DIR, "trends.db")
PROMETHEUS_URL = os.getenv("CI_OBSERVE_PROMETHEUS_URL", "http://127.0.0.1:9091").rstrip("/")
KEEP_DAYS = int(os.getenv("CI_OBSERVE_KEEP_DAYS", "90"))
HTTP_TIMEOUT_SECONDS = 10

# The labels that identify what fired, for a person reading the record
# (the live shapes, verified against the central Prometheus on 2026-12-12):
# instance is the machine or reporting host (the friendly name, "central"
# or a runner host); name is the runner (GitHubRunnerOffline); unit is the
# systemd unit (ServiceDown); store is the ci-observe store (the
# CiObserve* alerts); org is the GitHub org of the queue; kind and owner
# name an Autopilot event; mountpoint is the filesystem a disk alert is
# about; severity is the level the rule pinned (part of the alert's
# identity for Prometheus too, so a severity edit is a new episode); job
# and role are kept because ExporterDown fires per scrape job -- the
# central machine's exporters all share instance "central", and only job
# tells one from another (for the fleet targets job/role repeat the
# instance and stay as harmless context). Everything else is scrape
# plumbing or per-series noise (id, os, busy, status, labels, fstype,
# device): dropped from both the fingerprint and the row.
KEEP_LABELS = (
    "alertname", "instance", "job", "role", "name", "unit", "store", "org", "kind",
    "owner", "severity", "mountpoint",
)

SCHEMA = """
CREATE TABLE IF NOT EXISTS alerts_history (
    id INTEGER PRIMARY KEY,
    fingerprint TEXT NOT NULL,
    alertname TEXT NOT NULL,
    labels_json TEXT NOT NULL DEFAULT '{}',
    state TEXT NOT NULL,
    active_since TEXT NOT NULL,
    seen_until TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_alerts_history_episode
    ON alerts_history(fingerprint, active_since);
CREATE INDEX IF NOT EXISTS idx_alerts_history_seen ON alerts_history(seen_until);
"""

# Prometheus's activeAt, e.g. "2026-12-11T16:21:46.002292554Z" (nanosecond
# fractions -- the live answer carries nine digits). The second-precision
# prefix is the episode anchor; two activeAt inside one second of each
# other are one episode, which the record cannot tell apart anyway.
ACTIVE_AT_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})")


def keep_labels(labels: dict) -> dict:
    """The labels that identify what fired, sorted by name (the order the
    fingerprint and the stored row share)."""
    kept = {name: str(labels[name]) for name in KEEP_LABELS if labels.get(name) not in (None, "")}
    return dict(sorted(kept.items()))


def fingerprint(alertname: str, labels: dict) -> str:
    """The episode identity: the alert name plus its sorted kept labels.
    Readable on purpose -- a row's fingerprint names the alert it is."""
    return alertname + "|" + ",".join(f"{name}={labels[name]}" for name in labels)


def normalize_active_at(value: str) -> str | None:
    """activeAt as a second-precision UTC stamp, or None when Prometheus
    named no anchor. The caller falls back to the poll time; a warning is
    logged there, because a missing activeAt is a Prometheus behaving
    strangely, not a quiet minute."""
    match = ACTIVE_AT_RE.match(str(value or "").strip())
    if match is None:
        return None
    return match.group(1) + "Z"


def fetch_alerts(prometheus_url: str) -> list[dict]:
    """The active alerts (pending and firing), each as
    {labels, state, active_since}, or ValueError naming the failure for
    every way the read can fail -- the same checks the fleet endpoints of
    the exporter make, so a failed poll says why instead of recording a
    quiet minute that never was."""
    try:
        response = requests.get(f"{prometheus_url}/api/v1/alerts", timeout=HTTP_TIMEOUT_SECONDS)
    except requests.exceptions.RequestException as error:
        raise ValueError(f"the request failed: {error}") from error
    if not response.ok:
        raise ValueError(f"HTTP {response.status_code}: {(response.text or '')[:200]}")
    try:
        document = response.json()
    except ValueError as error:
        raise ValueError("the answer is not JSON") from error
    data = document.get("data") if isinstance(document, dict) else None
    alerts = data.get("alerts") if isinstance(data, dict) else None
    if not isinstance(document, dict) or document.get("status") != "success" or not isinstance(alerts, list):
        raise ValueError("the answer is not a successful alerts document")
    out = []
    for entry in alerts:
        labels = entry.get("labels") if isinstance(entry, dict) else None
        alertname = str((labels or {}).get("alertname") or "")
        if not alertname:
            logger.warning("a %s alert entry names no alertname; it is not recorded",
                           type(entry).__name__)
            continue
        out.append({
            "alertname": alertname,
            "labels": labels if isinstance(labels, dict) else {},
            "state": str(entry.get("state") or ""),
            # activeAt is only missing from a Prometheus that changed shape;
            # the poll time is the honest anchor then, and the log says so.
            "active_at": str(entry.get("activeAt") or ""),
        })
    return out


def open_db(path: str) -> sqlite3.Connection:
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    conn = sqlite3.connect(path, timeout=10)
    conn.row_factory = sqlite3.Row
    conn.executescript(SCHEMA)
    conn.commit()
    return conn


def record(conn: sqlite3.Connection, alerts: list[dict], now: datetime) -> dict:
    """One poll's writes, in one transaction: every seen alert refreshes its
    episode's seen_until and state, an alert whose (fingerprint, active_since)
    pair has no row opens one, and every write keys on that pair -- which is
    why a concurrent run is harmless: SQLite serializes the transactions and
    both runs write the same episode the same way. Returns what happened.

    Episodes are never closed here: a poll that stops seeing an alert simply
    stops touching its row, and seen_until stays at the last poll that saw
    it (see the module docstring -- the read side says what that means)."""
    stamp = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    opened = refreshed = unanchored = 0
    with conn:
        for alert in alerts:
            labels = keep_labels(alert["labels"])
            active_since = normalize_active_at(alert["active_at"])
            if active_since is None:
                unanchored += 1
                active_since = stamp
            mark = fingerprint(alert["alertname"], labels)
            cursor = conn.execute(
                "UPDATE alerts_history SET seen_until = ?, state = ?"
                " WHERE fingerprint = ? AND active_since = ?",
                (stamp, alert["state"], mark, active_since),
            )
            if cursor.rowcount:
                refreshed += 1
            else:
                conn.execute(
                    "INSERT OR IGNORE INTO alerts_history"
                    " (fingerprint, alertname, labels_json, state, active_since, seen_until)"
                    " VALUES (?, ?, ?, ?, ?, ?)",
                    (mark, alert["alertname"], json.dumps(labels), alert["state"], active_since, stamp),
                )
                opened += 1
        if unanchored:
            logger.warning("%d alert(s) named no activeAt; their episode is anchored at this poll", unanchored)
    return {"alerts": len(alerts), "opened": opened, "refreshed": refreshed, "unanchored": unanchored}


def prune(conn: sqlite3.Connection, now: datetime) -> int:
    """Delete episodes not seen for KEEP_DAYS days (seen_until, the episode's
    end: an episode alive within the retention stays whole)."""
    cutoff = (now - timedelta(days=KEEP_DAYS)).strftime("%Y-%m-%dT%H:%M:%SZ")
    with conn:
        deleted = conn.execute("DELETE FROM alerts_history WHERE seen_until < ?", (cutoff,)).rowcount
    return deleted


def main(argv=None, now=None) -> int:
    parser = argparse.ArgumentParser(description="Record the CI's alert episodes from Prometheus.")
    parser.add_argument("--prometheus-url", default=None, help="the monitoring Prometheus's base URL")
    parser.add_argument("--trends-db", default=None, help="path of trends.db")
    args = parser.parse_args(argv)
    logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO").upper(), format="%(asctime)s %(levelname)s %(message)s")

    prometheus_url = (args.prometheus_url or PROMETHEUS_URL).rstrip("/")
    trends_db = args.trends_db or TRENDS_DB
    now = now or datetime.now(UTC)
    try:
        alerts = fetch_alerts(prometheus_url)
    except ValueError as error:
        # Nothing is written and no pass is recorded: a failed poll must
        # never read as a minute without alerts, and a stale pass time must
        # stay behind so the read side can say the recorder is behind.
        logger.error("the alert recorder read nothing: Prometheus could not be read at %s: %s",
                     prometheus_url, error)
        return 1
    conn = open_db(trends_db)
    try:
        deleted = prune(conn, now)
        counts = record(conn, alerts, now)
        # A successful poll is a pass even when no alert is active: the
        # pass time is how the read side tells "no alerts" from "the
        # recorder is not running".
        phases.record_pass(conn, "alerts", now, f"{counts['alerts']} alert(s) active")
        logger.info("recorded %d alert(s): %d episode(s) opened, %d refreshed, %d pruned",
                    counts["alerts"], counts["opened"], counts["refreshed"], deleted)
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
