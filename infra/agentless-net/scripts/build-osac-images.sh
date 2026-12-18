#!/usr/bin/env bash
# Build the OSAC components for this commit and load them onto the cluster node.
set -euo pipefail

: "${GITHUB_OUTPUT:?}"
: "${GITHUB_RUN_ID:?}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${SCRIPT_DIR}/.."
REPO_ROOT="$(cd "${INFRA_DIR}/../.." && pwd)"

# Prefer the kubeconfig recorded for this SNO over the Make/default path.
# shellcheck source=use-kubeconfig.sh
source "${SCRIPT_DIR}/use-kubeconfig.sh"
use_kubeconfig "${INFRA_DIR}/.mgmt-network"
require_recorded_cluster

OSAC_REPO="${OSAC_REPO:-https://github.com/osac-project/osac.git}"
OSAC_BRANCH="${OSAC_BRANCH:-main}"
if [[ -z "$OSAC_REPO" ]]; then
    OSAC_REPO="https://github.com/osac-project/osac.git"
fi
if [[ -z "$OSAC_BRANCH" ]]; then
    OSAC_BRANCH="main"
fi

LOAD_IMAGE_HELPER="${REPO_ROOT}/.github/scripts/load_image_onto_node.py"
[[ -f "$LOAD_IMAGE_HELPER" ]] \
    || { echo "ERROR: missing ${LOAD_IMAGE_HELPER}" >&2; exit 1; }
UBI_MIRROR="${REPO_ROOT}/.github/scripts/ubi-mirror.sh"

# Resolve the ref once. Later component fetches and the chart install use this
# commit, so a branch moving mid-build cannot mix images and charts.
pin="$(mktemp -d "${RUNNER_TEMP:-/tmp}/osac-ref.XXXXXX")"
trap 'rm -rf -- "$pin"' EXIT
git init "$pin"
git -C "$pin" fetch --depth 1 "$OSAC_REPO" "$OSAC_BRANCH"
git -C "$pin" checkout FETCH_HEAD
osac_sha="$(git -C "$pin" rev-parse HEAD)"
printf 'osac_sha=%s\n' "$osac_sha" >>"$GITHUB_OUTPUT"

mapfile -t COMPONENTS <<'EOF'
fulfillment-service/Containerfile|.|fulfillment_service_image|containerfile
osac-operator/Containerfile|.|osac_operator_image|containerfile
osac-aap/execution-environment/execution-environment.yaml|.|osac_aap_image|ansible-builder
bare-metal-fulfillment-operator/Containerfile|.|bmf_operator_image|containerfile
EOF

NODE_NAME="$(oc get nodes -o jsonpath='{.items[0].metadata.name}')"
[[ -n "$NODE_NAME" ]] || { echo "ERROR: could not resolve the management node name." >&2; exit 1; }
index=0
for spec in "${COMPONENTS[@]}"; do
    IFS='|' read -r file context output_name build_type <<<"$spec"
    # A new source commit must change the pod image reference on workflow reruns.
    tag="localhost/component-${index}:${GITHUB_RUN_ID}-${osac_sha:0:12}"
    src="${RUNNER_TEMP:-/tmp}/component-${index}-src"
    echo "::group::Build ${output_name} from ${OSAC_REPO}@${osac_sha}"
    rm -rf "$src"
    git init "$src"
    git -C "$src" fetch --depth 1 "$OSAC_REPO" "$osac_sha"
    git -C "$src" checkout FETCH_HEAD
    component_dir="$src"
    containerfile_name="$file"
    if [[ "$file" == */* ]]; then
        component_dir="${src}/$(dirname "$file")"
        containerfile_name="$(basename "$file")"
    fi
    if [[ "$build_type" == "ansible-builder" ]]; then
        # Keep ansible-builder off the system Python. deploy-fabric runs
        # ansible-playbook from that interpreter after this build.
        venv="${RUNNER_TEMP:-/tmp}/osac-ansible-builder-venv"
        if [[ ! -x "${venv}/bin/ansible-builder" ]]; then
            /usr/bin/python3 -m venv "$venv"
            "${venv}/bin/pip" install --quiet 'ansible-builder~=3.0'
        fi
        "${venv}/bin/ansible-builder" create --file "${component_dir}/${containerfile_name}" --context "${component_dir}/context"
        if [[ -x "$UBI_MIRROR" ]]; then
            "$UBI_MIRROR" prepull "${component_dir}/context/Containerfile" || true
        fi
        podman build -t "$tag" -f "${component_dir}/context/Containerfile" "${component_dir}/context"
    else
        build_context="${src}/${context}"
        if [[ -x "$UBI_MIRROR" ]]; then
            "$UBI_MIRROR" prepull "${component_dir}/${containerfile_name}" || true
        fi
        podman build --env GODEBUG=http2client=0 --unsetenv GODEBUG -t "$tag" -f "${component_dir}/${containerfile_name}" "$build_context"
    fi
    echo "Loading ${tag} onto node ${NODE_NAME}"
    python3 -I "$LOAD_IMAGE_HELPER" "$tag" "$NODE_NAME"
    printf '%s=%s\n' "$output_name" "$tag" >>"$GITHUB_OUTPUT"
    echo "::endgroup::"
    index=$((index + 1))
done
