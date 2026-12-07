#!/usr/bin/env bash
# NetBox test environment for the bmaas e2e test steps.
#
# Must be SOURCED by the test command: it sets NETBOX_ENV_ARGS in the
# caller's shell for the test podman run, and does nothing when the
# inventory backend is not netbox.
#
# The tests run on the runner, outside the cluster, so they cannot reach
# the in-cluster URL from the deployed config, and the profile's token
# Secret is netbox-api-token, not the chart default the tests read. Hand
# them the route, the seed-maintained token and the router CA, like the
# device setup. The env file keeps the token off the command line.
#
# Required env:
#   INVENTORY_BACKEND — netbox or metal3
#   KUBECONFIG_PATH   — kubeconfig for the oc lookups
#   OSAC_NAMESPACE    — where the netbox-api-token Secret lives
#   RUNNER_TEMP       — where the env file and the CA land

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "ERROR: source this script — it sets NETBOX_ENV_ARGS in the caller." >&2
  exit 1
fi

NETBOX_ENV_ARGS=()
if [[ "${INVENTORY_BACKEND}" != "netbox" ]]; then
  return 0
fi

export KUBECONFIG="${KUBECONFIG_PATH}"
NETBOX_HOST="$(oc get route netbox -n osac-infra -o jsonpath='{.spec.host}' 2>/dev/null || true)"
if [[ -z "${NETBOX_HOST}" ]]; then
  echo "ERROR: no 'netbox' Route in osac-infra; the netbox tests need it." >&2
  exit 1
fi
NETBOX_TOKEN="$(oc get secret netbox-api-token -n "${OSAC_NAMESPACE}" \
  -o jsonpath='{.data.token}' | base64 -d)" || {
  echo "ERROR: could not read the netbox-api-token Secret (key token) in namespace ${OSAC_NAMESPACE}." >&2
  exit 1
}
if ! oc get secret -n openshift-ingress router-certs-default \
  -o jsonpath='{.data.tls\.crt}' | base64 -d >"${RUNNER_TEMP}/netbox-router-ca.crt" \
  || [[ ! -s "${RUNNER_TEMP}/netbox-router-ca.crt" ]]; then
  echo "ERROR: could not read a non-empty CA chain from openshift-ingress/router-certs-default." >&2
  exit 1
fi
umask 077
printf 'OSAC_NETBOX_URL=https://%s\nOSAC_NETBOX_TOKEN=%s\nOSAC_NETBOX_CA_FILE=/root/netbox-ca.crt\n' \
  "${NETBOX_HOST}" "${NETBOX_TOKEN}" >"${RUNNER_TEMP}/netbox.env"
NETBOX_CA_MOUNT="${RUNNER_TEMP}/netbox-router-ca.crt:/root/netbox-ca.crt:ro,Z"
# shellcheck disable=SC2034  # consumed by the sourcing test command
NETBOX_ENV_ARGS=(
  --env-file "${RUNNER_TEMP}/netbox.env"
  -v "${NETBOX_CA_MOUNT}"
)
