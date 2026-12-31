REPORTS_DIR ?= reports

# DEPLOY_SUITE selects what is deployed; TEST_SUITE selects the OSAC tests and
# defaults to the same name. See infra/netris/targets.md.
.PHONY: test lint format test-vmaas test-vmaas-sanity test-vmaas-sanity-regression test-stretched test-caas test-caas-sanity test-caas-sanity-regression test-caas-networking \
        test-caas_networking test-caas-vm-networking test-caas_vm_networking test-maas test-maas-networking test-maas_networking \
        test-storage test-vmaas-storage test-bmaas test-metering test-references test-full

test:
	mkdir -p $(REPORTS_DIR)
	pytest tests/ -v $(if $(TEST),-k "$(TEST)") --junitxml=$(REPORTS_DIR)/results.xml

lint:
	ruff check tests/
	ruff format --check tests/

format:
	ruff format tests/

# Two pytest runs, each with -x. The first is test_vmaas_networking.py, an ordered module whose tests depend on each
# other: never slice it with TEST. The second is the billing files. It starts even when the first failed, so a module
# failure cannot hide them, and it appends to e2e.log. A failure of either run fails the target, and the module's exit
# code wins. A billing file this osac checkout does not have is skipped, so this target merges in any order with osac.
VMAAS_SUITE_DIR = tests/e2e/networking/vmaas
VMAAS_BILLING_FILES = test_external_ip_billing.py test_external_ip_reattach_billing.py test_nat_gateway_billing.py

# Storage over the tenant SNAT path. Separate from test-vmaas on purpose: the
# default VMaaS target names its ordered module, so this file never joins it,
# and a lab without the storage endpoint skips these tests.
# The first path that this osac checkout has: the tests moved in osac#3406, and this
# target also runs older checkouts. The new layout adds the tenant lifecycle test
# (a tenant's storage is created and removed on the real array); the operator keeps
# the tenants' storage Secrets in the OSAC namespace.
VMAAS_STORAGE_DIR = tests/e2e/storage/vmaas
VMAAS_STORAGE_OLD = tests/e2e/networking/vmaas/test_vmaas_networking_storage.py
VMAAS_STORAGE_TEST ?=
test-vmaas-storage:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) || exit 2; \
	tests="$(VMAAS_STORAGE_TEST)"; \
	if [ -z "$$tests" ] && [ -d $(VMAAS_STORAGE_DIR) ]; then \
		tests="$(VMAAS_STORAGE_DIR) tests/e2e/storage/test_tenant_storage_lifecycle.py"; fi; \
	tests="$${tests:-$(VMAAS_STORAGE_OLD)}"; \
	OSAC_STORAGE_TIER="$${OSAC_VAST_NFS_TIER:?OSAC_VAST_NFS_TIER unset: run make setup-storage and load .env.infra}" \
	OSAC_STORAGE_BLOCK_TIER="$${OSAC_VAST_BLOCK_TIER:-}" \
	OSAC_STORAGE_CONFIG_NAMESPACE="$${OSAC_STORAGE_CONFIG_NAMESPACE:-$${OSAC_NAMESPACE:-osac-devel}}" \
	uv run pytest $$tests -x -n 0 -v --tb=short \
		--junitxml=$(abspath $(REPORTS_DIR))/vmaas-storage.xml

test-vmaas:
	@if [ -n "$(TEST)" ]; then echo "ERROR: test-vmaas runs one ordered module; TEST (-k) must not slice it" >&2; exit 2; fi
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) || exit 2; \
	main=0; billing=0; files=; \
	uv run pytest $(VMAAS_SUITE_DIR)/test_vmaas_networking.py -x -n 0 -v --tb=short --junitxml=$(abspath $(REPORTS_DIR))/vmaas-networking.xml || main=$$?; \
	for file in $(VMAAS_BILLING_FILES); do \
		if [ -e "$(VMAAS_SUITE_DIR)/$$file" ]; then files="$$files $(VMAAS_SUITE_DIR)/$$file"; \
		else echo "test-vmaas: skipping $$file, not in this osac checkout"; fi; \
	done; \
	if [ -n "$$files" ]; then \
		uv run pytest $$files -x -n 0 -v --tb=short -o log_file_mode=a --junitxml=$(abspath $(REPORTS_DIR))/vmaas-billing.xml || billing=$$?; \
	fi; \
	echo "test-vmaas: main module exit $$main, billing files exit $$billing"; \
	if [ "$$main" -ne 0 ]; then exit "$$main"; fi; \
	exit "$$billing"

# The VMaaS service tests (tests/e2e/vmaas/) and the reference tests, with the markers of
# the scheduled VMaaS run of osac. Every VM runs on the OCP node: eight workers fit the
# default lab and take about an hour. Without -x: the tests do not depend on each other.
# The lab has no virtctl, so the tests that reach a VM over SSH stop after their API checks:
# virtctl cannot reach a VM whose primary network is the tenant network.
test-vmaas-sanity-regression:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/vmaas/ tests/e2e/references/ -m "sanity or regression or requires_vmaas or reference_common or reference_networking" -n 8 --dist worksteal -v --tb=short --durations=60 $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/vmaas-sanity-regression.xml

# The sanity tier alone, as above.
test-vmaas-sanity:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/vmaas/sanity/ -m sanity -n 8 --dist worksteal -v --tb=short --durations=60 $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/vmaas-sanity.xml

test-stretched:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/networking/stretched/ -x -n 0 -v --tb=short $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/stretched.xml

test-caas:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/caas/ -v $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/caas.xml

# The CaaS service tests (tests/e2e/caas/) and the reference tests, with the markers of the
# scheduled CaaS run of osac. Three groups of tests run at once, and need five hosts:
# --dist loadgroup keeps the tests of a group on one worker, see docs/testing/e2e.md of osac.
# The reference tests run after them, one at a time: they delete the host type of a cluster
# that is still being deleted, and then the quota check refuses every new cluster of the tenant.
# A TEST filter can leave one of the two without tests (pytest exits with 5).
test-caas-sanity-regression:
	mkdir -p $(REPORTS_DIR)
	@caas=0; references=0; cd $(OSAC_MONO_DIR) || exit 2; \
	marks="sanity or regression or requires_caas or reference_common"; \
	uv run pytest tests/e2e/caas/ -m "$$marks" -n 3 --dist loadgroup -v --tb=short --durations=30 $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/caas-sanity-regression.xml || caas=$$?; \
	uv run pytest tests/e2e/references/ -m "$$marks" -n 0 -v --tb=short $(if $(TEST),-k "$(TEST)") -o log_file_mode=a --junitxml=$(abspath $(REPORTS_DIR))/caas-references.xml || references=$$?; \
	echo "test-caas-sanity-regression: caas exit $$caas, references exit $$references"; \
	if [ -n "$(TEST)" ] && [ "$$caas" -eq 5 ]; then exit "$$references"; fi; \
	if [ -n "$(TEST)" ] && [ "$$references" -eq 5 ]; then exit "$$caas"; fi; \
	if [ "$$caas" -ne 0 ]; then exit "$$caas"; fi; \
	exit "$$references"

# The sanity tier alone: two tests at once, on three hosts.
test-caas-sanity:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/caas/sanity/ -m sanity -n 2 --dist loadgroup -v --tb=short --durations=30 $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/caas-sanity.xml

test-storage:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/storage/ -v $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/storage.xml

# -n 0 keeps the BMH-consuming networking tests serial.
test-bmaas:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/networking/bmaas/ -x -n 0 -v --tb=short $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/bmaas-networking.xml

# One worker per test. Three of the four each drive a full BMI lifecycle against
# real Ironic on a host of their own, and the lab has three; the fourth uses none.
# --dist load, because osac's default keeps the tests of one file on one worker,
# and two of the long ones share a file. The Netris suite
# running this target needs a larger step timeout than the others
# (test-timeout-minutes).
test-bmaas-sanity:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/bmaas/sanity/ -x -n 4 --dist load -v --tb=short $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/bmaas-sanity.xml

# The sanity tests share the hosts as in test-bmaas-sanity. The regression tests
# run after them, one at a time: one takes every host, another checks that the
# inventory did not change. Like the sanity cohort, every test drives full BMI
# lifecycles against real Ironic, so the Netris suite running this target needs a
# much larger step timeout than the others (test-timeout-minutes). A TEST filter
# can leave one of the two without tests (pytest exits with 5).
#
# With a host of its own for the test that takes every host
# (OSAC_BMI_EXHAUSTION_HOST_LABEL, from setup-bmaas), only the tests that compare
# the inventory run alone. Both tiers share the first run then.
test-bmaas-sanity-regression:
	mkdir -p $(REPORTS_DIR)
	@sanity=0; regression=0; cd $(OSAC_MONO_DIR); \
	first="tests/e2e/bmaas/sanity/"; first_marks="sanity"; workers=4; second_marks="regression and not sanity"; \
	if [ -n "$${OSAC_BMI_EXHAUSTION_HOST_LABEL:-}" ]; then \
		first="tests/e2e/bmaas/"; first_marks="(sanity or regression) and not runs_alone"; \
		workers="$${OSAC_BMI_TEST_WORKERS:?}"; second_marks="runs_alone"; \
	fi; \
	uv run pytest $$first -m "$$first_marks" -x -n $$workers --dist load -v --tb=short $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/bmaas-sanity.xml || sanity=$$?; \
	uv run pytest tests/e2e/bmaas/ -m "$$second_marks" -x -n 0 -v --tb=short $(if $(TEST),-k "$(TEST)") -o log_file_mode=a --junitxml=$(abspath $(REPORTS_DIR))/bmaas-regression.xml || regression=$$?; \
	echo "test-bmaas-sanity-regression: sanity exit $$sanity, regression exit $$regression"; \
	if [ -n "$(TEST)" ] && [ "$$sanity" -eq 5 ]; then exit "$$regression"; fi; \
	if [ -n "$(TEST)" ] && [ "$$regression" -eq 5 ]; then exit "$$sanity"; fi; \
	if [ "$$sanity" -ne 0 ]; then exit "$$sanity"; fi; \
	exit "$$regression"

OSAC_MONO_DIR ?= /opt/osac

# full-ci enables all services. Run regular E2E plus the stretched test, serially.
# networking/vmaas is one ordered module and must not be filtered; networking/bmaas
# keeps PROTOCOL_ICMP rules, which the API rejects with cudn_evpn; networking/caas
# has its own dedicated Netris suite.
FULL_TEST_IGNORE = --ignore=tests/e2e/networking/vmaas --ignore=tests/e2e/networking/bmaas --ignore=tests/e2e/networking/caas
FULL_TEST_FILTER = not test_cluster_provisioning_chain_by_name and not test_cross_tenant_cluster_template_reference and not test_create_subnet_with_virtual_network_by_name and not test_disabled_services and not external_ip
test-full:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/ $(FULL_TEST_IGNORE) -n 0 -v --tb=short -k "$(if $(TEST),($(TEST)) and )$(FULL_TEST_FILTER)" --junitxml=$(abspath $(REPORTS_DIR))/full.xml

# Dedicated Netris suites live in the OSAC mono-repo. Their pytest fixtures
# create the shared tenants when those suites run.
OSAC_CAAS_NETRIS_TEST_PATH ?= tests/e2e/networking/caas
OSAC_MAAS_NETRIS_TEST_PATH ?= tests/e2e/maas/regression/netris

test-caas-networking test-caas_networking:
	cd $(OSAC_MONO_DIR) || exit 2; \
	tests="$(OSAC_CAAS_NETRIS_TEST_PATH)"; \
	if [ -d "$$tests/bmaas" ]; then tests="$$tests/bmaas"; fi; \
	uv run pytest "$$tests" -x -n 0 -v --tb=short

test-caas-vm-networking test-caas_vm_networking:
	cd $(OSAC_MONO_DIR) && uv run pytest $(OSAC_CAAS_NETRIS_TEST_PATH)/vmaas -x -n 0 -v --tb=short

test-maas-networking test-maas_networking:
	@if [ -e "$(OSAC_MONO_DIR)/$(OSAC_MAAS_NETRIS_TEST_PATH)" ]; then \
		cd $(OSAC_MONO_DIR) && uv run pytest $(OSAC_MAAS_NETRIS_TEST_PATH) -x -n 0 -v --tb=short; \
	else echo "ERROR: MaaS Netris tests do not exist at $(OSAC_MONO_DIR)/$(OSAC_MAAS_NETRIS_TEST_PATH)" >&2; exit 2; fi

# MaaS is also a persistent deployment suite; its dedicated pytest suite is pending.
test-maas: test-maas_networking

test-metering:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/ -m metering -v $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/metering.xml

test-references:
	mkdir -p $(REPORTS_DIR)
	cd $(OSAC_MONO_DIR) && uv run pytest tests/e2e/references/ -v $(if $(TEST),-k "$(TEST)") --junitxml=$(abspath $(REPORTS_DIR))/references.xml

# ─── Infrastructure orchestration ───────────────────────────────────

ifneq ($(origin SUITE),undefined)
$(error SUITE was replaced: use DEPLOY_SUITE and TEST_SUITE, see infra/netris/targets.md)
endif
ifneq ($(origin OSAC_DEPLOY_MODE),undefined)
$(error OSAC_DEPLOY_MODE was removed: every OSAC install is fresh)
endif

INFRA              ?=
DEPLOY_SUITE       ?= $(shell if [ -r "$(INFRA_DIR)/capabilities" ]; then . "$(INFRA_DIR)/capabilities"; printf '%s' "$${DEFAULT_DEPLOY_SUITE:-}"; fi)
TEST_SUITE         ?= $(DEPLOY_SUITE)
EXTRA_VARS         ?=
SUITE_STAGE        ?= all
INFRA_DIR           = infra/$(INFRA)
_FWD_KUBECONFIG     = $(if $(KUBECONFIG),KUBECONFIG=$(abspath $(KUBECONFIG)))
_FWD_VM_KUBECONFIG = $(if $(OSAC_VM_KUBECONFIG),OSAC_VM_KUBECONFIG=$(abspath $(OSAC_VM_KUBECONFIG)))
_FWD_PULL_SECRET    = $(if $(OSAC_PULL_SECRET_PATH),OSAC_PULL_SECRET_PATH=$(OSAC_PULL_SECRET_PATH))
_FWD_DEPLOY_SUITE   = DEPLOY_SUITE=$(DEPLOY_SUITE)

.PHONY: e2e deploy-suite deploy-setup setup-infra deploy-infra deploy-ocp deploy-osac setup-suite prepare-suite run-tests \
        destroy-ocp destroy-infra destroy-setup destroy-suite gather-infra gather-suite \
        deploy-storage verify-storage setup-storage \
        _require-backend _validate-backend _validate-suite-contract

_require-backend:
	@if [ -z "$(INFRA)" ]; then \
		echo "ERROR: INFRA is required; choose a backend under infra/"; exit 1; \
	fi
	@if [ ! -f $(INFRA_DIR)/Makefile ]; then \
		echo "ERROR: backend '$(INFRA)' not found at $(INFRA_DIR)/"; exit 1; \
	fi
	@if [ ! -f $(INFRA_DIR)/capabilities ]; then \
		echo "ERROR: backend '$(INFRA)' is missing $(INFRA_DIR)/capabilities"; exit 1; \
	fi

_validate-backend: _require-backend
	@. $(INFRA_DIR)/capabilities && \
		echo "$$SUPPORTED_DEPLOY_SUITES" | tr ' ' '\n' | grep -qx "$(DEPLOY_SUITE)" || \
		{ echo "ERROR: backend '$(INFRA)' does not support deployment suite '$(DEPLOY_SUITE)'"; \
		  echo "Supported: $$(. $(INFRA_DIR)/capabilities && echo $$SUPPORTED_DEPLOY_SUITES)"; \
		  exit 1; }

_validate-suite-contract: _require-backend
	@if [ ! -f $(INFRA_DIR)/.env.infra ]; then \
		echo "ERROR: $(INFRA_DIR)/.env.infra not found. Run 'make deploy-osac' first."; exit 1; \
	fi
	@set -e; \
	suite_contract='$(INFRA_DIR)/contracts/$(TEST_SUITE)'; \
	set -a; . "$(INFRA_DIR)/.env.infra"; set +a; \
	if [ -f "$$suite_contract" ]; then \
		. "$$suite_contract"; \
		missing=""; \
		for var in $$REQUIRED_VARS; do \
			val=$$(printenv "$$var" || true); \
			if [ -z "$$val" ]; then missing="$$missing $$var"; fi; \
		done; \
		if [ -n "$$missing" ]; then \
			echo "ERROR: backend '$(INFRA)' missing required vars for test suite '$(TEST_SUITE)':$$missing"; \
			exit 1; \
		fi; \
	fi

e2e: _validate-backend
	$(MAKE) deploy-setup INFRA=$(INFRA) DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) deploy-infra INFRA=$(INFRA) DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) deploy-ocp INFRA=$(INFRA) DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) deploy-osac INFRA=$(INFRA) DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) prepare-suite INFRA=$(INFRA) DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)'
	$(MAKE) run-tests INFRA=$(INFRA) DEPLOY_SUITE=$(DEPLOY_SUITE) TEST_SUITE=$(TEST_SUITE)

deploy-setup: _validate-backend
	$(MAKE) -C $(INFRA_DIR) deploy-setup EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

# Backward compatibility alias
setup-infra: deploy-setup

deploy-infra: _validate-backend
	$(MAKE) -C $(INFRA_DIR) deploy-infra EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

deploy-ocp: _validate-backend
	$(MAKE) -C $(INFRA_DIR) deploy-ocp EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

deploy-osac: _validate-backend
	$(MAKE) -C $(INFRA_DIR) deploy-osac EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

deploy-storage: _require-backend
	$(MAKE) -C $(INFRA_DIR) deploy-storage EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE)

verify-storage: _require-backend
	$(MAKE) -C $(INFRA_DIR) verify-storage EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE)

setup-storage: _require-backend
	$(MAKE) -C $(INFRA_DIR) setup-storage EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE)

setup-suite: _validate-backend
	$(MAKE) -C $(INFRA_DIR) setup-$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

prepare-suite: _validate-backend
	$(MAKE) -C $(INFRA_DIR) prepare-suite DEPLOY_SUITE=$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

# Operates on an installed OSAC lab; the backend prepares and deploys the suite.
# The target name is unrelated to the DEPLOY_SUITE variable.
deploy-suite: _validate-backend _validate-suite-contract
	$(MAKE) -C $(INFRA_DIR) deploy-suite DEPLOY_SUITE=$(DEPLOY_SUITE) SUITE_STAGE=$(SUITE_STAGE) EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_PULL_SECRET) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

run-tests: _validate-backend _validate-suite-contract
	@set -a && . $(INFRA_DIR)/.env.infra && set +a && \
		$(MAKE) test-$(TEST_SUITE)

destroy-ocp: _require-backend
	$(MAKE) -C $(INFRA_DIR) destroy-ocp EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

destroy-infra: _require-backend
	$(MAKE) -C $(INFRA_DIR) destroy-infra EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE)

destroy-setup: _require-backend
	$(MAKE) -C $(INFRA_DIR) destroy-setup EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE)

destroy-suite: _validate-backend
	$(MAKE) -C $(INFRA_DIR) destroy-suite EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE)

gather-infra: _require-backend
	$(MAKE) -C $(INFRA_DIR) gather-infra EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)

gather-suite: _validate-backend
	$(MAKE) -C $(INFRA_DIR) gather-$(DEPLOY_SUITE) EXTRA_VARS='$(EXTRA_VARS)' $(_FWD_DEPLOY_SUITE) $(_FWD_KUBECONFIG) $(_FWD_VM_KUBECONFIG)
