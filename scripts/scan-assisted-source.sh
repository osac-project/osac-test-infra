#!/usr/bin/env bash
# Scan fetched source before running any build or installer command from it.
set -euo pipefail

[[ $# -eq 1 && -d "$1" ]] || { echo "Usage: $0 SOURCE_DIRECTORY" >&2; exit 2; }
scan_dir=$(realpath -e -- "$1")

# Immutable multi-architecture images; no host package installation or sudo.
semgrep_image=docker.io/semgrep/semgrep@sha256:0c8dfa7aa1ca8c50233ec9110e8cd88d139dedd603d56507493f74c6f4b3e062
trivy_image=docker.io/aquasec/trivy@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb
trivy_cache="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/osac-assisted-trivy-cache"
install -d -m 0700 -- "${trivy_cache}"

echo "Running Semgrep SAST on ${scan_dir}"
podman run --rm -v "${scan_dir}:/src:ro,z" "${semgrep_image}" \
  semgrep scan --config p/security-audit --metrics off --exclude .git /src

echo "Running Trivy SCA and configuration scan on ${scan_dir}"
podman run --rm -v "${scan_dir}:/src:ro,z" -v "${trivy_cache}:/cache:Z" \
  -e TRIVY_CACHE_DIR=/cache "${trivy_image}" \
  fs --scanners vuln,misconfig --severity HIGH,CRITICAL --exit-code 0 \
  --skip-version-check --no-progress --skip-dirs /src/.git /src
