#!/usr/bin/env bash
set -euo pipefail
umask 077

: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
: "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
source_dir="${HOME}/.config/osac-assisted"
if [[ ! -d "${source_dir}" || -L "${source_dir}" ||
      "$(stat -c '%u:%a' -- "${source_dir}")" != "$(id -u):700" ]]; then
  echo "::error::Provision ${source_dir} as a runner-owned 0700 directory." >&2
  exit 1
fi
for name in pull-secret.json aap-license.zip; do
  path="${source_dir}/${name}"
  if [[ ! -s "${path}" || -L "${path}" ||
        "$(stat -c '%u:%a' -- "${path}")" != "$(id -u):600" ]]; then
    echo "::error::Provision ${path} as a runner-owned 0600 file." >&2
    exit 1
  fi
done

jq -e '(.auths | type == "object")' "${source_dir}/pull-secret.json" >/dev/null
python3 -c 'import sys, zipfile; sys.exit(not zipfile.is_zipfile(sys.argv[1]))' \
  "${source_dir}/aap-license.zip"

install -m 0600 "${source_dir}/pull-secret.json" "${RUNNER_TEMP}/pull-secret.json"
install -m 0600 "${source_dir}/aap-license.zip" "${RUNNER_TEMP}/aap-license.zip"
# Keep the exact bytes used by this run until the artifact release gate finishes.
# The runner's provisioned source can rotate while the cluster is installing.
install -m 0600 "${RUNNER_TEMP}/pull-secret.json" "${RUNNER_TEMP}/assisted-release-gate-secret.json"
/usr/bin/pkexec --disable-internal-agent /usr/local/sbin/osac-privileged auth-stage \
  "${GITHUB_RUN_ID}" "${GITHUB_RUN_ATTEMPT}" "${RUNNER_TEMP}/pull-secret.json"
echo "REGISTRY_AUTH_FILE=${RUNNER_TEMP}/pull-secret.json" >> "${GITHUB_ENV}"
echo "OSAC_ASSISTED_RELEASE_GATE_SECRET=${RUNNER_TEMP}/assisted-release-gate-secret.json" >> "${GITHUB_ENV}"
echo "Local Assisted test secrets staged."
