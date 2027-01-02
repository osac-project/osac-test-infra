#!/usr/bin/env bash
# pull-cluster-flavors.sh -- pre-pull the cluster flavors on a new CI host.
#
# Usage (as root, after the host has its Vault agent -- vault/scripts/vault-setup.sh --agent):
#   scripts/runners/pull-cluster-flavors.sh [FLAVOR ...]      default: sno-4-22 mno-3node-24gb
#
# The repository quay.io/osac-project/cluster-flavors is private. This builds the registry login the way the
# fetch-and-write-secrets action does for a job -- the OpenShift pull secret and the snapshot registry credential, plus
# the CI quay robot account for quay.io/osac-project, all read from Vault through the host's own AppRole -- pulls the
# flavors with cluster-tool (as root, like the jobs' "sudo cluster-tool pull") and removes the login again. Nothing
# secret is printed or left behind. A host without the flavors would pull them on its first job instead (about 130 GB
# for the two, roughly 15 minutes on a 1 Gbps link).
set -euo pipefail
FLAVORS=("$@")
[[ ${#FLAVORS[@]} -gt 0 ]] || FLAVORS=(sno-4-22 mno-3node-24gb)
start=$(date +%s)
auth=/root/.config/containers/auth.json
runuser -l github-runner -c '
set -euo pipefail
umask 077
export VAULT_ADDR=http://127.0.0.1:8200
a=~/.vault-server/.approle
export VAULT_TOKEN=$(vault write -field=token auth/approle/login role_id="$(cat $a/role-id)" secret_id="$(cat $a/secret-id)")
export QUAY_USER=$(vault kv get -field=user secret/osac/e2e/quay-io-osac-ci-bot-account)
export QUAY_PASSWORD=$(vault kv get -field=password secret/osac/e2e/quay-io-osac-ci-bot-account)
PS=$(vault kv get -field=dockerconfigjson secret/osac/e2e/pull-secret)
SR=$(vault kv get -field=dockerconfigjson secret/osac/e2e/snapshot-registry)
jq -s ".[0].auths * .[1].auths * {\"quay.io/osac-project\": {\"auth\": ((env.QUAY_USER + \":\" + env.QUAY_PASSWORD) | @base64)}} | {auths: .}" \
  <(printf "%s" "$PS") <(printf "%s" "$SR") > /tmp/.flavor-auth.json
'
install -d -m 700 /root/.config/containers
install -m 600 /tmp/.flavor-auth.json "$auth"
rm -f /tmp/.flavor-auth.json
trap 'rm -f "$auth"' EXIT
for flavor in "${FLAVORS[@]}"; do
  echo "== pulling $flavor ($(date -u +%T))"
  python3 /usr/local/bin/cluster-tool pull "quay.io/osac-project/cluster-flavors:$flavor" 2>&1 | tail -3
done
echo "== flavors now:"
python3 /usr/local/bin/cluster-tool flavors
echo "== done in $(( $(date +%s) - start )) s; data size: $(du -sh //cluster-tool/flavors 2>/dev/null | cut -f1)"
