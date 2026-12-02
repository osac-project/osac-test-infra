#!/usr/bin/env bash
# Shared by the ordinary bundle and the optional private CaaS snapshots.
set -eo pipefail

if [[ ! -d "${ARTIFACT_DIR}" ]]; then
  echo "No artifact directory — skipping gitleaks scan"
  exit 0
fi

COMPACT_DIAGNOSTICS=false
if [[ -f "${ARTIFACT_DIR}/compact-boot/.collection-complete" ]]; then
  COMPACT_DIAGNOSTICS=true
fi

# The post-upload scanner reads the artifacts of this run. A private
# publication never lands there, so nothing would catch what a failed
# or incomplete scan lets through: fail closed, as for compact-boot.
FAIL_CLOSED=${COMPACT_DIAGNOSTICS}
SCAN_SUBJECT="compact-boot diagnostics"
if [[ -n "${PRIVATE_REPO}" ]]; then
  FAIL_CLOSED=true
  SCAN_SUBJECT="artifacts bound for ${PRIVATE_REPO}"
fi

ENGINE=""
if command -v docker &>/dev/null; then
  ENGINE=docker
elif command -v podman &>/dev/null; then
  ENGINE=podman
else
  if [[ "${FAIL_CLOSED}" == "true" ]]; then
    echo "::error::No container runtime available to scan ${SCAN_SUBJECT} — removing artifacts instead of uploading"
    rm -rf "${ARTIFACT_DIR}"
    exit 1
  fi
  echo "::warning::Neither docker nor podman available — uploading without pre-scan (post-upload scanner will cover)"
  exit 0
fi

SELINUX_SUFFIX=""
if [[ -r /sys/fs/selinux/enforce ]] && [[ "$(</sys/fs/selinux/enforce)" == "1" ]]; then
  SELINUX_SUFFIX=",Z"
fi

REPORT_DIR=$(mktemp -d "${RUNNER_TEMP}/gitleaks-pre-upload.XXXXXX")
chmod 777 "${REPORT_DIR}"
trap 'rm -rf -- "${REPORT_DIR}"' EXIT

# The upload step runs with if: always(), so a failure while findings
# are being handled must not leave unredacted files behind for it:
# remove them and fail.
fail_closed() {
  echo "::endgroup::"
  echo "::error::$1 — removing artifacts instead of uploading unredacted logs"
  rm -rf "${ARTIFACT_DIR}"
  exit 1
}

MAX_PASSES=3
for pass in $(seq 1 ${MAX_PASSES}); do
  echo "::group::Gitleaks pre-upload scan (pass ${pass}/${MAX_PASSES})"
  REPORT="${REPORT_DIR}/findings-pass-${pass}.json"

  # Run as container root: under rootless podman only container UID 0
  # maps to the invoking user; any other UID lands in the subuid range
  # and cannot read mode-0600 artifact files (worker serial logs, e2e
  # results), so gitleaks would silently skip them. scan-run-logs.sh
  # relies on the same image default for its post-upload scan.
  if ! "${ENGINE}" run --rm --network=none \
    --user 0:0 \
    -v "${ARTIFACT_DIR}:/scan:ro${SELINUX_SUFFIX}" \
    -v "${GITLEAKS_CONFIG}:/gitleaks.toml:ro${SELINUX_SUFFIX}" \
    -v "${REPORT_DIR}:/out:rw${SELINUX_SUFFIX}" \
    "${GITLEAKS_IMAGE}" dir /scan \
    --config=/gitleaks.toml \
    --report-format=json \
    --report-path="/out/$(basename "${REPORT}")" \
    --exit-code=0; then
    if [[ "${FAIL_CLOSED}" == "true" ]]; then
      fail_closed "Gitleaks scan failed for ${SCAN_SUBJECT}"
    fi
    echo "::warning::Gitleaks scan failed — uploading anyway (post-upload scanner will cover)"
    echo "::endgroup::"
    rm -rf "${REPORT_DIR}"
    exit 0
  fi

  if [[ ! -f "${REPORT}" ]]; then
    echo "[]" > "${REPORT}"
  fi

  FINDING_COUNT=$(jq 'length' "${REPORT}") \
    || fail_closed "Could not read the gitleaks report of pass ${pass}"
  echo "Pass ${pass}: ${FINDING_COUNT} finding(s)"
  if [[ "${FINDING_COUNT}" -gt 0 ]]; then
    echo "Findings (sanitized):"
    jq -r '.[] | "  \(.RuleID) \(.File):\(.StartLine)"' "${REPORT}" || true
  fi
  echo "::endgroup::"

  if [[ "${FINDING_COUNT}" -eq 0 ]]; then
    echo "Artifacts are clean after pass ${pass}"
    break
  fi

  echo "::group::Redacting ${FINDING_COUNT} finding(s) (pass ${pass})"
  python3 "${BASH_SOURCE[0]%/*}/redact.py" "${REPORT}" "${ARTIFACT_DIR}" \
    || fail_closed "Redaction of pass ${pass} failed"
  echo "::endgroup::"

  if [[ "${pass}" -eq "${MAX_PASSES}" ]]; then
    FINAL_REPORT="${REPORT_DIR}/findings-final.json"
    if ! "${ENGINE}" run --rm --network=none \
      --user 0:0 \
      -v "${ARTIFACT_DIR}:/scan:ro${SELINUX_SUFFIX}" \
      -v "${GITLEAKS_CONFIG}:/gitleaks.toml:ro${SELINUX_SUFFIX}" \
      -v "${REPORT_DIR}:/out:rw${SELINUX_SUFFIX}" \
      "${GITLEAKS_IMAGE}" dir /scan \
      --config=/gitleaks.toml \
      --report-format=json \
      --report-path="/out/findings-final.json" \
      --exit-code=0; then
      if [[ "${FAIL_CLOSED}" == "true" ]]; then
        fail_closed "Final gitleaks scan failed for ${SCAN_SUBJECT}"
      fi
      echo "::warning::Final gitleaks scan failed — uploading anyway (post-upload scanner will cover)"
      break
    fi
    if [[ ! -f "${FINAL_REPORT}" ]]; then
      echo "[]" > "${FINAL_REPORT}"
    fi
    REMAINING=$(jq 'length' "${FINAL_REPORT}") \
      || fail_closed "Could not read the final gitleaks report"
    if [[ "${REMAINING}" -gt 0 ]]; then
      if [[ "${FAIL_CLOSED}" == "true" ]]; then
        fail_closed "${REMAINING} finding(s) remain in ${SCAN_SUBJECT} after ${MAX_PASSES} redaction passes"
      fi
      echo "::warning::${REMAINING} finding(s) remain after ${MAX_PASSES} redaction passes — uploading anyway (post-upload scanner will cover)"
      echo "Remaining findings (sanitized):"
      jq -r '.[] | "  \(.RuleID) \(.File):\(.StartLine)"' "${FINAL_REPORT}" || true
    fi
  fi
done

rm -rf "${REPORT_DIR}"
