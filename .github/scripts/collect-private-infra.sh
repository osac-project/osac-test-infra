#!/usr/bin/env bash
# Keep namespace output and inventories out of the ordinary artifact tree.
set -euo pipefail
umask 077

work="${RUNNER_TEMP}/osac-infra-private"
main_inventory="${RUNNER_TEMP}/osac-secret-inventory/k8s-secrets.json"
rm -rf -- "${work}"
[[ -n "${GH_DISPATCH_TOKEN:-}" && -f "${KUBECONFIG}" && -s "${main_inventory}" &&
   "${E2E_NAMESPACE}" != osac-infra ]] || exit 0

# A token scoped to actions:write was minted before this step. Check the
# destination's visibility before asking the cluster for additional data.
if ! curl -fsS --max-time 10 -H "Authorization: Bearer ${GH_DISPATCH_TOKEN}" \
    https://api.github.com/repos/osac-project/osac-ci-artifacts 2>/dev/null \
    | jq -e '.full_name == "osac-project/osac-ci-artifacts" and .private == true and (.archived | not)' >/dev/null 2>&1; then
  exit 0
fi
unset GH_DISPATCH_TOKEN

if ! timeout 10s oc get namespace osac-infra >/dev/null 2>&1; then
  exit 0
fi
mkdir -m 700 "${work}"
trap 'rm -rf -- "${work}"' EXIT
trap 'exit 1' HUP INT TERM

# Never put either inventory under artifacts/. A failed or invalid response
# must not authorize collection, even when it produced partial stdout.
if ! timeout 30s oc get secrets -n osac-infra -o json > "${work}/infra.json" 2>/dev/null ||
   ! jq -es --arg main "${E2E_NAMESPACE}" '
       def inventory($ns): (.items | type == "array") and all(.items[]; .metadata.namespace == $ns);
       if length == 2 and (.[0] | inventory($main)) and (.[1] | inventory("osac-infra"))
       then {items: (.[0].items + .[1].items)} else error("invalid inventory") end
       ' "${main_inventory}" "${work}/infra.json" > "${work}/k8s-secrets.json" 2>/dev/null; then
  exit 0
fi
rm -f -- "${work}/infra.json"

# The collector's per-request timeouts stay in this timeout's process group.
if ! timeout --kill-after=2s 90s "${GITHUB_WORKSPACE}/scripts/gather-osac-logs.sh" \
    "${work}/artifacts" --osac-infra-only >/dev/null 2>&1; then
  exit 0
fi
touch "${work}/artifacts/.redaction-complete"
echo "ready=true" >> "${GITHUB_OUTPUT}"
trap - EXIT
