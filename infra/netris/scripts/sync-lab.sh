#!/usr/bin/env bash
# Sync this checkout to a lab host without deleting runtime-only files.
#
# The lab checkout holds files that are not in git and must survive a sync:
# config, .env.infra, license.key/license.zip, logs and the generated overlay.
# Never use `--delete-excluded` (it implies --delete and removes them); this
# script uses no delete at all.
set -euo pipefail

dest="${1:?usage: infra/netris/scripts/sync-lab.sh user@host:/path/to/osac-test-infra}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)" || exit 1

rsync -a \
  --exclude .git \
  --exclude logs \
  --exclude artifacts \
  --exclude config \
  --exclude .env.infra \
  --exclude .superpowers \
  "$root/" "$dest/"
