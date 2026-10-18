#!/usr/bin/env bash
# Tests for scripts/ec2-runner/build-components.sh with stubbed git, podman, oc and python.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/../../scripts/ec2-runner/build-components.sh"

WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK}"' EXIT
mkdir -p "${WORK}/bin"

cat > "${WORK}/bin/git" <<'STUB'
#!/usr/bin/env bash
echo "git $*" >> "${STUB_LOG}"
if [[ -n "${STUB_EMPTY_COMMIT:-}" && "$1" == init ]]; then
  mkdir -p "$2/osac-installer/charts/osac"
  echo 'global: {}' > "$2/osac-installer/charts/osac/values.yaml"
  exit 0
fi
case "$*" in
  "init "*)
    mkdir -p "$2/fulfillment-service" "$2/osac-operator" "$2/bare-metal-fulfillment-operator" \
      "$2/osac-metering/metering-service" "$2/osac-metering/adapters" "$2/osac-notifications"
    for file in fulfillment-service/Containerfile osac-operator/Containerfile \
      bare-metal-fulfillment-operator/Containerfile osac-metering/metering-service/Containerfile \
      osac-metering/adapters/Containerfile.echo-adapter osac-notifications/Containerfile; do
      {
        echo 'FROM registry.access.redhat.com/ubi10/go-toolset:1.26.10-1793622842 AS builder'
        echo 'FROM registry.access.redhat.com/ubi10-minimal:10.2-1793642335'
      } > "$2/$file"
    done
    ;;
  *" fetch "*) [[ "$(grep -c '^git .* fetch ' "${STUB_LOG}")" -gt "${STUB_FETCH_FAILURES:-0}" ]] ;;
  *"rev-parse HEAD"*) echo "${STUB_SHA:-abc123}" ;;
esac
STUB
cat > "${WORK}/bin/podman" <<'STUB'
#!/usr/bin/env bash
echo "podman $*" >> "${STUB_LOG}"
case "$1" in
  build)
    sleep "${STUB_BUILD_SLEEP:-0}"
    if [[ "$*" == *"${STUB_GATED_TAG:-no such tag}"* ]]; then
      until [[ -e "${STUB_LOG}.gate" ]]; do sleep 0.1; done
    fi
    echo "stub build output for $*"
    # Builds run at once: mkdir gives each failure to exactly one of them.
    for n in $(seq 1 "${STUB_BUILD_FAILURES:-0}"); do
      mkdir "${STUB_LOG}.failure-$n" 2> /dev/null && exit 1
    done
    [[ "$*" != *"${STUB_FAILING_TAG:-no such tag}"* ]] || exit 1
    exit "${STUB_PODMAN_RC:-0}"
    ;;
  image) exit "${STUB_IMAGE_INSPECT_RC:-0}" ;;
  pull) exit "${STUB_PODMAN_PULL_RC:-0}" ;;
  save) echo "image-bytes" ;;
esac
STUB
# Stands in for the system Python: only "-m venv <dir>" does anything. The
# ansible-builder stub writes the context/Containerfile that "create" would.
cat > "${WORK}/bin/fake-python" <<'STUB'
#!/usr/bin/env bash
echo "python3 $*" >> "${STUB_LOG}"
if [[ "${1:-}" == "-m" && "${2:-}" == "venv" ]]; then
  mkdir -p "$3/bin"
  printf '#!/usr/bin/env bash\necho "venv-pip $*" >> "${STUB_LOG}"\n' > "$3/bin/pip"
  cat > "$3/bin/ansible-builder" <<'AB'
#!/usr/bin/env bash
echo "venv-ansible-builder $*" >> "${STUB_LOG}"
if [[ "${1:-}" == "create" ]]; then
  context=""
  while (($#)); do
    case "$1" in
      --context) context=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  mkdir -p "${context}"
  echo 'FROM registry.access.redhat.com/ubi10-minimal:10.2-1793642999' > "${context}/Containerfile"
fi
AB
  chmod +x "$3/bin/"*
fi
STUB
REAL_PYTHON3="$(command -v python3)"
export REAL_PYTHON3
cat > "${WORK}/bin/python3" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *validate_containerfile_context.py* ]]; then
  echo "validator $*" >> "${STUB_LOG}"
  exit "${STUB_VALIDATOR_RC:-0}"
fi
exec "${REAL_PYTHON3}" "$@"
STUB
cat > "${WORK}/bin/oc" <<'STUB'
#!/usr/bin/env bash
echo "oc $*" >> "${STUB_LOG}"
case "$*" in
  "get nodes"*) printf 'node-a' ;;
  *) cat > /dev/null ;;
esac
STUB
chmod +x "${WORK}/bin/"*

export PATH="${WORK}/bin:${PATH}"
export COMPONENT_PYTHON="${WORK}/bin/fake-python"
export GITHUB_RUN_ID=777
export OSAC_REPO=https://example.test/osac.git
export OSAC_BRANCH=deadbeef
export COMPONENT_POLL_SECONDS=1

CORE_OVERRIDES='{"fulfillment_service_image":"localhost/component-0:777","osac_operator_image":"localhost/component-1:777","osac_aap_image":"localhost/component-2:777","bmf_operator_image":"localhost/component-3:777","metering_service_image":"localhost/component-4:777","metering_echo_adapter_image":"localhost/component-5:777"}'

FAILED=0
CURRENT=""
fail() {
  echo "FAIL ${CURRENT}: $*" >&2
  FAILED=1
}
assert_eq() { [[ "$1" == "$2" ]] || fail "$3: expected '$2', got '$1'"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "$3: '$2' not found in: $1"; }
count_calls() { grep -c -- "$1" "${STUB_LOG}" || true; }

export RETRY_DELAY=0

# Fresh state directory, call log and step-output file for one test.
reset() {
  CURRENT="$1"
  export COMPONENT_STATE_DIR="${WORK}/state-$1"
  export GITHUB_OUTPUT="${WORK}/output-$1"
  export STUB_LOG="${WORK}/calls-$1.log"
  rm -rf "${COMPONENT_STATE_DIR}"
  : > "${STUB_LOG}"
  rm -rf "${STUB_LOG}".failure-*
  : > "${GITHUB_OUTPUT}"
  unset STUB_GATED_TAG STUB_FAILING_TAG STUB_FETCH_FAILURES STUB_BUILD_FAILURES \
    STUB_PODMAN_RC STUB_BUILD_SLEEP STUB_PODMAN_PULL_RC STUB_IMAGE_INSPECT_RC \
    STUB_VALIDATOR_RC
  export COMPONENTS_JSON_INPUT='[]'
}

# Runs the script, capturing combined output in OUT and the exit code in RC.
run() {
  RC=0
  OUT="$(bash "${SCRIPT}" "$@" 2>&1)" || RC=$?
}

test_build_core_only() {
  reset build_core_only
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(jq -cS . "${COMPONENT_STATE_DIR}/overrides.json" 2>&1)" "$(jq -cS . <<<"${CORE_OVERRIDES}")" "overrides.json"
  assert_eq "$(tr '\n' ' ' < "${COMPONENT_STATE_DIR}/images.txt" 2>&1)" \
    "localhost/component-0:777 localhost/component-1:777 localhost/component-2:777 localhost/component-3:777 localhost/component-4:777 localhost/component-5:777 " "images.txt"
  assert_eq "$(count_calls '^podman build')" 6 "podman build count"
  assert_eq "$(count_calls '^podman build --env GODEBUG=http2client=0 --unsetenv GODEBUG')" 5 "Containerfile builds with GODEBUG flags"
  assert_eq "$(count_calls '^git .* fetch ')" 6 "git fetch count"
  # The first clone resolves OSAC_BRANCH; the other five reuse the commit it resolved to.
  assert_eq "$(count_calls '^git .* fetch .* deadbeef$')" 1 "git fetches of OSAC_BRANCH"
  assert_eq "$(count_calls '^git .* fetch .* abc123$')" 5 "git fetches of the commit the first clone resolved"
  assert_eq "$(count_calls '^validator ')" 5 "Containerfile context validations"
  local last_validator first_build
  last_validator=$(grep -n '^validator ' "${STUB_LOG}" | tail -n 1 | cut -d: -f1)
  first_build=$(grep -n '^podman build' "${STUB_LOG}" | head -n 1 | cut -d: -f1)
  [[ "${last_validator}" -lt "${first_build}" ]] || fail "a build started before every context was validated"
}

test_build_ignores_overridden_core_keys() {
  reset build_ignores_overridden_core_keys
  export COMPONENTS_JSON_INPUT='[{"repo":"x/y","ref":"main","imageKey":"service.images.service"},{"repo":"x/y","ref":"main","imageKey":"aap.configAsCode.eeImage"},{"repo":"x/y","ref":"main","imageKey":"metering.image.repository"},{"repo":"x/y","ref":"main","imageKey":"metering.echoAdapter.image.repository"}]'
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(count_calls '^podman build')" 6 "podman build count"
  assert_eq "$(jq -cS . "${COMPONENT_STATE_DIR}/overrides.json" 2>&1)" "$(jq -cS . <<<"${CORE_OVERRIDES}")" "overrides.json"
}

test_build_fails_when_every_component_is_skipped() {
  reset build_fails_when_every_component_is_skipped
  # The chart values without any component, and no Containerfile.
  export STUB_EMPTY_COMMIT=1
  run build
  unset STUB_EMPTY_COMMIT
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "No component of" "error output"
  assert_eq "$(count_calls '^validator ')" 0 "Containerfile context validations"
  assert_eq "$(count_calls '^podman build')" 0 "podman build count"
}

test_build_adds_the_notifications_image() {
  reset build_adds_the_notifications_image
  export COMPONENTS_JSON_INPUT='[{"repo":"x/y","ref":"main","containerfile":"osac-notifications/Containerfile","context":".","imageKey":"notifications.image.repository"}]'
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(count_calls '^podman build')" 7 "podman build count"
  assert_eq "$(jq -r .notifications_image "${COMPONENT_STATE_DIR}/overrides.json" 2>&1)" "localhost/component-6:777" "notifications_image"
}

test_build_rejects_unknown_image_key() {
  reset build_rejects_unknown_image_key
  export COMPONENTS_JSON_INPUT='[{"repo":"x/y","ref":"main","imageKey":"nope.key"}]'
  run build
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "nope.key" "error output"
  assert_eq "$(count_calls '^podman build')" 0 "podman build count"
}

test_build_uses_venv_for_ansible_builder() {
  reset build_uses_venv_for_ansible_builder
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  [[ "$(count_calls '^venv-pip install')" -ge 1 ]] || fail "ansible-builder was not installed with the venv pip"
  [[ "$(count_calls '^venv-ansible-builder create')" -ge 1 ]] || fail "ansible-builder was not run from the venv"
  assert_eq "$(count_calls '^python3 -m pip')" 0 "pip installs into the system Python"
}

test_build_fails_when_podman_fails() {
  reset build_fails_when_podman_fails
  export STUB_PODMAN_RC=1
  run build
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  [[ -z "$(ls "${COMPONENT_STATE_DIR}"/component-*.built 2> /dev/null)" ]] || fail "a failed image is marked as built"
}

test_build_runs_the_images_at_once() {
  reset build_runs_the_images_at_once
  export STUB_BUILD_SLEEP=2
  local began=${SECONDS}
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  [[ $((SECONDS - began)) -lt 8 ]] || fail "six 2s builds took $((SECONDS - began))s"
  grep -qE '^Built osac_operator_image=localhost/component-1:777 in [0-9]+s$' <<<"${OUT}" || fail "no build time in the log: ${OUT}"
}

test_one_failed_image_fails_the_build() {
  reset one_failed_image_fails_the_build
  export STUB_FAILING_TAG=component-1:777
  run build
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "::error::osac_operator_image did not build" "the failed image is named"
  [[ ! -e "${COMPONENT_STATE_DIR}/component-1.built" ]] || fail "the failed image is marked as built"
}

test_abort_prints_the_log_of_an_unfinished_image() {
  reset abort_prints_the_log_of_an_unfinished_image
  mkdir -p "${COMPONENT_STATE_DIR}"
  echo "half a build" > "${COMPONENT_STATE_DIR}/component-0.log"
  : > "${COMPONENT_STATE_DIR}/build.log"
  run abort
  assert_contains "${OUT}" "half a build" "log of the unfinished image"
}

test_build_retries_failed_downloads() {
  reset build_retries_failed_downloads
  export STUB_FETCH_FAILURES=2 STUB_BUILD_FAILURES=1
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(count_calls '^git .* fetch ')" 8 "fetch count (6 components and 2 retries)"
  assert_eq "$(count_calls '^podman build')" 7 "podman build count (6 components and 1 retry)"
}

test_build_prepulls_and_retags_ubi_bases() {
  reset build_prepulls_and_retags_ubi_bases
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(count_calls '^podman build')" 6 "podman build count"
  # Five components build on the two mirrored bases, and the generated
  # ansible-builder Containerfile adds a third ref. Every copy is already in
  # local storage, so prepull retags it without pulling.
  assert_eq "$(count_calls '^podman image inspect ghcr.io/osac-project/')" 11 "prepull inspections"
  assert_eq "$(count_calls '^podman pull ')" 0 "prepull pulls for images already local"
  assert_eq "$(count_calls '^podman tag ghcr.io/osac-project/')" 11 "prepull retags"
  assert_contains "$(grep '^podman tag ' "${STUB_LOG}")" \
    "ghcr.io/osac-project/ubi10-minimal:10.2-1793642335 registry.access.redhat.com/ubi10-minimal:10.2-1793642335" \
    "mirror retagged as the source reference"
  assert_contains "$(grep '^podman tag ' "${STUB_LOG}")" \
    "ghcr.io/osac-project/ubi10-minimal:10.2-1793642999 registry.access.redhat.com/ubi10-minimal:10.2-1793642999" \
    "generated ansible-builder Containerfile is prepulled"
}

test_build_pulls_mirror_when_missing_locally() {
  reset build_pulls_mirror_when_missing_locally
  export STUB_IMAGE_INSPECT_RC=1
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(count_calls '^podman pull ghcr.io/osac-project/')" 11 "prepull pulls"
  assert_eq "$(count_calls '^podman tag ghcr.io/osac-project/')" 11 "prepull retags"
}

test_build_falls_back_when_mirror_pull_fails() {
  reset build_falls_back_when_mirror_pull_fails
  export STUB_IMAGE_INSPECT_RC=1
  export STUB_PODMAN_PULL_RC=1
  run build
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_contains "${OUT}" "could not pull ghcr.io/osac-project/ubi10-minimal" "fallback warning"
  assert_eq "$(count_calls '^podman tag ')" 0 "prepull retags after a failed pull"
  assert_eq "$(count_calls '^podman build')" 6 "podman build count"
}

test_build_fails_before_build_when_context_is_invalid() {
  reset build_fails_before_build_when_context_is_invalid
  export STUB_VALIDATOR_RC=1
  run build
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_eq "$(count_calls '^podman build')" 0 "podman build count"
}

test_requires_state_dir() {
  reset requires_state_dir
  unset COMPONENT_STATE_DIR
  run build
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "COMPONENT_STATE_DIR" "error output"
}

# Waits up to 15 seconds for the detached builder to record its exit code.
wait_for_status() {
  for _ in $(seq 1 150); do
    [[ -f "${COMPONENT_STATE_DIR}/build.status" ]] && return 0
    sleep 0.1
  done
  fail "the detached build never wrote a status"
}

test_start_returns_before_build_finishes() {
  reset start_returns_before_build_finishes
  export STUB_BUILD_SLEEP=1
  local began=${SECONDS}
  run start
  assert_eq "${RC}" 0 "exit code (${OUT})"
  [[ $((SECONDS - began)) -lt 2 ]] || fail "start took $((SECONDS - began))s, it must not wait for the build"
  [[ -s "${COMPONENT_STATE_DIR}/build.pid" ]] || fail "build.pid is missing"
  [[ ! -e "${COMPONENT_STATE_DIR}/build.status" ]] || fail "status exists before the build can have finished"
  wait_for_status
  assert_eq "$(cat "${COMPONENT_STATE_DIR}/build.status" 2>&1)" 0 "status"
}

test_load_success() {
  reset load_success
  run start
  wait_for_status
  run load
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(cat "${GITHUB_OUTPUT}")" "overrides=${CORE_OVERRIDES}" "step output"
  run wait
  assert_eq "${RC}" 0 "exit code of wait (${OUT})"
  assert_contains "${OUT}" "stub build output for" "build log in the wait output"
  assert_contains "${OUT}" "Loaded localhost/component-5:777 in " "load log in the wait output"
  assert_eq "$(count_calls '^oc debug node/node-a ')" 6 "oc debug count"
  assert_eq "$(count_calls '^podman save localhost/component-')" 6 "podman save count"
}

test_load_does_not_wait_for_the_build() {
  reset load_does_not_wait_for_the_build
  export STUB_GATED_TAG=component-  # no build ends before the gate opens
  run start
  run load
  assert_eq "${RC}" 0 "exit code (${OUT})"
  : > "${STUB_LOG}.gate"
  assert_eq "$(cat "${GITHUB_OUTPUT}")" "overrides=${CORE_OVERRIDES}" "step output"
  run wait
  assert_eq "${RC}" 0 "exit code of wait (${OUT})"
  assert_eq "$(count_calls '^oc debug node/node-a ')" 6 "oc debug count"
}

test_an_image_is_loaded_while_another_still_builds() {
  reset an_image_is_loaded_while_another_still_builds
  export STUB_GATED_TAG=component-2:777
  run start
  run load
  for _ in $(seq 1 300); do
    [[ "$(count_calls '^podman save')" -eq 5 ]] && break
    sleep 0.1
  done
  assert_eq "$(count_calls '^podman save')" 5 "podman save count while component-2 builds"
  : > "${STUB_LOG}.gate"
  run wait
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_eq "$(grep '^podman save' "${STUB_LOG}" | tail -n 1)" "podman save localhost/component-2:777" "last image loaded"
  assert_eq "$(count_calls '^podman save')" 6 "podman save count"
}

test_wait_fails_on_build_failure() {
  reset wait_fails_on_build_failure
  export STUB_GATED_TAG=component- STUB_PODMAN_RC=1
  run start
  run load
  assert_eq "${RC}" 0 "exit code of load, before the build fails (${OUT})"
  : > "${STUB_LOG}.gate"
  run wait
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "stub build output for" "build log in the wait output"
  assert_contains "${OUT}" "::error::The component image build failed" "error output"
  assert_eq "$(count_calls '^oc debug')" 0 "oc debug count"
}

test_wait_fails_when_an_image_does_not_load() {
  reset wait_fails_when_an_image_does_not_load
  export LOAD_IMAGE_SCRIPT="${WORK}/failing-load.py"
  echo 'raise SystemExit(1)' > "${LOAD_IMAGE_SCRIPT}"
  run start
  run load
  run wait
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
}

test_wait_without_a_load() {
  reset wait_without_a_load
  run wait
  assert_eq "${RC}" 0 "a deploy outside CI builds no images (${OUT})"
}

test_wait_fails_when_the_loader_died() {
  reset wait_fails_when_the_loader_died
  mkdir -p "${COMPONENT_STATE_DIR}"
  bash -c 'exit 0' &
  local dead=$!
  wait "${dead}"
  echo "${dead}" > "${COMPONENT_STATE_DIR}/load.pid"
  run wait
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "recorded no result" "error output"
}

test_load_fails_on_build_failure() {
  reset load_fails_on_build_failure
  export STUB_PODMAN_RC=1
  run start
  wait_for_status
  run load
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "stub build output for" "build log in the load output"
  assert_eq "$(count_calls '^oc debug')" 0 "oc debug count"
  assert_eq "$(cat "${GITHUB_OUTPUT}")" "" "step output"
}

test_load_fails_when_builder_died() {
  reset load_fails_when_builder_died
  mkdir -p "${COMPONENT_STATE_DIR}"
  bash -c 'exit 0' &
  local dead=$!
  wait "${dead}"
  echo "${dead}" > "${COMPONENT_STATE_DIR}/build.pid"
  local began=${SECONDS}
  COMPONENT_WAIT_SECONDS=60 run load
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  [[ $((SECONDS - began)) -lt 5 ]] || fail "load waited $((SECONDS - began))s for a builder that is gone"
  assert_eq "$(count_calls '^oc debug')" 0 "oc debug count"
}

test_load_fails_when_build_never_started() {
  reset load_fails_when_build_never_started
  COMPONENT_WAIT_SECONDS=60 run load
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_eq "$(count_calls '^oc debug')" 0 "oc debug count"
}

test_load_times_out() {
  reset load_times_out
  mkdir -p "${COMPONENT_STATE_DIR}"
  sleep 30 &
  local alive=$!
  echo "${alive}" > "${COMPONENT_STATE_DIR}/build.pid"
  COMPONENT_WAIT_SECONDS=2 run load
  kill "${alive}" 2> /dev/null || true
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "did not finish within 2 seconds" "error output"
  assert_eq "$(count_calls '^oc debug')" 0 "oc debug count"
}

test_the_load_times_out() {
  reset the_load_times_out
  export STUB_BUILD_SLEEP=60
  run start
  for _ in $(seq 1 300); do
    [[ -f "${COMPONENT_STATE_DIR}/overrides.json" ]] && break
    sleep 0.1
  done
  export COMPONENT_WAIT_SECONDS=3
  run load
  run wait
  unset COMPONENT_WAIT_SECONDS
  [[ "${RC}" -ne 0 ]] || fail "expected a non-zero exit"
  assert_contains "${OUT}" "did not finish within 3 seconds" "error output"
  run abort
}

test_abort_stops_a_running_load() {
  reset abort_stops_a_running_load
  export STUB_BUILD_SLEEP=20
  run start
  run load
  local pid
  pid=$(cat "${COMPONENT_STATE_DIR}/load.pid")
  run abort
  assert_eq "${RC}" 0 "exit code (${OUT})"
  for _ in $(seq 1 30); do
    kill -0 "${pid}" 2> /dev/null || break
    sleep 0.1
  done
  ! kill -0 "${pid}" 2> /dev/null || fail "the loader is still running after abort"
}

test_abort_stops_running_build_and_prints_log() {
  reset abort_stops_running_build_and_prints_log
  export STUB_BUILD_SLEEP=20
  run start
  local pid
  pid=$(cat "${COMPONENT_STATE_DIR}/build.pid")
  for _ in $(seq 1 50); do
    grep -q 'Build component\[0\]' "${COMPONENT_STATE_DIR}/build.log" 2> /dev/null && break
    sleep 0.1
  done
  run abort
  assert_eq "${RC}" 0 "exit code (${OUT})"
  assert_contains "${OUT}" "Build component[0]" "build log in the abort output"
  for _ in $(seq 1 30); do
    kill -0 "${pid}" 2> /dev/null || break
    sleep 0.1
  done
  ! kill -0 "${pid}" 2> /dev/null || fail "the builder is still running after abort"
}

test_abort_does_not_repeat_a_printed_log() {
  reset abort_does_not_repeat_a_printed_log
  run start
  wait_for_status
  run load
  run wait
  run abort
  assert_eq "${RC}" 0 "exit code (${OUT})"
  [[ "${OUT}" != *"stub build output for"* ]] || fail "abort printed a build log that wait already printed"
}

test_abort_without_a_build() {
  reset abort_without_a_build
  run abort
  assert_eq "${RC}" 0 "exit code (${OUT})"
}

# Keep the wall-clock concurrency assertion isolated from the validator
# subprocesses started by every other test; run all remaining tests at once.
test_build_runs_the_images_at_once
unset -f test_build_runs_the_images_at_once

# All at once: each test has its own state directory and call log.
names=() pids=()
while read -r name; do
  ("${name}"; exit "${FAILED}") > "${WORK}/${name}.out" 2>&1 &
  names+=("${name}")
  pids+=("$!")
done < <(compgen -A function test_)
for i in "${!pids[@]}"; do
  wait "${pids[$i]}" && continue
  FAILED=1
  echo "--- ${names[$i]}" >&2
  cat "${WORK}/${names[$i]}.out" >&2
done

if [[ "${FAILED}" -ne 0 ]]; then
  echo "build-components tests FAILED" >&2
  exit 1
fi
echo "${#names[@]} build-components tests passed"
