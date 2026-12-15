#!/usr/bin/env bash
# Guard: the CI setup path (the setup-{bmc,bmaas,vmaas,caas,storage} playbooks and
# every role/task file they reach through roles:, include_role, include_tasks)
# must not call osac. osac's E2E fixtures create the pool, catalog items, BMI
# type, storage backend and tiers from the lab facts in .env.infra. Manual-only
# flows live in tasks_from files (osac-objects.yml, osac-catalog.yml), which the
# walk never reaches. The matcher is first self-tested, then run on the real path.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GUARD=(python3 -I "${HERE}/ci_setup_no_osac_calls.py")
MANUAL="${ROOT}/infra/netris/roles/create-caas/tasks/osac-catalog.yml"
COMMENTS="${HERE}/testdata/ci-setup-guard-comment-only.yml"

# Self-test 1: every osac call line of the manual-only catalog file is reported.
expected="$(grep -nE '\bosac\s+(--tenant|--private|get|create|delete|edit|login|describe)\b|/api/private/|/api/controller/v2/job_templates|fulfillment-internal-api' "${MANUAL}" | grep -vE '^[0-9]+:\s*#' | cut -d: -f1 | sort -n)"
if [[ "$(wc -l <<< "${expected}")" -lt 5 ]]; then
  echo "self-test setup error: expected at least 5 osac call lines in ${MANUAL}" >&2
  exit 2
fi
reported="$("${GUARD[@]}" --scan "${MANUAL}" | grep -oE 'osac-catalog\.yml:[0-9]+' | cut -d: -f2 | sort -n || true)"
for line in ${expected}; do
  if ! grep -qx "${line}" <<< "${reported}"; then
    echo "self-test FAIL: matcher missed osac-catalog.yml:${line}" >&2
    exit 1
  fi
done

# Self-test 2: argv forms and a comment mentioning /api/private/.
if "${GUARD[@]}" --scan "${COMMENTS}" > /dev/null; then
  :
else
  echo "self-test FAIL: a comment-only file was reported" >&2
  exit 1
fi
tmp="$(mktemp)"
trap 'rm -f -- "${tmp}"' EXIT
printf -- '- ansible.builtin.command:\n    argv:\n      - osac\n      - get\n- ansible.builtin.command:\n    argv: [osac, get]\n- ansible.builtin.shell: osac --private get x\n' > "${tmp}"
argv_hits="$("${GUARD[@]}" --scan "${tmp}" | grep -c 'pattern' || true)"
if [[ "${argv_hits}" -ne 3 ]]; then
  echo "self-test FAIL: expected 3 argv/shell hits, got ${argv_hits}" >&2
  exit 1
fi
echo "self-test ok"

# Self-test 3: the walker reaches files behind an inline-dict role item and a
# block-form include_tasks, and fails closed on forms it cannot parse.
FIXTURE="${HERE}/testdata/walker"
walked="$("${GUARD[@]}" --walk-root "${FIXTURE}" --list)"
for reached in roles/inline/tasks/main.yml roles/inline/tasks/more.yml roles/blockinc/tasks/main.yml; do
  if ! grep -q "testdata/walker/${reached}" <<< "${walked}"; then
    echo "self-test FAIL: walker did not reach ${reached}" >&2
    exit 1
  fi
done

bad="$(mktemp -d)"
trap 'rm -f -- "${tmp}"; rm -rf -- "${bad}"' EXIT
expect_walk_error() {
  local what="$1"
  if "${GUARD[@]}" --walk-root "${bad}" --list > /dev/null 2>&1; then
    echo "self-test FAIL: walker accepted ${what}" >&2
    exit 1
  fi
}
reset_bad() {
  rm -rf -- "${bad:?}"/*
  mkdir -p "${bad}/playbooks" "${bad}/roles/r/tasks" "${bad}/roles/r/meta"
}
reset_bad
printf -- '- hosts: all\n  roles:\n    - {tags: x}\n' > "${bad}/playbooks/p.yml"
expect_walk_error "an inline roles item without a role"
reset_bad
printf -- '- hosts: all\n  roles:\n    - r\n' > "${bad}/playbooks/p.yml"
printf -- '- ansible.builtin.include_tasks:\n    apply:\n      tags: x\n' > "${bad}/roles/r/tasks/main.yml"
expect_walk_error "a block-form include without a file"
reset_bad
printf -- '- hosts: all\n  roles:\n    - r\n' > "${bad}/playbooks/p.yml"
printf -- '- ansible.builtin.debug:\n    msg: x\n' > "${bad}/roles/r/tasks/main.yml"
printf -- 'dependencies:\n  - role: other\n' > "${bad}/roles/r/meta/main.yml"
expect_walk_error "a role with meta dependencies"
reset_bad
printf -- '- hosts: all\n  roles:\n    - r\n' > "${bad}/playbooks/p.yml"
printf -- '- ansible.builtin.debug:\n    msg: x\n' > "${bad}/roles/r/tasks/main.yml"
printf -- 'dependencies:\n  [other]\n' > "${bad}/roles/r/meta/main.yml"
expect_walk_error "flow-style meta dependencies on the next line"
reset_bad
printf -- '- hosts: all\n  tasks:\n    - ansible.builtin.include_role:\n        name: r\n        tasks_from: "{{ x }}"\n' > "${bad}/playbooks/p.yml"
printf -- '- ansible.builtin.debug:\n    msg: x\n' > "${bad}/roles/r/tasks/main.yml"
expect_walk_error "a templated tasks_from"
reset_bad
printf -- '- hosts: all\n  roles:\n    - r\n' > "${bad}/playbooks/p.yml"
printf -- '- "ansible.builtin.include_tasks": hidden.yml\n' > "${bad}/roles/r/tasks/main.yml"
printf -- '- ansible.builtin.command: osac get diskimages\n' > "${bad}/roles/r/tasks/hidden.yml"
if "${GUARD[@]}" --walk-root "${bad}" > /dev/null 2>&1; then
  echo "self-test FAIL: walker missed an osac call behind a quoted include_tasks key" >&2
  exit 1
fi
echo "walker self-test ok"

# The real check.
if "${GUARD[@]}"; then
  echo "ok: CI setup path is free of osac calls"
else
  echo "FAIL: the CI setup path calls osac; move it into the manual-only tasks_from files." >&2
  exit 1
fi
