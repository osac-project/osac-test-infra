#!/usr/bin/env bash
# Reserve less requested memory for the three small installer-provided static
# pods on each compact master. This leaves room for the 8-GiB VMaaS resize test VM
# without changing the captured 24-GiB-per-node flavor.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG is required}"
for node in master-0-0 master-0-1 master-0-2; do
  oc get "node/${node}" >/dev/null
  config_state=''
  for ((debug_attempt = 1; debug_attempt <= 6; debug_attempt++)); do
    if config_state=$(oc debug "node/${node}" -t=false -- chroot /host bash -ceu '
    keepalived_disabled=0
    for name in coredns haproxy keepalived; do
      file="/etc/kubernetes/manifests/${name}.yaml"
      if [ "$name" = keepalived ] && [ ! -f "$file" ] &&
          [ -f /var/tmp/keepalived.yaml.osac-assisted-disabled ]; then
        keepalived_disabled=1
        continue
      fi
      test -f "$file"
      old=$(grep -c "memory: 200Mi" "$file" || true)
      intermediate=$(grep -c "memory: 64Mi" "$file" || true)
      new=$(grep -c "memory: 16Mi" "$file" || true)
      if [ "$old" -eq 2 ] || [ "$intermediate" -eq 2 ]; then
        sed -i -e "s/memory: 200Mi/memory: 16Mi/g" \
          -e "s/memory: 64Mi/memory: 16Mi/g" "$file"
      elif [ "$new" -ne 2 ]; then
        echo "Unexpected memory requests in ${file}" >&2
        exit 1
      fi
    done
    echo "KEEPALIVED_DISABLED=$keepalived_disabled"
    # Keep this short command alive long enough for oc debug to attach.
    sleep 3
  ' 2>&1); then
      break
    fi
    if [[ "${config_state}" != *"error attaching to container: container is not created or running"* &&
          "${config_state}" != *"unable to upgrade connection: container"* ]]; then
      printf '%s\n' "${config_state}" >&2
      exit 1
    fi
    if ((debug_attempt == 6)); then
      echo "Could not attach to debug pod on ${node} after six attempts" >&2
      exit 1
    fi
    sleep 10
  done

  pod_names=("coredns-${node}" "haproxy-${node}")
  if [[ "${config_state}" != *"KEEPALIVED_DISABLED=1"* ]]; then
    pod_names+=("keepalived-${node}")
  fi
  expected_pods=${#pod_names[@]}
  expected_containers=$((expected_pods * 2))

  ready=false
  for ((attempt = 1; attempt <= 60; attempt++)); do
    if oc get pod "${pod_names[@]}" -n openshift-kni-infra -o json 2>/dev/null |
        jq -e --argjson expected_pods "${expected_pods}" \
          --argjson expected_containers "${expected_containers}" '
          (.items | length) == $expected_pods and
          ([.items[].spec.containers[].resources.requests.memory] | length) == $expected_containers and
          ([.items[].spec.containers[].resources.requests.memory] | all(. == "16Mi")) and
          ([.items[].status.containerStatuses[]?.ready] | length) == $expected_containers and
          ([.items[].status.containerStatuses[]?.ready] | all)
        ' >/dev/null; then
      ready=true
      break
    fi
    sleep 5
  done
  [[ "$ready" == true ]] || {
    echo "Compact infrastructure pods on ${node} did not become Ready" >&2
    exit 1
  }
  echo "Compact infrastructure pods on ${node} are Ready with 16Mi requests."
done

oc wait --for=condition=Ready nodes --all --timeout=300s
