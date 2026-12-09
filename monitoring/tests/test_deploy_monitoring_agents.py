"""The agent fan-out of deploy-monitoring.yml.

The central runner and the agents' SSH user are different accounts with
different home directories, so no path built from the central home may be
used on an agent.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import yaml

WORKFLOW = Path(__file__).resolve().parents[2] / ".github" / "workflows" / "deploy-monitoring.yml"


def update_agents_script() -> str:
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["deploy"]["steps"]
    return next(step["run"] for step in steps if step.get("id") == "update_agents")


def tool(directory: Path, name: str, body: str) -> None:
    path = directory / name
    path.write_text("#!/usr/bin/env bash\nset -eu\n" + body)
    path.chmod(0o755)


def test_agents_are_updated_under_their_own_home(tmp_path: Path) -> None:
    central, agent, fakes = tmp_path / "central", tmp_path / "agent", tmp_path / "bin"
    (central / ".monitoring-server" / "config").mkdir(parents=True)
    (central / ".ssh").mkdir()
    (central / ".monitoring-server" / "config" / "remote-runners.txt").write_text("one 192.0.2.1 9110\n")
    agent.mkdir()
    fakes.mkdir()
    ran = tmp_path / "ran"

    tool(fakes, "ssh-keygen", "echo 'pinned host key'\n")
    # ssh runs its last argument in the agent's home, as sshd would.
    tool(fakes, "ssh", f'cd {agent} && HOME={agent} bash -c "${{@: -1}}"\n')
    # rsync resolves a relative destination against the agent's home, and
    # delivers a stand-in setup script that records what it was given.
    tool(
        fakes,
        "rsync",
        f'destination="${{@: -1}}"; destination="${{destination#*:}}"; cd {agent}\n'
        'mkdir -p "${destination}scripts"\n'
        f"""echo 'echo "$MONITORING_REPO_DIR $*" > {ran}' > "${{destination}}scripts/monitoring-setup.sh"\n""",
    )

    done = subprocess.run(
        ["bash", "-c", update_agents_script()],
        env={**os.environ, "HOME": str(central), "PATH": f"{fakes}:{os.environ['PATH']}"},
        cwd=tmp_path,
        capture_output=True,
        text=True,
    )

    assert done.returncode == 0, done.stdout + done.stderr
    assert ran.read_text() == f"{agent}/.monitoring-server-repo-sync/monitoring --update-agent\n"
    assert not (central / ".monitoring-server-repo-sync").exists()
