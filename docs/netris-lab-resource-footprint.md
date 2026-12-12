# Netris lab resource footprint

What a Netris lab costs in CPU, memory and storage, per deployment scenario, so a lab is requested
from measurements rather than from the "32+ cores, 128+ GB RAM" floor in
[`infra/netris/README.md`](../infra/netris/README.md).

Measured on `rdu-infra-edge-06` (80 cores, 376 GiB RAM, 3.0 TB root disk) on 2026-12-06: first with
the `vmaas` scenario and the VAST storage endpoint, then with the operators the other scenarios add
(MCE/ACM, Hive, Metal3/Ironic) installed on top. Rows that come from configuration rather than
measurement say so.

## Three pools, sized for different reasons

- **Host pool** — the libvirt domains. Bounded by host cores, RAM and `/var/lib/libvirt/images`.
- **In-cluster** — what the deployment installs into the OCP SNO's 20 vCPU / 64 GiB. Bounded by the
  SNO's memory and its LVMS volume group, not by the host.
- **Guest** — ComputeInstances, CaaS clusters and bare-metal instances. Bounded by the storage tier
  they land on.

## Always on: fabric and OCP

Created by `setup-infra` and `deploy-ocp` for every scenario.

| Component | Domains | vCPU | RAM | Disk (actual) |
|---|---|---|---|---|
| Cumulus switches | `ns-spine-0/1`, `ns-leaf-0/1`, `ns-oob-leaf-0` | 5 × 4 = 20 | 5 × 8 GiB = 40 GiB | ~3.3 GiB each |
| Softgates | `ns-softgate-0..3` | 4 × 2 = 8 | 4 × 8 GiB = 32 GiB | ~3.6 GiB each |
| ISP and management servers | `isp-server`, `mgmt-server` | 2 + 2 = 4 | 4 + 4 GiB = 8 GiB | ~1.4 + 1.6 GiB |
| OCP SNO | `hgx-pod00-su0-h00` | 20 | 64 GiB | 68 GiB of 300 GiB, plus a 300 GiB LVMS disk |
| **Baseline** | 12 domains | **52** | **144 GiB** | **~100 GiB** |

The fabric is small but not free in memory: switches settle at ~3.2-3.5 GiB resident, softgates at
~6.2 GiB, so the fabric alone is ~39 GiB of the host.

## Per scenario: what the VMs add

`vmaas` adds no workers: its ComputeInstances run inside the SNO, and the three HGX slots
`setup-infra` creates (`hgx-pod00-su0-h01..h03`) sit idle until a scenario sizes them. `maas` reuses
the `caas` VM set (`setup-maas` runs `setup-caas.yml`) at the `g5` size — 10 vCPU / 20 GiB per worker,
not the `caas` 4 vCPU / 16 GiB (`MAAS_WORKER_COUNT` is the cluster size, not the VM count). `full` is
`caas` then `bmaas` over the same three worker domains, and `setup-bmaas` finds the three BMHs already
`available`, so it skips the VM prep and `full` keeps the `caas` sizing rather than adding a second set.

| Scenario | Adds | vCPU | RAM | Disk (virtual → actual) |
|---|---|---|---|---|
| `vmaas` | 3 idle HGX slots, `hgx-pod00-su0-h01..h03` (never sized) | 3 × 1 = 3 | 3 × 1 GiB = 3 GiB | — |
| `caas` | 3 worker VMs, `hgx-pod00-su0-h01..h03` | 3 × 4 = 12 | 3 × 16 GiB = 48 GiB | 3 × 100 GiB → ~87 GiB |
| `maas` | the same 3 workers at the `g5` size (`MAAS_WORKER_VCPU=10`, `MAAS_WORKER_MEMORY_MB=20480`) | 3 × 10 = 30 | 3 × 20 GiB = 60 GiB | 3 × 100 GiB → ~87 GiB |
| `bmaas` | 3 simulated BM hosts, same domain names | 3 × 4 = 12 | 3 × 8 GiB = 24 GiB | 3 × 50 GiB, thin (replaces the CaaS disks, unmeasured) |
| `full` | the `caas` workers — `setup-bmaas` finds them ready and skips the VM prep | 12 | 48 GiB | 3 × 100 GiB → ~87 GiB |
| storage endpoint (any) | VAST appliance, `vast-5-4` | 32 | 128 GiB | 1 TiB disk; golden 109 GiB + overlay ~71 GiB + base 25 GiB |

## Per scenario: what the operators add

The VM count is not the whole story: each profile installs a different operator set into the same
64 GiB SNO. From the installer profiles (`osac-installer/values/<scenario>-ci/`):

| Operator / component | `caas` | `maas` | `bmaas` | `vmaas` | `full` |
|---|---|---|---|---|---|
| CNV (KubeVirt) | — | — | — | ✓ | ✓ |
| MCE (Multi-Cluster Engine / ACM hub) + Hive | ✓ | ✓ | — | — | ✓ |
| Metal3 / BMO + Ironic (`metal3`) | ✓ | ✓ | ✓ | — | ✓ |
| LVMS | ✓ | ✓ | ✓ | ✓ | ✓ |
| MetalLB | ✓ | ✓ | — | ✓ | ✓ |
| cert-manager, trust-manager, CA issuer | ✓ | ✓ | ✓ | ✓ | ✓ |
| Keycloak, Kafka (+ exporter in `full`), bundled Postgres/Vault | ✓ | ✓ | ✓ | ✓ | ✓ |
| AAP instance groups | cluster + network | cluster + network | cluster + network | storage + network | cluster + network + storage |
| OSAC UI | — | — | ✓ | ✓ | ✓ |

**A live lab cannot be flipped between these.** Upgrading a running `vmaas` lab to the `full` profile
is refused by the fulfillment service:

```
Enabling BMaaS or CaaS after networking resources exist is not supported in this release;
delete every VirtualNetwork or reinstall
```

and the gRPC server exits, leaving the release `failed`. Measure a different scenario by deploying it
on a fresh lab (or after deleting every VirtualNetwork), not by upgrading one that has run suites.
For the numbers below the operator charts (`osac-deps`, `osac-infra`) were upgraded in place and the
`osac` chart was rolled back, which is enough to measure the operators but is not a supported profile.

## In-cluster footprint, measured

### `vmaas` + storage endpoint

Actual pod usage against the sum of container requests:

| Namespace | Actual | Requests |
|---|---|---|
| `osac-e2e-ci` (fulfillment-service, osac-operator, AAP controller, metering) | 316 m / 5.9 GiB | 1370 m / 3.4 GiB |
| `openshift-cnv` (KubeVirt) | 94 m / 2.6 GiB | 1290 m / 4.7 GiB |
| `osac-kafka` | 180 m / 4.9 GiB | 200 m / 0.4 GiB |
| `openshift-monitoring` | 283 m / 3.4 GiB | 150 m / 1.9 GiB |
| `keycloak` | 7 m / 1.2 GiB | — |
| `ansible-aap` (operator) | 8 m / 0.5 GiB | 320 m / 1.8 GiB |
| `vast-csi-system` (storage endpoint only) | 47 m / 0.4 GiB | 715 m / 1.4 GiB |
| `openshift-machine-api` (machine API only, no Metal3 in this profile) | — | 70 m / 0.2 GiB |
| `osac-infra`, `openshift-nmstate`, `openshift-storage`, `metallb-system`, `cert-manager` | ~115 m / 0.9 GiB | ~510 m / 0.8 GiB |

**Node totals: 7126 m CPU requests (36% of 20 vCPU), 25564 Mi (40% of 64 GiB), ~39.5 GiB actually
used.**

Requests and usage diverge in both directions — Kafka asks 0.4 GiB and uses 4.9 GiB, KubeVirt asks
4.7 GiB and uses 2.6 GiB — so headroom has to be reasoned from requests, not from `top`.

### What MCE and Metal3 add

Measured by installing the `caas`/`full` operator set on the same lab and diffing:

| Namespace | Pods | Requests | Actual |
|---|---|---|---|
| `multicluster-engine` | 38 | 1701 m / 4.9 GiB | 89 m / 2.3 GiB |
| `hive` | 5 | 150 m / 1.5 GiB | 10 m / 0.5 GiB |
| `open-cluster-management-hub` | 6 | 14 m / 0.1 GiB | 13 m / 0.3 GiB |
| `open-cluster-management-agent` + `-addon` | 2 + 5 | 62 m / 0.2 GiB | 26 m / 0.3 GiB |
| Metal3 / Ironic, inside `openshift-machine-api` | +4 | +95 m / +0.7 GiB | — |
| **Total the non-`vmaas` operators add** | **+60 pods** | **+2022 m / +7.6 GiB** | ~112 m / 3.2 GiB |

Node totals moved from 7126 m / 25564 Mi to **9185 m (47%) / 33596 Mi (53%)**, with memory *limits*
at 38704 Mi — 61% of the SNO. So MCE + Metal3 cost ~2 vCPU and ~8 GiB of requests: the `full` profile
is roughly 29% more CPU-requested and 31% more memory-requested inside the same 64 GiB VM than
`vmaas`, and the installer count goes from 204 to **216 CSVs**.

## Storage

### Host pool

`/var/lib/libvirt/images`, thin qcow2 on the 3 TB root disk:

| Item | Virtual | Allocated |
|---|---|---|
| OCP SNO install disk | 300 GiB | 68 GiB |
| OCP SNO LVMS disk (`ocp_lvm_disk_gb`) | 300 GiB | 1.2 GiB |
| CaaS worker disks (`caas`/`maas`/`full`) | 3 × 100 GiB | ~87 GiB |
| Simulated BM host disks (`bmaas`/`full`) | 3 × 50 GiB | ~87 GiB |
| VAST appliance disk | 1 TiB | 70 GiB |
| VAST golden and its overlay | — | 109 + 71 GiB (+ a 25 GiB base) |
| Fabric base images | — | cumulus 1.1 GiB, ubuntu 0.6 GiB, hgx-00-lvm 1.2 GiB |

The directory was 471 GiB. Prunable: the `pre-deploy-ocp-*` / `pre-restore-ocp-*` volumes (a ~71 GiB
copy of the previous OCP disk, written before a snapshot restore) once the new cluster is healthy,
and obsolete base images.

### In-cluster: the SNO's container store

The SNO's `/var` is a 300 GiB disk and holds the container store.

| Metric | `vmaas` + storage | after adding MCE + Metal3 |
|---|---|---|
| `/var/lib/containers/storage` | 185 GiB | **250 GiB** |
| Images | 179 images, 77 GiB | 218 images, 95 GiB |
| `/var` used | 70 GiB of 300 GiB | 145 GiB of 300 GiB |

Two things dominate it, and neither is the running workload:

- **Most of the store is untagged leftovers.** 199 of the 218 images are untagged and account for
  **82 GiB**: 36 GiB of `quay.io/openshift-release-dev/ocp-v4.0-art-dev` from OCP upgrades, 12 GiB of
  `ghcr.io/osac-project/osac-aap` (the same execution environment pulled under four digests, ~3 GiB
  each), plus the three operator index catalogs (~1 GiB each) and per-operator images
  (`hive-rhel9` 1.8 GiB, `assisted-service` ~1.9 GiB). `crictl rmi --prune` reclaims the untagged
  ones; nothing does it on a lab today.
- **Adding MCE + Metal3 cost +18 GiB of images and +65 GiB of store.** The image content grew by 18
  GiB but the store grew by 65 GiB — writable layers and duplicated layers account for the rest, so
  size a lab from the *store* number, not from the image list.

### In-cluster: the LVMS volume group

LVMS (`lvms-vg1`) sits on the dedicated 300 GiB disk and carries every stateful service. Requests
grow with the scenario:

| PVC | `vmaas` | `full` (+MCE) |
|---|---|---|
| Kafka, 3 replicas | 3 × 100 GiB | 3 × 100 GiB |
| MCE assisted-service | — | 20 GiB |
| MCE image-service | — | 50 GiB |
| MCE Postgres | — | 10 GiB |
| OSAC Postgres (`osac-infra`) + OpenBao | 10 + 10 GiB | 10 + 10 GiB |
| AAP Postgres | 8 GiB | 8 GiB |
| Keycloak database | 2 GiB | 2 GiB |
| **Requested** | **330 GiB** | **410 GiB** |

Both exceed the 300 GiB volume group from first boot — `vmaas` by 30 GiB, `full` by 110 GiB. It works
because everything is thin (Kafka uses ~5 GiB, MCE's image service holds a few ISOs), but
`vgs` showed only **30 GiB free** after the operator install. Raise `ocp_lvm_disk_gb` before running
`full` with the storage endpoint, and watch the VG: Kafka alone is nominally the entire volume group.

### Per guest

`vmaas` guests are 20 GiB root disks on the tier's StorageClass — LVMS, or the VAST NFS tier when the
storage endpoint is on, in which case they land on the appliance export instead of the SNO.
`caas`/`bmaas` guests live on the worker and BM host disks above. The VAST export advertises 3.0 TB
and had 15 GiB used after a few hours of ComputeInstances, so the appliance disk, not the host or the
SNO, bounds how many VAST-backed guests a lab can hold.

## Totals

| Scenario | vCPU | RAM | Host disk (steady) | In-cluster requests |
|---|---|---|---|---|
| `vmaas` + storage | 87 | 275 GiB | ~305 GiB | 7.1 vCPU / 25 GiB |
| `caas` + storage | 96 | 320 GiB | ~392 GiB | ~9.2 vCPU / 33 GiB |
| `maas` + storage | 114 | 332 GiB | ~392 GiB | ~9.2 vCPU / 33 GiB |
| `bmaas` + storage | 96 | 296 GiB | ~305 GiB + ≤150 GiB thin | ~9.2 vCPU / 33 GiB |
| `full` + storage | 96 | 320 GiB | ~392 GiB | ~9.2 vCPU / 33 GiB |

The measured host ran `vmaas` + storage — the twice-daily `netris-vast` shape — at 87 vCPU and
275 GiB configured across 16 domains: oversubscribed on 80 cores by design, with sustained load 32-36
during a suite run and ~237 GiB resident of 376 GiB. The 3 vCPU / 3 GiB over the baseline-plus-storage
84 / 272 GiB are the idle HGX slots; a scenario that sizes them up replaces that, it does not add to
it. A `full` + storage lab wants ~96 vCPU and ~320 GiB configured — `full` is `caas` plus the MCE /
Metal3 operator set, not a second set of VMs — so give it 96+ cores and 384+ GiB to keep the same
headroom, plus ~400 GiB of host disk and a larger `ocp_lvm_disk_gb`.

## Transients

- An OCP install or snapshot restore writes a 300 GiB install disk plus a backup of the previous one
  (~71 GiB here).
- `make build-golden` writes a fresh 116 GiB golden while the install it captures still exists: ~120
  GiB on top of the storage row.
- Installing MCE pulls ACM images and an RHCOS live ISO; the OS images land on the LVMS volume group.

## Measuring it again

`scripts/resource-snapshot.sh <label> [output-dir]` writes a complete inventory to
`<output-dir>/resource-snapshot-<label>/`, so nothing depends on a remembered list of namespaces:

| File | Contents |
|---|---|
| `namespaces.tsv` | every namespace: pods, CPU/mem requests, CPU/mem actual |
| `csvs.tsv`, `subscriptions.tsv`, `catalogsources.tsv` | the installed-operator inventory (CSVs are authoritative — 216 here) |
| `images.tsv`, `images-by-repo.tsv` | every image with size, so duplicates and untagged leftovers are visible |
| `pvcs.tsv`, `storageclasses.tsv`, `node-storage.txt` | every PVC by class, `df`, container store, `vgs`/`pvs` |
| `node-describe.txt` | allocated requests and limits on the SNO |
| `domains.tsv`, `domain-disks.txt`, `host-images-du.txt` | every domain (vCPU, max mem, resident), its disks, the host pool |

## Still to measure

- Peak during `deploy-ocp` / `deploy-osac`; only steady state is recorded here.
- `caas` and `bmaas` as deployed profiles (their operator sets are measured above, their VM sets and
  suites are not).
- Storage growth over a long run: the LVMS VG against its 300 GiB, and the VAST overlay with guests
  live.
- How much the guest ComputeInstances add inside the SNO during a VMaaS run.
