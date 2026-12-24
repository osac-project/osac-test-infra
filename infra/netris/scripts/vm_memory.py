#!/usr/bin/env python3
"""Record the peak memory each lab VM used, as its guest sees it.

    vm_memory.py <peaks.tsv> [--interval SECONDS] [--samples N]

Used memory is the guest's total minus what it could still hand out
(MemTotal - MemAvailable), from the virtio balloon. The host's view does not
help to size a VM: memory a guest touched once stays resident. The table is
rewritten after every sample, so it survives the end of the job, and a restarted
recorder keeps the peaks in it. "reports" counts the figures a peak is based on:
few of them in a long job mean that the VM was off, or that its guest stopped
reporting. A resized VM starts over. Peaks shorter than the interval can be missed. deploy-infra starts it
and gather-infra collects the table.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HEADER = ("vm", "configured_mib", "peak_used_mib", "guest_total_mib", "reports", "peak_at", "last_report")


def virsh(*args: str) -> str:
    run = subprocess.run(["virsh", *args], capture_output=True, text=True, timeout=60, check=True)
    return run.stdout


def read_table(path: Path) -> dict[str, list[str]]:
    if not path.exists():
        return {}
    rows = (line.split("\t") for line in path.read_text(encoding="utf-8").splitlines()[1:])
    return {row[0]: row for row in rows}


def sample(peaks: dict[str, list[str]], now: str) -> None:
    for block in virsh("domstats", "--balloon", "--list-running").split("Domain: ")[1:]:
        name = block.split("'")[1]
        stats = {key: int(value) for key, value in re.findall(r"balloon\.([\w-]+)=(\d+)", block)}
        configured = str(stats["maximum"] // 1024) if "maximum" in stats else "-"
        if name not in peaks or peaks[name][1] != configured:  # new, or resized: older figures say nothing
            peaks[name] = [name, configured, "-", "-", "0", "-", "0"]
        row = peaks[name]
        reported = stats.get("last-update", 0)
        fresh = not reported or str(reported) != row[6]
        if "available" in stats and "usable" in stats and fresh:
            row[6] = str(reported)
            row[4] = str(int(row[4]) + 1)
            used = (stats["available"] - stats["usable"]) // 1024
            if row[2] == "-" or used > int(row[2]):
                row[2], row[3], row[5] = str(used), str(stats["available"] // 1024), now
        try:
            # Guests report only when asked, and a restarted VM has to be asked again.
            virsh("dommemstat", name, "--period", "10", "--live")
        except (OSError, subprocess.SubprocessError) as error:  # it can go away between two calls
            print(f"vm_memory: {name}: {error}", file=sys.stderr, flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description="Record the peak memory of the lab VMs.")
    parser.add_argument("table", type=Path)
    parser.add_argument("--interval", type=float, default=20)
    parser.add_argument("--samples", type=int, default=0, help="stop after this many (default: never)")
    args = parser.parse_args()
    peaks = read_table(args.table)
    taken = 0
    while True:
        try:
            sample(peaks, datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))  # noqa: UP017 (the runner has Python 3.9)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"vm_memory: {error}", file=sys.stderr, flush=True)
        rows = [HEADER, *(peaks[name] for name in sorted(peaks))]
        temporary = args.table.with_suffix(".tmp")
        temporary.write_text("".join("\t".join(row) + "\n" for row in rows), encoding="utf-8")
        temporary.replace(args.table)
        taken += 1
        if taken == args.samples:
            return 0
        time.sleep(args.interval)


if __name__ == "__main__":
    sys.exit(main())
