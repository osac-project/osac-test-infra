# Merge queue preflight pilot

Run the pilot manually from this checkout to observe `osac-project/osac` `main`. It writes reports to stdout and exits after the requested observations. It uses read-only GitHub GraphQL queries and anonymous Git reads of the public repository.

## Observe the queue

Use Python 3.11 or newer with `requests` from the monitoring test requirements, and system Git with `merge-tree --write-tree --name-only -z`. Have the authorized environment supply a read-only GitHub credential in `OSAC_PREFLIGHT_GITHUB_TOKEN`. Keep it out of command arguments and observation files. The scanner sends the credential only in the HTTPS header to GitHub GraphQL. It disables HTTP redirects and gives Git a separate environment and configuration without credentials.

From the repository root, with those prerequisites available:

```bash
python3 monitoring/scripts/merge_queue_preflight.py scan > observations.jsonl
python3 monitoring/scripts/merge_queue_preflight.py scan --observations 5 --interval 60 >> observations.jsonl
```

The second command takes five fresh samples, with 60 seconds between them. A manual recheck is another `scan` appended to the same file. The repeat limit is 10 samples, with an interval of 10 to 300 seconds. If the scanner detects a changed snapshot or ref, it writes an `incomplete` record and makes one immediate recheck. Exit 0 means each requested sample yielded a validated observation, including samples with conflict warnings. Exit 2 means at least one sample remained incomplete or the invocation failed.

Every record includes UTC timestamps, scope and validation status. When a snapshot is available, the record also includes the base OID and each entry ID, queue position, PR number, enqueue time and PR head OID. The scanner pages the ordered queue, checks identity and count across pages and verifies that the canonical `refs/heads/main` and `refs/pull/<number>/head` match the snapshot. Each simulation runs in a temporary bare repository, using Git plumbing with no checkout, inherited Git configuration, hooks, submodule recursion or configured filters. The scanner checks the remote refs again and rereads the entire queue before accepting the results. A null queue, a missing page or a failed read yields an incomplete observation. These separate reads detect observed changes and cannot guarantee a transactional snapshot or detect a change that reverses between reads.

| Verdict | Meaning |
| --- | --- |
| `clean` | Git merged the PR into the cumulative tree in this snapshot. |
| `base_conflict` | The cumulative merge conflicted and a separate merge into the same `main` OID also conflicted. The report includes both path lists. |
| `predecessor_conflict` | The cumulative merge conflicted and the same PR merged cleanly into `main` alone. The listed paths depend on the preceding queue entries. |
| `unknown` | An earlier entry blocked the cumulative simulation, or the observation failed validation. |

OSAC's public `main` rule sets the queue merge method to `SQUASH`. The pilot writes a local one-parent commit for each successful merge tree and uses it as the base for the next entry. It stops at the first unresolved conflict. Some conflicts, such as an unclear directory rename, have no file paths in Git's output. These results describe local Git tree merges. GitHub can rebuild batches or remove entries for reasons that the pilot does not evaluate, including required checks. [Public branch rules](https://api.github.com/repos/osac-project/osac/rules/branches/main) · [GitHub GraphQL schema](https://docs.github.com/public/fpt/schema.docs.graphql) · [git merge-tree](https://git-scm.com/docs/git-merge-tree)

## Compare with actual removals

Set `WINDOW_START` and `WINDOW_END` to the chosen ISO 8601 timestamps with UTC offsets after the observation window ends. The start is inclusive and the end is exclusive. Export GitHub queue timeline events for the PRs present in validated observations of that window, then compare the files offline:

```bash
python3 monitoring/scripts/merge_queue_preflight.py export-timeline observations.jsonl \
  --start "$WINDOW_START" --end "$WINDOW_END" > timeline.json
python3 monitoring/scripts/merge_queue_preflight.py compare observations.jsonl timeline.json > comparison.json
```

The dated export keeps older enqueue events to identify episodes that started before the window. It labels failed or incomplete PR timelines `unavailable` and exits 2 if any were unavailable. The comparison can still use the available evidence. Retain both local inputs to reproduce the report. The export is limited to 100 observed PRs and 10 pages per PR. The queue reader also caps each read at 10 pages.

- Counts cover distinct observed entry IDs and removals for **observed PRs with readable timelines**, including removals of episodes the scanner missed. A confirmed conflict requires an explicit GitHub reason of `conflict`, `conflicts`, `merge conflict` or `merge conflicts` after normalization. The report counts blank reasons, ambiguous reasons, explicit merge bookkeeping and events with an unknown queue separately. Generic check failures and branch protection do not establish a conflict.
- A warning joins by PR number, queue ID and an exact enqueue timestamp that identifies one entry. It can match a single removal after the warning and before the next enqueue. Tied timestamps, uncertain queue identity, multiple removals, observed head changes, or snapshots that disagree with the removal timing leave the match ambiguous. Timelines lack a shared queue-entry ID or verifiable PR head for the whole episode.
- Warning lead time starts at the first validated warning and ends at a matched, confirmed conflict removal. A later validated clean observation for the same entry and head records a clear. An entry that disappears or has an unknown verdict supplies no evidence of a clear. Cleared warnings can also have unverified outcomes. No estimate is made for episodes outside the window, between samples or missing from the export.

## Owner acceptance check

An owner must run `scan` with the intended OSAC CI read-only identity during a window when `main` has at least one known queue entry. Verify the record is `validated` and that the PR numbers and positions agree with the live queue, with a base OID and a head OID for each entry. If the first sample changes, use the bounded recheck or repeat manually. An empty queue response or successful PR timeline export alone does not establish access to live queue entries. The checkout's offline tests and public schema verification leave this check pending.

The focused offline suite uses local Git fixtures and fake responses. From `monitoring/tests`, run `python3 -m pytest -o addopts= test_merge_queue_preflight.py` in the monitoring test environment.
