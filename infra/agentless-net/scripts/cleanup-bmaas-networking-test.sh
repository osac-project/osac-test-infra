#!/usr/bin/env bash
# Unit tests for cleanup-bmaas-networking marker lookup semantics.
# A failed oc GET must not be treated as an absent marker.
set -euo pipefail

pass=0
fail=0

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    echo "PASS: ${name}"
    pass=$((pass + 1))
  else
    echo "FAIL: ${name} (expected=${expected} actual=${actual})"
    fail=$((fail + 1))
  fi
}

assert_rc() {
  local name="$1" expected_rc="$2"
  shift 2
  set +e
  "$@" >/dev/null 2>&1
  local rc=$?
  set -e
  assert_eq "${name}" "${expected_rc}" "${rc}"
}

# Mirror the cleanup helper's marker loader against a controllable oc stub.
run_load_with_oc() {
  local oc_stub="$1"
  local tmp
  tmp="$(mktemp -d)"
  cat >"${tmp}/oc" <<EOF
#!/usr/bin/env bash
${oc_stub}
EOF
  chmod +x "${tmp}/oc"
  PATH="${tmp}:${PATH}" KUBECONFIG=/dev/null OSAC_NAMESPACE=osac-e2e-ci \
    STATE_CONFIGMAP=agentless-net-bmaas-network-state bash -c '
set -euo pipefail
die() { printf "ERROR: %s\n" "$*" >&2; exit 1; }
MARKER_EXISTS=false
load_cleanup_state_marker() {
    local marker_json marker_name
    marker_json="$(KUBECONFIG="$KUBECONFIG" oc get configmap "$STATE_CONFIGMAP" \
        -n "$OSAC_NAMESPACE" --ignore-not-found -o json)" \
        || die "Could not read the BMaaS provider-state marker; refusing to destroy the fabric while marker state is unknown."
    if [[ -z "$marker_json" ]]; then
        MARKER_EXISTS=false
        return
    fi
    marker_name="$(jq -r ".metadata.name // \"\"" <<<"$marker_json")" \
        || die "The BMaaS provider-state marker is not valid JSON."
    if [[ -z "$marker_name" ]]; then
        case "$marker_json" in
            "{}"|null) MARKER_EXISTS=false ;;
            *) die "The BMaaS provider-state lookup returned an object without a ConfigMap name." ;;
        esac
    elif [[ "$marker_name" == "$STATE_CONFIGMAP" ]]; then
        MARKER_EXISTS=true
    else
        die "The BMaaS provider-state lookup returned an unexpected ConfigMap."
    fi
}
load_cleanup_state_marker
printf "%s\n" "$MARKER_EXISTS"
'
  local status=$?
  rm -rf "$tmp"
  return "$status"
}

# Failed GET must exit non-zero, not report MARKER_EXISTS=false.
assert_rc "failed marker GET stops cleanup" 1 run_load_with_oc 'echo "error: connection refused" >&2; exit 1'

# Successful empty lookup (not found) is the only absent case.
absent_out="$(run_load_with_oc 'exit 0' || true)"
assert_eq "successful empty marker GET means absent" "false" "${absent_out}"

# Successful present marker sets MARKER_EXISTS=true.
present_out="$(run_load_with_oc 'printf "%s\n" "{\"metadata\":{\"name\":\"agentless-net-bmaas-network-state\"}}"' || true)"
assert_eq "successful marker GET records presence" "true" "${present_out}"

# Guard the production script still fails closed on oc errors (no || true).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLEANUP_SCRIPT="${SCRIPT_DIR}/cleanup-bmaas-networking.sh"
if grep -nE 'oc get configmap "\$STATE_CONFIGMAP".*\|\| true' "${CLEANUP_SCRIPT}"; then
  echo "FAIL: cleanup still suppresses marker GET failures with || true"
  fail=$((fail + 1))
else
  echo "PASS: cleanup does not suppress marker GET failures with || true"
  pass=$((pass + 1))
fi

# Pool list must validate .items is an array before treating empty as absent.
if grep -qF '.items | type == "array"' "${CLEANUP_SCRIPT}"; then
  echo "PASS: cleanup validates pool list items array before parsing IDs"
  pass=$((pass + 1))
else
  echo "FAIL: cleanup does not validate pool list items array"
  fail=$((fail + 1))
fi

# Pool IDs must prefer top-level .id and fail closed when an item lacks an id.
if grep -qF '.id // .metadata.id' "${CLEANUP_SCRIPT}" \
  && grep -qF 'item without an id' "${CLEANUP_SCRIPT}" \
  && ! grep -qE 'items\[\]\?\.metadata\.id' "${CLEANUP_SCRIPT}"; then
  echo "PASS: cleanup reads pool .id with metadata.id fallback and rejects missing ids"
  pass=$((pass + 1))
else
  echo "FAIL: cleanup still infers pool absence from metadata.id-only parsing"
  fail=$((fail + 1))
fi

# Net-node is required only when a tenant/pool delete is still needed.
inspect_hits="$(grep -c 'docker inspect "$NET_NODE_CONTAINER"' "${CLEANUP_SCRIPT}" || true)"
if grep -q 'require_net_node_for_delete' "${CLEANUP_SCRIPT}" \
  && [[ "${inspect_hits}" -eq 1 ]]; then
  echo "PASS: net-node guard is deferred until a delete is required"
  pass=$((pass + 1))
else
  echo "FAIL: net-node guard still runs unconditionally before tenant/pool checks"
  fail=$((fail + 1))
fi

echo ""
echo "${pass} passed, ${fail} failed"
if [[ "${fail}" -gt 0 ]]; then
  exit 1
fi
