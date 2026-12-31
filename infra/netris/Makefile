# ─── Variables ──────────────────────────────────────────────────────

ifneq ($(origin SUITE),undefined)
$(error SUITE was replaced: use DEPLOY_SUITE and TEST_SUITE, see targets.md)
endif
ifneq ($(origin OSAC_DEPLOY_MODE),undefined)
$(error OSAC_DEPLOY_MODE was removed: every OSAC install is fresh)
endif
EXTRA_VARS ?=
ENV_INFRA := .env.infra

# DEPLOY_SUITE selects the profile and setup. The root TEST_SUITE selects the tests.
# DEPLOY_SUITE=caas (default) — setup-caas / deploy-caas.
# DEPLOY_SUITE=maas — setup-maas / deploy-maas.
DEPLOY_SUITE ?= caas

OSAC_NAMESPACE ?= osac-e2e-ci
KUBECONFIG ?= /root/.kube/config
OSAC_VM_KUBECONFIG ?= $(KUBECONFIG)
export KUBECONFIG
ifeq ($(origin OSAC_PROFILE),command line)
$(error OSAC_PROFILE is derived from DEPLOY_SUITE; choose the deployment scenario with DEPLOY_SUITE)
endif
OSAC_PROFILE = $(if $(filter vmaas,$(DEPLOY_SUITE)),vmaas-ci,$(if $(filter bmaas,$(DEPLOY_SUITE)),bmaas-ci,$(if $(filter full,$(DEPLOY_SUITE)),full-ci,caas-ci)))
OSAC_PULL_SECRET_PATH ?= /root/pull-secret
export OSAC_PULL_SECRET_PATH
KUBECONFIG_ABS = $(abspath $(KUBECONFIG))
OSAC_VM_KUBECONFIG_ABS = $(abspath $(OSAC_VM_KUBECONFIG))

# Lab VAST storage endpoint (OSAC-8073). Reported to the suite through the
# OSAC_STORAGE_* variables so the suite stays backend-agnostic.
LAB_VAST_DOMAIN ?= vast-5-4
LAB_VAST_SERVER_IP ?= 192.168.124.20
LAB_VAST_MGMT_IP ?= 192.168.16.60
LAB_VAST_EXPORT ?= /lab-storage
LAB_VAST_SSH_HOST ?= centos@$(LAB_VAST_MGMT_IP)
LAB_VAST_SSH_IDENTITY ?= /root/.ssh/lab-vast
LAB_VAST_LOG_PATH ?= /var/log/osac-vast-clients.log

# Device counts of the lab: LAB_SPINES, LAB_LEAVES, LAB_GENERAL_SOFTGATES,
# LAB_SNAT_SOFTGATES, LAB_SERVERS and LAB_OOB, and the size of the VMs:
# LAB_{SWITCH,SOFTGATE,OCP,HOST}_{MEMORY_GB,VCPU}, from the environment or the make
# command line. Make passes both on to Ansible and to scripts/lab_topology.py,
# which has the rules. Use the same values for every target of one lab.
# LAB_TEST_SUITE names the suite that will run when it is not the deploy suite.
LAB_TEST_SUITE ?=

# Public Make inputs are translated here into Ansible variables. User
# EXTRA_VARS comes first; backend-owned deployment context and path mappings
# follow so each value has one canonical public input.
ANSIBLE_EXTRA = $(if $(EXTRA_VARS),-e '$(EXTRA_VARS)') \
	-e deploy_suite=$(DEPLOY_SUITE) \
	-e bare_metal_services=$(BARE_METAL_SERVICES) \
	-e osac_profile=$(OSAC_PROFILE) \
	-e osac_namespace=$(OSAC_NAMESPACE) \
	-e osac_values_file=values/$(OSAC_PROFILE)/instance.yaml \
	-e 'kubeconfig_path=$(KUBECONFIG_ABS)' \
	-e 'pull_secret_path=$(OSAC_PULL_SECRET_PATH)'

# vmaas, caas and full configure the OCP host as an EVPN VTEP.
EVPN_DEPLOY_SUITES = vmaas caas full
VMAAS_UNDERLAY_EXTRA = $(if $(filter $(EVPN_DEPLOY_SUITES),$(DEPLOY_SUITE)),-e ocp_underlay_enabled=true,)
OCP_ANSIBLE_EXTRA = $(ANSIBLE_EXTRA) $(VMAAS_UNDERLAY_EXTRA)
EVPN_VALUES_FILE = $(abspath .evpn-values.yaml)
VMAAS_EVPN_VALUES_EXTRA = $(if $(filter $(EVPN_DEPLOY_SUITES),$(DEPLOY_SUITE)),-f $(EVPN_VALUES_FILE))
# Netris values live in the service profile directories. prep-osac always
# generates the runtime overlay. caas-ci got its netris.yaml later than the other
# profiles, so an older osac checkout may not have it.
NETRIS_PROFILE_VALUES = $(if $(or $(filter-out caas-ci,$(OSAC_PROFILE)),$(shell test -f /opt/osac/osac-installer/values/caas-ci/netris.yaml && echo found)),-f values/$(OSAC_PROFILE)/netris.yaml)
NETRIS_INSTANCE_VALUES_EXTRA = $(strip $(NETRIS_PROFILE_VALUES) -f values/$(OSAC_PROFILE)/netris-runtime.yaml)
OSAC_TEST_TENANT_NAME ?= tenant1
CAAS_BAREMETAL_INSTANCE_TYPE ?= ci-worker
CAAS_DISK_IMAGE_NAME ?= rhcos-4-22-amd64
CAAS_DISK_IMAGE_SOURCE_REF ?= oci://quay.io/osac-project/rhcos:4.22.0
CAAS_WORKER_COUNT ?= 1
# CaaS and MaaS always provision workers through BMaaS.
# LAB_HOST_VCPU and LAB_HOST_MEMORY_GB size them, as for BMaaS.
CAAS_WORKER_VCPU ?= $(or $(LAB_HOST_VCPU),4)
CAAS_WORKER_MEMORY_MB ?= $(if $(LAB_HOST_MEMORY_GB),$(shell expr $(LAB_HOST_MEMORY_GB) \* 1024),16384)
# BMaaS, CaaS, MaaS and full need the BMC service infrastructure.
BARE_METAL_SERVICES ?= $(if $(filter caas maas bmaas full,$(DEPLOY_SUITE)),true,false)

# ─── Convenience targets ───────────────────────────────────────────
#
#   make deploy       — full fresh install: deploy-infra → deploy-ocp → deploy-osac

deploy: deploy-infra deploy-ocp deploy-osac

# Fresh VMaaS/EVPN installs must use images built from the branch under test
# (operator, fulfillment-service, AAP bootstrap); see check_images.yml.
# CI builds the images after deploy-ocp, so prep-osac checks them there.
_check-osac-images:
	@if [ -n "$$GITHUB_ACTIONS" ]; then echo "Image overrides are checked by prep-osac in CI."; else ansible-playbook playbooks/check-osac-images.yml $(ANSIBLE_EXTRA); fi

# ─── Contract targets ──────────────────────────────────────────────
#
# Called by the root Makefile (make -C infra/netris <target>).
# See infra/contract.md for the interface spec.

_check-lab-topology:
	@python3 scripts/lab_topology.py --deploy-suite '$(DEPLOY_SUITE)' --test-suite '$(LAB_TEST_SUITE)'

deploy-setup: _check-lab-topology _check-osac-images
	ansible-playbook playbooks/deploy-setup.yml $(ANSIBLE_EXTRA)

# Backward compatibility alias
setup-infra: deploy-setup

deploy-infra: _check-lab-topology _check-osac-images
	ansible-playbook playbooks/deploy-infra.yml $(ANSIBLE_EXTRA) $(VMAAS_UNDERLAY_EXTRA)

# Additive lab storage endpoint (OSAC-8073). Safe to run against a live lab.
deploy-storage:
	ansible-playbook playbooks/deploy-storage.yml $(ANSIBLE_EXTRA)
	@$(MAKE) --no-print-directory _storage-env

verify-storage:
	ansible-playbook playbooks/verify-storage.yml $(ANSIBLE_EXTRA)

destroy-storage:
	ansible-playbook playbooks/destroy-storage.yml $(ANSIBLE_EXTRA)
	@if [ -f $(ENV_INFRA) ]; then sed -i '/^OSAC_STORAGE_/d' $(ENV_INFRA); fi

# (Re)write the endpoint in .env.infra; deploy-osac calls it when the appliance runs.
_storage-env:
	@touch $(ENV_INFRA)
	@sed -i '/^OSAC_STORAGE_/d' $(ENV_INFRA)
	@printf '%s\n' \
		'OSAC_STORAGE_NFS_SERVER=$(LAB_VAST_SERVER_IP)' \
		'OSAC_STORAGE_NFS_EXPORT=$(LAB_VAST_EXPORT)' \
		'OSAC_STORAGE_SSH_HOST=$(LAB_VAST_SSH_HOST)' \
		'OSAC_STORAGE_SSH_IDENTITY=$(LAB_VAST_SSH_IDENTITY)' \
		'OSAC_STORAGE_LOG_PATH=$(LAB_VAST_LOG_PATH)' \
		>> $(ENV_INFRA)

# After a green verify-storage: capture the appliance so later deploys clone it.
capture-golden:
	ansible-playbook playbooks/capture-golden.yml $(ANSIBLE_EXTRA)

# The license is a one-month term, so a golden image is only usable for ~30
# days from the install it was captured from. Report both dates, and fail when
# fewer than LAB_VAST_GOLDEN_LICENSE_MIN_DAYS (14) remain.
LAB_VAST_GOLDEN_IMAGE ?= /var/lib/libvirt/images/vast/vast_5_4-golden.qcow2
LAB_VAST_GOLDEN_REF ?=
# A second ref to publish the same artifact to, so a dated tag can coexist with
# the `latest` the suites pull. Empty: publish only LAB_VAST_GOLDEN_REF.
LAB_VAST_GOLDEN_ALIAS ?=
# The disk is published as slices of this size, one OCI layer each. A pull then
# fetches whole blobs (measured ~165 MB/s) instead of HTTP ranges (~11 MB/s per
# connection), which is the difference between ~12 and ~44 minutes for the
# golden. Empty: keep it a single layer (only for old artifacts).
LAB_VAST_GOLDEN_PART_SIZE ?= 8G
LAB_VAST_GOLDEN_PART_TYPE ?= application/vnd.osac.vast-golden.qcow2.part
# Compress each slice on publish and decompress it on pull. The disk measures
# 2.2x at zstd -3, which halves the transfer (49 GiB instead of 109 GiB) while
# the file on disk stays a plain qcow2 -- this is transfer compression, not the
# qcow2-internal compression lab_vast_golden_compress controls. A number is the
# zstd level; `off` publishes raw slices, like artifacts published before this.
LAB_VAST_GOLDEN_PART_COMPRESSION ?= 3
LAB_VAST_GOLDEN_PART_TYPE_ZSTD ?= application/vnd.osac.vast-golden.qcow2.part.zstd
LAB_VAST_GOLDEN_LICENSE_MIN_DAYS ?= 14
# Optional registry credentials file for oras (push and pull). oras looks in
# ~/.docker/config.json by default, which does not exist on the lab; podman
# stores its login in /run/user/0/containers/auth.json. CI logs in with
# `oras login` instead and leaves this empty.
LAB_VAST_REGISTRY_CONFIG ?=
golden-info: LAB_VAST_GOLDEN_IMAGE ?= /var/lib/libvirt/images/vast/vast_5_4-golden.qcow2
golden-info:
	$(abspath scripts/vast-golden-info.py) \
		--meta $(LAB_VAST_GOLDEN_IMAGE).meta \
		--min-days $(LAB_VAST_GOLDEN_LICENSE_MIN_DAYS)

# Rebuild the golden image from the base image and (when a ref is set) publish
# it. This is the periodic job: a full install re-activates the trial license,
# capture-golden snapshots it, and push-golden copies it to the registry.
build-golden:
	@if [ -z "$(LAB_VAST_GOLDEN_REF)" ]; then \
		echo "ERROR: set LAB_VAST_GOLDEN_REF (e.g. quay.io/<org>/osac-vast-golden:<tag>)" >&2; exit 2; fi
	-$(abspath scripts/vast-golden-info.py) --meta $(LAB_VAST_GOLDEN_IMAGE).meta \
		--min-days 0
	$(MAKE) --no-print-directory destroy-storage EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) --no-print-directory deploy-storage EXTRA_VARS='lab_vast_use_golden=false $(EXTRA_VARS)'
	$(MAKE) --no-print-directory verify-storage EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) --no-print-directory capture-golden EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) --no-print-directory push-golden \
		LAB_VAST_GOLDEN_REF=$(LAB_VAST_GOLDEN_REF) LAB_VAST_GOLDEN_ALIAS=$(LAB_VAST_GOLDEN_ALIAS)

# Publish the captured golden (qcow2 + .meta) as an OCI artifact, to
# LAB_VAST_GOLDEN_REF and, when set, to LAB_VAST_GOLDEN_ALIAS. The capture dates
# travel as manifest annotations so the weekly freshness check can read them with
# a single manifest fetch instead of pulling the disk. The slicing and the
# optional zstd compression live in scripts/push-golden.sh.
push-golden:
	@if [ -z "$(LAB_VAST_GOLDEN_REF)" ]; then \
		echo "ERROR: set LAB_VAST_GOLDEN_REF" >&2; exit 2; fi
	@if [ ! -f "$(LAB_VAST_GOLDEN_IMAGE)" ]; then \
		echo "ERROR: $(LAB_VAST_GOLDEN_IMAGE) does not exist; run make capture-golden" >&2; exit 2; fi
	PART_SIZE='$(LAB_VAST_GOLDEN_PART_SIZE)' \
	PART_COMPRESSION='$(LAB_VAST_GOLDEN_PART_COMPRESSION)' \
	PART_TYPE='$(LAB_VAST_GOLDEN_PART_TYPE)' \
	PART_TYPE_ZSTD='$(LAB_VAST_GOLDEN_PART_TYPE_ZSTD)' \
	REGISTRY_CONFIG='$(LAB_VAST_REGISTRY_CONFIG)' \
	$(abspath scripts/push-golden.sh) $(LAB_VAST_GOLDEN_IMAGE) \
		$(LAB_VAST_GOLDEN_REF) $(LAB_VAST_GOLDEN_ALIAS)
	$(abspath scripts/vast-golden-info.py) --meta $(LAB_VAST_GOLDEN_IMAGE).meta --min-days 0

# Publish the VAST UI on the lab host (like the OCP ingress on :9444).
vast-ui-forward:
	ansible-playbook playbooks/deploy-storage.yml $(ANSIBLE_EXTRA) --tags lab_vast_ui

# Re-align the VAST VIP policy routes. OSAC creates tenant VIP pools while it
# onboards tenants, after deploy-storage ran, so their policy tables need the
# same alignment before a client can mount them.
vast-vip-routes:
	ansible-playbook playbooks/deploy-storage.yml $(ANSIBLE_EXTRA) --tags lab_vast_vip_routes

# Remove OSAC-owned Netris objects left by a previous install. destroy-ocp runs
# it so a fresh install does not collide with the old ExternalIPPool CIDR.
netris-orphan-sweep:
	$(abspath scripts/netris-orphan-sweep.py) --config $(abspath config)

# Export the VAST backend and NFS/BLOCK tier facts to .env.infra; osac's E2E
# fixtures register them. Makes no osac calls and skips when OSAC was installed
# without the storage endpoint. Run after deploy-osac.
setup-storage:
	ansible-playbook playbooks/setup-storage.yml $(ANSIBLE_EXTRA)

# Prepare the CSP-side VAST objects the storage-tier E2E suite consumes:
# the pinned tenant, its VIP pool, a BLOCK view (the subsystem) and a
# TENANT_ADMIN manager, publishing the suite's OSAC_STORAGE_* variables to
# .env.infra. Idempotent: reuses a manager whose published password still
# authenticates. Run after setup-storage; the suite skips csp-managed VAST
# without these variables.
setup-storage-csp:
	ansible-playbook playbooks/setup-storage-csp.yml $(ANSIBLE_EXTRA)

# Prepare the CSP-managed VAST storage for a POOL of candidate tenants:
# the setup_storage_csp role runs once per lab_vast_csp_tenants entry
# (comma-separated), each claiming the first free /32 address in
# lab_vast_csp_vip_range, and .env.infra ends up with the full list in
# OSAC_STORAGE_TENANT_POOL so the storage-tier suite can rotate tenants.
setup-storage-pool:
	ansible-playbook playbooks/setup-storage-pool.yml $(ANSIBLE_EXTRA)

# Remove the Netris objects a test run created (tenant VPCs/VNets/Subnets/NAT/
# ExternalIPs) while keeping the lab ExternalIPPool, so the cluster stays
# installed and ready for another run. netris-orphan-sweep is the full reset
# (everything, including the pool) used before a fresh install.
clean-netris:
	$(abspath scripts/netris-orphan-sweep.py) --config $(abspath config) --preserve-external-ip-pool

# Remove the OSAC-owned objects (tenants, VIP pools, logins, views, quotas,
# volumes) from the lab VAST appliance, keeping the lab's own objects.
# destroy-ocp runs it too. Does nothing when the appliance is not running.
# Deletes tenant data: it only targets LAB_VAST_MGMT_IP.
LAB_VAST_ADMIN_USER ?= admin
LAB_VAST_ADMIN_PASSWORD ?= 123456
clean-vast:
	@if ! virsh domstate $(LAB_VAST_DOMAIN) 2>/dev/null | grep -q running; then \
		echo "VAST $(LAB_VAST_DOMAIN) is not running; nothing to clean"; exit 0; fi; \
	$(abspath scripts/vast-orphan-sweep.py) --host $(LAB_VAST_MGMT_IP) \
		--user $(LAB_VAST_ADMIN_USER) --password '$(LAB_VAST_ADMIN_PASSWORD)' $(if $(DRY_RUN),--dry-run)

deploy-ocp:
	@rm -f .evpn-values.yaml
	ansible-playbook playbooks/deploy-ocp.yml $(OCP_ANSIBLE_EXTRA)

deploy-osac:
	@$(MAKE) install-osac
	@printf '%s\n' \
		'KUBECONFIG=$(KUBECONFIG_ABS)' \
		'OSAC_NAMESPACE=$(OSAC_NAMESPACE)' \
		'OSAC_VM_KUBECONFIG=$(if $(filter $(EVPN_DEPLOY_SUITES),$(DEPLOY_SUITE)),$(OSAC_VM_KUBECONFIG_ABS),$(KUBECONFIG_ABS))' \
		'OSAC_PULL_SECRET_PATH=$(OSAC_PULL_SECRET_PATH)' \
		'OSAC_E2E_FABRIC_SNAPSHOT_CMD=$(abspath scripts/fabric-snapshot.sh)' \
		> $(ENV_INFRA)
	ansible-playbook playbooks/record-storage-choice.yml $(ANSIBLE_EXTRA)
	@if virsh domstate $(LAB_VAST_DOMAIN) 2>/dev/null | grep -q running; then $(MAKE) --no-print-directory _storage-env; fi

# VMaaS setup/gather is read-only: tenant resources remain owned by the suite fixtures.
setup-vmaas: DEPLOY_SUITE = vmaas
setup-vmaas:
	ansible-playbook playbooks/setup-vmaas.yml $(OCP_ANSIBLE_EXTRA)

gather-vmaas: DEPLOY_SUITE = vmaas
gather-vmaas:
	ansible-playbook playbooks/gather-vmaas.yml $(ANSIBLE_EXTRA) -e 'osac_vm_kubeconfig=$(OSAC_VM_KUBECONFIG_ABS)'

destroy-vmaas:
	@echo "VMaaS setup creates no tenant resources; cluster prerequisites are removed with destroy-ocp. Removing helper resources left by aborted test runs."
	-KUBECONFIG=$(KUBECONFIG_ABS) kubectl delete pod,secret,networkpolicy -A -l osac-e2e/ssh-helper=true --ignore-not-found

# Keep suite teardown backend-owned: full destroys the whole lab and is not a
# suite-level cleanup operation. The root dispatcher uses this contract target.
ifeq ($(DEPLOY_SUITE),full)
destroy-suite:
	@echo "ERROR: destroy-suite DEPLOY_SUITE=full is not supported; use 'make -C infra/netris destroy-full' only when you intend to destroy the entire lab." >&2
	@exit 2
else
destroy-suite:
	$(MAKE) destroy-$(DEPLOY_SUITE) DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'
endif

test-caas-networking test-caas_networking:
	$(MAKE) -C ../.. run-tests INFRA=netris DEPLOY_SUITE=caas TEST_SUITE=caas_networking

test-maas-networking test-maas_networking:
	$(MAKE) -C ../.. run-tests INFRA=netris DEPLOY_SUITE=maas TEST_SUITE=maas_networking

# E2E setup stops before tenant creation; pytest fixtures provide test tenants.
prepare-suite:
	@case "$(DEPLOY_SUITE)" in caas|maas|bmaas|vmaas|full) ;; *) echo "Unsupported deployment suite: $(DEPLOY_SUITE)" >&2; exit 2;; esac
	$(MAKE) setup-$(DEPLOY_SUITE) DEPLOY_SUITE=$(DEPLOY_SUITE)
	@if grep -qx 'OSAC_E2E_STORAGE_ENABLED=true' $(ENV_INFRA) 2>/dev/null && \
	    virsh domstate $(LAB_VAST_DOMAIN) 2>/dev/null | grep -q running; then \
		$(MAKE) --no-print-directory setup-storage DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'; \
	fi

# Persistent deployment playbooks prepare tenants and Netris networking before workloads.
# The target name is unrelated to the DEPLOY_SUITE variable.
SUITE_STAGE ?= all
deploy-suite:
	@case "$(DEPLOY_SUITE)" in caas|maas|bmaas) ;; *) echo "Unsupported deployment suite: $(DEPLOY_SUITE)" >&2; exit 2;; esac
	@case "$(SUITE_STAGE)" in \
		all) $(MAKE) prepare-suite DEPLOY_SUITE=$(DEPLOY_SUITE) && $(MAKE) deploy-$(DEPLOY_SUITE) DEPLOY_SUITE=$(DEPLOY_SUITE) ;; \
		setup) $(MAKE) setup-$(DEPLOY_SUITE) DEPLOY_SUITE=$(DEPLOY_SUITE) ;; \
		workload) $(MAKE) deploy-$(DEPLOY_SUITE) DEPLOY_SUITE=$(DEPLOY_SUITE) ;; \
		*) echo "Unsupported deploy-suite stage: $(SUITE_STAGE)" >&2; exit 2 ;; \
	esac

setup-caas:
	ansible-playbook playbooks/setup-caas.yml \
	  -e 'caas_baremetal_instance_type=$(CAAS_BAREMETAL_INSTANCE_TYPE)' \
	  -e 'caas_disk_image_name=$(CAAS_DISK_IMAGE_NAME)' \
	  -e 'caas_disk_image_source_ref=$(CAAS_DISK_IMAGE_SOURCE_REF)' \
	  -e 'caas_worker_count=$(CAAS_WORKER_COUNT)' \
	  -e 'caas_worker_vcpu=$(CAAS_WORKER_VCPU)' \
	  -e 'caas_worker_memory_mb=$(CAAS_WORKER_MEMORY_MB)' \
	  -e 'osac_test_tenant_name=$(OSAC_TEST_TENANT_NAME)' \
	  $(ANSIBLE_EXTRA)

deploy-caas:
	ansible-playbook playbooks/deploy-caas.yml \
	  -e 'caas_baremetal_instance_type=$(CAAS_BAREMETAL_INSTANCE_TYPE)' \
	  -e 'caas_disk_image_name=$(CAAS_DISK_IMAGE_NAME)' \
	  -e 'caas_disk_image_source_ref=$(CAAS_DISK_IMAGE_SOURCE_REF)' \
	  -e 'caas_worker_count=$(CAAS_WORKER_COUNT)' \
	  -e 'osac_test_tenant_name=$(OSAC_TEST_TENANT_NAME)' \
	  $(ANSIBLE_EXTRA)

destroy-ocp:
	ansible-playbook playbooks/destroy-ocp.yml $(OCP_ANSIBLE_EXTRA)
	@rm -f .evpn-values.yaml

destroy-infra:
	ansible-playbook playbooks/destroy-infra.yml $(ANSIBLE_EXTRA)
	@rm -f $(ENV_INFRA)

destroy-setup:
	ansible-playbook playbooks/destroy-setup.yml $(ANSIBLE_EXTRA)

destroy-caas:
	ansible-playbook playbooks/destroy-caas.yml \
	  -e 'osac_test_tenant_name=$(OSAC_TEST_TENANT_NAME)' \
	  $(ANSIBLE_EXTRA)

force-destroy-caas:
	ansible-playbook playbooks/force-destroy-caas.yml \
	  -e 'osac_test_tenant_name=$(OSAC_TEST_TENANT_NAME)' \
	  $(ANSIBLE_EXTRA)

gather-infra:
	ansible-playbook playbooks/gather-infra.yml $(OCP_ANSIBLE_EXTRA)

gather-mgmt-cluster:
	ansible-playbook playbooks/gather-mgmt-cluster.yml $(ANSIBLE_EXTRA)

gather-caas:
	ansible-playbook playbooks/gather-caas.yml $(ANSIBLE_EXTRA)

setup-bmc:
	ansible-playbook playbooks/setup-bmc.yml $(ANSIBLE_EXTRA)

setup-bmaas:
	ansible-playbook playbooks/setup-bmaas.yml $(ANSIBLE_EXTRA)

# Keep the upstream full-profile order: CaaS prerequisites, BMaaS defaults, then EVPN.
setup-full:
	$(MAKE) setup-caas DEPLOY_SUITE=caas
	$(MAKE) setup-bmaas DEPLOY_SUITE=bmaas
	$(MAKE) setup-vmaas DEPLOY_SUITE=vmaas

deploy-bmaas:
	ansible-playbook playbooks/deploy-bmaas.yml $(ANSIBLE_EXTRA)

destroy-bmaas:
	ansible-playbook playbooks/destroy-bmaas.yml $(ANSIBLE_EXTRA)

gather-bmaas:
	ansible-playbook playbooks/gather-bmaas.yml $(ANSIBLE_EXTRA)

# Collect diagnostics for each service configured by the full-ci profile.
gather-full:
	$(MAKE) gather-caas
	$(MAKE) gather-bmaas
	$(MAKE) gather-vmaas
	$(MAKE) gather-infra

# ---------------------------------------------------------------------------
# MaaS — thin wrappers over CaaS playbooks with MaaS-specific variable overrides
# Override defaults with MAAS_CLUSTER_NAME=... and MAAS_BAREMETAL_INSTANCE_TYPE=....
# ---------------------------------------------------------------------------
MAAS_CLUSTER_NAME     ?= maas-cluster
# MaaS selects g5 workers; CaaS retains the ci-worker default.
MAAS_BAREMETAL_INSTANCE_TYPE ?= g5
MAAS_WORKER_COUNT ?= 2
MAAS_CLUSTER_TEMPLATE ?= osac.templates.ocp_4_20_ai_maas
MAAS_CATALOG_ITEM     ?= maas-ocp
# MaaS currently uses the same RHCOS 4.22 DiskImage as CaaS; override independently if needed.
MAAS_DISK_IMAGE_NAME ?= $(CAAS_DISK_IMAGE_NAME)
MAAS_DISK_IMAGE_SOURCE_REF ?= $(CAAS_DISK_IMAGE_SOURCE_REF)
# All three MaaS BMaaS worker VMs use the same size; MAAS_WORKER_COUNT controls the initial cluster size.
MAAS_WORKER_VCPU      ?= $(or $(LAB_HOST_VCPU),10)
MAAS_WORKER_MEMORY_MB ?= $(if $(LAB_HOST_MEMORY_GB),$(shell expr $(LAB_HOST_MEMORY_GB) \* 1024),20480)

MAAS_EXTRA = \
  -e 'caas_cluster_name=$(MAAS_CLUSTER_NAME)' \
  -e 'caas_worker_count=$(MAAS_WORKER_COUNT)' \
  -e 'caas_disk_image_name=$(MAAS_DISK_IMAGE_NAME)' \
  -e 'caas_baremetal_instance_type=$(MAAS_BAREMETAL_INSTANCE_TYPE)' \
  -e 'caas_cluster_template=$(MAAS_CLUSTER_TEMPLATE)' \
  -e 'caas_catalog_item=$(MAAS_CATALOG_ITEM)' \
  -e 'caas_catalog_item_title=MaaS OCP' \
  -e 'caas_catalog_item_description=OCP cluster for MaaS testing' \
  -e 'caas_worker_vcpu=$(MAAS_WORKER_VCPU)' \
  -e 'caas_worker_memory_mb=$(MAAS_WORKER_MEMORY_MB)' \
  -e 'osac_test_tenant_name=$(OSAC_TEST_TENANT_NAME)'

setup-maas:
	ansible-playbook playbooks/setup-caas.yml \
	  $(MAAS_EXTRA) \
	  -e 'caas_disk_image_source_ref=$(MAAS_DISK_IMAGE_SOURCE_REF)' \
	  $(ANSIBLE_EXTRA)

deploy-maas:
	ansible-playbook playbooks/deploy-caas.yml $(MAAS_EXTRA) \
	  -e 'caas_disk_image_source_ref=$(MAAS_DISK_IMAGE_SOURCE_REF)' \
	  $(ANSIBLE_EXTRA)

destroy-maas:
	ansible-playbook playbooks/destroy-caas.yml $(MAAS_EXTRA) $(ANSIBLE_EXTRA)

force-destroy-maas:
	ansible-playbook playbooks/force-destroy-caas.yml $(MAAS_EXTRA) $(ANSIBLE_EXTRA)

# ─── Internal sub-targets (deploy-osac implementation) ─────────────

# The forwarded ingress (:9444) lets people reach the UI and Keycloak on a lab.
# It moves the Keycloak issuer for every consumer after the install, and a
# consumer it misses fails when it next starts, so CI, which reaches OSAC
# through the portless issuer the install starts with, skips it. GitHub Actions
# sets CI=true; pass INGRESS_FORWARD=true or false to choose explicitly.
INGRESS_FORWARD ?= $(if $(filter true,$(CI)),false,true)

# Fresh install: clone mono-repo, patch Helm values, run make install, then
# reconcile the forwarded ingress when INGRESS_FORWARD is true (the installer
# hardcodes the portless Keycloak hostname and UI issuer with its own --set
# flags).
# CI prepares the checkout before restoring cached Helm dependencies.
install-osac: $(if $(filter true,$(OSAC_PREPARED)),,prep-osac) run-osac-setup $(if $(filter true,$(INGRESS_FORWARD)),ingress-forward)

prep-osac:
	ansible-playbook playbooks/prep-osac.yml $(OCP_ANSIBLE_EXTRA)

ingress-forward:
	ansible-playbook playbooks/ingress-forward.yml $(OCP_ANSIBLE_EXTRA)

# Of a CI job (scripts/ec2-runner/build-components.sh); empty elsewhere.
COMPONENT_STATE_DIR ?= $(if $(RUNNER_TEMP),$(RUNNER_TEMP)/component-build)
COMPONENT_IMAGES = COMPONENT_STATE_DIR='$(COMPONENT_STATE_DIR)' $(abspath ../../scripts/ec2-runner/build-components.sh)

# Only the application chart uses the component images: CI still builds and
# loads them while the infrastructure charts install. AAP, the slowest part of the
# application chart, starts then too, and --take-ownership hands it to the chart.
# So does MCE, the slowest part of the infrastructure charts, where the profile has it.
run-osac-setup:
	@if [ -n "$(VMAAS_EVPN_VALUES_EXTRA)" ] && [ ! -s "$(EVPN_VALUES_FILE)" ]; then \
		echo "Missing $(EVPN_VALUES_FILE); run make deploy-ocp DEPLOY_SUITE=$(DEPLOY_SUITE) first." >&2; \
		exit 1; \
	fi
# OLM resolves nothing while any catalog is unready, and then it can stay idle for
# about ten minutes before it tries again. After the restore the catalogs need up to
# a few minutes, often longer than the cluster operators.
	@echo "=== Waiting for the operator catalogs ==="
	@oc wait --for=jsonpath='{.status.connectionState.lastObservedState}'=READY \
		catalogsource --all -n openshift-marketplace --timeout=600s \
	|| { oc get catalogsource,pods -n openshift-marketplace -o wide; exit 1; }
	@echo "=== Installing OSAC infrastructure via Helm (make install-infra) ==="
	KUBECONFIG=$(KUBECONFIG_ABS) $(abspath scripts/start-aap-early.sh) /opt/osac/osac-installer $(OSAC_NAMESPACE) \
		-f values/$(OSAC_PROFILE)/instance.yaml $(NETRIS_INSTANCE_VALUES_EXTRA) & early=$$!; \
	$(if $(filter caas-ci full-ci,$(OSAC_PROFILE)),KUBECONFIG=$(KUBECONFIG_ABS) $(abspath scripts/start-mce-early.sh) & early="$$early $$!";) \
	trap 'kill $$early 2>/dev/null; wait $$early || true' EXIT; \
	cd /opt/osac/osac-installer && KUBECONFIG=$(KUBECONFIG_ABS) make install-infra \
		PLATFORM=openshift \
		PROFILE=$(OSAC_PROFILE) \
		NS=$(OSAC_NAMESPACE) \
		INFRA_VALUES_EXTRA="$(VMAAS_EVPN_VALUES_EXTRA)" \
	$(if $(COMPONENT_STATE_DIR),|| { $(COMPONENT_IMAGES) abort; exit 1; })
	$(if $(COMPONENT_STATE_DIR),$(COMPONENT_IMAGES) wait)
# Written by prep-osac when AAP gets its project as an archive. It runs the AAP image,
# so it starts after the component images are on the node.
	@if [ -s /opt/osac/.aap-project.yaml ]; then \
		echo "=== Starting the AAP project server ==="; \
		oc apply --server-side --force-conflicts -f /opt/osac/.aap-project.yaml \
		&& oc rollout status deployment/aap-project -n osac-aap-project --timeout=5m \
		|| { oc get pods,events -n osac-aap-project; exit 1; }; \
	fi
	@echo "=== Installing OSAC application via Helm (make install-osac) ==="
	cd /opt/osac/osac-installer && KUBECONFIG=$(KUBECONFIG_ABS) make install-osac \
		PLATFORM=openshift \
		PROFILE=$(OSAC_PROFILE) \
		NS=$(OSAC_NAMESPACE) \
		INSTANCE_VALUES_EXTRA="$(NETRIS_INSTANCE_VALUES_EXTRA)" \
		EXTRA_HELM_ARGS=--take-ownership

# ─── Utilities ─────────────────────────────────────────────────────

connectivity:
	ansible-playbook playbooks/connectivity.yml $(ANSIBLE_EXTRA)

vendor-update:
	rm -rf vendor/ansible_collections/ansible vendor/ansible_collections/ansible.*.info
	ansible-galaxy collection install -r requirements.yml -p vendor --force

lint:
	ansible-lint

cleanup-dns:
	ansible-playbook playbooks/cleanup-dns.yml $(ANSIBLE_EXTRA)

# ─── Operational tooling (BM lab management) ───────────────────────

destroy-full:
	ansible-playbook playbooks/destroy-full.yml $(ANSIBLE_EXTRA)
	@if [ -f $(ENV_INFRA) ]; then sed -i '/^OSAC_STORAGE_/d' $(ENV_INFRA); fi

# DEPLOY_SUITE=caas (default), maas, or bmaas — selects setup/deploy flow.
redeploy-fresh redeploy-continue: SHELL := /bin/bash
redeploy-fresh:
	@echo "=== Destroying all infrastructure ==="
	-$(MAKE) destroy-full
	@sync
	@echo "=== Starting deploy (DEPLOY_SUITE=$(DEPLOY_SUITE)) ==="
	@set -o pipefail; DEPLOY_SUITE=$(DEPLOY_SUITE) \
		scripts/redeploy-server.sh --fresh \
		"$(EXTRA_VARS)" 2>&1 | tee -a /root/deploy.log

redeploy-continue:
	@set -o pipefail; DEPLOY_SUITE=$(DEPLOY_SUITE) \
		scripts/redeploy-server.sh \
		"$(EXTRA_VARS)" 2>&1 | tee -a /root/deploy.log

deploy-jump:
	@scripts/deploy-jump.sh

disk-setup:
	ansible-playbook playbooks/disk-setup.yml $(ANSIBLE_EXTRA)

access-doc:
	ansible-playbook playbooks/access-doc.yml $(ANSIBLE_EXTRA)

post-install:
	ansible-playbook playbooks/post-install.yml $(ANSIBLE_EXTRA)

health-check:
	scripts/health-check.sh

# ─── .PHONY ────────────────────────────────────────────────────────

.PHONY: deploy \
        _check-lab-topology \
        deploy-setup setup-infra deploy-infra deploy-storage verify-storage destroy-storage _storage-env capture-golden deploy-ocp deploy-osac _check-osac-images \
        vast-vip-routes netris-orphan-sweep clean-netris clean-vast setup-storage setup-storage-csp setup-storage-pool \
        golden-info build-golden push-golden \
        setup-caas deploy-caas setup-vmaas gather-vmaas destroy-vmaas \
        test-caas-networking test-caas_networking test-maas-networking test-maas_networking \
        prepare-suite deploy-suite \
        destroy-ocp destroy-infra destroy-setup destroy-full destroy-suite \
        destroy-caas force-destroy-caas \
        setup-maas deploy-maas destroy-maas force-destroy-maas \
        gather-infra gather-mgmt-cluster gather-caas \
        setup-bmc setup-bmaas deploy-bmaas destroy-bmaas gather-bmaas \
        setup-full gather-full \
        install-osac prep-osac run-osac-setup ingress-forward \
        connectivity vendor-update lint cleanup-dns \
        redeploy-fresh redeploy-continue deploy-jump disk-setup access-doc post-install health-check
