#!/usr/bin/env bash
# Check free space on the cluster-tool data filesystem (where flavors and
# overlays live). Runs as root as part of the ephemeral-box bootstrap.
set -euo pipefail

[[ $# -eq 1 ]] || { echo "Usage: $0 sno|mno" >&2; exit 2; }
case "$1" in
  sno) minimum_gib=160 ;;
  mno) minimum_gib=240 ;;
  *) echo "Unsupported cluster topology: $1" >&2; exit 2 ;;
esac

data_root=/var/lib/cluster-tool
[[ -d "${data_root}/overlays" ]] || {
  echo "cluster-tool data directory ${data_root}/overlays does not exist." >&2
  exit 1
}

if ! available_bytes=$(df -B1 --output=avail -- "${data_root}/overlays" | tail -n 1); then
  echo "Could not measure free space on the cluster-tool overlay filesystem." >&2
  exit 1
fi
[[ "${available_bytes}" =~ ^[0-9]+$ ]] || {
  echo "Could not measure free space on the cluster-tool overlay filesystem." >&2
  exit 1
}
if (( available_bytes < minimum_gib * 1024 * 1024 * 1024 )); then
  echo "Insufficient space for $1 OSAC testing: need at least ${minimum_gib} GiB free on the cluster-tool filesystem." >&2
  exit 1
fi

echo "Sufficient host space for $1 OSAC testing."
