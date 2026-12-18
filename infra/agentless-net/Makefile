# ─── Variables ──────────────────────────────────────────────────────

EXTRA_VARS ?=
ENV_INFRA := .env.infra
SCRIPTS := scripts

# DEPLOY_SUITE selects the scenario. The profile is derived from it.
# caas (default) keeps the existing CaaS flow. bmaas installs the bmaas-ci profile.
# The root Makefile also forwards KUBECONFIG, OSAC_VM_KUBECONFIG, OSAC_PULL_SECRET_PATH,
# and EXTRA_VARS. This backend records KUBECONFIG and does not consume EXTRA_VARS.
DEPLOY_SUITE ?= caas
ifeq ($(origin OSAC_PROFILE),command line)
$(error OSAC_PROFILE is derived from DEPLOY_SUITE; choose the deployment scenario with DEPLOY_SUITE)
endif
OSAC_PROFILE = $(if $(filter bmaas,$(DEPLOY_SUITE)),bmaas-ci,caas-ci)

MGMT_CLONE_NAME ?= agentless-lab-mgmt
OSAC_NAMESPACE ?= osac-e2e-ci
OSAC_VALUES_FILE ?= values/caas-ci/values.yaml
OSAC_PULL_SECRET_PATH ?= /root/pull-secret
# command line and environment are explicit. The ?= default is not, or it
# would hide the kubeconfig recorded in .mgmt-network. A child make inherits
# that default through the environment; keep the parent's decision instead of
# treating the inherited value as a new override.
ifeq ($(origin OSAC_KUBECONFIG_FROM_CALLER),undefined)
ifeq ($(origin KUBECONFIG),command line)
OSAC_KUBECONFIG_FROM_CALLER := yes
else ifeq ($(origin KUBECONFIG),environment)
OSAC_KUBECONFIG_FROM_CALLER := yes
else
OSAC_KUBECONFIG_FROM_CALLER :=
endif
endif
KUBECONFIG ?= $(HOME)/.kube/$(MGMT_CLONE_NAME).kubeconfig

export DEPLOY_SUITE OSAC_PROFILE MGMT_CLONE_NAME OSAC_NAMESPACE OSAC_VALUES_FILE OSAC_PULL_SECRET_PATH KUBECONFIG OSAC_KUBECONFIG_FROM_CALLER

# ─── Contract targets ──────────────────────────────────────────────
#
# Called individually from the workflow or command line.
# This stage installs the BMaaS OSAC profile and fabric. Creating a virtual BMH
# and a BareMetalInstance is the next part of the split, so this Makefile only
# exposes the deploy targets used by the workflow here.

setup-infra:
	@echo "=== Installing prerequisites ==="
	$(SCRIPTS)/setup-infra.sh

deploy-ocp:
	@echo "=== Booting SNO from snapshot via cluster-tool, fixing DNS ==="
	$(SCRIPTS)/deploy-ocp.sh

deploy-osac:
	@echo "=== Installing OSAC via Helm ==="
	$(SCRIPTS)/deploy-osac.sh
	@kc="$$(cat .effective-kubeconfig)" || { echo "ERROR: cannot read .effective-kubeconfig" >&2; exit 1; }; \
	test -n "$$kc" || { echo "ERROR: .effective-kubeconfig is empty" >&2; exit 1; }; \
	printf 'KUBECONFIG=%q\nOSAC_NAMESPACE=%s\nOSAC_VM_KUBECONFIG=%q\nOSAC_PULL_SECRET_PATH=%q\n' \
		"$$kc" "$(OSAC_NAMESPACE)" "$$kc" "$(OSAC_PULL_SECRET_PATH)" \
		> $(ENV_INFRA)

deploy-fabric:
	@echo "=== Deploying containerlab topology, configuring switches, and preparing tenant NAT ==="
	$(SCRIPTS)/deploy-fabric.sh

# Prepare provider networking after the fabric and its AAP inventory are ready.
prepare-bmaas-networking:
	@echo "=== Ensuring the shared pool and BMaaS tenant default networking are ready ==="
	$(SCRIPTS)/prepare-bmaas-networking.sh

setup-caas:
	@echo "=== Registering host type, creating InfraEnv, booting VMs, approving agents ==="
	$(SCRIPTS)/setup-caas.sh

test-e2e:
	@echo "=== Running E2E tests ==="
	$(SCRIPTS)/test-e2e.sh

destroy-osac:
	@echo "=== Tearing down OSAC ==="
	$(SCRIPTS)/destroy-osac.sh
	@rm -f $(ENV_INFRA)

destroy-ocp:
	@echo "=== Tearing down OCP ==="
	$(SCRIPTS)/destroy-ocp.sh
	@rm -f $(ENV_INFRA)

destroy-fabric:
	@echo "=== Tearing down containerlab fabric ==="
	$(SCRIPTS)/destroy-fabric.sh

destroy-caas:
	@echo "=== Tearing down CaaS VMs ==="
	$(SCRIPTS)/destroy-caas.sh

gather-infra:
	@echo "=== Gathering infra diagnostics ==="
	$(SCRIPTS)/gather-infra.sh || true

gather-e2e:
	@echo "=== Gathering E2E diagnostics ==="
	$(SCRIPTS)/gather-e2e.sh || true

# ─── .PHONY ────────────────────────────────────────────────────────

.PHONY: setup-infra deploy-ocp deploy-osac deploy-fabric prepare-bmaas-networking \
        setup-caas test-e2e \
        destroy-osac destroy-ocp destroy-fabric destroy-caas \
        gather-infra gather-e2e
