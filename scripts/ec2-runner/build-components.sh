#!/usr/bin/env bash
# build-components.sh - build the OSAC component images for a Netris E2E job
# in the background, then load them onto the OCP node.
#
#   build-components.sh start   launch "build" detached and return at once
#   build-components.sh build   build every image in the foreground
#   build-components.sh load    write the "overrides" step output and launch
#                               "push" detached; needs the node, not the images
#   build-components.sh push    load each image onto the node once it is built
#   build-components.sh wait    wait for "push" and print both logs; does
#                               nothing when no load was started
#   build-components.sh abort   after a failure: stop what still runs and
#                               print the logs that "wait" did not
#
# The build needs only podman and the OSAC commit, so a job starts it before
# the lab and OCP deploy. Only the OSAC chart uses the images, so the job
# installs the infrastructure charts meanwhile and waits before that chart
# (run-osac-setup in infra/netris/Makefile).
#
# Fulfillment Service, OSAC Operator, the AAP execution environment, the
# Bare-metal Fulfillment Operator, the metering service and the metering echo
# adapter are always built from OSAC_REPO at OSAC_BRANCH, so a release branch
# never runs main's images. COMPONENTS_JSON_INPUT adds more; an entry whose
# imageKey names one of those core images is dropped. The notifications service
# is one of the extra ones: release branches do not have its Containerfile.
#
# Env:
#   COMPONENT_STATE_DIR     (all, required) directory for the files below
#   COMPONENTS_JSON_INPUT   (build, start) JSON array of extra components
#   OSAC_REPO, OSAC_BRANCH  (build, start) source of the core images
#   GITHUB_RUN_ID           (build, start) image tag suffix
#   COMPONENT_PYTHON        (build) Python that creates the ansible-builder
#                           venv, default /usr/bin/python3
#   KUBECONFIG              (load) cluster that owns the node
#   GITHUB_OUTPUT           (load) step output file
#   COMPONENT_WAIT_SECONDS  (load, push) how long to wait for the build, default 1800
#   COMPONENT_POLL_SECONDS  (load, push, wait) poll interval, default 5
#   LOAD_IMAGE_SCRIPT       (push) replaces load_image_onto_node.py in tests
#
# Files in COMPONENT_STATE_DIR:
#   overrides.json   {"<ansible variable>": "<image tag>", ...}, written before
#                    the builds: the tags do not depend on them
#   images.txt       one image tag per line, component 0 first
#   component-N.log  output of a running image build, moved to build.log when all end
#   component-N.built  marks an image that is ready to load
#   build.log, build.pid, build.status  the detached "build"; the status is its
#   load.log, load.pid, load.status     exit code, written last. Same for "push"
#   log.printed      marks that the logs already went to the job log
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
UBI_MIRROR_SCRIPT="${SCRIPT_DIR}/../../.github/scripts/ubi-mirror.sh"
NOT_DEPLOYED_SCRIPT="${SCRIPT_DIR}/../../.github/scripts/component-not-deployed.sh"
# shellcheck source=.github/scripts/retry.sh
source "${SCRIPT_DIR}/../../.github/scripts/retry.sh"
LOAD_IMAGE_SCRIPT="${LOAD_IMAGE_SCRIPT:-${SCRIPT_DIR}/../../.github/scripts/load_image_onto_node.py}"

MODE="${1:-}"
: "${COMPONENT_STATE_DIR:?COMPONENT_STATE_DIR is required}"

# Ansible variable that carries the image built for a Helm value path.
var_name_for() {
  case "$1" in
    service.images.service) echo fulfillment_service_image ;;
    operator.image.repository) echo osac_operator_image ;;
    aap.bootstrap.image) echo osac_aap_image ;;
    bmf.image.repository) echo bmf_operator_image ;;
    metering.image.repository) echo metering_service_image ;;
    metering.echoAdapter.image.repository) echo metering_echo_adapter_image ;;
    notifications.image.repository) echo notifications_image ;;
    *) return 1 ;;
  esac
}

# The core components followed by the extra ones.
components_json() {
  local core
  core=$(jq -nc \
    --arg repo "${OSAC_REPO}" \
    --arg ref "${OSAC_BRANCH}" \
    '[
      {repo: $repo, ref: $ref, containerfile: "fulfillment-service/Containerfile", context: ".", imageKey: "service.images.service"},
      {repo: $repo, ref: $ref, containerfile: "osac-operator/Containerfile", context: ".", imageKey: "operator.image.repository"},
      {repo: $repo, ref: $ref, containerfile: "osac-aap/execution-environment/execution-environment.yaml", imageKey: "aap.bootstrap.image", buildType: "ansible-builder"},
      {repo: $repo, ref: $ref, containerfile: "bare-metal-fulfillment-operator/Containerfile", context: ".", imageKey: "bmf.image.repository"},
      {repo: $repo, ref: $ref, containerfile: "osac-metering/metering-service/Containerfile", context: ".", imageKey: "metering.image.repository"},
      {repo: $repo, ref: $ref, containerfile: "osac-metering/adapters/Containerfile.echo-adapter", context: ".", imageKey: "metering.echoAdapter.image.repository"}
    ]')
  local input="${COMPONENTS_JSON_INPUT:-}"
  if [[ -z "${input}" || "${input}" == "[]" ]]; then
    echo "${core}"
    return
  fi
  jq -c --argjson core "${core}" '
    map(select(
      .imageKey != "service.images.service" and
      .imageKey != "operator.image.repository" and
      .imageKey != "aap.bootstrap.image" and
      .imageKey != "aap.configAsCode.eeImage" and
      .imageKey != "bmf.image.repository" and
      .imageKey != "metering.image.repository" and
      .imageKey != "metering.echoAdapter.image.repository"
    )) as $additional
    | $core + $additional
  ' <<<"${input}"
}

# Load the CI-mirrored UBI bases into local storage under the names the
# Containerfile uses. Best effort: prepull falls back to the source registry,
# so a base bumped ahead of the mirror refresh still builds.
prepull_ubi_bases() {
  [[ -f "$1" ]] || return 0
  "${UBI_MIRROR_SCRIPT}" prepull "$1" || echo "::warning title=ubi-prepull::prepull failed for $1"
}

# ansible-builder lives in its own venv: the lab's ansible-playbook runs from
# the system Python at the same time, and a pip install there would replace
# jinja2, PyYAML and cryptography underneath it.
ansible_builder() {
  local venv="${COMPONENT_STATE_DIR}/ansible-builder-venv"
  if [[ ! -x "${venv}/bin/ansible-builder" ]]; then
    "${COMPONENT_PYTHON:-/usr/bin/python3}" -m venv "${venv}"
    "${venv}/bin/pip" install --quiet 'ansible-builder~=3.0'
  fi
  "${venv}/bin/ansible-builder" "$@"
}

# build_image <index> <variable> <tag> <podman build arguments>
build_image() {
  local index=$1 var_name=$2 tag=$3 began=${SECONDS}
  shift 3
  # Finished layers stay cached, so a second build only repeats the step that failed.
  if ! retry 2 podman build "$@"; then
    echo "::error::${var_name} did not build"
    return 1
  fi
  echo "Built ${var_name}=${tag} in $((SECONDS - began))s"
  : > "${COMPONENT_STATE_DIR}/component-${index}.built"
}

build() {
  : "${OSAC_REPO:?OSAC_REPO is required}"
  : "${OSAC_BRANCH:?OSAC_BRANCH is required}"
  : "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
  mkdir -p "${COMPONENT_STATE_DIR}/src"

  local components count i
  components=$(components_json)
  count=$(jq 'length' <<<"${components}")

  # Reject an unknown imageKey before the first build, not after an hour of them.
  local image_key
  for i in $(seq 0 $((count - 1))); do
    image_key=$(jq -r ".[$i].imageKey" <<<"${components}")
    if ! var_name_for "${image_key}" > /dev/null; then
      echo "::error::components[$i].imageKey '${image_key}' is not a recognized override key"
      exit 1
    fi
  done

  local overrides="{}" images=() component_sha=() component_skipped=() vars=() containerfiles=() contexts=() flags=()
  declare -A pinned_sha
  local repo ref file build_type context tag src repo_url sha effective_context
  local component_dir build_context containerfile_name var_name

  # Resolve every source first and validate all Containerfile contexts before
  # starting any expensive image build.  The second loop builds the exact
  # commits inspected here, even if a branch advances in the meantime.
  for i in $(seq 0 $((count - 1))); do
    repo=$(jq -r ".[$i].repo" <<<"${components}")
    ref=$(jq -r ".[$i].ref" <<<"${components}")
    file=$(jq -r ".[$i].containerfile // \"Containerfile\"" <<<"${components}")
    image_key=$(jq -r ".[$i].imageKey" <<<"${components}")
    build_type=$(jq -r ".[$i].buildType // \"containerfile\"" <<<"${components}")
    context=$(jq -r ".[$i].context // empty" <<<"${components}")

    src="${COMPONENT_STATE_DIR}/src/component-${i}"

    echo "::group::Validate component[$i]: ${repo}@${ref} (${file})"
    repo_url="${repo}"
    if [[ "${repo_url}" != *://* && "${repo_url}" != git@* ]]; then
      repo_url="https://github.com/${repo_url%.git}.git"
    fi
    # Every component of one repo is built from the commit its first clone resolved.
    git init "${src}"
    if [[ -n "${pinned_sha[$repo]:-}" ]]; then
      sha="${pinned_sha[$repo]}"
      echo "Cloning ${repo} at pinned SHA ${sha} (first clone resolved this from ref '${ref}')."
      retry 3 git -C "${src}" fetch --depth 1 "${repo_url}" "${sha}"
      git -C "${src}" checkout FETCH_HEAD
    else
      retry 3 git -C "${src}" fetch --depth 1 "${repo_url}" "${ref}"
      git -C "${src}" checkout FETCH_HEAD
      sha=$(git -C "${src}" rev-parse HEAD)
      pinned_sha[$repo]="${sha}"
      echo "Pinned ${repo} to SHA ${sha} (resolved from ref '${ref}')."
    fi
    component_sha[$i]="${sha}"

    # A component that the commit under test does not have yet.
    if "${NOT_DEPLOYED_SCRIPT}" "${src}" "${file}" "${image_key}"; then
      component_skipped[$i]=1
      echo "::endgroup::"
      continue
    fi

    if [[ "${build_type}" != "ansible-builder" ]]; then
      effective_context="${context:-$(dirname "${file}")}"
      python3 .github/scripts/validate_containerfile_context.py \
        --label "components[$i]" \
        --repo-root "${src}" \
        --containerfile "${file}" \
        --context "${effective_context}"
    fi
    echo "::endgroup::"
  done

  for i in $(seq 0 $((count - 1))); do
    repo=$(jq -r ".[$i].repo" <<<"${components}")
    ref=$(jq -r ".[$i].ref" <<<"${components}")
    file=$(jq -r ".[$i].containerfile // \"Containerfile\"" <<<"${components}")
    image_key=$(jq -r ".[$i].imageKey" <<<"${components}")
    build_type=$(jq -r ".[$i].buildType // \"containerfile\"" <<<"${components}")
    context=$(jq -r ".[$i].context // empty" <<<"${components}")

    tag="localhost/component-${i}:${GITHUB_RUN_ID}"
    src="${COMPONENT_STATE_DIR}/src/component-${i}"
    sha="${component_sha[$i]}"

    echo "::group::Build component[$i]: ${repo}@${ref} (${file})"

    if [[ "${component_skipped[$i]:-}" == 1 ]]; then
      echo "::endgroup::"
      continue
    fi

    component_dir="${src}"
    containerfile_name="${file}"
    if [[ "${file}" == */* ]]; then
      component_dir="${src}/$(dirname "${file}")"
      containerfile_name="$(basename "${file}")"
    fi
    if [[ -n "${context}" ]]; then
      build_context="${src}/${context}"
    else
      build_context="${component_dir}"
    fi

    if [[ "${build_type}" == "ansible-builder" ]]; then
      ansible_builder create --file "${component_dir}/${containerfile_name}" --context "${component_dir}/context"
      prepull_ubi_bases "${component_dir}/context/Containerfile"
      containerfiles+=("${component_dir}/context/Containerfile")
      contexts+=("${component_dir}/context")
      flags+=("")
    else
      prepull_ubi_bases "${component_dir}/${containerfile_name}"
      containerfiles+=("${component_dir}/${containerfile_name}")
      contexts+=("${build_context}")
      flags+=("--env GODEBUG=http2client=0 --unsetenv GODEBUG")
    fi

    var_name=$(var_name_for "${image_key}")
    overrides=$(jq -c --arg k "${var_name}" --arg v "${tag}" '. + {($k): $v}' <<<"${overrides}")
    images+=("${tag}")
    vars+=("${var_name}")
    echo "::endgroup::"
  done

  if ((${#images[@]} == 0)); then
    echo "::error::No component of ${OSAC_REPO} at ${OSAC_BRANCH} can be built: is it an OSAC commit?"
    exit 1
  fi

  # By rename, so a reader never sees half a file; overrides.json last.
  printf '%s\n' "${images[@]}" > "${COMPONENT_STATE_DIR}/images.txt"
  echo "${overrides}" > "${COMPONENT_STATE_DIR}/overrides.json.tmp"
  mv "${COMPONENT_STATE_DIR}/overrides.json.tmp" "${COMPONENT_STATE_DIR}/overrides.json"

  # All at once: one after another they took longer than the lab and OCP deploy.
  local pids=() failed=0
  for i in "${!images[@]}"; do
    # shellcheck disable=SC2086  # flags are separate words
    build_image "$i" "${vars[$i]}" "${images[$i]}" ${flags[$i]} -t "${images[$i]}" -f "${containerfiles[$i]}" "${contexts[$i]}" \
      > "${COMPONENT_STATE_DIR}/component-${i}.log" 2>&1 &
    pids+=("$!")
  done
  for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || failed=1
  done
  for i in "${!pids[@]}"; do
    echo "::group::Build log of ${vars[$i]}"
    cat "${COMPONENT_STATE_DIR}/component-${i}.log"
    rm -f "${COMPONENT_STATE_DIR}/component-${i}.log"
    echo "::endgroup::"
  done
  [[ "${failed}" -eq 0 ]] || exit 1
}

# detach <mode> <name>: runs a mode in its own session, so it outlives the
# workflow step that started it. The exit code is recorded last, by rename, so
# "<name>.status" is either absent or complete.
detach() {
  local mode=$1 name=$2
  mkdir -p "${COMPONENT_STATE_DIR}"
  rm -f "${COMPONENT_STATE_DIR:?}/${name:?}.status" "${COMPONENT_STATE_DIR:?}/${name:?}.pid"
  # shellcheck disable=SC2016  # expanded by the detached shell, not here
  setsid bash -c '
    echo "$$" > "$2.pid"
    rc=0
    "$1" "$3" > "$2.log" 2>&1 || rc=$?
    echo "${rc}" > "$2.status.tmp"
    mv "$2.status.tmp" "$2.status"
  ' build-components "$(realpath "$0")" "${COMPONENT_STATE_DIR}/${name}" "${mode}" < /dev/null > /dev/null 2>&1 &
  for _ in $(seq 1 50); do
    [[ -s "${COMPONENT_STATE_DIR}/${name}.pid" ]] && break
    sleep 0.1
  done
  [[ -s "${COMPONENT_STATE_DIR}/${name}.pid" ]] || {
    echo "::error::The component image ${name} did not start"
    exit 1
  }
  echo "Component image ${name} started (pid $(cat "${COMPONENT_STATE_DIR}/${name}.pid")); log: ${COMPONENT_STATE_DIR}/${name}.log"
}

print_logs() {
  [[ -f "${COMPONENT_STATE_DIR}/build.log" ]] || return 0
  cat "${COMPONENT_STATE_DIR}/build.log"
  # Images that were still building.
  cat "${COMPONENT_STATE_DIR}"/component-*.log 2> /dev/null || true
  echo "::endgroup::"
  cat "${COMPONENT_STATE_DIR}/load.log" 2> /dev/null || true
  : > "${COMPONENT_STATE_DIR}/log.printed"
}

# alive <name>: whether the detached process still runs.
alive() {
  local pid
  pid=$(cat "${COMPONENT_STATE_DIR}/$1.pid" 2> /dev/null) || return 1
  [[ -n "${pid}" ]] && kill -0 "${pid}" 2> /dev/null
}

# Fails when the build failed, is gone without a result, or ran out of time.
check_build() {
  local deadline=$1 wait_seconds=$2 status_file="${COMPONENT_STATE_DIR}/build.status" status
  # It writes its status just before it exits, so look for that second.
  if ! alive build && [[ ! -f "${status_file}" ]]; then
    echo "::error::The component image build is not running and recorded no result"
    return 1
  fi
  if [[ -f "${status_file}" ]]; then
    status=$(cat "${status_file}")
    [[ "${status}" == "0" ]] && return 0
    echo "::error::The component image build failed with exit code ${status}"
    return 1
  fi
  if ((SECONDS >= deadline)); then
    echo "::error::The component image build did not finish within ${wait_seconds} seconds"
    return 1
  fi
}

load() {
  : "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
  local wait_seconds="${COMPONENT_WAIT_SECONDS:-1800}"
  local deadline=$((SECONDS + wait_seconds))
  while true; do
    check_build "${deadline}" "${wait_seconds}" || { print_logs; exit 1; }
    [[ -f "${COMPONENT_STATE_DIR}/overrides.json" ]] && break
    sleep "${COMPONENT_POLL_SECONDS:-5}"
  done
  detach push load
  echo "overrides=$(jq -c . "${COMPONENT_STATE_DIR}/overrides.json")" >> "${GITHUB_OUTPUT}"
}

push() {
  local wait_seconds="${COMPONENT_WAIT_SECONDS:-1800}"
  local deadline=$((SECONDS + wait_seconds))
  local node images waiting i began
  node=$(oc get nodes -o jsonpath='{.items[0].metadata.name}')
  mapfile -t images < "${COMPONENT_STATE_DIR}/images.txt"
  while ((${#images[@]})); do
    waiting=true
    for i in "${!images[@]}"; do
      [[ -f "${COMPONENT_STATE_DIR}/component-${i}.built" ]] || continue
      began=${SECONDS}
      # Unbuffered, so "abort" does not lose its output. The infrastructure install
      # can disturb the API meanwhile (EVPN): six attempts last about five minutes.
      python3 -I -u "${LOAD_IMAGE_SCRIPT}" "${images[$i]}" "${node}" --max-attempts 6
      echo "Loaded ${images[$i]} in $((SECONDS - began))s, at $(date -u +%H:%M:%S)"
      unset "images[$i]"
      waiting=false
    done
    if ((${#images[@]})) && [[ "${waiting}" == true ]]; then
      check_build "${deadline}" "${wait_seconds}" || exit 1
      sleep "${COMPONENT_POLL_SECONDS:-5}"
    fi
  done
}

wait_for_load() {
  local status_file="${COMPONENT_STATE_DIR}/load.status" began=${SECONDS}
  if [[ ! -f "${COMPONENT_STATE_DIR}/load.pid" ]]; then
    echo "No component images are being loaded."
    return 0
  fi
  # "push" has the deadlines: one for the build, one for each load.
  until [[ -f "${status_file}" ]]; do
    if ! alive load && [[ ! -f "${status_file}" ]]; then
      print_logs
      echo "::error::The component image load is not running and recorded no result"
      exit 1
    fi
    sleep "${COMPONENT_POLL_SECONDS:-5}"
  done
  print_logs
  [[ "$(cat "${status_file}")" == "0" ]] || {
    echo "::error::The component images were not loaded onto the node"
    exit 1
  }
  echo "The component images are on the node; waited $((SECONDS - began))s for them."
}

# For a failed or cancelled job: stops a build and a load that still run and
# prints their logs unless "wait" already did, so they are not lost with the
# box. Never fails the step.
abort() {
  local name pid
  for name in load build; do
    if alive "${name}"; then
      pid=$(cat "${COMPONENT_STATE_DIR}/${name}.pid")
      echo "Stopping the component image ${name} (process group ${pid})..."
      # "detach" made it a session leader, so its PID names its group.
      kill -TERM -- "-${pid}" 2> /dev/null || true
    fi
  done
  [[ -e "${COMPONENT_STATE_DIR}/log.printed" ]] || print_logs
}

case "${MODE}" in
  build) build ;;
  start) detach build build ;;
  load) load ;;
  push) push ;;
  wait) wait_for_load ;;
  abort) abort ;;
  *)
    echo "usage: $0 start|build|load|push|wait|abort" >&2
    exit 2
    ;;
esac
