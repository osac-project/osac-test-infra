#!/usr/bin/env python3
"""Read-only merge queue observations and offline comparison for osac main."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from collections import Counter, defaultdict
from collections.abc import Callable, Iterable
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, Self

import requests
from ci_observe_prs import queue_reason_text, removal_reason_class

REPOSITORY = "osac-project/osac"
BRANCH = "main"
REMOTE = f"https://github.com/{REPOSITORY}.git"
GRAPHQL = "https://api.github.com/graphql"
TOKEN_ENV = "OSAC_PREFLIGHT_GITHUB_TOKEN"
VERSION = 1
BASE_REF = "refs/heads/main"
OID = re.compile(r"[0-9a-f]{40}")
PAGE_LIMIT = 10
WARNING_VERDICTS = {"base_conflict", "predecessor_conflict"}
ADDED = "AddedToMergeQueueEvent"
REMOVED = "RemovedFromMergeQueueEvent"
SCOPE = {"version": VERSION, "repository": REPOSITORY, "branch": BRANCH}

QUEUE_QUERY = """query OsacQueue($after: String) {
  repository(owner: "osac-project", name: "osac") {
    ref(qualifiedName: "refs/heads/main") { name prefix target { __typename oid } }
    mergeQueue(branch: "main") {
      id
      configuration { mergeMethod }
      entries(first: 50, after: $after) {
        totalCount
        pageInfo { hasNextPage endCursor }
        nodes { id position enqueuedAt pullRequest { number baseRefName headRefOid } }
      }
    }
  }
}"""

# The same timeline item types used by ci_observe_prs.LIFECYCLE_QUERY. IDs let
# the comparison detect repeated pages and keep different enqueue episodes apart.
TIMELINE_QUERY = """query OsacQueueTimeline($number: Int!, $after: String) {
  repository(owner: "osac-project", name: "osac") {
    pullRequest(number: $number) {
      number
      timelineItems(
        first: 100, after: $after, itemTypes: [ADDED_TO_MERGE_QUEUE_EVENT, REMOVED_FROM_MERGE_QUEUE_EVENT]
      ) {
        totalCount
        pageInfo { hasNextPage endCursor }
        nodes {
          __typename
          ... on AddedToMergeQueueEvent { id createdAt mergeQueue { id } }
          ... on RemovedFromMergeQueueEvent { id createdAt mergeQueue { id } reason }
        }
      }
    }
  }
}"""

JSONObject = dict[str, Any]
Query = Callable[[str, JSONObject], JSONObject]


class PreflightError(Exception):
    """An observation or input could not support a verdict."""


class SnapshotChanged(PreflightError):
    """The sampled queue or a fetched ref changed."""


class ArgumentParser(argparse.ArgumentParser):
    def error(self, _message: str) -> None:
        # argparse can echo argument values, including an accidental token.
        self.exit(2, "invalid command arguments; see --help\n")


@dataclass(frozen=True)
class Entry:
    number: int
    entry_id: str
    position: int
    head_oid: str
    enqueued_at: str


@dataclass(frozen=True)
class Snapshot:
    queue_id: str
    base_oid: str
    entries: tuple[Entry, ...]


def now() -> str:
    return datetime.now(UTC).isoformat().replace("+00:00", "Z")


def timestamp(value: object) -> datetime:
    if not isinstance(value, str):
        raise PreflightError("expected a timestamp with a UTC offset")
    try:
        date = datetime.fromisoformat(value)
        if date.tzinfo is not None:
            return date.astimezone(UTC)
    except (TypeError, ValueError, OverflowError):
        pass
    raise PreflightError("expected a timestamp with a UTC offset")


def object_at(value: object, name: str) -> JSONObject:
    if not isinstance(value, dict):
        raise PreflightError(f"missing or invalid {name}")
    return value


def identifier(value: object, name: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise PreflightError(f"missing or invalid {name}")
    return value


def number_at(value: object, name: str, minimum: int = 1) -> int:
    if type(value) is not int or value < minimum:
        raise PreflightError(f"missing or invalid {name}")
    return value


def oid_at(value: object) -> str:
    if not isinstance(value, str) or not OID.fullmatch(value):
        raise PreflightError("missing or invalid Git object ID")
    return value


def graphql_data(payload: object) -> JSONObject:
    response = object_at(payload, "GraphQL response")
    if response.get("errors"):
        raise PreflightError("GitHub GraphQL returned errors")
    return object_at(response.get("data"), "GraphQL data")


def request_graphql(session: requests.Session, token: str, query: str, variables: JSONObject) -> JSONObject:
    try:
        response = session.post(
            GRAPHQL,
            json={"query": query, "variables": variables},
            headers={"Authorization": f"Bearer {token}"},
            allow_redirects=False,
            timeout=(10, 30),
        )
    except requests.RequestException:
        raise PreflightError("GitHub GraphQL request failed") from None
    if response.status_code != 200:
        raise PreflightError(f"GitHub GraphQL returned HTTP {response.status_code}")
    try:
        return graphql_data(response.json())
    except ValueError:
        raise PreflightError("GitHub GraphQL returned invalid JSON") from None


def connection_nodes(read_page: Callable[[str | None], object]) -> Iterable[JSONObject]:
    cursor = None
    cursors = set()
    expected = None
    count = 0
    for _ in range(PAGE_LIMIT):
        connection = object_at(read_page(cursor), "GraphQL connection")
        total = number_at(connection.get("totalCount"), "connection totalCount", 0)
        if expected is not None and total != expected:
            raise SnapshotChanged("connection count changed during pagination")
        expected = total
        nodes = connection.get("nodes")
        page = object_at(connection.get("pageInfo"), "pagination info")
        more = page.get("hasNextPage")
        if not isinstance(nodes, list) or type(more) is not bool:
            raise PreflightError("invalid GraphQL page")
        count += len(nodes)
        if count > total or (more and (not nodes or count >= total)):
            raise SnapshotChanged("connection page disagrees with total count")
        for node in nodes:
            yield object_at(node, "GraphQL node")
        if not more:
            if count != total:
                raise SnapshotChanged("connection ended before total count")
            return
        cursor = identifier(page.get("endCursor"), "next cursor")
        if cursor in cursors:
            raise SnapshotChanged("GraphQL cursor repeated")
        cursors.add(cursor)
    raise PreflightError(f"GraphQL pagination exceeded {PAGE_LIMIT} pages")


def read_queue(query: Query) -> Snapshot:
    identity: tuple[str, str] | None = None

    def page(after: str | None) -> object:
        nonlocal identity
        repo = object_at(query(QUEUE_QUERY, {"after": after}).get("repository"), "repository")
        ref = object_at(repo.get("ref"), "main ref")
        target = object_at(ref.get("target"), "main commit")
        if (ref.get("prefix"), ref.get("name"), target.get("__typename")) != ("refs/heads/", BRANCH, "Commit"):
            raise PreflightError("unexpected main ref or target")
        queue = object_at(repo.get("mergeQueue"), "main merge queue")
        config = object_at(queue.get("configuration"), "queue configuration")
        if config.get("mergeMethod") != "SQUASH":
            raise PreflightError("main merge queue did not report SQUASH")
        current = identifier(queue.get("id"), "queue ID"), oid_at(target.get("oid"))
        if identity is not None and current != identity:
            raise SnapshotChanged("queue or main changed during pagination")
        identity = current
        return queue.get("entries")

    entries = []
    for node in connection_nodes(page):
        pr = object_at(node.get("pullRequest"), "queued pull request")
        if pr.get("baseRefName") != BRANCH:
            raise SnapshotChanged("queued pull request no longer targets main")
        enqueued = identifier(node.get("enqueuedAt"), "enqueue timestamp")
        timestamp(enqueued)
        entries.append(
            Entry(
                number_at(pr.get("number"), "PR number"),
                identifier(node.get("id"), "entry ID"),
                number_at(node.get("position"), "queue position", 0),
                oid_at(pr.get("headRefOid")),
                enqueued,
            )
        )
    if identity is None:
        raise PreflightError("missing queue identity")
    entries.sort(key=lambda entry: entry.position)
    if entries:
        first = entries[0].position
        if (
            first not in (0, 1)
            or [entry.position for entry in entries] != list(range(first, first + len(entries)))
            or len({entry.number for entry in entries}) != len(entries)
            or len({entry.entry_id for entry in entries}) != len(entries)
        ):
            raise SnapshotChanged("queue entries or positions are duplicated or missing")
    return Snapshot(*identity, tuple(entries))


def refs(snapshot: Snapshot) -> dict[str, str]:
    pull_refs = {f"refs/pull/{entry.number}/head": entry.head_oid for entry in snapshot.entries}
    return {BASE_REF: snapshot.base_oid, **pull_refs}


class GitSandbox:
    """Git plumbing in a fresh bare repository, with no inherited Git config or credentials."""

    def __enter__(self) -> Self:
        self.directory = tempfile.TemporaryDirectory(prefix="osac-queue-")
        isolated = Path(self.directory.name)
        self.path = isolated / "objects.git"
        self.env = {
            "PATH": os.defpath,
            "HOME": str(isolated),
            "XDG_CONFIG_HOME": str(isolated),
            "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ATTR_NOSYSTEM": "1",
            "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_AUTHOR_NAME": "OSAC preflight",
            "GIT_AUTHOR_EMAIL": "preflight@example.invalid",
            "GIT_COMMITTER_NAME": "OSAC preflight",
            "GIT_COMMITTER_EMAIL": "preflight@example.invalid",
        }
        self.path.mkdir()
        try:
            self.run("init", "--bare", "--quiet", "--template=", "--object-format=sha1")
        except PreflightError:
            self.directory.cleanup()
            raise
        return self

    def __exit__(self, *_args: object) -> None:
        self.directory.cleanup()

    def run(self, operation: str, *args: str, accepted: tuple[int, ...] = (0,)) -> subprocess.CompletedProcess[bytes]:
        command = [
            "git",
            "-c",
            "credential.helper=",
            "-c",
            "protocol.allow=never",
            "-c",
            "protocol.https.allow=always",
            "-c",
            "http.followRedirects=false",
            "-c",
            "merge.renormalize=false",
            operation,
            *args,
        ]
        try:
            result = subprocess.run(
                command,
                cwd=self.path,
                env=self.env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                timeout=180,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            raise PreflightError(f"git {operation} could not run or timed out") from None
        if result.returncode not in accepted:
            raise PreflightError(f"git {operation} failed (exit {result.returncode})")
        return result

    def fetch(self, snapshot: Snapshot) -> None:
        try:
            self.run(
                "fetch",
                "--atomic",
                "--no-tags",
                "--no-recurse-submodules",
                "--no-write-fetch-head",
                "--no-auto-maintenance",
                REMOTE,
                *(f"{ref}:{ref}" for ref in refs(snapshot)),
            )
        except PreflightError:
            # A vanished ref can make the exact-ref fetch fail before verify_refs.
            try:
                self.verify_remote(snapshot)
            except SnapshotChanged:
                raise
            except PreflightError:
                pass
            raise
        self.verify_refs(snapshot)

    def verify_refs(self, snapshot: Snapshot) -> None:
        expected = refs(snapshot)
        output = self.run("for-each-ref", "--format=%(refname) %(objectname) %(objecttype)", *expected).stdout
        found = {}
        for line in output.decode("ascii").splitlines():
            ref, oid, kind = line.split()
            if ref in expected and kind == "commit":
                found[ref] = oid
        for ref, oid in expected.items():
            if found.get(ref) != oid:
                raise SnapshotChanged(f"canonical ref changed: {ref}")

    def verify_remote(self, snapshot: Snapshot) -> None:
        expected = refs(snapshot)
        output = self.run("ls-remote", "--refs", "--exit-code", REMOTE, *expected, accepted=(0, 2)).stdout
        found = {}
        for line in output.decode("ascii", errors="replace").splitlines():
            oid, separator, ref = line.partition("\t")
            if not separator or ref not in expected or ref in found:
                raise PreflightError("git ls-remote returned unexpected refs")
            found[ref] = oid_at(oid)
        if found != expected:
            raise SnapshotChanged("canonical refs changed during simulation")

    def merge(self, cumulative: str, head: str) -> tuple[str, list[str] | None]:
        result = self.run(
            "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", cumulative, head, accepted=(0, 1)
        )
        tree_bytes, separator, rest = result.stdout.partition(b"\0")
        tree = oid_at(tree_bytes.decode("ascii", errors="replace")) if separator else ""
        if not tree or (rest and not rest.endswith(b"\0")):
            raise PreflightError("git merge-tree returned invalid output")
        paths = rest[:-1].split(b"\0") if rest else []
        if any(not path for path in paths) or (paths and result.returncode == 0):
            raise PreflightError("git merge-tree returned invalid conflict paths")
        # A conflict can have no unmerged file paths, for example an unclear directory rename.
        return tree, [os.fsdecode(path) for path in paths] if result.returncode == 1 else None

    def squash(self, tree: str, parent: str) -> str:
        result = self.run("commit-tree", tree, "-p", parent, "-m", "OSAC merge queue preflight")
        return oid_at(result.stdout.decode().strip())


def simulate(git: GitSandbox, snapshot: Snapshot) -> list[JSONObject]:
    cumulative = snapshot.base_oid
    blocked_by = None
    rows = []
    for entry in snapshot.entries:
        row = {**asdict(entry), "verdict": "unknown", "paths": []}
        rows.append(row)
        if blocked_by is not None:
            row["blocked_by"] = blocked_by
            continue
        tree, paths = git.merge(cumulative, entry.head_oid)
        if paths is None:
            row["verdict"] = "clean"
            cumulative = git.squash(tree, cumulative)
            continue
        base_paths = paths if cumulative == snapshot.base_oid else git.merge(snapshot.base_oid, entry.head_oid)[1]
        row.update(
            verdict="base_conflict" if base_paths is not None else "predecessor_conflict",
            paths=paths,
            base_conflict_paths=base_paths or [],
        )
        blocked_by = entry.entry_id
    return rows


def observe(read: Callable[[], Snapshot]) -> JSONObject:
    started = now()
    snapshot = None
    try:
        snapshot = read()
        with GitSandbox() as git:
            if snapshot.entries:
                git.fetch(snapshot)
            rows = simulate(git, snapshot)
            git.verify_remote(snapshot)
            if read() != snapshot:
                raise SnapshotChanged("queue or main changed during simulation")
            result = {"status": "validated", "observed_at": now(), "entries": rows}
    except (PreflightError, OSError) as exc:
        result = {
            "status": "incomplete",
            "error": str(exc) if isinstance(exc, PreflightError) else "temporary Git storage failed",
            "changed": isinstance(exc, SnapshotChanged),
            "entries": [{**asdict(entry), "verdict": "unknown"} for entry in snapshot.entries] if snapshot else [],
        }
    if snapshot:
        result.update(queue_id=snapshot.queue_id, base_oid=snapshot.base_oid)
    return {**SCOPE, "started_at": started, "observed_at": now(), **result}


def check_scope(data: JSONObject) -> None:
    if any(data.get(key) != value for key, value in SCOPE.items()):
        raise PreflightError("input is not a version 1 osac main document")


def select_observations(
    records: Iterable[JSONObject], start: datetime, end: datetime
) -> tuple[str, list[tuple[datetime, JSONObject]]]:
    if start >= end:
        raise PreflightError("window start must precede its end")
    selected = []
    queues = set()
    for observation in records:
        check_scope(observation)
        at = timestamp(observation.get("observed_at"))
        status = observation.get("status")
        if status not in ("validated", "incomplete"):
            raise PreflightError("invalid observation status")
        if status == "validated" and start <= at < end:
            queues.add(identifier(observation.get("queue_id"), "observation queue ID"))
            selected.append((at, observation))
    if len(queues) != 1:
        raise PreflightError("window must contain validated observations of exactly one queue ID")
    return queues.pop(), sorted(selected, key=lambda pair: pair[0])


def observation_entries(observation: JSONObject) -> list[JSONObject]:
    entries = observation.get("entries")
    if not isinstance(entries, list):
        raise PreflightError("missing observation entries")
    return [object_at(entry, "observation entry") for entry in entries]


def read_timeline(query: Query, number: int) -> list[JSONObject]:
    def page(after: str | None) -> object:
        repo = object_at(query(TIMELINE_QUERY, {"number": number, "after": after}).get("repository"), "repository")
        pr = object_at(repo.get("pullRequest"), "timeline pull request")
        if pr.get("number") != number:
            raise PreflightError("timeline returned the wrong pull request")
        return pr.get("timelineItems")

    return timeline_events(list(connection_nodes(page)))


def event_queue(event: JSONObject) -> str | None:
    queue = event.get("mergeQueue")
    return None if queue is None else identifier(object_at(queue, "event queue").get("id"), "event queue ID")


def timeline_events(raw: object) -> list[JSONObject]:
    if not isinstance(raw, list):
        raise PreflightError("missing timeline events")
    ids = set()
    events = []
    for raw_event in raw:
        event = object_at(raw_event, "timeline event")
        event_id = identifier(event.get("id"), "timeline event ID")
        if event_id in ids:
            raise SnapshotChanged("timeline event ID repeated")
        ids.add(event_id)
        timestamp(event.get("createdAt"))
        event_queue(event)
        kind = event.get("__typename")
        if kind not in (ADDED, REMOVED):
            raise PreflightError("unexpected queue timeline event type")
        if kind == REMOVED and event.get("reason") is not None and not isinstance(event["reason"], str):
            raise PreflightError("invalid queue removal reason")
        events.append(event)
    return events


def export_timeline(query: Query, records: list[JSONObject], start_text: str, end_text: str) -> JSONObject:
    start, end = timestamp(start_text), timestamp(end_text)
    if end > datetime.now(UTC):
        raise PreflightError("timeline window must have ended before export")
    queue_id, selected = select_observations(records, start, end)
    numbers = sorted(
        {number_at(row.get("number"), "PR number") for _, record in selected for row in observation_entries(record)}
    )
    if len(numbers) > 100:
        raise PreflightError("timeline export is limited to 100 observed PRs; narrow the window")
    pull_requests = []
    for number in numbers:
        try:
            events = read_timeline(query, number)
            pull_requests.append(
                {
                    "number": number,
                    "status": "complete",
                    "events": [event for event in events if timestamp(event["createdAt"]) < end],
                }
            )
        except PreflightError as exc:
            pull_requests.append({"number": number, "status": "unavailable", "error": str(exc)})
    return {
        **SCOPE,
        "queue_id": queue_id,
        "window_start": start_text,
        "window_end": end_text,
        "exported_at": now(),
        "pull_requests": pull_requests,
    }


def reason_class(event: JSONObject) -> str:
    reason = queue_reason_text(event.get("reason")).strip().lower()
    if not reason:
        return "missing"
    if reason == "merged":
        return "merged"
    # The dashboard's conflict class also includes branch protection. Count
    # only an explicit conflict reason here, and never infer one from runs.
    if re.fullmatch(r"(?:merge )?conflicts?(?:[.!])?", reason):
        return "conflict"
    classification = removal_reason_class(reason=reason)
    return classification if classification not in ("conflict", "other") else "ambiguous"


def match_removal(
    events: list[JSONObject], queue_id: str, enqueued: datetime, warned: datetime
) -> tuple[str, JSONObject | None]:
    relevant = [(timestamp(event["createdAt"]), event) for event in events if event_queue(event) in (queue_id, None)]
    additions = [at for at, event in relevant if event["__typename"] == ADDED and event_queue(event) == queue_id]
    if additions.count(enqueued) != 1:
        return ("ambiguous_match" if enqueued in additions else "unverified"), None
    next_add = min((at for at in additions if at > enqueued), default=None)
    episode = [(at, event) for at, event in relevant if at >= enqueued and (next_add is None or at <= next_add)]
    removals = [(at, event) for at, event in episode if event["__typename"] == REMOVED]
    if any(event_queue(event) is None for _, event in episode) or len(removals) > 1:
        return "ambiguous_match", None
    if not removals:
        return "unverified", None
    at, event = removals[0]
    if (next_add is not None and at == next_add) or at <= warned:
        return "ambiguous_match", None
    reason = reason_class(event)
    outcome = {
        "conflict": "confirmed_conflict",
        "missing": "missing_reason",
        "ambiguous": "ambiguous_reason",
        "merged": "merged",
    }.get(reason, "other_removal")
    return outcome, event


def compare(records: list[JSONObject], export: JSONObject) -> JSONObject:
    check_scope(export)
    start, end = timestamp(export.get("window_start")), timestamp(export.get("window_end"))
    if timestamp(export.get("exported_at")) < end:
        raise PreflightError("timeline export predates its window end")
    queue_id, selected = select_observations(records, start, end)
    if export.get("queue_id") != queue_id:
        raise PreflightError("timeline export and observations refer to different queues")
    observations = defaultdict(list)
    episodes = {}
    enqueue_times = defaultdict(set)
    pr_samples = defaultdict(list)
    for at, snapshot in selected:
        seen = set()
        for row in observation_entries(snapshot):
            entry_id = identifier(row.get("entry_id"), "entry ID")
            if entry_id in seen or row.get("verdict") not in (*WARNING_VERDICTS, "clean", "unknown"):
                raise PreflightError("observation repeats an entry or has an invalid verdict")
            seen.add(entry_id)
            oid_at(row.get("head_oid"))
            number = number_at(row.get("number"), "PR number")
            enqueued = timestamp(row.get("enqueued_at"))
            if episodes.setdefault(entry_id, (number, enqueued)) != (number, enqueued):
                raise PreflightError("an entry ID changed pull request or enqueue time")
            enqueue_times[number].add(enqueued)
            pr_samples[number].append((at, entry_id))
            observations[entry_id].append((at, row))
    episode_counts = Counter(episodes.values())

    timelines = {}
    removal_counts: Counter[str] = Counter()
    unscoped = 0
    for raw_item in export["pull_requests"]:
        item = object_at(raw_item, "timeline pull request")
        number = number_at(item.get("number"), "timeline PR number")
        if number in timelines or number not in enqueue_times:
            raise PreflightError("timeline export repeats a pull request or includes an unobserved pull request")
        status = item.get("status")
        if status not in ("complete", "unavailable"):
            raise PreflightError("invalid timeline status")
        events = None if status == "unavailable" else timeline_events(item.get("events"))
        if events is not None:
            events = [event for event in events if timestamp(event["createdAt"]) < end]
        timelines[number] = events
        for event in events or []:
            if event["__typename"] != REMOVED or not start <= timestamp(event["createdAt"]) < end:
                continue
            event_id = event_queue(event)
            if event_id == queue_id:
                removal_counts[reason_class(event)] += 1
            elif event_id is None:
                unscoped += 1

    warnings = []
    for entry_id, samples in observations.items():
        number, enqueued = episodes[entry_id]
        warned = next(((at, row) for at, row in samples if row["verdict"] in WARNING_VERDICTS), None)
        if warned is None:
            continue
        first_at, first_row = warned
        head = oid_at(first_row.get("head_oid"))
        events = timelines.get(number)
        outcome, removal = (
            match_removal(events, queue_id, enqueued, first_at) if events is not None else ("unverified", None)
        )
        removal_at = end
        if episode_counts[number, enqueued] > 1:
            outcome, removal = "ambiguous_match", None
        elif removal is not None:
            at = timestamp(removal["createdAt"])
            conflicting_sample = any(
                first_at <= sampled_at <= at and other_id != entry_id for sampled_at, other_id in pr_samples[number]
            )
            if (
                samples[-1][0] >= at
                or conflicting_sample
                or any(enqueued < other <= at for other in enqueue_times[number])
            ):
                outcome, removal = "ambiguous_match", None
            else:
                removal_at = at
        later = [(at, row) for at, row in samples if first_at < at < removal_at]
        if any(row["head_oid"] != head for _, row in later):
            outcome, removal = "ambiguous_match", None
        cleared = next((at for at, row in later if row["verdict"] == "clean" and row["head_oid"] == head), None)
        warnings.append(
            {
                "entry_id": entry_id,
                "number": number,
                "verdict": first_row["verdict"],
                "first_warning_at": first_at.isoformat(),
                "outcome": outcome,
                "cleared_at": cleared.isoformat().replace("+00:00", "Z") if cleared else None,
                "removal_event_id": removal["id"] if removal else None,
                "warning_to_ejection_seconds": (removal_at - first_at).total_seconds()
                if outcome == "confirmed_conflict"
                else None,
            }
        )

    return {
        **SCOPE,
        "queue_id": queue_id,
        "window_start": export["window_start"],
        "window_end": export["window_end"],
        "timeline_exported_at": export["exported_at"],
        "validated_observations": len(selected),
        "observed_entries": len(observations),
        "observed_pull_requests": len(enqueue_times),
        "observed_pull_requests_with_complete_timeline": sum(
            timelines.get(number) is not None for number in enqueue_times
        ),
        "confirmed_conflict_removals": removal_counts["conflict"],
        "removals_by_reason": dict(removal_counts),
        "removals_with_unknown_queue": unscoped,
        "warnings_cleared": sum(row["cleared_at"] is not None for row in warnings),
        "warnings_by_outcome": dict(Counter(row["outcome"] for row in warnings)),
        "warnings": warnings,
    }


def read_json(path: Path) -> JSONObject:
    try:
        with path.open(encoding="utf-8") as source:
            return object_at(json.load(source), "timeline export")
    except (OSError, ValueError):
        raise PreflightError("unable to read the timeline JSON file") from None


def read_observations(path: Path) -> list[JSONObject]:
    try:
        with path.open(encoding="utf-8") as source:
            return [object_at(json.loads(line), "observation") for line in source if line.strip()]
    except (OSError, ValueError):
        raise PreflightError("unable to read the observations JSON Lines file") from None


def main(argv: list[str] | None = None) -> int:
    parser = ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    scan = commands.add_parser("scan", help="report one or more queue observations as JSON Lines")
    scan.add_argument("--observations", type=int, default=1, choices=range(1, 11), metavar="1-10")
    scan.add_argument(
        "--interval",
        type=int,
        default=60,
        choices=range(10, 301),
        metavar="10-300",
        help="seconds between observations",
    )
    export = commands.add_parser("export-timeline", help="read dated GitHub timeline evidence for observed PRs")
    export.add_argument("observations_file", type=Path)
    export.add_argument("--start", required=True, help="inclusive ISO timestamp with UTC offset")
    export.add_argument("--end", required=True, help="exclusive ISO timestamp with UTC offset")
    comparison = commands.add_parser("compare", help="compare observations with a local timeline export")
    comparison.add_argument("observations_file", type=Path)
    comparison.add_argument("timeline_file", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.command == "compare":
            print(json.dumps(compare(read_observations(args.observations_file), read_json(args.timeline_file))))
            return 0
        token = os.environ.get(TOKEN_ENV)
        if not token or not token.strip():
            raise PreflightError(f"set {TOKEN_ENV} using your authorized read-only credential")
        with requests.Session() as session:
            session.trust_env = False

            def query(text: str, variables: JSONObject) -> JSONObject:
                return request_graphql(session, token, text, variables)

            if args.command == "export-timeline":
                result = export_timeline(query, read_observations(args.observations_file), args.start, args.end)
                print(json.dumps(result))
                return 2 if any(item["status"] != "complete" for item in result["pull_requests"]) else 0
            incomplete = False
            for index in range(args.observations):
                if index:
                    time.sleep(args.interval)
                result = observe(lambda: read_queue(query))
                print(json.dumps(result), flush=True)
                if result.get("changed"):
                    # One immediate recheck with fresh objects and a new snapshot.
                    result = observe(lambda: read_queue(query))
                    print(json.dumps(result), flush=True)
                incomplete |= result["status"] == "incomplete"
            return 2 if incomplete else 0
    except (PreflightError, KeyError, TypeError) as exc:
        message = str(exc) if isinstance(exc, PreflightError) else "input document is missing a required field"
        print(message, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
