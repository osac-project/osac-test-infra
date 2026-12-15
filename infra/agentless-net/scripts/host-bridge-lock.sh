#!/usr/bin/env bash
# Serialize every operation that changes the shared AgentlessNet host topology
# or its bridge sysctl checkpoint, regardless of which account starts the job.

HOST_BRIDGE_LOCK_FILE=/run/lock/osac-agentless-net-host-bridge.lock

# Keep one flock descriptor open so nested deploy and teardown helpers share it.
acquire_agentless_host_lock() {
    if [[ "${OSAC_AGENTLESS_HOST_LOCK_HELD:-}" == "yes" ]]; then
        # A child may reuse fd 9 only when it still refers to this lock inode
        # and proves that the inherited open file description owns the flock.
        local inherited_lock_fd="/proc/$$/fd/9" expected_inode inherited_inode
        if [[ ! -e "$inherited_lock_fd" ]]; then
            unset OSAC_AGENTLESS_HOST_LOCK_HELD
            echo "ERROR: inherited host lock marker has no open lock descriptor." >&2
            return 1
        fi
        if ! expected_inode="$(stat -Lc '%d:%i' "$HOST_BRIDGE_LOCK_FILE")" \
            || ! inherited_inode="$(stat -Lc '%d:%i' "$inherited_lock_fd")" \
            || [[ "$inherited_inode" != "$expected_inode" ]]; then
            unset OSAC_AGENTLESS_HOST_LOCK_HELD
            echo "ERROR: inherited descriptor 9 does not reference ${HOST_BRIDGE_LOCK_FILE}." >&2
            return 1
        fi
        if ! flock --exclusive --nonblock 9; then
            unset OSAC_AGENTLESS_HOST_LOCK_HELD
            echo "ERROR: inherited descriptor 9 does not hold the AgentlessNet host lock." >&2
            return 1
        fi
        return 0
    fi
    unset OSAC_AGENTLESS_HOST_LOCK_HELD
    local lock_timeout="${HOST_BRIDGE_LOCK_TIMEOUT:-1800}"
    if [[ ! "$lock_timeout" =~ ^[1-9][0-9]{0,4}$ ]] || ((lock_timeout > 86400)); then
        echo "ERROR: HOST_BRIDGE_LOCK_TIMEOUT must be between 1 and 86400 seconds." >&2
        return 1
    fi
    if ! command -v flock >/dev/null 2>&1; then
        echo "ERROR: flock is required to serialize AgentlessNet host changes." >&2
        return 1
    fi
    if [[ -L /run/lock || ! -d /run/lock ]]; then
        echo "ERROR: /run/lock is not a stable lock directory." >&2
        return 1
    fi
    local lock_dir_owner
    lock_dir_owner="$(stat -c '%u' /run/lock)"
    if [[ "$lock_dir_owner" != "0" ]]; then
        echo "ERROR: /run/lock must be root-owned so every operator shares the same host lock." >&2
        return 1
    fi
    if [[ -L "$HOST_BRIDGE_LOCK_FILE" ]]; then
        echo "ERROR: ${HOST_BRIDGE_LOCK_FILE} is a symlink; refusing to use it." >&2
        return 1
    fi
    if [[ ! -e "$HOST_BRIDGE_LOCK_FILE" ]]; then
        # Bootstrap creates this before the runner starts. A root-run manual
        # deployment can create it too, without replacing another lock inode.
        if [[ "$EUID" -eq 0 ]]; then
            if ! (umask 000; set -C; : >"$HOST_BRIDGE_LOCK_FILE") 2>/dev/null; then
                if [[ ! -f "$HOST_BRIDGE_LOCK_FILE" ]]; then
                    echo "ERROR: could not create ${HOST_BRIDGE_LOCK_FILE}." >&2
                    return 1
                fi
            fi
        else
            echo "ERROR: ${HOST_BRIDGE_LOCK_FILE} is missing; rerun machine-init.sh runner-user to initialize the shared lock." >&2
            return 1
        fi
    fi
    if [[ -L "$HOST_BRIDGE_LOCK_FILE" || ! -f "$HOST_BRIDGE_LOCK_FILE" ]]; then
        echo "ERROR: ${HOST_BRIDGE_LOCK_FILE} is not a regular lock file." >&2
        return 1
    fi
    local owner mode
    owner="$(stat -c '%u' "$HOST_BRIDGE_LOCK_FILE")"
    mode="$(stat -c '%a' "$HOST_BRIDGE_LOCK_FILE")"
    if [[ "$owner" != "0" || "$mode" != "666" ]]; then
        echo "ERROR: ${HOST_BRIDGE_LOCK_FILE} must be root-owned and mode 666 so all lab operators share one lock." >&2
        return 1
    fi
    exec 9>>"$HOST_BRIDGE_LOCK_FILE"
    # A stuck process must not block every later fabric and CaaS operation forever.
    if ! flock --exclusive --wait "$lock_timeout" 9; then
        echo "ERROR: timed out waiting ${lock_timeout}s for ${HOST_BRIDGE_LOCK_FILE}." >&2
        return 1
    fi
    OSAC_AGENTLESS_HOST_LOCK_HELD=yes
    export OSAC_AGENTLESS_HOST_LOCK_HELD
}
