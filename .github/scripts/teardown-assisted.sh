#!/usr/bin/env bash
# Destroy the cluster clone, clean up temporary files, and remove the test
# container image.
#
# Required env: E2E_IMAGE
set -euo pipefail

: "${E2E_IMAGE:?E2E_IMAGE is required}"

# Remove staged credentials before cluster-tool destroy, which may take most
# of the remaining cancellation window.
secret_files_cleaned=true
if ! rm -f "$RUNNER_TEMP/pull-secret.json" "$RUNNER_TEMP/aap-license.zip" "$RUNNER_TEMP/kubeconfig"; then
  echo "ERROR: Could not remove staged Assisted credentials." >&2
  secret_files_cleaned=false
fi
auth_cleaned=false
for attempt in 1 2 3; do
  if /usr/bin/pkexec --disable-internal-agent /usr/local/sbin/osac-privileged auth-clean \
      "${GITHUB_RUN_ID}" "${GITHUB_RUN_ATTEMPT}"; then
    auth_cleaned=true
    break
  fi
  echo "Registry auth cleanup failed (attempt ${attempt}/3)." >&2
  sleep 2
done

# --- Destroy cluster clone ---
clone_destroyed=false
dns_cleaned=true
if [[ -n "${CLONE_NAME:-}" ]]; then
  echo "Destroying clone '${CLONE_NAME}'..."
  if /usr/bin/pkexec --disable-internal-agent /usr/local/sbin/osac-privileged cluster-tool destroy "${CLONE_NAME}" 2>&1; then
    clone_destroyed=true
  else
    echo "ERROR: Failed to destroy clone '${CLONE_NAME}'." >&2
  fi
  if [[ "${clone_destroyed}" == true && "${CLUSTER_TOPOLOGY:-sno}" == mno ]]; then
    if ! /usr/bin/pkexec --disable-internal-agent /usr/local/sbin/osac-privileged dns remove "${CLONE_NAME}"; then
      echo "ERROR: Failed to remove clone DNS for '${CLONE_NAME}'." >&2
      dns_cleaned=false
    fi
  fi

fi

# --- Clean up remaining temporary files ---
rm -rf "$RUNNER_TEMP/osac-source"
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
