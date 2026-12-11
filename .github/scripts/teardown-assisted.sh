#!/usr/bin/env bash
# Destroy the cluster clone, clean up temporary files, and remove the test
# container image.
#
# Required env: E2E_IMAGE
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

: "${E2E_IMAGE:?E2E_IMAGE is required}"

# Remove staged credentials before cluster-tool destroy, which may take most
# of the remaining cancellation window.
secret_files_cleaned=true
if ! rm -f "${RUNNER_TEMP}/pull-secret.json" "${RUNNER_TEMP}/aap-license.zip" "${RUNNER_TEMP}/kubeconfig"; then
  echo "ERROR: Could not remove staged Assisted credentials." >&2
  secret_files_cleaned=false
fi

# --- Remove job-scoped registry auth ---
auth_cleaned=true
auth_dir="/root/.config/containers/osac-assisted-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
if [[ -e "${auth_dir}" || -L "${auth_dir}" ]]; then
  if [[ -d "${auth_dir}" && ! -L "${auth_dir}" &&
        "$(stat -c '%u:%a' -- "${auth_dir}")" == '0:700' ]]; then
    if ! rm -rf -- "${auth_dir}"; then
      echo "ERROR: Could not remove the job-scoped registry auth directory." >&2
      auth_cleaned=false
    fi
  else
    echo "ERROR: Unexpected registry auth directory: ${auth_dir}" >&2
    auth_cleaned=false
  fi
fi

# --- Destroy cluster clone ---
clone_destroyed=false
dns_cleaned=true
if [[ -n "${CLONE_NAME:-}" ]]; then
  echo "Destroying clone '${CLONE_NAME}'..."
  if "${SCRIPT_DIR}/../../scripts/osac-assisted-cluster-tool" destroy "${CLONE_NAME}" 2>&1; then
    clone_destroyed=true
  else
    echo "ERROR: Failed to destroy clone '${CLONE_NAME}'." >&2
  fi
  if [[ "${clone_destroyed}" == true && "${CLUSTER_TOPOLOGY:-sno}" == mno ]]; then
    if ! "${SCRIPT_DIR}/../../scripts/osac-compact-dns" remove "${CLONE_NAME}"; then
      echo "ERROR: Failed to remove clone DNS for '${CLONE_NAME}'." >&2
      dns_cleaned=false
    fi
  fi

fi

# --- Clean up remaining temporary files ---
rm -rf "${RUNNER_TEMP}/osac-source"
podman rmi "${E2E_IMAGE}" 2>/dev/null || true

teardown_status=0
if [[ "${secret_files_cleaned}" != true ]]; then
  teardown_status=1
fi
if [[ "${auth_cleaned}" != true ]]; then
  echo "ERROR: Job-scoped registry auth was not removed from the runner." >&2
  teardown_status=1
fi
if [[ "${CLONE_BOOT_ATTEMPTED:-false}" == true && "${clone_destroyed}" != true ]]; then
  echo "ERROR: Clone '${CLONE_NAME}' may remain on the runner." >&2
  teardown_status=1
fi
if [[ "${dns_cleaned}" != true ]]; then
  teardown_status=1
fi
exit "${teardown_status}"
