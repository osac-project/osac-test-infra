# VAST storage and OSAC: how it fits together

This page explains how OSAC uses a VAST array: the objects on each side, how
they map to each other, what happens at setup time and at request time, and
which OSAC service and storage tier combinations work today. The lab-specific
deployment and targets are in the [README](README.md#lab-storage-endpoint-vast);
the per-target inputs are in [targets.md](targets.md).

The code references are to the OSAC mono-repo:

- `osac-aap/collections/ansible_collections/osac/templates/roles/vast_storage/`:
  the role that creates the VAST objects;
- `osac-operator/internal/controller/vast_vendor_provisioner.go`: the
  operator's standalone-volume path;
- `osac-csi-driver/charts/csi-backends/`: the vendor CSI controller chart.

## Three layers

```
 OSAC API (what users ask for)      StorageBackend, StorageTier, Tenant,
                                    ComputeInstance disk, Volume, ClusterOrder
            │
            ▼
 Kubernetes (what OSAC builds)      StorageClass, CSI Secret, DataVolume/PVC,
                                    Volume CR, VAST CSI drivers
            │
            ▼
 VAST (where the bytes live)        Tenant, VIP pool, View, View policy,
                                    Quota, Subsystem, Volume
```

OSAC never writes data to VAST. It does two kinds of work:

1. **Setup**: it creates objects on VAST and in Kubernetes so that storage is
   ready to use.
2. **Requests**: when someone asks for a disk, a CSI driver (VAST's own
   software) creates the storage itself.

## Which CSI driver: VAST's, not OSAC's

Two CSI drivers are relevant to OSAC storage. **Only the first one is used.**

| | VAST CSI driver | OSAC CSI meta-driver |
|---|---|---|
| What it is | VAST's own driver: `csi.vastdata.com` (NFS) and `block.csi.vastdata.com` (block) | OSAC's routing driver (`osac-csi-driver/` in the mono-repo). It would sit in front of the vendor drivers and proxy CSI calls to them |
| Who installs it | The `vast_storage` role, in setup step 2: it subscribes the cluster to the VAST CSI operator (`vast-csi-operator` from the `certified-operators` catalog, namespace `vast-csi-system`), which deploys the controller and node plugins | Nothing. The OSAC installer does not deploy it |
| Used in this lab | **Yes.** Every OSAC StorageClass names one of its two provisioners, so every PVC and every VM disk is created by it | **No.** No `csi.osac.io` CSIDriver is registered |
| Status | Supported data path | **Not fully implemented.** The OSAC storage docs list the routing meta-driver as Planned |

On the cluster this looks like:

```
$ oc get csidriver
NAME                     ATTACHREQUIRED   MODES
block.csi.vastdata.com   true             Persistent,Ephemeral
csi.vastdata.com         true             Persistent,Ephemeral
topolvm.io               false            Persistent
```

`topolvm.io` is the local LVMS driver used by the built-in `shared` and
`system` tenants.

What the meta-driver is meant to do when it lands: a PVC on an OSAC-managed
StorageClass would create an OSAC `Volume` through the fulfillment API, and the
driver would then forward attach and mount calls to the vendor driver. Kubernetes
would know the volume by its OSAC ID, which is what would make a standalone
`Volume` usable (today it is not; see [path B](#path-b-a-standalone-volume-goes-through-the-operator)).

A third piece is easy to confuse with these two: the
`osac-csi-driver/charts/csi-backends` chart. It is **not a driver**. It runs
VAST's controller binary behind a Service so that the OSAC operator can call it
for standalone `Volume`s (path B). The product does not deploy it yet
(OSAC-4252), and it is not involved in PVCs or VM disks.

## The VAST side

VAST has two planes:

- the **management plane (VMS)**, a REST API at `https://<mgmt-ip>/api/...`
  where every object is created;
- the **data plane**, which serves NFS and NVMe/TCP block from VIPs. The VIPs
  live on CNodes (protocol front ends), and the data lives on DNodes
  (capacity).

The lab appliance is a loopback cluster with two simulated CNodes and two
DNodes in one VM, but the object model is the same as on a real cluster.

| VAST object | Plain meaning |
|---|---|
| **Tenant** | A customer's private area on the array. Every other object belongs to one tenant. |
| **Local provider** | The tenant's identity domain. |
| **Manager + role** | An API login. A `TENANT_ADMIN` manager is limited to one tenant and must send `X-Tenant-Name` when it logs in. |
| **VIP pool** | The IP addresses where a tenant's storage can be reached (`role: PROTOCOLS`, `cnode_ids`, `gw_ip`). |
| **View policy** | Who may access a view, and whether root is squashed. |
| **View** | A folder that is shared over a protocol (NFS, NFSv4 or block). |
| **Quota** | A size limit on a folder. |
| **Subsystem** | The block (NVMe) form of a view: a container for LUNs. |
| **Volume** | One LUN, that is, one block device. |

VAST serves two kinds of storage:

- **File (NFS)**: a client mounts a folder over the network.
- **Block (NVMe/TCP)**: a client attaches a raw disk over the network.

Two details that are easy to get wrong:

- In a view's protocols, `NFS` means NFSv3 only; NFSv4.x is `NFS4`. An NFSv4
  mount also needs `NFS4` on every view above it, including the default
  tenant's `/`. Clients see that `/` only as an empty NFSv4 pseudo-root, not
  the default tenant's data.
- There is no "export" object. An export is the combination of a view, an
  enabled protocol, and a VIP from a pool the tenant can use.

## The OSAC side

| OSAC object | Who creates it | What it becomes |
|---|---|---|
| `StorageBackend` (`provider: vast`) | Admin | Only the connection to the array (endpoint and admin login). Nothing is created on VAST. |
| `StorageTier` (`NFS` or `BLOCK`) | Admin | A named offering: "this backend, this protocol". Nothing is created on VAST; the tier name appears in view paths and StorageClass names. |
| `Tenant` | Admin / onboarding | **Setup step 1** (VAST tenant, VIP pool, tenant-only login) and step 2 for the VMaaS cluster (views, StorageClasses). See [Setup](#setup-two-steps). |
| `ComputeInstance` disk (`bootDisk.storageTier`, additional disks) | Tenant user | A VM disk. Request path A. |
| `Volume` (`storageTier`, `sizeGiB`) | Tenant user | A standalone block device. Request path B. |
| `ClusterOrder` | Tenant user | A cluster. Setup step 2 runs again on the new cluster. |

## Setup: two steps

The `vast_storage` AAP role does the setup in two steps. Both log in to VAST
with the admin login from the `StorageBackend`.

### Step 1: tenant onboarding (`tasks/setup.yaml`)

Runs once per tenant and backend.

**On VAST**

1. Check for the VIP pool `osac-<tenant>-vippool` first, and fail early when it
   is missing and cannot be created (see [VIP pools](#vip-pools)).
2. Create a local provider, `lp-<tenant>`, and the tenant, `<tenant>`.
3. Create the VIP pool if it was missing. This needs the tenant's VAST ID,
   which is why it comes after the tenant.
4. Create a role, `osac-csi-<tenant>-<backend>`, with `create_logical`,
   `view_logical`, `edit_logical` and `delete_logical`, and a `TENANT_ADMIN`
   manager with the same name. This is the **tenant-only login**.

**On the hub**

5. Write the Secret `vast-tenant-config-<tenant>-<backend>` with the IDs, the VIP
   pool, the endpoint and the tenant-only login, plus an alias without the
   backend suffix, `vast-tenant-config-<tenant>`, which the operator reads.

If any of this fails, the role rolls back the manager and the Secrets.

### Step 2: cluster storage (`tasks/ensure_storage_class.yaml`)

Runs for **each cluster that runs the tenant's workloads**: the VMaaS cluster,
and each CaaS cluster when its ClusterOrder is Ready. It reads the hub Secret
from step 1 and then:

**On VAST** (created here, not in step 1, so a tier added later still gets its
objects; the names are deterministic, so a second cluster reuses them)

1. One view policy per protocol, `osac-<tenant>-<protocol>`, with root squash
   turned off (`nfs_no_squash: ["*"]`): KubeVirt must `chown` a disk image
   before the VM boots, and a squashed root cannot.
2. **One view per tier**: `view-<tenant>-<uidhash>-<tier>` at
   `/osac-<tenant>-<uidhash>/<tier>`. `<uidhash>` is the first 8 hex
   characters of SHA-256 of the tenant UID, so a tenant that is deleted and
   created again cannot collide with its old objects.
3. A QoS policy per tier, when the tier sets one.

**On the cluster**

4. The VAST CSI drivers (`VastCSIDriver`; `verifySsl` follows
   `VAST_VALIDATE_CERTS`).
5. A CSI Secret, `vast-csi-<tenant>-<backend>`, in the tenant namespace, with
   the **tenant-only login** and its `tenant` field (the driver sends it as
   `X-Tenant-Name`).
6. **One StorageClass per tier**, labeled with the tenant and the tier:
   - NFS: `vast-nfs-<tenant>-<tier>`, provisioner `csi.vastdata.com`, with
     `root_export` set to the tier's view path and the tier's `view_policy`;
     binding `Immediate`;
   - Block: `vast-block-<tenant>-<tier>`, provisioner `block.csi.vastdata.com`,
     with `subsystem` set to the tier's view name, the tenant name, and
     `volumeGroup=<cluster>/{namespace}`; binding `WaitForFirstConsumer`.
7. A VolumeSnapshotClass per tier, when the snapshot CRDs are installed.

After setup, each tier is a ready StorageClass that points at the tenant's own
view and uses the tenant's own login. **The admin login is never placed on the
cluster.**

Every name is deterministic, which makes the role idempotent and lets teardown
find each object by tenant. Teardown removes the StorageClasses and the CSI
Secret first, then the views, quotas, policies, the manager and the tenant.

## Requests: two different paths

### Path A: ComputeInstance disks go through a StorageClass

```
ComputeInstance (bootDisk.storageTier = vast-nfs)
  → the ocp_virt_vm role creates a DataVolume with
    storageClassName = vast-nfs-<tenant>-vast-nfs
  → the VAST CSI driver creates a folder inside the tenant's view
    and sets a quota equal to the requested size
  → KubeVirt mounts it and the VM boots
```

The OSAC operator does not call VAST on this path: Kubernetes and the VAST CSI
driver do the work.

OSAC also writes a `Volume` record for each VM disk. In this release that
record is **bookkeeping only**: the fulfillment-service recognizes it as
ComputeInstance disk inventory (`IsComputeInstanceVolumeInventory`, OSAC-7670)
and never sends it to the operator.

### Path B: a standalone `Volume` goes through the operator

```
Volume (storageTier = vast-block)
  → the fulfillment-service creates a Volume CR on the hub
  → the operator's VastVendorProvisioner reads vast-tenant-config-<tenant>
  → it calls the VAST vendor CSI controller over gRPC (CreateVolume)
    with the tenant-only login
  → a LUN is created in the tier's subsystem; its ID is the
    Volume's vendorVolumeId
```

This path exists because a standalone Volume has no pod and no PVC, so nothing
would make Kubernetes call CSI. The operator calls the CSI controller itself.
Two limits apply today:

- It supports **block only**. An NFS `Volume` fails with "protocol not yet
  implemented".
- The vendor controller (`osac-csi-backends`, plugin `block`) is **not
  deployed by the product** (OSAC-4252). In this lab it was installed by hand
  with `helm install` of `osac-csi-driver/charts/csi-backends`,
  `vast.config.plugin=block`, `vmsHost=<appliance>`, `verifySsl=false`. One
  VAST CSI process serves one plugin, so block and NFS need separate
  deployments (OSAC-4262).

## Every combination

| Service | File (NFS) tier | Block tier |
|---|---|---|
| **VMaaS: VM disk** (boot and additional disks) | ✅ **Works, proven.** Path A. | ✅ **Works, proven**, with `volumeMode: Block` (the VMaaS role now sets it for block tiers). See [the block tier notes](#the-block-tier-and-volume-mode). |
| **Standalone `Volume`** | ❌ **Not implemented.** The operator rejects non-block volumes. | ⚠️ **Works with a manual step.** Path B, with the vendor controller installed by hand (OSAC-4252). |
| **CaaS: tenant cluster** | 🟡 **Partly built.** When a ClusterOrder is Ready, the storage controller runs the setup step on the new cluster (`ClusterStorageReady`), and the tenant's own pods use the tier StorageClass as plain Kubernetes. The OSAC docs mark CaaS tenant-cluster storage tiers as Planned, and it is untested with VAST. | 🟡 Same as File. |
| **BMaaS: bare metal** | ⛔ **No integration.** Bare-metal hosts use their local disks; the BMaaS API has no tier field. Planned in the OSAC docs. | ⛔ Same. |

### The block tier and volumeMode

A `DataVolume` on the block StorageClass fails today with:

```
[CreateVolume]. HTTP 400: {"detail":"Volume size must be multiple of 512 bytes."}
```

CDI inflates a **filesystem-mode** DataVolume by 6% for filesystem overhead
(`1Gi` → `1138166334`, `2Gi` → `2276332667`), and VAST's block driver rejects a
size that is not a multiple of 512. With `volumeMode: Block` there is no
overhead, the request is exactly `1073741824`, and the whole path works: the
DataVolume reaches `Succeeded`, the PVC binds, and a pod wrote 8 MiB to the raw
device.

The VMaaS role therefore sets `volumeMode: Block` on the boot and additional
DataVolumes when the disk's StorageClass carries
`osac.openshift.io/storage-protocol=block`; file and local tiers keep the
filesystem default. A plain filesystem PVC on the block class does work (it
bound, attached, and a pod wrote to it), which is why this only shows up
through CDI.

### Deleting an NFS PVC leaks its view

Deleting a bound NFS PVC does not remove its view. The PV stays `Released` and
the driver logs:

```
[DeleteVolume]: Ensure that deletionViewPolicy is properly configured in your
Helm configuration to perform local volume deletion.
```

`deletionViewPolicy` is a field on the `VastCSIDriver` CR (`oc get crd
vastcsidrivers…`) and is unset. The leaked view keeps its directory and quota,
which is how the appliance accumulated views from earlier installs. Block
volumes are not affected: their LUN was deleted on PVC deletion.

Fixing this needs a per-tenant policy the driver may use for deletion (one
driver-level value cannot serve several tenants whose policies differ), or an
accepted leak that `clean-vast` reaps.

What was proven in this lab:

- **NFS VM disk**: a ComputeInstance (`vm-9ghnk`) booted from a 20 GiB VAST
  NFS volume. The appliance showed a `20GiB` quota, view `107`, and about
  628 MiB used.
- **VM on the NFS tier, through OSAC**: `osac create computeinstance
  --boot-disk-storage-tier vast-nfs` produced a Running ComputeInstance
  (`192.168.101.5`), a `Filesystem` PVC on `vast-nfs-tenant2-vast-nfs` and a
  Running VMI, with the matching VAST view on the appliance.
- **VM on the block tier, through OSAC**: the same command with
  `--boot-disk-storage-tier vast-block` produced a Running ComputeInstance
  (`192.168.101.9`), a **`Block`** PVC on `vast-block-tenant2-vast-block`, a
  Running VMI, and a 10 GiB LUN (`10737418240` bytes, exactly aligned) on the
  appliance.
- **NFS PVC**: a 1 Gi PVC on `vast-nfs-tenant1-vast-nfs` bound, a pod wrote to
  it, the appliance showed the view and a `1 GiB` quota, and the client log
  showed the node (`198.51.100.2`) talking to the tenant's VIP.
- **Block PVC (filesystem mode)**: bound through `block.csi.vastdata.com`,
  attached, and a pod wrote; the LUN appeared on the appliance.
- **Block DataVolume**: filesystem mode fails (above); `volumeMode: Block`
  succeeds end to end.
- **Standalone block Volume**: a Volume reached `AVAILABLE` with
  `vendorVolumeId=vol-6lh4d` (10 GiB) in subsystem
  `view-tenant1-7441de20-vast-block`, using the hand-installed vendor
  controller.

## VIP pools

OSAC gives **each tenant its own VIP pool**; tenants do not share one.

- The role looks for the pool named `osac-<tenant>-vippool`.
- If it exists, the role reuses it only when it is owned by that tenant or by
  All-Tenants. A pool owned by another tenant is rejected: a block
  `TENANT_ADMIN` could not resolve it (the OSAC-4260 failure).
- If it does not exist and `VAST_VIP_POOL_SUPERNET` is set, the role creates it.
  The addresses are chosen deterministically: the slice starts at
  `tenant_id × VAST_VIP_POOL_SLICE_SIZE` inside the supernet, so two tenants
  never overlap, and onboarding fails if the slice would leave the supernet.
- If it does not exist and no supernet is set, onboarding fails with
  instructions to pre-create the pool.

How VAST knows which tenant a client belongs to:

| Pool type | How the tenant is chosen |
|---|---|
| Owned by a tenant (the OSAC default) | By the **VIP** the client connects to: that VIP belongs to one tenant, so the client is served that tenant's views. |
| Not tenant-scoped (All-Tenants, pre-created by an admin) | By the client's **source IP**, matched against each tenant's `client_ip_ranges`. Those ranges must then be unique per tenant. |

So the isolation unit is the tenant. Two tenants that use the same tenant CIDR
(as the E2E suites do) still stay apart: they reach storage from different SNAT
addresses and through different VIPs.

The role never deletes a pool itself (a comment in `setup.yaml` calls this a
leak). In practice a pool owned by the tenant goes away with it: teardown
deletes the tenant with `force_remove`, and VAST removes the tenant's own pools
with it. This was observed in this lab. A pre-created All-Tenants pool is not
owned by the tenant, so it survives, as it should.

## Why VM disks use the file tier

"Volume" does not mean "raw block". A Kubernetes PersistentVolume has
`volumeMode: Filesystem` (the default) or `Block`, and a KubeVirt disk is a file
(raw or qcow2) inside a filesystem volume: the file that CDI's DataVolume
imports. A VM disk on NFS therefore still is a volume; NFS is its backing
store.

OSAC lets any tier back a VM disk. NFS is the only VM-disk path proven so far,
and it suits VM disks well:

- **Shared read-write access.** `ReadWriteMany` lets a VM live-migrate without
  detaching and attaching a disk, which a `ReadWriteOnce` LUN would force.
- **No block setup on the node.** Block needs an NVMe/TCP session on every node
  and the vendor node plugin; NFS needs only a mount.
- **The quota is the disk size.** The driver puts a quota on the folder equal to
  the requested size.
- **Snapshots are view snapshots**, not LUN operations.

Block is the better choice for raw throughput, low latency or a raw device,
such as a database: NFS adds per-operation protocol overhead and has a
per-mount connection limit.

## Cleanup: what a reset leaves on the appliance

OSAC deletes a tenant's VAST objects only when the tenant is deleted through
OSAC: the `vast_storage` teardown removes its views, quotas, policies, login,
tenant and local provider, by tenant ID, so it also catches views left by an
earlier install. The tenant-owned VIP pool goes with the tenant. The tenant
delete is an asynchronous VAST task (`force_delete_tenant`); the tenant stays
visible until it completes, and its local provider can only be deleted after.

A lab reset (`destroy-ocp` + `deploy-ocp`) deletes the cluster instead, so none
of that runs and the appliance keeps everything. Worse, the next install adds
more: it registers a new backend (the login and role names include the backend
ID) and gives each tenant a new UID (the view names include its hash). After one
reset the lab appliance held two managers, two roles and two sets of views per
tenant, a block LUN from an earlier test, and about 628 MiB of old VM-disk data.

`scripts/vast-orphan-sweep.py` removes those objects; `make clean-vast` runs it,
and `destroy-ocp` runs it right after the Netris sweep:

- It finds OSAC's tenants by their `lp-<tenant>` local provider,
  `osac-<tenant>-vippool` pool or `/osac-<tenant>-` views.
- It deletes, in the order VAST requires: block volumes in their views, quotas,
  views (deepest first), view policies, QoS policies, `osac-*` managers,
  `osac-csi-*` roles, `osac-*-vippool` pools, the tenants (`force_remove`),
  then their local providers. It follows each tenant's delete task and
  confirms the tenant is gone before deleting its local provider, and it also
  removes an `lp-*` provider whose tenant no longer exists.
- It never touches the `default` tenant or the lab's own objects (`lab`,
  `lab-pool`, `lab-policy`, `/lab-storage`, `/`).
- `make clean-vast DRY_RUN=1` lists what it would delete. It does nothing when
  the appliance is shut off, and is safe to repeat.
- It deletes tenant data, so it targets only the lab appliance
  (`LAB_VAST_MGMT_IP`).

For a running install, delete a tenant through OSAC rather than sweeping it:
the sweep removes only the VAST side, and the tenant's hub Secrets and
StorageClasses would then point at objects that no longer exist.

## Golden image freshness: a periodic rebuild is required

The golden image is a snapshot of a running appliance, so it carries two
time-limited things:

| Item | Value on the current golden | Consequence |
|---|---|---|
| VAST license | Started 2026-11-25, expires **2026-12-25** (`period: "1"`, unlimited capacity) | **The hard deadline.** The cluster stops serving when it expires |
| Management certificate | Valid to **2028-06-08** | The second date. NFS data traffic keeps working past it, but the management API and UI will not |
| Appliance build | `release-5-4-1-sp3-2209349` | A new VAST build means a new golden |
| Cluster identity | GUID is preserved by the golden | Every clone shares one identity, so the license is bound to it |

The license is auto-activated when the appliance is installed (its start date
is the install date, not the image date), and **no VAST license key exists in
this repository**. `grep -ri vast.*license` finds only the Netris and AAP
licenses.

So a `capture-golden` at time T produces an artifact that stops working at
T + 30 days. That is the reason the golden cannot be a one-off lab artifact.

### Cost of a rebuild

Measured on this host:

- full install with `lab_vast_use_golden=false`: **~2.5 h**, and
  `verify-storage` is part of that run;
- `capture-golden`: **~5 min**;
- artifact: **114 GB** uncompressed (base image 24 GB; compression is off
  because it makes every clone read decompress);
- **push**: measured **21m13s** for the 114 GB artifact to a registry on the
  same host (~90 MB/s, which is the disk/loopback bound). To a remote registry
  it is the link speed: at 50 MB/s ~40 min, at 10 MB/s ~3.5 h. The artifact
  carries both the qcow2 and its `.meta`.
- **pull**: `deploy-storage` on a host with no local golden pulled the artifact
  and cloned it in **27m17s** end to end (pull, clone boot, and the checks
  `deploy-storage` runs); `verify-storage` then passed, and a re-capture with
  the recorded `license_expires` reported the true deadline.

Budget **3-4 h of host time per rebuild**, plus the push.

### The rebuild job

The flow is implemented; the scheduled workflow calls it.

```bash
make golden-info        # build, capture date and license deadline; fails under 14 days
make build-golden       # destroy-storage -> full install -> verify -> capture -> push
make push-golden        # publish the captured qcow2 + .meta as an OCI artifact
```

- **`golden-info`** (`scripts/vast-golden-info.py`) prints the build, capture
  date and license expiry and fails when fewer than
  `LAB_VAST_GOLDEN_LICENSE_MIN_DAYS` (14) remain. With the appliance stopped
  after a capture it estimates the expiry from the capture date.
- **`build-golden`** requires `LAB_VAST_GOLDEN_REF`. It deletes the deploy
  overlay, runs a **full install** (`lab_vast_use_golden=false`, which
  re-activates the one-month trial), verifies, captures and pushes.
- **`push-golden`** writes `vast_5_4-golden.qcow2` and its `.meta` as an OCI
  artifact with `oras` (`application/vnd.osac.vast-golden.v1`).
- **Registry credentials**: `oras` reads `~/.docker/config.json`, which a lab
  host does not have (podman keeps its login in
  `/run/user/0/containers/auth.json`). Pass `LAB_VAST_REGISTRY_CONFIG` to the
  make targets, and `lab_vast_golden_registry_config` to `deploy-storage` for
  the pull. Without either, the pull authenticates with the backend's
  `quay_username`/`quay_password` (the CI secrets staged into `config`) through
  a generated config at `lab_vast_golden_registry_config_path`, because the
  published golden is a private artifact.
- **`setup-infra` pulls it, `deploy-storage` expects it**: with
  `netris_storage_endpoint_enabled` and `lab_vast_golden_ref` set,
  `playbooks/deploy-setup.yml` runs `pull-golden.yml` (tag `vast_golden`, so it
  can be run alone). `deploy-storage` then only stats the file and fails with
  "run `make setup-infra`" instead of silently doing a 2.5 h full install. A
  fresh host or a CI runner therefore needs only the ref.

`.github/workflows/vast-golden-build.yml` runs weekly and rebuilds only when the
published golden is close to expiry (or on dispatch with `force`). It does **not**
run on the lab: it provisions a throwaway EC2 metal box, like the E2E suites, so
no runner on the base-image host is needed and the rebuild cannot disturb a lab
someone is using. The freshness check, the provisioning and the alert still run
on the existing `osac-ci-orchestrator` self-hosted runner and need its Vault
access (`127.0.0.1:8200`), as the E2E suites do.

- **Sizing**: a rebuild holds the fabric (~80 GiB), the OCP SNO (64 GiB) and the
  VAST appliance (128 GiB) at once, so the box is an `m5n.metal` (96 vCPU /
  384 GiB), not the `c5n.metal` (192 GiB) the suites use -- the appliance alone
  would not fit there.
- **The base image** (`vast_5_4.qcow2`, 24 GB, not downloadable) is published
  once to `quay.io/osac-project/osac-vast-base`, and the job pulls it. Publish it
  from a host that has the file:
  `oras push --registry-config <auth> quay.io/osac-project/osac-vast-base:5-4-1-sp3 vast_5_4.qcow2:application/vnd.osac.vast-base.qcow2`
- **Pulls fetch whole blobs, not ranges**: quay serves a blob through a redirect
  to its CDN with a pre-signed URL that lives 600 s, which no 100 GiB layer can
  cross in one request. Range requests work but are slow (measured ~11 MB/s per
  connection against ~165 MB/s for a plain GET), so `push-golden` publishes the
  disk as 8 GiB part layers (`LAB_VAST_GOLDEN_PART_SIZE`) and
  `scripts/pull-vast-artifact.sh` fetches each part whole, in parallel,
  concatenates them in title order and verifies `osac.vast.full-sha256`. A
  single-layer artifact still pulls through the ranged fallback.
- **Each part is zstd-compressed on publish.** The disk measures 2.2x at
  `zstd -3` (1.7-3.1x per 512 MiB sample), so the transfer is ~49 GiB instead of
  109 GiB: a one-flow pull is ~317 s instead of ~703 s, and the push is ~5 min
  instead of ~15. `LAB_VAST_GOLDEN_PART_COMPRESSION` sets the level (default 3;
  `off` publishes raw parts, which is what older artifacts are).
  `split --filter` compresses while it splits, so the golden host never holds a
  second uncompressed copy. The pull decompresses each part into the assembled
  file and deletes it as it is consumed, so the disk on arrival is a plain qcow2
  (no clone-time penalty) and peak disk is one image plus what is still on the
  wire. This is transfer compression; `lab_vast_golden_compress` is the
  qcow2-internal kind and stays off.
- **The freshness decision** reads the published `:latest` manifest's
  annotations (`osac.vast.captured`, `osac.vast.license-expires`), not a
  local file, so an ordinary weekly run costs seconds and a stale alias is due by
  construction.
- `VAST_GOLDEN_REF` (repository variable) is optional: with it unset the job
  publishes a dated tag (`5-4-1-sp3-<date>`) and moves `latest` to the same
  artifact after `verify-storage` has passed, which is the tag the suites pull.

Two preconditions stay with the lab:

- the VAST **base image** (`vast_5_4.qcow2`) must be on that host;
- whether VAST re-issues the one-month trial to the same cluster GUID is still
  unconfirmed. If it refuses, the job needs a real license key applied through
  `POST /api/latest/licenses/`, stored outside the repo.

## How this lab connects tenants to VAST

On a real site, tenants reach the storage VIPs over a routed data network. In
this lab, tenants sit behind the Netris NAT gateway, so the lab adds the
network pieces that make the OSAC-created objects reachable:

- **Tenants arrive from their SNAT address.** A tenant's traffic reaches the
  host from the NAT slice (`198.51.100.24/29`), so that is the source address
  VAST sees.
- **The SNO node mounts VM disks.** virt-launcher pods mount the NFS volume
  from the node, which has no NAT gateway. Its traffic arrives as
  `ocp_snat_ip`/`ocp_dnat_ip`.
- **Firewall rules on the host.** firewalld allows only the NAT slice and those
  two node addresses from `br-public` into `br-vast` and drops everything else.
  This is how "a VirtualNetwork without a NAT gateway has no storage path"
  (FR5-02) is enforced: in the lab network, not in OSAC.
- **VIP routes.** VAST puts every VIP in a policy-routing table whose default
  route points at a dummy interface, so replies would never leave the guest.
  OSAC creates tenant pools after `deploy-storage` has run, so a host timer
  (`osac-vast-vip-routes.timer`, every 60 s) repoints each table at `eth1`.
  `make vast-vip-routes` runs it once.
- **A server-side check.** The appliance mounts its own export read-only, so a
  test can prove that a write reached the server and not only the guest.

In short: **OSAC owns the VAST objects and the Kubernetes storage objects; the
lab owns the network that makes them reachable.**
