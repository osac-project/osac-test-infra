#!/usr/bin/env bash
# Verify the LVMS device inside the management node and emit per-run Helm values.
set -euo pipefail

node=$(oc get nodes -o json | jq -er '
  .items | if length == 1 then .[0].metadata.name else error("LVMS preflight requires one management node") end
')
# Pass the adjacent guest script as an argument because oc debug with an
# explicit command does not default to forwarding stdin.
probe=$(<"${BASH_SOURCE[0]%/*}/caas-lvms-guest-probe.py")
if ! disk_path=$(oc debug --quiet "node/${node}" -t=false -- chroot /host python3 -c "${probe}"); then
  echo "::error::Could not verify the management LVMS disk in RHCOS."
  exit 1
fi
if [[ ! "${disk_path}" =~ ^/dev/disk/by-id/[A-Za-z0-9][A-Za-z0-9._:+-]*$ ]]; then
  echo "::error::Management LVMS preflight did not return a single by-id path."
  exit 1
fi
values_file=$(mktemp "${RUNNER_TEMP}/caas-lvms.XXXXXXXX.json")
jq -n --arg path "${disk_path}" '{lvms:{deviceSelector:{paths:[$path],optionalPaths:[]}}}' > "${values_file}"
echo "values-file=${values_file}" >> "${GITHUB_OUTPUT}"
echo "Verified required LVMS path ${disk_path}"
