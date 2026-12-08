#!/usr/bin/env bash
# The CI runner runs this after the opted-in CaaS management clone boots.
# Probe its RHCOS node, then pass a per-run Helm values filename to the workflow.
# A failed check stops the step before it reports a filename.
#
# For example, the provisioned serial osac-lvms-data may match /dev/sda or
# /dev/sdb. If the guest's verified link is /dev/disk/by-id/scsi-example-data,
# the Helm values file contains this JSON.
# {"lvms":{"deviceSelector":{"paths":["/dev/disk/by-id/scsi-example-data"],"optionalPaths":[]}}}
set -euo pipefail

# Require exactly one node so a multi-node result cannot pick an arbitrary target.
node=$(oc get nodes -o json | jq -er '
  .items | if length == 1 then .[0].metadata.name else error("LVMS preflight requires one management node") end
')
# Read the probe from beside this wrapper. Explicit oc debug commands leave
# stdin forwarding off by default, so pass the source as one quoted argument.
probe=$(<"${BASH_SOURCE[0]%/*}/caas-lvms-guest-probe.py")
# Chroot gives the probe the node's device and mount information.
if ! disk_path=$(oc debug --quiet "node/${node}" -t=false -- chroot /host python3 -c "${probe}"); then
  echo "::error::Could not verify the management LVMS disk in RHCOS."
  exit 1
fi
# Accept one by-id path as Helm input. Extra stdout or a drive letter fails here.
if [[ ! "${disk_path}" =~ ^/dev/disk/by-id/[A-Za-z0-9][A-Za-z0-9._:+-]*$ ]]; then
  echo "::error::Management LVMS preflight did not return a single by-id path."
  exit 1
fi
# Use a fresh file for this run. Clear optionalPaths to remove the profile's
# drive-letter fallback so Helm requires only the verified path.
values_file=$(mktemp "${RUNNER_TEMP}/caas-lvms.XXXXXXXX.json")
jq -n --arg path "${disk_path}" '{lvms:{deviceSelector:{paths:[$path],optionalPaths:[]}}}' > "${values_file}"
# The workflow uses values-file to pass this exact overlay to the install step.
echo "values-file=${values_file}" >> "${GITHUB_OUTPUT}"
echo "Verified required LVMS path ${disk_path}"
