"""Offline contract tests for the opt-in merge queue pilot."""

from __future__ import annotations

import json
import subprocess
from collections.abc import Iterator
from pathlib import Path
from types import ModuleType
from typing import Any

import pytest
from conftest import SCRIPTS_DIR, _load

START = "2026-01-01T00:00:00Z"
ENQUEUED = "2026-01-01T00:01:00Z"
WARNING = "2026-01-01T00:02:00Z"
REMOVAL = "2026-01-01T00:04:00Z"
END = "2026-01-01T01:00:00Z"
BASE = "a" * 40
HEAD = "b" * 40


@pytest.fixture
def pilot(monkeypatch: pytest.MonkeyPatch) -> ModuleType:
    monkeypatch.syspath_prepend(str(SCRIPTS_DIR))
    return _load("merge_queue_preflight", "merge_queue_preflight.py")


def entry_node(number: int, position: int = 1) -> dict[str, Any]:
    return {
        "id": f"entry-{number}",
        "position": position,
        "enqueuedAt": ENQUEUED,
        "pullRequest": {"number": number, "baseRefName": "main", "headRefOid": HEAD},
    }


def queue_page(nodes: list[Any], count: int, cursor: str | None = None, base: str = BASE) -> dict[str, Any]:
    return {
        "repository": {
            "ref": {"name": "main", "prefix": "refs/heads/", "target": {"oid": base, "__typename": "Commit"}},
            "mergeQueue": {
                "id": "queue",
                "configuration": {"mergeMethod": "SQUASH"},
                "entries": {
                    "nodes": nodes,
                    "totalCount": count,
                    "pageInfo": {"hasNextPage": cursor is not None, "endCursor": cursor},
                },
            },
        }
    }


def test_queue_reads_every_page_and_preserves_entry_identity(pilot: ModuleType) -> None:
    pages = {None: queue_page([entry_node(11)], 2, "next"), "next": queue_page([entry_node(12, 2)], 2)}
    snapshot = pilot.read_queue(lambda _query, variables: pages[variables["after"]])
    assert snapshot.base_oid == BASE
    assert snapshot.queue_id == "queue"
    assert [(entry.number, entry.position, entry.entry_id, entry.head_oid) for entry in snapshot.entries] == [
        (11, 1, "entry-11", HEAD),
        (12, 2, "entry-12", HEAD),
    ]


@pytest.mark.parametrize(
    "later",
    [
        queue_page([entry_node(11, 2)], 2),
        queue_page([entry_node(12, 1)], 2),
        queue_page([entry_node(12, 2)], 2, base="c" * 40),
        queue_page([None], 2),
        queue_page([], 2),
        queue_page([entry_node(12, 2)], 3),
        {"repository": {"mergeQueue": None}},
    ],
)
def test_inconsistent_or_missing_queue_pages_are_incomplete(pilot: ModuleType, later: dict[str, Any]) -> None:
    pages = iter([queue_page([entry_node(11)], 2, "next"), later])
    with pytest.raises(pilot.PreflightError):
        pilot.read_queue(lambda *_args: next(pages))


@pytest.mark.parametrize("payload", [{"errors": [{"message": "refused"}], "data": {}}, {"data": None}])
def test_graphql_error_or_null_is_not_an_empty_queue(pilot: ModuleType, payload: dict[str, Any]) -> None:
    with pytest.raises(pilot.PreflightError):
        pilot.graphql_data(payload)


def test_graphql_redirect_is_refused_without_echoing_response(
    pilot: ModuleType, capsys: pytest.CaptureFixture[str]
) -> None:
    class Redirect:
        status_code = 302

    class Session:
        def post(self, url: str, **options: object) -> Redirect:
            assert url == "https://api.github.com/graphql"
            assert options["allow_redirects"] is False
            assert options["headers"] == {"Authorization": "Bearer fixture-value"}
            return Redirect()

    with pytest.raises(pilot.PreflightError, match="HTTP 302") as raised:
        pilot.request_graphql(Session(), "fixture-value", "query", {})
    assert "fixture-value" not in str(raised.value)
    assert not capsys.readouterr().out


@pytest.fixture
def graph(pilot: ModuleType, tmp_path: Path) -> Iterator[tuple[Any, dict[str, str]]]:
    with pilot.GitSandbox() as git_objects:
        yield git_objects, fixture_commits(tmp_path, git_objects.path, git_objects.env)


def fixture_commits(tmp_path: Path, destination: Path, env: dict[str, str]) -> dict[str, str]:
    source = tmp_path / "source"
    source.mkdir()

    def git(*args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(source), *args], env=env, check=True, capture_output=True, text=True
        ).stdout.strip()

    git("init", "--quiet", "--initial-branch=main", "--template=")
    path = source / "shared.txt"

    def commit(text: str, name: str, filename: Path = path) -> str:
        filename.write_text(text, encoding="utf-8")
        git("add", ".")
        git("commit", "--quiet", "-m", name)
        return git("rev-parse", "HEAD")

    root = commit("original\n", "root")
    base = commit("main change\n", "main")
    git("checkout", "--quiet", "--detach", root)
    base_conflict = commit("PR edit\n", "base conflict")
    git("checkout", "--quiet", "--detach", base)
    first = commit("first edit\n", "first")
    stacked = commit("stacked edit\n", "stacked")
    git("checkout", "--quiet", "--detach", base)
    second = commit("second edit\n", "second")
    clean = commit("other file\n", "other", source / "other.txt")
    pull_heads = {11: first, 12: second, 13: clean, 14: base_conflict, 15: stacked}
    pull_refs = {f"refs/pull/{number}/head": oid for number, oid in pull_heads.items()}
    for ref, oid in pull_refs.items():
        git("update-ref", ref, oid)
    subprocess.run(
        [
            "git",
            "-C",
            str(destination),
            "fetch",
            "--quiet",
            "--no-tags",
            str(source),
            *(f"{ref}:{ref}" for ref in ("refs/heads/main", *pull_refs)),
        ],
        env=env,
        check=True,
        capture_output=True,
    )
    return dict(base=base, first=first, second=second, clean=clean, conflict=base_conflict, stacked=stacked)


def test_conditional_conflict_clears_after_removing_precursor(pilot: ModuleType, graph: tuple[Any, Any]) -> None:
    git, oids = graph
    first = pilot.Entry(11, "first", 1, oids["first"], ENQUEUED)
    second = pilot.Entry(12, "second", 2, oids["second"], ENQUEUED)
    third = pilot.Entry(13, "third", 3, oids["clean"], ENQUEUED)
    initial = pilot.Snapshot("queue", oids["base"], (first, second, third))
    rows = pilot.simulate(git, initial)
    assert [row["verdict"] for row in rows] == ["clean", "predecessor_conflict", "unknown"]
    assert rows[1]["paths"] == ["shared.txt"]
    recheck = pilot.Snapshot("queue", oids["base"], (pilot.Entry(12, "second", 1, oids["second"], ENQUEUED),))
    assert pilot.simulate(git, recheck)[0]["verdict"] == "clean"


def test_squash_parent_is_only_the_previous_cumulative_commit(pilot: ModuleType, graph: tuple[Any, Any]) -> None:
    git, oids = graph
    tree, _paths = git.merge(oids["base"], oids["first"])
    squashed = git.squash(tree, oids["base"])
    parents = git.run("rev-list", "--parents", "-n", "1", squashed).stdout.decode().split()
    assert parents == [squashed, oids["base"]]
    snapshot = pilot.Snapshot(
        "queue",
        oids["base"],
        (
            pilot.Entry(11, "first", 1, oids["first"], ENQUEUED),
            pilot.Entry(15, "stacked", 2, oids["stacked"], ENQUEUED),
        ),
    )
    assert pilot.simulate(git, snapshot)[1]["verdict"] == "predecessor_conflict"


def test_base_conflict_and_missing_object_are_distinct(pilot: ModuleType, graph: tuple[Any, Any]) -> None:
    git, oids = graph
    conflict = pilot.Entry(14, "conflict", 1, oids["conflict"], ENQUEUED)
    snapshot = pilot.Snapshot("queue", oids["base"], (conflict,))
    assert pilot.simulate(git, snapshot)[0]["verdict"] == "base_conflict"
    with pytest.raises(pilot.PreflightError, match="merge-tree"):
        git.merge(oids["base"], HEAD)


def test_merge_tree_conflict_without_reported_paths_still_blocks_the_queue(
    pilot: ModuleType, monkeypatch: pytest.MonkeyPatch
) -> None:
    with pilot.GitSandbox() as git:

        def run(operation: str, *_args: str, **_kwargs: object) -> subprocess.CompletedProcess[bytes]:
            assert operation == "merge-tree"
            # Git emits no conflicted-file rows for some directory conflicts.
            return subprocess.CompletedProcess([], 1, stdout=f"{BASE}\0".encode())

        monkeypatch.setattr(git, "run", run)
        entries = (pilot.Entry(11, "first", 1, HEAD, ENQUEUED), pilot.Entry(12, "second", 2, HEAD, ENQUEUED))
        rows = pilot.simulate(git, pilot.Snapshot("queue", BASE, entries))
        assert [(row["verdict"], row["paths"]) for row in rows] == [("base_conflict", []), ("unknown", [])]


def test_git_ref_verification_detects_a_moved_head(pilot: ModuleType, graph: tuple[Any, Any]) -> None:
    git, oids = graph
    snapshot = pilot.Snapshot("queue", oids["base"], (pilot.Entry(11, "first", 1, oids["second"], ENQUEUED),))
    with pytest.raises(pilot.SnapshotChanged, match="ref"):
        git.verify_refs(snapshot)


def test_remote_ref_revalidation_and_fetch_environment(pilot: ModuleType, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv(pilot.TOKEN_ENV, "fixture-value")
    monkeypatch.setenv("GIT_CONFIG_COUNT", "1")
    git = pilot.GitSandbox()
    expected = [BASE, "c" * 40]
    with git:

        def run(command: list[str], **options: object) -> subprocess.CompletedProcess[bytes]:
            env = options["env"]
            assert isinstance(env, dict)
            assert pilot.TOKEN_ENV not in env
            assert "GIT_CONFIG_COUNT" not in env
            assert "fixture-value" not in command
            assert "ls-remote" in command
            assert command[-3:] == [pilot.REMOTE, "refs/heads/main", "refs/pull/11/head"]
            stdout = f"{expected.pop(0)}\trefs/heads/main\n{HEAD}\trefs/pull/11/head\n".encode()
            return subprocess.CompletedProcess(command, 0, stdout=stdout)

        monkeypatch.setattr(pilot.subprocess, "run", run)
        snapshot = pilot.Snapshot("queue", BASE, (pilot.Entry(11, "first", 1, HEAD, ENQUEUED),))
        git.verify_remote(snapshot)
        with pytest.raises(pilot.SnapshotChanged, match="refs changed"):
            git.verify_remote(snapshot)


@pytest.mark.parametrize("ref_changed", [True, False])
def test_failed_fetch_rechecks_whether_the_public_refs_changed(
    pilot: ModuleType, monkeypatch: pytest.MonkeyPatch, ref_changed: bool
) -> None:
    with pilot.GitSandbox() as git:

        def run(operation: str, *args: str, **_kwargs: object) -> subprocess.CompletedProcess[bytes]:
            if operation == "fetch":
                assert args[-3:] == (
                    pilot.REMOTE,
                    "refs/heads/main:refs/heads/main",
                    "refs/pull/11/head:refs/pull/11/head",
                )
                raise pilot.PreflightError("git fetch failed")
            assert operation == "ls-remote"
            lines = f"{BASE}\trefs/heads/main\n"
            if not ref_changed:
                lines += f"{HEAD}\trefs/pull/11/head\n"
            return subprocess.CompletedProcess([], 0, stdout=lines.encode())

        monkeypatch.setattr(git, "run", run)
        snapshot = pilot.Snapshot("queue", BASE, (pilot.Entry(11, "first", 1, HEAD, ENQUEUED),))
        with pytest.raises(pilot.PreflightError) as raised:
            git.fetch(snapshot)
        assert isinstance(raised.value, pilot.SnapshotChanged) is ref_changed


@pytest.mark.parametrize("failure", ["changed", "api", "git"])
def test_observation_discards_unvalidated_results(
    pilot: ModuleType, monkeypatch: pytest.MonkeyPatch, failure: str
) -> None:
    snapshot = pilot.Snapshot("queue", BASE, (pilot.Entry(11, "first", 1, HEAD, ENQUEUED),))

    def read() -> object:
        if failure == "api":
            raise pilot.PreflightError("API failed")
        return pilot.Snapshot("queue", "c" * 40, snapshot.entries)

    reader = iter([lambda: snapshot, read])

    def simulate(_git: object, _snapshot: object) -> list[dict[str, Any]]:
        if failure == "git":
            raise pilot.PreflightError("git failed")
        return [{"verdict": "clean"}]

    monkeypatch.setattr(pilot, "simulate", simulate)
    monkeypatch.setattr(pilot.GitSandbox, "fetch", lambda *_args: None)
    monkeypatch.setattr(pilot.GitSandbox, "verify_remote", lambda *_args: None)
    record = pilot.observe(lambda: next(reader)())
    assert record["status"] == "incomplete"
    assert [row["verdict"] for row in record["entries"]] == ["unknown"]
    assert record["error"]


def test_scan_rechecks_a_changed_snapshot_once(
    pilot: ModuleType, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv(pilot.TOKEN_ENV, "fixture-value")
    records = iter([{"status": "incomplete", "changed": True}, {"status": "validated"}])
    monkeypatch.setattr(pilot, "observe", lambda _read: next(records))
    assert pilot.main(["scan"]) == 0
    output = capsys.readouterr()
    assert [json.loads(line)["status"] for line in output.out.splitlines()] == ["incomplete", "validated"]
    assert "fixture-value" not in output.out + output.err


def test_cli_does_not_echo_unrecognized_argument_values(pilot: ModuleType, capsys: pytest.CaptureFixture[str]) -> None:
    with pytest.raises(SystemExit) as exit_signal:
        pilot.main(["scan", "--token", "fixture-value"])
    assert exit_signal.value.code == 2
    output = capsys.readouterr()
    assert "fixture-value" not in output.out + output.err


def observed(number: int, entry: str, verdict: str, enqueued: str = ENQUEUED) -> dict[str, Any]:
    return {"number": number, "entry_id": entry, "verdict": verdict, "enqueued_at": enqueued, "head_oid": HEAD}


def record(at: str, *entries: dict[str, Any]) -> dict[str, Any]:
    return {
        "version": 1,
        "repository": "osac-project/osac",
        "branch": "main",
        "status": "validated",
        "queue_id": "queue",
        "observed_at": at,
        "entries": list(entries),
    }


def event(event_id: str, kind: str, at: str, reason: str | None = None) -> dict[str, Any]:
    node = {"__typename": kind, "id": event_id, "createdAt": at, "mergeQueue": {"id": "queue"}}
    if kind == "RemovedFromMergeQueueEvent":
        node.update(reason=reason)
    return node


def test_comparison_joins_episodes_and_keeps_reason_gaps(pilot: ModuleType) -> None:
    added, removed = "AddedToMergeQueueEvent", "RemovedFromMergeQueueEvent"
    requeued = "2026-01-01T00:06:00Z"
    later_warning = "2026-01-01T00:07:00Z"
    observations = [
        record(
            WARNING,
            observed(11, "first", "predecessor_conflict"),
            observed(12, "second", "base_conflict"),
            observed(13, "third", "base_conflict"),
            observed(14, "fourth", "predecessor_conflict"),
        ),
        record("2026-01-01T00:03:00Z", observed(14, "fourth", "clean")),
        record(later_warning, observed(11, "requeued", "base_conflict", requeued)),
    ]
    export = {
        "version": 1,
        "repository": "osac-project/osac",
        "branch": "main",
        "queue_id": "queue",
        "window_start": START,
        "window_end": END,
        "exported_at": END,
        "pull_requests": [
            {
                "number": 11,
                "status": "complete",
                "events": [
                    event("a", added, ENQUEUED),
                    event("b", removed, REMOVAL, "MERGE_CONFLICT"),
                    event("c", added, requeued),
                ],
            },
            {"number": 12, "status": "complete", "events": [event("d", added, ENQUEUED), event("e", removed, REMOVAL)]},
            {
                "number": 13,
                "status": "complete",
                "events": [
                    event("f", added, ENQUEUED),
                    event("g", added, ENQUEUED),
                    event("h", removed, REMOVAL, "branch protection rule"),
                ],
            },
            {"number": 14, "status": "unavailable"},
        ],
    }
    summary = pilot.compare(observations, export)
    assert summary["observed_entries"] == 5
    assert summary["removals_by_reason"] == {"conflict": 1, "missing": 1, "ambiguous": 1}
    warnings = {item["entry_id"]: item for item in summary["warnings"]}
    assert warnings["first"]["warning_to_ejection_seconds"] == 120
    assert warnings["second"]["outcome"] == "missing_reason"
    assert warnings["third"]["outcome"] == "ambiguous_match"
    assert warnings["fourth"]["cleared_at"] == "2026-01-01T00:03:00Z"
    assert warnings["requeued"]["outcome"] == "unverified"
    json.dumps(summary)


@pytest.mark.parametrize(
    ("second_observation", "expected_outcomes"),
    [
        (
            record("2026-01-01T00:03:00Z", observed(11, "second", "base_conflict")),
            ["ambiguous_match", "ambiguous_match"],
        ),
        (record("2026-01-01T00:05:00Z", observed(11, "second", "clean", "2026-01-01T00:02:30Z")), ["ambiguous_match"]),
        (record("2026-01-01T00:03:00Z", observed(11, "second", "clean", START)), ["ambiguous_match"]),
        (record("2026-01-01T00:05:00Z", observed(11, "first", "base_conflict")), ["ambiguous_match"]),
    ],
)
def test_comparison_refuses_conflicting_episode_evidence(
    pilot: ModuleType, second_observation: dict[str, Any], expected_outcomes: list[str]
) -> None:
    observations = [record(WARNING, observed(11, "first", "base_conflict")), second_observation]
    timeline = {
        **pilot.SCOPE,
        "queue_id": "queue",
        "window_start": START,
        "window_end": END,
        "exported_at": END,
        "pull_requests": [
            {
                "number": 11,
                "status": "complete",
                "events": [
                    event("add", "AddedToMergeQueueEvent", ENQUEUED),
                    event("remove", "RemovedFromMergeQueueEvent", REMOVAL, "conflict"),
                ],
            }
        ],
    }
    summary = pilot.compare(observations, timeline)
    assert summary["confirmed_conflict_removals"] == 1
    assert [warning["outcome"] for warning in summary["warnings"]] == expected_outcomes
    assert all(warning["warning_to_ejection_seconds"] is None for warning in summary["warnings"])


def test_timeline_export_and_offline_cli_preserve_scope_and_unavailable_reads(
    pilot: ModuleType, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    observations = [record(WARNING, observed(11, "first", "base_conflict"), observed(12, "second", "clean"))]
    later = event("outside", "RemovedFromMergeQueueEvent", END, "conflict")
    pages = {
        None: ([event("a", "AddedToMergeQueueEvent", ENQUEUED)], "next"),
        "next": ([event("b", "RemovedFromMergeQueueEvent", REMOVAL, "conflict"), later], None),
    }

    def query(text: str, variables: dict[str, Any]) -> dict[str, Any]:
        assert text == pilot.TIMELINE_QUERY
        if variables["number"] == 12:
            raise pilot.PreflightError("GraphQL returned errors")
        nodes, cursor = pages[variables["after"]]
        return {
            "repository": {
                "pullRequest": {
                    "number": 11,
                    "timelineItems": {
                        "nodes": nodes,
                        "totalCount": 3,
                        "pageInfo": {"hasNextPage": cursor is not None, "endCursor": cursor},
                    },
                }
            }
        }

    result = pilot.export_timeline(query, observations, START, END)
    assert [item["status"] for item in result["pull_requests"]] == ["complete", "unavailable"]
    assert [item["id"] for item in result["pull_requests"][0]["events"]] == ["a", "b"]
    monkeypatch.delenv(pilot.TOKEN_ENV, raising=False)
    observations_path, timeline_path = tmp_path / "observations.jsonl", tmp_path / "timeline.json"
    observations_path.write_text(json.dumps(observations[0]), encoding="utf-8")
    timeline_path.write_text(json.dumps(result), encoding="utf-8")
    assert pilot.main(["compare", str(observations_path), str(timeline_path)]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["confirmed_conflict_removals"] == 1
    assert report["observed_pull_requests_with_complete_timeline"] == 1
