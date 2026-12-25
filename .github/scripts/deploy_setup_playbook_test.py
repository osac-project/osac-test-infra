#!/usr/bin/env python3
"""Structural tests for infra/netris/playbooks/deploy-setup.yml.

Two ways the setup-infra golden pull has gone wrong, neither of which a
syntax check catches:

  * `tasks_from` on a play-level `roles:` entry is silently ignored by
    Ansible, so the whole lab_vast_storage role (image, domain, install...)
    would run during setup-infra instead of just pull-golden.yml.
  * The pull must come after the disk-setup play: disk-setup moves
    /var/lib/libvirt/images onto the data disk, and a golden pulled before
    that lands on the root filesystem (ENOSPC on small-root hosts) or is
    removed by disk-setup's copy-then-rm.

Run: python3 -I .github/scripts/deploy_setup_playbook_test.py [playbook]
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

DEFAULT = Path(__file__).resolve().parents[2] / "infra/netris/playbooks/deploy-setup.yml"
PLAYBOOK = Path(sys.argv.pop(1)) if len(sys.argv) > 1 and not sys.argv[1].startswith("-") else DEFAULT


def plays() -> list[dict]:
    return yaml.safe_load(PLAYBOOK.read_text())


def index_of(predicate: str) -> int:
    for i, play in enumerate(plays()):
        if predicate in play.get("name", ""):
            return i
    raise AssertionError(f"no play named like {predicate!r} in {PLAYBOOK}")


class DeploySetupPlaybookTest(unittest.TestCase):
    def test_no_play_uses_tasks_from_on_a_roles_entry(self) -> None:
        for play in plays():
            for role in play.get("roles") or []:
                if isinstance(role, dict):
                    self.assertNotIn(
                        "tasks_from",
                        role,
                        f"play {play.get('name')!r}: tasks_from on a roles: entry is ignored; use include_role",
                    )

    def test_golden_pull_includes_only_pull_golden(self) -> None:
        play = plays()[index_of("VAST golden image")]
        includes = [
            task.get("ansible.builtin.include_role") or task.get("include_role") for task in play.get("tasks") or []
        ]
        includes = [i for i in includes if i]
        self.assertEqual(len(includes), 1, "the golden play should include the role exactly once")
        self.assertEqual(includes[0].get("name"), "lab_vast_storage")
        self.assertEqual(includes[0].get("tasks_from"), "pull-golden")

    def test_golden_pull_runs_after_disk_setup(self) -> None:
        self.assertGreater(
            index_of("VAST golden image"),
            index_of("Provision data disk"),
            "the golden pull must run after disk-setup moves /var/lib/libvirt/images",
        )


class ProvisioningNetworkTest(unittest.TestCase):
    def test_the_hosts_network_is_set_up_before_the_osac_install(self) -> None:
        # Created right before the hosts boot, it was not active yet: they had no address and could not pull.
        roles = Path(__file__).resolve().parents[2] / "infra/netris/roles"
        early = (roles / "prep-osac/tasks/main.yml").read_text(encoding="utf-8")
        self.assertRegex(early, r"name: setup-bmaas\n +tasks_from: provisioning-network\n +when: bare_metal_services")
        late = (roles / "setup-bmaas/tasks/main.yml").read_text(encoding="utf-8")
        self.assertLess(late.index("include_tasks: provisioning-network.yml"), late.index("kind: BareMetalHost\n"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
