#!/usr/bin/env python3
"""Tests for infra/netris/scripts/lab_topology.py and its use in the workflows."""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "infra/netris/scripts/lab_topology.py"
WORKFLOWS = ROOT / ".github/workflows"

spec = importlib.util.spec_from_file_location("lab_topology", SCRIPT)
lab_topology = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab_topology)


# What the manual forms leave out to stay within GitHub's 25 inputs.
NOT_ON_THE_FORM = {
    "e2e-vmaas-netris-full-install-caller.yml": ("lab-host-vcpu",),
    "e2e-bmaas-netris-full-install-caller.yml": ("lab-switch-vcpu", "lab-softgate-vcpu"),
}


def errors(deploy_suite: str = "", test_suite: str = "", **counts: object) -> list[str]:
    topology, bad_values = lab_topology.read({f"LAB_{key.upper()}": str(value) for key, value in counts.items()})
    return bad_values or lab_topology.check(topology, deploy_suite, test_suite)


class RulesTest(unittest.TestCase):
    def test_default_lab_fits_every_suite(self) -> None:
        for suite in lab_topology.SUITE_SERVERS:
            self.assertEqual(errors(suite), [], suite)

    def test_smallest_lab(self) -> None:
        found = errors("vmaas", spines=1, leaves=1, general_softgates=1, snat_softgates=1, servers=1, oob=0)
        self.assertEqual(found, [])

    def test_unset_and_empty_keep_the_default(self) -> None:
        # A workflow input that was not given arrives as an empty variable.
        topology, _ = lab_topology.read({"LAB_LEAVES": "1", "LAB_SPINES": ""})
        self.assertEqual(topology, {**lab_topology.load_defaults(), "leaves": 1})

    def test_not_a_number(self) -> None:
        for value in ("two", "-1", "1.5", "1;id"):
            self.assertEqual(errors(leaves=value), [f"LAB_LEAVES={value}: not a number"])

    def test_limits(self) -> None:
        for key, values in {
            "spines": (0, 3),
            "leaves": (0, 3),
            "general_softgates": (0,),
            "snat_softgates": (0,),
            "servers": (0, 17),
            "oob": (2,),
        }.items():
            for value in values:
                found = errors(**{key: value})
                self.assertEqual(len(found), 1, found)
                self.assertTrue(found[0].startswith(f"LAB_{key.upper()}={value}: must be one of"), found)

    def test_vm_sizes(self) -> None:
        self.assertEqual(errors(switch_memory_gb=4, softgate_memory_gb=4, ocp_memory_gb=48, host_memory_gb=4), [])
        for key, value in {
            "switch_memory_gb": 1,
            "softgate_memory_gb": 1,
            "ocp_memory_gb": 16,
            "host_memory_gb": 1,
        }.items():
            self.assertTrue(errors(**{key: value})[0].startswith(f"LAB_{key.upper()}={value}: must be"))

    def test_vm_cpus(self) -> None:
        self.assertEqual(errors(switch_vcpu=2, softgate_vcpu=1, ocp_vcpu=16, host_vcpu=2), [])
        for key, value in {"switch_vcpu": 0, "softgate_vcpu": 0, "ocp_vcpu": 4, "host_vcpu": 1}.items():
            self.assertTrue(errors(**{key: value})[0].startswith(f"LAB_{key.upper()}={value}: must be"))

    def test_softgate_total(self) -> None:
        self.assertEqual(errors(general_softgates=3, snat_softgates=1), [])
        self.assertIn("5 softgates", errors(general_softgates=3, snat_softgates=2)[0])

    def test_servers_divide_over_leaf_pairs(self) -> None:
        self.assertEqual(errors(leaves=4, servers=6), [])
        self.assertIn("divide evenly", errors(leaves=4, servers=5)[0])
        self.assertEqual(errors(leaves=2, servers=5), [])

    def test_suite_servers(self) -> None:
        self.assertIn("suite bmaas needs at least 4", errors("bmaas", servers=3)[0])
        self.assertEqual(errors("full", "stretched", servers=2), [])
        self.assertIn("suite stretched needs at least 2", errors("full", "stretched", servers=1)[0])
        # A test suite without its own rule falls back to the deploy suite.
        self.assertIn("suite caas", errors("caas", "caas_networking", servers=1)[0])

    def test_every_broken_rule_is_reported(self) -> None:
        self.assertEqual(len(errors(spines=3, leaves=3, servers=0)), 3)

    def test_command_line(self) -> None:
        for leaves, code in (("1", 0), ("3", 1)):
            run = subprocess.run(
                [sys.executable, "-I", str(SCRIPT)], capture_output=True, text=True, env={"LAB_LEAVES": leaves}
            )
            self.assertEqual(run.returncode, code, run.stderr)
            self.assertIn(f"LAB_LEAVES={leaves}", run.stderr if code else run.stdout)

    def test_every_supported_deploy_suite_has_a_rule(self) -> None:
        capabilities = (ROOT / "infra/netris/capabilities").read_text(encoding="utf-8")
        suites = capabilities.split('SUPPORTED_DEPLOY_SUITES="')[1].split('"')[0].split()
        self.assertLessEqual(set(suites), set(lab_topology.SUITE_SERVERS))


class WorkflowTest(unittest.TestCase):
    def test_topology_is_checked_before_a_server_is_rented(self) -> None:
        for suite in ("bmaas", "vmaas", "caas"):
            jobs = yaml.safe_load((WORKFLOWS / f"e2e-{suite}-netris-full-install.yml").read_text())["jobs"]
            check = [step for step in jobs["authorize"]["steps"] if step.get("name") == "Validate lab topology"]
            self.assertEqual(len(check), 1, suite)
            self.assertEqual(jobs["provision"]["needs"], "authorize", suite)
            for key in lab_topology.LIMITS:
                name = f"lab-{key.replace('_', '-')}"
                for env in (check[0]["env"], jobs["e2e"]["env"]):
                    self.assertEqual(env[lab_topology.variable(key)], f"${{{{ inputs.{name} }}}}", suite)
                self.assertIn(f"inputs.{name}", check[0]["if"], suite)

    def test_callers_forward_every_count(self) -> None:
        forwarding = 0
        for path in sorted(WORKFLOWS.glob("*-caller.yml")):
            workflow = yaml.safe_load(path.read_text(encoding="utf-8"))
            offered = (workflow[True].get("workflow_dispatch") or {}).get("inputs") or {}  # YAML reads `on` as True
            if not any(name.startswith("lab-") for name in offered):
                continue
            forwarding += 1
            self.assertLessEqual(len(offered), 25, f"{path.name}: GitHub's limit")
            passed = [job["with"] for job in workflow["jobs"].values() if "lab-leaves" in (job.get("with") or {})]
            self.assertEqual(len(passed), 1, path.name)
            for key in lab_topology.LIMITS:
                name = f"lab-{key.replace('_', '-')}"
                if name in NOT_ON_THE_FORM.get(path.name, ()):  # a caller can still write it in `with`
                    continue
                self.assertIn(name, offered, path.name)
                self.assertEqual(passed[0][name], f"${{{{ inputs.{name} || '' }}}}", path.name)
        self.assertEqual(forwarding, 4)

    def test_test_suite_reaches_the_rules_and_the_tests(self) -> None:
        for suite in ("bmaas", "vmaas"):
            jobs = yaml.safe_load((WORKFLOWS / f"e2e-{suite}-netris-full-install.yml").read_text())["jobs"]
            check = next(step for step in jobs["authorize"]["steps"] if step.get("name") == "Validate lab topology")
            self.assertEqual(check["env"].get("TEST_SUITE"), "${{ inputs.test-suite }}", suite)
            self.assertIn('--test-suite "${TEST_SUITE}"', check["run"], suite)
            self.assertEqual(jobs["e2e"]["env"].get("LAB_TEST_SUITE"), "${{ inputs.test-suite }}", suite)
            run = next(step for step in jobs["e2e"]["steps"] if step.get("id") == "test")
            self.assertEqual(run["env"].get("TEST_SUITE"), "${{ inputs.test-suite || inputs.deploy-suite }}", suite)
            self.assertIn('TEST_SUITE="${TEST_SUITE}"', run["run"], suite)

    def test_stretched_is_a_choice_that_deploys_full(self) -> None:
        workflow = yaml.safe_load((WORKFLOWS / "e2e-vmaas-netris-full-install-caller.yml").read_text(encoding="utf-8"))
        choice = workflow[True]["workflow_dispatch"]["inputs"]["deploy-suite"]
        self.assertEqual(choice["options"], ["vmaas", "full", "stretched"])
        inputs = next(job["with"] for job in workflow["jobs"].values() if "lab-leaves" in (job.get("with") or {}))
        self.assertEqual(
            inputs["deploy-suite"],
            "${{ (inputs.deploy-suite == 'full' || inputs.deploy-suite == 'stretched') && 'full' || 'vmaas' }}",
        )
        self.assertEqual(inputs.get("test-suite"), "${{ inputs.deploy-suite == 'stretched' && 'stretched' || '' }}")

    def test_make_checks_the_topology_before_it_changes_the_host(self) -> None:
        for target in ("setup-infra", "deploy-infra"):
            plan = self.make("-n", target, "DEPLOY_SUITE=caas").stdout
            self.assertLess(plan.index("lab_topology.py"), plan.index("ansible-playbook"), target)

    def test_make_passes_the_counts_and_suites_to_the_rules(self) -> None:
        check = ("_check-lab-topology", "DEPLOY_SUITE=full")
        self.assertEqual(self.make(*check, LAB_LEAVES="1").returncode, 0)
        self.assertIn("LAB_LEAVES=3", self.make(*check, LAB_LEAVES="3").stderr)
        self.assertIn("suite full needs", self.make(*check, LAB_SERVERS="2").stderr)
        self.assertEqual(self.make(*check, LAB_SERVERS="2", LAB_TEST_SUITE="stretched").returncode, 0)

    def test_caas_and_maas_workers_follow_the_host_size(self) -> None:
        for suite, default in (("caas", (4, 16384)), ("maas", (10, 20480))):
            for env, (vcpu, memory) in (
                ({}, default),
                ({"LAB_HOST_VCPU": "6", "LAB_HOST_MEMORY_GB": "24"}, (6, 24576)),
            ):
                plan = self.make("-n", f"setup-{suite}", f"DEPLOY_SUITE={suite}", **env).stdout
                self.assertIn(f"caas_worker_vcpu={vcpu}'", plan, suite)
                self.assertIn(f"caas_worker_memory_mb={memory}'", plan, suite)

    def test_an_unset_host_size_is_not_shown_where_the_suite_has_its_own(self) -> None:
        shown = self.make("_check-lab-topology", "DEPLOY_SUITE=caas").stdout
        self.assertIn("LAB_OCP_MEMORY_GB=64", shown)
        self.assertNotIn("LAB_HOST_", shown)
        self.assertIn(
            "LAB_HOST_VCPU=6", self.make("_check-lab-topology", "DEPLOY_SUITE=caas", LAB_HOST_VCPU="6").stdout
        )

    @staticmethod
    def make(*args: str, **env: str) -> subprocess.CompletedProcess[str]:
        command = ["make", "-C", str(ROOT / "infra/netris"), *args]
        return subprocess.run(command, capture_output=True, text=True, env={"PATH": os.environ["PATH"], **env})

    def test_counts_written_in_callers_are_valid(self) -> None:
        for path in sorted(WORKFLOWS.glob("*.yml")):
            for name, job in (yaml.safe_load(path.read_text()).get("jobs") or {}).items():
                inputs = job.get("with") or {}
                counts = {key: str(inputs.get(f"lab-{key.replace('_', '-')}", "")) for key in lab_topology.LIMITS}
                counts = {key: value for key, value in counts.items() if value and "${{" not in value}
                if counts:
                    found = errors(inputs.get("deploy-suite", ""), inputs.get("test-suite", ""), **counts)
                    self.assertEqual(found, [], f"{path.name}: {name}")


if __name__ == "__main__":
    unittest.main()
