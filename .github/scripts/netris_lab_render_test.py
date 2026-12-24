#!/usr/bin/env python3
"""Render the Netris lab's Ansible variables for several sizes, with real Ansible.

Needs `ansible-playbook` on PATH. CI runs this on ansible-core 2.15, the version
the EC2 runner gets: before 2.19 a templated count is a string, which newer
versions hide.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml

NETRIS = Path(__file__).resolve().parents[2] / "infra/netris"
ROLES = NETRIS / "netris-lab/roles"
COMPACT = {"spines": 1, "leaves": 1, "general_softgates": 1, "snat_softgates": 1, "oob": 0}


def role_task(path: str, name: str) -> dict:
    tasks = yaml.safe_load((ROLES / path).read_text(encoding="utf-8"))
    return next(task for task in tasks if task.get("name") == name)


def render(running: tuple[str, ...] = (), **counts: object) -> dict:
    """The values the roles see for a lab of this size, on a host where these VMs run."""
    vm_check = role_task("cloudsim/tasks/main.yml", "Verify VMs are running")
    assert vm_check["shell"] == "virsh list --state-running --name"  # without the state, paused VMs are listed too
    vm_check |= {"shell": "printf '%s\\n' " + " ".join(running), "ignore_errors": True}
    result = {
        "softgates": "{{ softgates }}",
        "vm_check_failed": "{{ running_vms is failed }}",
        "bmaas_hosts": "{{ bmaas_vm_patterns }}",
        "caas_hosts": "{{ caas_worker_vm_patterns }}",
        "ssh_hosts": "{{ bmaas_ssh_hosts }}",
        "dhcp_end": "{{ bmaas_provisioning_dhcp_end }}",
        "ocp_memory": "{{ ocp_server_memory_gb }}",
        "host_memory": "{{ bmaas_vm_memory_mb }}",
        "ocp_vcpu": "{{ ocp_server_vcpu }}",
        "host_vcpu": "{{ bmaas_vm_vcpu }}",
        "controller_ip": "{{ controller_agent_ip }}",
        "underlay": "{{ ocp_underlay_leaf_index }} {{ ocp_underlay_leaf_port }}",
    }
    with tempfile.TemporaryDirectory() as tmp:
        play = {
            "hosts": "localhost",
            "connection": "local",
            "gather_facts": False,
            "vars": {"netris_password": "x", "dns_server": "192.0.2.1", "controller_url": "http://x"},
            "tasks": [
                {"include_vars": {"file": str(NETRIS / "netris-lab/group_vars/all.yml")}},
                role_task("connectivity/tasks/softgates.yml", "Build softgate list"),
                vm_check,
                {"template": {"src": str(ROLES / "topology/templates/terraform.tfvars.j2"), "dest": f"{tmp}/tfvars"}},
                {
                    "template": {
                        "src": str(ROLES / "cloudsim/templates/Pulumi.main.yaml.j2"),
                        "dest": f"{tmp}/pulumi.yml",
                    },
                    "vars": {"vm_root_password": "x", "_lab_apt_mirror_url": ""},
                },
                {"set_fact": {"result": result}},
                {"copy": {"content": "{{ result | to_json }}", "dest": f"{tmp}/result.json"}},
            ],
        }
        playbook = Path(tmp) / "play.yml"
        playbook.write_text(json.dumps([play]), encoding="utf-8")
        env = {key: value for key, value in os.environ.items() if not key.startswith("LAB_")}
        env |= {f"LAB_{key.upper()}": str(value) for key, value in counts.items()}
        run = subprocess.run(
            ["ansible-playbook", "-i", "inventory/local.yml", "-e", '{"ssh_auth_keys": ["key"]}', str(playbook)],
            cwd=NETRIS,
            env=env | {"ANSIBLE_NOCOLOR": "1"},
            capture_output=True,
            text=True,
        )
        if run.returncode:
            raise AssertionError(run.stdout[-3000:] + run.stderr[-1000:])
        rendered = json.loads((Path(tmp) / "result.json").read_text(encoding="utf-8"))
        pairs = re.findall(r"^\s*([\w-]+)\s*=\s*(.+?)\s*$", (Path(tmp) / "tfvars").read_text(), re.M)
        pulumi = yaml.safe_load((Path(tmp) / "pulumi.yml").read_text(encoding="utf-8"))["config"]
        del pulumi["netris-air:vm_root_password_hash"]  # salted: different every time
        return rendered | {"tfvars": dict(pairs), "pulumi": pulumi}


def tfvars(lab: dict) -> dict:
    keys = ("spine-count", "leaf-count", "softgate-count", "softgate-roles", "softgate-leaf-list", "oob-leaf-count")
    return {key: json.loads(lab["tfvars"][key]) for key in keys}


class RenderTest(unittest.TestCase):
    def test_default_lab(self) -> None:
        lab = render()
        self.assertEqual(
            [(s["name"], s["mgmt_ip"], s["main_ip"], s["role"]) for s in lab["softgates"]],
            [
                ("ns-softgate-0", "10.3.3.1", "10.2.3.1", "general"),
                ("ns-softgate-1", "10.3.3.2", "10.2.3.2", "general"),
                ("ns-softgate-2", "10.3.3.3", "10.2.3.3", "snat"),
                ("ns-softgate-3", "10.3.3.4", "10.2.3.4", "snat"),
            ],
        )
        self.assertEqual(
            tfvars(lab),
            {
                "spine-count": 2,
                "leaf-count": 2,
                "softgate-count": 4,
                "softgate-roles": ["general", "general", "snat", "snat"],
                "softgate-leaf-list": [0, 1],
                "oob-leaf-count": 0,
            },
        )
        hosts = ["hgx-pod00-su0-h01", "hgx-pod00-su0-h02", "hgx-pod00-su0-h03"]
        self.assertEqual(lab["bmaas_hosts"], hosts)
        self.assertEqual(lab["caas_hosts"], hosts)
        self.assertEqual(
            lab["ssh_hosts"], dict(zip(hosts, ("192.168.16.3", "192.168.16.4", "192.168.16.5"), strict=True))
        )
        self.assertEqual(lab["dhcp_end"], "10.98.0.4")
        self.assertEqual(lab["underlay"], "1 swp1s0")

    def test_out_of_band_switches_can_be_added(self) -> None:
        for servers, switches in ((4, 1), (5, 2)):
            self.assertEqual(tfvars(render(oob=1, servers=servers))["oob-leaf-count"], switches)

    def test_compact_lab(self) -> None:
        lab = render(**COMPACT)
        self.assertEqual([s["role"] for s in lab["softgates"]], ["general", "snat"])
        self.assertEqual(
            tfvars(lab),
            {
                "spine-count": 1,
                "leaf-count": 1,
                "softgate-count": 2,
                "softgate-roles": ["general", "snat"],
                "softgate-leaf-list": [0, 0],
                "oob-leaf-count": 0,
            },
        )
        self.assertEqual(lab["underlay"], "0 swp1s1")

    def test_vm_sizes(self) -> None:
        for counts, sizes in (
            ({}, (8192, 8192, 64, 8192)),
            (
                {"switch_memory_gb": 4, "softgate_memory_gb": 5, "ocp_memory_gb": 48, "host_memory_gb": 6},
                (4096, 5120, 48, 6144),
            ),
        ):
            lab = render(**counts)
            found = [lab["pulumi"][f"netris-air:{kind}_memory"] for kind in ("switch", "softgate")]
            self.assertEqual((*found, int(lab["ocp_memory"]), int(lab["host_memory"])), sizes)

    def test_vm_cpus(self) -> None:
        for counts, cpus in (
            ({}, (4, 2, 20, 4)),
            ({"switch_vcpu": 2, "softgate_vcpu": 3, "ocp_vcpu": 16, "host_vcpu": 6}, (2, 3, 16, 6)),
        ):
            lab = render(**counts)
            found = [lab["pulumi"][f"netris-air:{kind}_vcpu"] for kind in ("switch", "softgate")]
            self.assertEqual((*found, int(lab["ocp_vcpu"]), int(lab["host_vcpu"])), cpus)

    def test_only_the_bare_metal_hosts_are_created_stopped(self) -> None:
        hosts = ["hgx-pod00-su0-h01", "hgx-pod00-su0-h02", "hgx-pod00-su0-h03"]
        self.assertEqual(render()["pulumi"]["netris-air:stopped_vms"], hosts)
        self.assertEqual(render(**COMPACT, servers=1)["pulumi"]["netris-air:stopped_vms"], [])

    def test_agents_and_the_lab_host_agree_on_the_controller_address(self) -> None:
        lab = render()
        self.assertEqual(lab["pulumi"]["netris-air:lab_host_ip"], "192.168.16.254")
        templates = (NETRIS / "netris-lab/netris-cloudsim/templates.go").read_text(encoding="utf-8")
        self.assertIn(f'const controllerIP = "{lab["controller_ip"]}"', templates)

    def test_an_older_lab_gets_its_new_route_before_the_vpn_stops(self) -> None:
        tasks = yaml.safe_load((ROLES / "connectivity/tasks/mgmt_routes.yml").read_text(encoding="utf-8"))
        names = [task["name"] for task in tasks]
        self.assertIn("Route the controller address on the mgmt-server", names)
        self.assertLess(
            names.index("Route the controller address on the mgmt-server"),
            names.index("Stop the VPN client of an older lab"),
        )

    def test_vm_check_wants_every_vm_that_is_not_a_bare_metal_host(self) -> None:
        # Bare metal hosts can be off: Ironic owns their power in a lab that is in use.
        # One that runs must not stand in for a VM that does not.
        hosts = ("hgx-pod00-su0-h01", "hgx-pod00-su0-h02")
        cases = []
        for counts, wanted in (({}, 11), ({"oob": 1}, 12), (COMPACT, 7), ({**COMPACT, "servers": 3}, 7)):
            vms = tuple(f"vm-{number}" for number in range(wanted))
            cases += [(counts, vms, False), (counts, vms[1:] + hosts, True)]
        with ThreadPoolExecutor(max_workers=3) as pool:
            labs = pool.map(lambda case: render(case[1], **case[0]), cases)
            for (counts, running, fails), lab in zip(cases, labs, strict=True):
                self.assertEqual(lab["vm_check_failed"], fails, f"{counts}: {running}")

    def test_an_update_does_not_leave_a_host_on_that_was_off(self) -> None:
        tasks = yaml.safe_load((ROLES / "cloudsim/tasks/main.yml").read_text(encoding="utf-8"))
        names = [task["name"] for task in tasks]
        before, after = "Find the bare metal hosts that are off", "Turn off the hosts that the update started"
        self.assertEqual(
            sorted((before, "Deploy cloudsim VMs", after), key=names.index), [before, "Deploy cloudsim VMs", after]
        )
        with tempfile.TemporaryDirectory() as tmp:
            virsh = Path(tmp) / "virsh"
            # h01 was off; the update started it. h02 is in use. An OCP node that is off is not ours to touch.
            virsh.write_text(
                f"""#!/bin/sh
[ "$1" = list ] && {{ printf 'hgx-pod00-su0-h01\\nhgx-pod00-su0-h00\\nhgx-pod00-su0-h03\\n\\n'; exit 0; }}
echo "$*" >> {tmp}/calls
[ "$2" = hgx-pod00-su0-h03 ] && {{ echo "error: Requested operation is not valid: domain is not running" >&2; exit 1; }}
exit 0
""",
                encoding="utf-8",
            )
            virsh.chmod(0o755)
            hosts = [f"hgx-pod00-su0-h0{number}" for number in (1, 2, 3)]
            play = {
                "hosts": "localhost",
                "connection": "local",
                "gather_facts": False,
                "vars": {"lab_bare_metal_hosts": hosts},
                "tasks": [tasks[names.index(before)], tasks[names.index(after)]],
            }
            (Path(tmp) / "play.yml").write_text(json.dumps([play]), encoding="utf-8")
            run = subprocess.run(
                ["ansible-playbook", "-i", "localhost,", f"{tmp}/play.yml"],
                env=os.environ | {"PATH": f"{tmp}:{os.environ['PATH']}"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(run.returncode, 0, run.stdout[-1500:])
            calls = (Path(tmp) / "calls").read_text(encoding="utf-8").split("\n")[:-1]
            self.assertEqual(calls, ["destroy hgx-pod00-su0-h01", "destroy hgx-pod00-su0-h03"])

    def test_the_lab_on_its_own_knows_its_bare_metal_hosts(self) -> None:
        # `make deploy` in netris-lab does not read the parent's inventory.
        both = [
            yaml.safe_load((NETRIS / path).read_text(encoding="utf-8")).get("lab_bare_metal_hosts")
            for path in ("inventory/group_vars/all.yml", "netris-lab/group_vars/all.yml")
        ]
        self.assertIsNotNone(both[0])
        self.assertEqual(both[0], both[1])

    def test_blank_values_keep_the_default(self) -> None:
        defaults = json.loads((NETRIS / "netris-lab/topology-defaults.json").read_text(encoding="utf-8"))
        self.assertEqual(render(**dict.fromkeys(defaults, " ")), render())


if __name__ == "__main__":
    unittest.main()
