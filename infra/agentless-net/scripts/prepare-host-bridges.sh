#!/usr/bin/env bash
#
# Attach the containerlab host veths to the bridges the virtual BMH fabric
# NICs use, and keep bridged frames out of the host firewall.
#
# DHCP discovers are IPv4 broadcasts from 0.0.0.0 to 255.255.255.255. With
# net.bridge.bridge-nf-call-iptables=1 those frames hit the host FORWARD
# chain, whose policy drops anything outside 10/8 and 192.168/16. ARP is
# not filtered, so a bridge can look healthy while the guest never gets
# a lease. Disabling the bridge netfilter hook is what lets the discover
# reach the leaf.
#
# Idempotent. Called after containerlab has created leaf1-swp2 and leaf2-swp2.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGES=(br-host1 br-host2)
VETHS=(leaf1-swp2 leaf2-swp2)
SYSCTL_FILE=/etc/sysctl.d/99-osac-host-bridges.conf
# Previous runtime values. A second prepare keeps this file so teardown
# restores the values from before the first change, not the zeros we set.
# The root-owned directory is searchable but not listable so the scoped runner
# can check known state paths; each checkpoint and ledger file remains mode 600.
STATE_DIR=/var/lib/osac-host-bridges
STATE_FILE=/var/lib/osac-host-bridges/sysctl.prior
BRIDGE_STATE_FILE=/var/lib/osac-host-bridges/bridges.created

# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
acquire_agentless_host_lock

info() { echo "==> $*"; }

ensure_bridge_state_dir() {
    # Mode 711 lets a scoped runner check known state paths without listing
    # this directory; the checkpoint and bridge ledger themselves stay mode 600.
    if sudo test -L "$STATE_DIR"; then
        echo "ERROR: ${STATE_DIR} is a symlink; refusing to store rollback state there." >&2
        return 1
    fi
    if sudo test -e "$STATE_DIR"; then
        if ! sudo test -d "$STATE_DIR"; then
            echo "ERROR: ${STATE_DIR} is not a directory." >&2
            return 1
        fi
        local owner mode
        owner="$(sudo stat -c '%u' "$STATE_DIR")"
        mode="$(sudo stat -c '%a' "$STATE_DIR")"
        if [[ "$owner" != "0" || ( "$mode" != "700" && "$mode" != "711" ) ]]; then
            echo "ERROR: ${STATE_DIR} must be root-owned and mode 700 or 711." >&2
            return 1
        fi
        if [[ "$mode" == "700" ]]; then
            sudo chmod 711 "$STATE_DIR"
        fi
        return 0
    fi
    sudo install -d -m 711 -o root -g root "$STATE_DIR"
}

# Accept the ownership ledger only when root owns it and its permissions are private.
bridge_state_file_is_trusted() {
    if sudo test -L "$BRIDGE_STATE_FILE"; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is a symlink; refusing to use it." >&2
        return 1
    fi
    if ! sudo test -f "$BRIDGE_STATE_FILE"; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is not a regular file." >&2
        return 1
    fi
    local owner mode
    owner="$(sudo stat -c '%u' "$BRIDGE_STATE_FILE")"
    mode="$(sudo stat -c '%a' "$BRIDGE_STATE_FILE")"
    if [[ "$owner" != "0" || "$mode" != "600" ]]; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is not a root-owned private file." >&2
        return 1
    fi
    return 0
}

# Create an empty private ledger on first use without following a symlink.
ensure_bridge_state_file() {
    if sudo test -L "$BRIDGE_STATE_FILE"; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is a symlink; refusing to use it." >&2
        return 1
    fi
    if sudo test -e "$BRIDGE_STATE_FILE"; then
        bridge_state_file_is_trusted
        return $?
    fi
    local state_tmp
    state_tmp="$(mktemp)"
    if ! sudo install -m 600 -o root -g root "$state_tmp" "$BRIDGE_STATE_FILE"; then
        rm -f "$state_tmp"
        echo "ERROR: could not create ${BRIDGE_STATE_FILE}." >&2
        return 1
    fi
    rm -f "$state_tmp"
}

# Atomically replace the ledger with a root-owned 0600 file. Writing through
# tee -a can recreate a removed ledger with the runner's broader default umask.
publish_bridge_state_contents() {
    local contents="$1" state_tmp staging
    state_tmp="$(mktemp)" || {
        echo "ERROR: could not create a temporary bridge ledger." >&2
        return 1
    }
    if ! printf '%s\n' "$contents" >"$state_tmp"; then
        rm -f "$state_tmp"
        echo "ERROR: could not write the temporary bridge ledger." >&2
        return 1
    fi
    staging="${BRIDGE_STATE_FILE}.pending.$$"
    if sudo test -L "$staging"; then
        rm -f "$state_tmp"
        echo "ERROR: ${staging} is a symlink; refusing to publish the bridge ledger." >&2
        return 1
    fi
    if sudo test -e "$staging" && ! sudo rm -f "$staging"; then
        rm -f "$state_tmp"
        echo "ERROR: could not remove stale ledger staging file ${staging}." >&2
        return 1
    fi
    if ! sudo install -m 600 -o root -g root "$state_tmp" "$staging"; then
        rm -f "$state_tmp"
        sudo rm -f "$staging" || true
        echo "ERROR: could not stage a private bridge ledger." >&2
        return 1
    fi
    rm -f "$state_tmp"
    if ! sudo mv -f "$staging" "$BRIDGE_STATE_FILE"; then
        sudo rm -f "$staging" || true
        echo "ERROR: could not atomically publish ${BRIDGE_STATE_FILE}." >&2
        return 1
    fi
}

# Read the ownership alias from the live interface instead of trusting its name.
bridge_alias() {
    local bridge="$1" alias_file="/sys/class/net/${1}/ifalias"
    if ! sudo test -r "$alias_file"; then
        echo "ERROR: cannot read the ownership alias for ${bridge}." >&2
        return 1
    fi
    sudo cat "$alias_file"
}

# Distinguish a missing ledger row from an unsafe or unreadable ledger.
bridge_is_recorded() {
    local bridge="$1" awk_status
    if sudo test -L "$BRIDGE_STATE_FILE"; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is a symlink; refusing to inspect it." >&2
        return 2
    fi
    if ! sudo test -e "$BRIDGE_STATE_FILE"; then
        return 1
    fi
    if ! sudo test -f "$BRIDGE_STATE_FILE"; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is not a regular file." >&2
        return 2
    fi
    if sudo awk -F'|' -v name="$bridge" '$1 == name { found = 1 } END { exit !found }' "$BRIDGE_STATE_FILE"; then
        return 0
    else
        awk_status=$?
    fi
    if [[ "$awk_status" -eq 1 ]]; then
        return 1
    fi
    echo "ERROR: could not read ${BRIDGE_STATE_FILE}." >&2
    return 2
}

# Return the alias stored for a bridge so cleanup can compare instances.
bridge_recorded_alias() {
    local bridge="$1"
    sudo awk -F'|' -v name="$bridge" '$1 == name { print $2; exit }' "$BRIDGE_STATE_FILE"
}

bridge_recorded_state() {
    local bridge="$1"
    sudo awk -F'|' -v name="$bridge" '$1 == name { print $3; exit }' "$BRIDGE_STATE_FILE"
}

# Record a new bridge, replacing stale name entries with one atomic ledger write.
record_created_bridge() {
    local bridge="$1" owner_alias="$2" record_state="${3:-}" recorded_alias recorded_state record_status replace_existing=0
    local contents filtered updated
    ensure_bridge_state_file || return 1
    bridge_state_file_is_trusted || return 1
    if [[ ! "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
        echo "ERROR: invalid ownership alias for ${bridge}." >&2
        return 1
    fi
    if recorded_alias="$(sudo awk -F'|' -v name="$bridge" '$1 == name { print $2; exit }' "$BRIDGE_STATE_FILE")"; then
        :
    else
        echo "ERROR: could not read ${BRIDGE_STATE_FILE}." >&2
        return 1
    fi
    if ! recorded_state="$(bridge_recorded_state "$bridge")"; then
        echo "ERROR: could not read the state for ${bridge} from ${BRIDGE_STATE_FILE}." >&2
        return 1
    fi
    if bridge_is_recorded "$bridge"; then
        if [[ "$recorded_alias" == "$owner_alias" && "$recorded_state" == "$record_state" ]]; then
            return 0
        fi
        # The live alias proves this is a new or recovered lab bridge instance.
        # Replace its stale row in one atomic publish so a failed write keeps
        # the previous ownership ledger available for cleanup.
        replace_existing=1
    else
        record_status=$?
        if [[ "$record_status" -ne 1 ]]; then
            echo "ERROR: could not read ${BRIDGE_STATE_FILE}." >&2
            return 1
        fi
    fi
    if ! contents="$(sudo cat "$BRIDGE_STATE_FILE")"; then
        echo "ERROR: could not read ${BRIDGE_STATE_FILE}; keeping its ownership records." >&2
        return 1
    fi
    if [[ "$replace_existing" == 1 ]]; then
        if ! filtered="$(printf '%s\n' "$contents" | awk -F'|' -v name="$bridge" '$1 != name')"; then
            echo "ERROR: could not filter the stale ownership row for ${bridge}." >&2
            return 1
        fi
    else
        filtered="$contents"
    fi
    if [[ -n "$filtered" ]]; then
        updated="${filtered}"$'\n'"${bridge}|${owner_alias}"
    else
        updated="${bridge}|${owner_alias}"
    fi
    if [[ -n "$record_state" ]]; then
        updated+="|${record_state}"
    fi
    publish_bridge_state_contents "$updated"
}

# Remove one bridge row while preserving other bridges' ownership records.
retire_bridge_record() {
    local bridge="$1" contents filtered
    if ! sudo test -e "$BRIDGE_STATE_FILE" && ! sudo test -L "$BRIDGE_STATE_FILE"; then
        return 0
    fi
    bridge_state_file_is_trusted || return 1
    if ! contents="$(sudo cat "$BRIDGE_STATE_FILE")"; then
        echo "ERROR: could not read ${BRIDGE_STATE_FILE}; keeping its ownership records." >&2
        return 1
    fi
    if ! filtered="$(printf '%s\n' "$contents" | awk -F'|' -v name="$bridge" '$1 != name')"; then
        echo "ERROR: could not filter ${bridge} from the bridge ledger." >&2
        return 1
    fi
    if [[ -z "$filtered" ]]; then
        if ! sudo rm -f "$BRIDGE_STATE_FILE"; then
            echo "ERROR: could not remove the empty bridge ledger." >&2
            return 1
        fi
        return 0
    fi
    publish_bridge_state_contents "$filtered"
}

# Match a link name while ignoring peer suffixes in `ip -o link show` output.
link_output_contains() {
    local links="$1" wanted="$2"
    awk -F': ' -v wanted="$wanted" '
        {
            name = $2
            sub(/:.*/, "", name)
            sub(/@.*/, "", name)
            if (name == wanted) found = 1
        }
        END { exit !found }
    ' <<<"$links"
}

# Return 0 when present, 1 when a successful complete link listing confirms
# absence, and 2 when the host cannot provide a trustworthy listing.
bridge_is_present() {
    local bridge="$1" links
    if ! links="$(ip -o link show 2>/dev/null)"; then
        return 2
    fi
    link_output_contains "$links" "$bridge"
}

# Delete only lab-owned bridges after all fabric veths are confirmed absent.
remove_created_bridges() {
    local bridge veth members owner_alias verified_alias record_state links cleanup_failed=0 bridge_status
    local ledger_exists=0 contents=""
    BRIDGE_CLEANUP_ACTIVE=1
    if ! command -v ip >/dev/null 2>&1; then
        echo "ERROR: ip is unavailable; cannot confirm that the AgentlessNet fabric is detached." >&2
        return 1
    fi
    # Enumerate links successfully before deciding that the fabric is detached.
    if ! links="$(ip -o link show 2>/dev/null)"; then
        echo "ERROR: could not enumerate host links; leaving bridge cleanup and sysctl restoration pending." >&2
        return 1
    fi
    for veth in "${VETHS[@]}"; do
        if link_output_contains "$links" "$veth"; then
            echo "ERROR: ${veth} still exists; leaving host bridges and sysctls for the active fabric." >&2
            return 1
        fi
    done
    BRIDGE_CLEANUP_ACTIVE=0
    if sudo test -e "$BRIDGE_STATE_FILE" || sudo test -L "$BRIDGE_STATE_FILE"; then
        bridge_state_file_is_trusted || return 1
        ledger_exists=1
        if ! contents="$(sudo cat "$BRIDGE_STATE_FILE")"; then
            echo "ERROR: could not read ${BRIDGE_STATE_FILE}; leaving recorded bridges in place." >&2
            return 1
        fi
        while IFS='|' read -r bridge owner_alias record_state; do
            [[ -n "$bridge" ]] || continue
            case "$bridge" in
                br-host1|br-host2) ;;
                *)
                    echo "ERROR: ${BRIDGE_STATE_FILE} contains an unknown bridge name; refusing cleanup." >&2
                    return 1
                    ;;
            esac
            if [[ -n "$owner_alias" && ! "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
                echo "ERROR: ${BRIDGE_STATE_FILE} contains an invalid owner token for ${bridge}." >&2
                return 1
            fi
            case "$record_state" in
                ""|pending) ;;
                *)
                    echo "ERROR: ${BRIDGE_STATE_FILE} contains an invalid record state for ${bridge}." >&2
                    return 1
                    ;;
            esac
        done <<< "$contents"
    fi

    for bridge in "${BRIDGES[@]}"; do
        recorded_alias=""
        record_state=""
        if bridge_is_present "$bridge"; then
            bridge_status=0
        else
            bridge_status=$?
        fi
        if [[ "$bridge_status" -eq 1 ]]; then
            if [[ "$ledger_exists" -eq 1 ]] && bridge_is_recorded "$bridge"; then
                if ! retire_bridge_record "$bridge"; then
                    cleanup_failed=1
                    continue
                fi
                info "The recorded lab bridge ${bridge} is already absent."
            fi
            continue
        fi
        if [[ "$bridge_status" -ne 0 ]]; then
            echo "ERROR: could not confirm whether ${bridge} is absent; keeping its ownership record." >&2
            cleanup_failed=1
            continue
        fi
        if ! owner_alias="$(bridge_alias "$bridge")"; then
            cleanup_failed=1
            continue
        fi
        if [[ "$ledger_exists" -eq 1 ]] && bridge_is_recorded "$bridge"; then
            if ! record_state="$(bridge_recorded_state "$bridge")" \
                || ! recorded_alias="$(bridge_recorded_alias "$bridge")"; then
                echo "ERROR: could not read pending ownership for ${bridge}; preserving it." >&2
                cleanup_failed=1
                continue
            fi
            if [[ "$record_state" == pending ]]; then
                if [[ "$recorded_alias" != "$owner_alias" ]]; then
                    echo "ERROR: ${bridge} does not match its pending create alias; preserving it for manual cleanup." >&2
                    cleanup_failed=1
                    continue
                fi
                if ! record_created_bridge "$bridge" "$owner_alias"; then
                    cleanup_failed=1
                    continue
                fi
            fi
        fi
        if [[ ! "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
            if [[ "$ledger_exists" -eq 1 ]] && bridge_is_recorded "$bridge"; then
                if [[ -n "$recorded_alias" && "$recorded_alias" != "$owner_alias" ]]; then
                    echo "WARN: ${bridge} is a replacement for the recorded lab bridge; preserving the replacement and retiring the old record." >&2
                    if ! retire_bridge_record "$bridge"; then
                        cleanup_failed=1
                    fi
                else
                    echo "WARN: ${bridge} has a legacy name-only record; preserving the bridge because its instance cannot be verified." >&2
                    cleanup_failed=1
                fi
            fi
            continue
        fi
        if ! members="$(ip -o link show master "$bridge" 2>/dev/null)"; then
            echo "ERROR: could not inspect members of ${bridge}; leaving its owner alias and ledger record for retry." >&2
            cleanup_failed=1
            continue
        fi
        if [[ -n "$members" ]]; then
            echo "ERROR: ${bridge} still has attached interfaces after fabric teardown; preserving it and restoring the host sysctls." >&2
            cleanup_failed=1
            continue
        fi
        # Confirm the exact bridge instance and empty member list again just
        # before deletion while all repository setup/teardown paths hold lock 9.
        if ! verified_alias="$(bridge_alias "$bridge")" || [[ "$verified_alias" != "$owner_alias" ]]; then
            echo "ERROR: ${bridge} changed identity during teardown; preserving it and its record." >&2
            cleanup_failed=1
            continue
        fi
        if ! members="$(ip -o link show master "$bridge" 2>/dev/null)"; then
            echo "ERROR: could not recheck members of ${bridge}; preserving it and its record." >&2
            cleanup_failed=1
            continue
        fi
        if [[ -n "$members" ]]; then
            echo "ERROR: ${bridge} gained an attached interface during teardown; preserving it and its record." >&2
            cleanup_failed=1
            continue
        fi
        if [[ "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
            if ! sudo ip link delete "$bridge"; then
                if bridge_is_present "$bridge"; then
                    echo "ERROR: could not remove lab-created bridge ${bridge}; keeping its owner alias and ledger record for retry." >&2
                    cleanup_failed=1
                else
                    bridge_status=$?
                    if [[ "$bridge_status" -ne 1 ]]; then
                        echo "ERROR: could not confirm whether ${bridge} was removed; keeping its ownership record." >&2
                        cleanup_failed=1
                    elif ! retire_bridge_record "$bridge"; then
                        cleanup_failed=1
                    else
                        info "${bridge} was already absent after the delete command failed."
                    fi
                fi
                continue
            fi
            if bridge_is_present "$bridge"; then
                echo "ERROR: ${bridge} remains after the delete command; keeping its ledger record for retry." >&2
                cleanup_failed=1
                continue
            else
                bridge_status=$?
            fi
            if [[ "$bridge_status" -ne 1 ]]; then
                echo "ERROR: could not confirm ${bridge} was removed; keeping its ownership record." >&2
                cleanup_failed=1
                continue
            fi
            info "Removed bridge created by this lab: ${bridge}"
            if ! retire_bridge_record "$bridge"; then
                cleanup_failed=1
            fi
        fi
    done
    return "$cleanup_failed"
}

# Treat saved checkpoints, ledger rows, and tagged bridges as pending cleanup state.
host_bridge_state_is_pending() {
    local owner mode bridge alias_file owner_alias
    # The root-owned, non-listable state directory exposes only existence
    # checks for the known files; checkpoint contents remain mode 600.
    if [[ ! -e "$STATE_DIR" && ! -L "$STATE_DIR" ]]; then
        return 1
    fi
    if [[ -L "$STATE_DIR" || ! -d "$STATE_DIR" ]]; then
        echo "ERROR: ${STATE_DIR} is not a trusted state directory." >&2
        return 2
    fi
    owner="$(stat -c '%u' "$STATE_DIR")"
    mode="$(stat -c '%a' "$STATE_DIR")"
    if [[ "$owner" != "0" || ( "$mode" != "711" && ( "$EUID" -ne 0 || "$mode" != "700" ) ) ]]; then
        echo "ERROR: cannot safely inspect bridge state in ${STATE_DIR}; rerun machine-init.sh runner-user." >&2
        return 2
    fi
    if [[ -e "$STATE_FILE" || -L "$STATE_FILE" || -s "$BRIDGE_STATE_FILE" || -L "$BRIDGE_STATE_FILE" ]]; then
        return 0
    fi
    # A failed rollback can leave an alias-tagged bridge before its ledger row
    # was published. Treat that interface as pending state so teardown retries.
    for bridge in "${BRIDGES[@]}"; do
        alias_file="/sys/class/net/${bridge}/ifalias"
        if [[ -e "$alias_file" ]]; then
            if [[ ! -r "$alias_file" ]] || ! owner_alias="$(cat "$alias_file")"; then
                echo "ERROR: cannot inspect the owner alias for ${bridge}." >&2
                return 2
            fi
            if [[ "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
                return 0
            fi
        fi
    done
    return 1
}

# Verify the sysctl checkpoint is a root-owned private file before reading it.
state_file_is_trusted() {
    if sudo test -L "$STATE_FILE"; then
        echo "ERROR: ${STATE_FILE} is a symlink; refusing to use it." >&2
        return 1
    fi
    if ! sudo test -f "$STATE_FILE"; then
        echo "ERROR: ${STATE_FILE} is not a regular file; refusing to use it." >&2
        return 1
    fi
    local owner mode
    owner="$(sudo stat -c '%u' "$STATE_FILE")"
    mode="$(sudo stat -c '%a' "$STATE_FILE")"
    if [[ "$owner" != "0" || "$mode" != "600" ]]; then
        echo "ERROR: ${STATE_FILE} is not a root-owned private file; refusing to use it." >&2
        return 1
    fi
    return 0
}

# Read one saved setting from the checkpoint after its trust checks have passed.
state_value() {
    local key="$1"
    sudo sed -n "s/^${key}=//p" "$STATE_FILE" | head -n 1
}

# Reject malformed or incomplete checkpoint data before changing host settings.
validate_state_checkpoint() {
    local version ipt ip6 file_existed mode uid gid contents
    version="$(state_value state_version)"
    ipt="$(state_value net.bridge.bridge-nf-call-iptables)"
    ip6="$(state_value net.bridge.bridge-nf-call-ip6tables)"
    file_existed="$(state_value sysctl_file_existed)"
    if [[ "$version" != "2" || ! "$ipt" =~ ^[01]$ || ! "$ip6" =~ ^[01]$ ]]; then
        echo "ERROR: ${STATE_FILE} is missing a valid version-2 bridge sysctl checkpoint." >&2
        return 1
    fi
    if [[ "$file_existed" != "0" && "$file_existed" != "1" ]]; then
        echo "ERROR: ${STATE_FILE} has no valid saved ${SYSCTL_FILE} existence state." >&2
        return 1
    fi
    if [[ "$file_existed" == "1" ]]; then
        mode="$(state_value sysctl_file_mode)"
        uid="$(state_value sysctl_file_uid)"
        gid="$(state_value sysctl_file_gid)"
        if [[ ! "$mode" =~ ^[0-7]{1,4}$ || ! "$uid" =~ ^[0-9]+$ || ! "$gid" =~ ^[0-9]+$ ]]; then
            echo "ERROR: ${STATE_FILE} has invalid saved ${SYSCTL_FILE} ownership or permissions." >&2
            return 1
        fi
        if ! sudo grep -q '^sysctl_file_base64=' "$STATE_FILE"; then
            echo "ERROR: ${STATE_FILE} has no saved ${SYSCTL_FILE} contents." >&2
            return 1
        fi
        if ! contents="$(state_value sysctl_file_base64)"; then
            echo "ERROR: could not read the saved ${SYSCTL_FILE} contents from ${STATE_FILE}." >&2
            return 1
        fi
        if ! printf '%s' "$contents" | base64 --decode >/dev/null 2>&1; then
            echo "ERROR: ${STATE_FILE} has an invalid saved ${SYSCTL_FILE} copy." >&2
            return 1
        fi
    fi
}

# Restore the prior sysctl override without replacing unexpected files or links.
restore_persistent_sysctl_file() {
    local file_existed mode uid gid contents restored
    file_existed="$(state_value sysctl_file_existed)"
    if [[ "$file_existed" == "0" ]]; then
        if sudo test -L "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} became a symlink; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if sudo test -e "$SYSCTL_FILE" && ! sudo rm -f "$SYSCTL_FILE"; then
            echo "ERROR: failed to remove ${SYSCTL_FILE}; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if sudo test -e "$SYSCTL_FILE" || sudo test -L "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} is still present; keeping ${STATE_FILE}." >&2
            return 1
        fi
        return 0
    fi
    if [[ "$file_existed" != "1" ]]; then
        echo "ERROR: ${STATE_FILE} has no saved ${SYSCTL_FILE} existence state." >&2
        return 1
    fi
    if sudo test -L "$SYSCTL_FILE"; then
        echo "ERROR: ${SYSCTL_FILE} became a symlink; keeping ${STATE_FILE}." >&2
        return 1
    fi
    mode="$(state_value sysctl_file_mode)"
    uid="$(state_value sysctl_file_uid)"
    gid="$(state_value sysctl_file_gid)"
    if ! sudo grep -q '^sysctl_file_base64=' "$STATE_FILE"; then
        echo "ERROR: ${STATE_FILE} has no saved ${SYSCTL_FILE} contents; keeping the checkpoint." >&2
        return 1
    fi
    if ! contents="$(state_value sysctl_file_base64)"; then
        echo "ERROR: could not read saved ${SYSCTL_FILE} contents; keeping ${STATE_FILE}." >&2
        return 1
    fi
    restored="$(mktemp)"
    if ! printf '%s' "$contents" | base64 --decode >"$restored"; then
        rm -f "$restored"
        echo "ERROR: could not decode the saved ${SYSCTL_FILE}; keeping ${STATE_FILE}." >&2
        return 1
    fi
    if ! sudo install -o "$uid" -g "$gid" -m "$mode" "$restored" "$SYSCTL_FILE"; then
        rm -f "$restored"
        echo "ERROR: could not restore ${SYSCTL_FILE}; keeping ${STATE_FILE}." >&2
        return 1
    fi
    if ! sudo cmp -s "$restored" "$SYSCTL_FILE"; then
        rm -f "$restored"
        echo "ERROR: ${SYSCTL_FILE} does not match its saved contents; keeping ${STATE_FILE}." >&2
        return 1
    fi
    rm -f "$restored"
}

# Save this attempt's file contents and metadata so rollback can restore them.
capture_attempt_sysctl_file() {
    attempt_sysctl_file_existed=0
    attempt_sysctl_file_mode=""
    attempt_sysctl_file_uid=""
    attempt_sysctl_file_gid=""
    attempt_sysctl_file_backup=""
    if sudo test -L "$SYSCTL_FILE"; then
        echo "ERROR: ${SYSCTL_FILE} is a symlink; refusing to replace it." >&2
        return 1
    fi
    if ! sudo test -e "$SYSCTL_FILE"; then
        return 0
    fi
    if ! sudo test -f "$SYSCTL_FILE"; then
        echo "ERROR: ${SYSCTL_FILE} is not a regular file; refusing to replace it." >&2
        return 1
    fi
    attempt_sysctl_file_existed=1
    if ! attempt_sysctl_file_mode="$(sudo stat -c '%a' "$SYSCTL_FILE")"; then
        echo "ERROR: could not read ${SYSCTL_FILE} permissions for this preparation attempt." >&2
        return 1
    fi
    if ! attempt_sysctl_file_uid="$(sudo stat -c '%u' "$SYSCTL_FILE")"; then
        echo "ERROR: could not read ${SYSCTL_FILE} owner for this preparation attempt." >&2
        return 1
    fi
    if ! attempt_sysctl_file_gid="$(sudo stat -c '%g' "$SYSCTL_FILE")"; then
        echo "ERROR: could not read ${SYSCTL_FILE} group for this preparation attempt." >&2
        return 1
    fi
    if ! attempt_sysctl_file_backup="$(mktemp)"; then
        echo "ERROR: could not create a temporary backup for ${SYSCTL_FILE}." >&2
        return 1
    fi
    if ! sudo cat "$SYSCTL_FILE" | tee "$attempt_sysctl_file_backup" >/dev/null; then
        if ! rm -f "$attempt_sysctl_file_backup"; then
            echo "WARN: could not remove temporary sysctl backup ${attempt_sysctl_file_backup}; rollback will retry cleanup." >&2
        else
            attempt_sysctl_file_backup=""
        fi
        echo "ERROR: could not back up ${SYSCTL_FILE} for this preparation attempt." >&2
        return 1
    fi
}

# Restore only the persistent sysctl file changes made by this attempt.
restore_attempt_sysctl_file() {
    if [[ "$attempt_sysctl_file_existed" == "1" ]]; then
        if [[ -z "$attempt_sysctl_file_backup" || ! -f "$attempt_sysctl_file_backup" ]]; then
            echo "ERROR: attempt backup for ${SYSCTL_FILE} is missing; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if sudo test -L "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} became a symlink; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if ! sudo install -o "$attempt_sysctl_file_uid" -g "$attempt_sysctl_file_gid" \
            -m "$attempt_sysctl_file_mode" "$attempt_sysctl_file_backup" "$SYSCTL_FILE"; then
            echo "ERROR: could not restore this attempt's ${SYSCTL_FILE}; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if ! sudo cmp -s "$attempt_sysctl_file_backup" "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} does not match this attempt's backup; keeping ${STATE_FILE}." >&2
            return 1
        fi
    else
        if sudo test -L "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} became a symlink; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if sudo test -e "$SYSCTL_FILE" && ! sudo rm -f "$SYSCTL_FILE"; then
            echo "ERROR: could not remove this attempt's ${SYSCTL_FILE}; keeping ${STATE_FILE}." >&2
            return 1
        fi
        if sudo test -e "$SYSCTL_FILE" || sudo test -L "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} is still present; keeping ${STATE_FILE}." >&2
            return 1
        fi
    fi
    if [[ -n "$attempt_sysctl_file_backup" ]]; then
        if ! rm -f "$attempt_sysctl_file_backup"; then
            echo "WARN: could not remove temporary sysctl backup ${attempt_sysctl_file_backup}." >&2
        fi
        attempt_sysctl_file_backup=""
    fi
    return 0
}

# Remove owned bridges and restore saved host settings after fabric teardown.
restore_host_bridge_sysctls() {
    trap - ERR
    local state_presence_status
    if host_bridge_state_is_pending; then
        :
    else
        state_presence_status=$?
        if [[ "$state_presence_status" -eq 1 ]]; then
            return 0
        fi
        return 1
    fi
    # Do not probe sudo with `true`: scoped runners grant named commands only.
    # The first privileged operation below reports the specific access failure.
    local has_sysctl_state=0 bridge_cleanup_status=0
    if [[ -e "$STATE_FILE" || -L "$STATE_FILE" ]]; then
        has_sysctl_state=1
        if ! state_file_is_trusted; then
            return 1
        fi
        if ! validate_state_checkpoint; then
            return 1
        fi
    fi
    # Try bridge cleanup after confirming the fabric veths are gone. A failed
    # delete then leaves its record for retry without blocking sysctl restore.
    remove_created_bridges || bridge_cleanup_status=$?
    if [[ "$BRIDGE_CLEANUP_ACTIVE" -eq 1 ]]; then
        return 1
    fi
    if [[ "$has_sysctl_state" -eq 0 ]]; then
        if [[ "$bridge_cleanup_status" -ne 0 ]]; then
            echo "ERROR: bridge cleanup failed; its ownership record is retained for retry." >&2
            return 1
        fi
        return 0
    fi
    # A reboot can unload this module while the saved bridge sysctl keys remain.
    # Load it before restoring those keys so teardown can finish in one run.
    if ! sudo modprobe br_netfilter; then
        echo "ERROR: cannot restore bridge sysctls because br_netfilter could not be loaded." >&2
        return 1
    fi
    local ipt ip6
    ipt="$(sudo sed -n 's/^net.bridge.bridge-nf-call-iptables=//p' "$STATE_FILE")"
    ip6="$(sudo sed -n 's/^net.bridge.bridge-nf-call-ip6tables=//p' "$STATE_FILE")"
    if [[ ! "$ipt" =~ ^[01]$ || ! "$ip6" =~ ^[01]$ ]]; then
        echo "ERROR: ${STATE_FILE} has no saved bridge sysctl values; leaving the runtime settings unchanged." >&2
        return 1
    fi
    # Restore the on-disk override first so a sysctl reload cannot reapply
    # the lab values between the file cleanup and the runtime restoration.
    if ! restore_persistent_sysctl_file; then
        return 1
    fi
    # Check each write so a failure cannot fall through to deleting the saved values.
    if ! sudo sysctl -w "net.bridge.bridge-nf-call-iptables=${ipt}"; then
        echo "ERROR: failed to restore net.bridge.bridge-nf-call-iptables; keeping ${STATE_FILE}." >&2
        return 1
    fi
    if ! sudo sysctl -w "net.bridge.bridge-nf-call-ip6tables=${ip6}"; then
        echo "ERROR: failed to restore net.bridge.bridge-nf-call-ip6tables; keeping ${STATE_FILE}." >&2
        return 1
    fi
    if ! sudo rm -f "$STATE_FILE"; then
        echo "ERROR: restored the runtime sysctls but could not remove ${STATE_FILE}." >&2
        return 1
    fi
    info "Restored bridge netfilter sysctls"
    if [[ "$bridge_cleanup_status" -ne 0 ]]; then
        echo "ERROR: sysctls were restored, but bridge cleanup failed; its ownership record is retained for retry." >&2
        return 1
    fi
}

if [[ "${1:-}" == "restore" ]]; then
    restore_host_bridge_sysctls || exit $?
    exit 0
fi

# Roll back only sysctls this attempt changed. A retry that fails before
# those writes must not restore the original checkpoint over a running lab.
changed_sysctls=0
checkpoint_created=0
checkpoint_pending=""
checkpoint_source_tmp=""
preparation_committed=0
attempt_ipt=0
attempt_ip6=0
sysctl_file_written=0
attempt_sysctl_file_existed=0
attempt_sysctl_file_mode=""
attempt_sysctl_file_uid=""
attempt_sysctl_file_gid=""
attempt_sysctl_file_backup=""
# Track only bridges this attempt created until their alias and ledger row are
# committed, so a cancellation cannot leave a new, untagged host bridge.
PENDING_CREATED_BRIDGES=()
declare -A PENDING_BRIDGE_ALIASES=()
BRIDGE_CREATE_IN_PROGRESS=0
PENDING_PREPARE_SIGNAL=0

# Drop a bridge from this attempt's rollback set after ownership is committed.
forget_pending_bridge() {
    local wanted="$1" bridge
    local remaining=()
    for bridge in "${PENDING_CREATED_BRIDGES[@]}"; do
        [[ "$bridge" == "$wanted" ]] || remaining+=("$bridge")
    done
    PENDING_CREATED_BRIDGES=("${remaining[@]}")
    unset 'PENDING_BRIDGE_ALIASES[$wanted]'
}

# Remove only bridges this preparation attempt created before it completed.
rollback_pending_bridges() {
    local bridge expected_alias current_alias members cleanup_status=0
    for bridge in "${PENDING_CREATED_BRIDGES[@]}"; do
        if ! ip link show "$bridge" >/dev/null 2>&1; then
            continue
        fi
        expected_alias="${PENDING_BRIDGE_ALIASES[$bridge]:-}"
        if ! current_alias="$(bridge_alias "$bridge")"; then
            echo "ERROR: could not verify the unfinished bridge ${bridge}; preserving it for manual cleanup." >&2
            cleanup_status=1
            continue
        fi
        if [[ -n "$current_alias" && "$current_alias" != "$expected_alias" ]]; then
            echo "ERROR: unfinished bridge ${bridge} changed identity; preserving it." >&2
            cleanup_status=1
            continue
        fi
        if ! members="$(ip -o link show master "$bridge" 2>/dev/null)" || [[ -n "$members" ]]; then
            echo "ERROR: unfinished bridge ${bridge} has attached interfaces or cannot be inspected; preserving it." >&2
            cleanup_status=1
            continue
        fi
        if ! sudo ip link delete "$bridge" || ip link show "$bridge" >/dev/null 2>&1; then
            echo "ERROR: could not remove unfinished bridge ${bridge}; preserving its ownership alias for teardown." >&2
            cleanup_status=1
            continue
        fi
        if ! retire_bridge_record "$bridge"; then
            cleanup_status=1
        fi
        info "Removed unfinished bridge created by this preparation: ${bridge}"
    done
    return "$cleanup_status"
}

# Finish rollback before returning the status associated with the received signal.
prepare_signal() {
    local status="$1"
    if [[ "$BRIDGE_CREATE_IN_PROGRESS" -eq 1 ]]; then
        PENDING_PREPARE_SIGNAL="$status"
        return 0
    fi
    exit "$status"
}

# On failure, restore this attempt's host settings and discard uncommitted bridges.
prepare_failed() {
    local status=$?
    trap - ERR EXIT
    trap '' HUP INT TERM
    if [[ "$preparation_committed" -eq 1 ]]; then
        exit "$status"
    fi
    if [[ -n "$checkpoint_source_tmp" ]]; then
        rm -f "$checkpoint_source_tmp" || echo "WARN: could not remove temporary checkpoint source ${checkpoint_source_tmp}." >&2
    fi
    if [[ -n "$checkpoint_pending" ]]; then
        sudo rm -f "$checkpoint_pending" || echo "WARN: could not remove checkpoint staging file ${checkpoint_pending}." >&2
    fi
    rollback_pending_bridges || echo "ERROR: one or more uncommitted bridges need later cleanup." >&2
    local ipt_restored=0
    local ip6_restored=0
    local persistent_restored=1
    if [[ "$sysctl_file_written" -eq 1 ]]; then
        persistent_restored=0
        if restore_attempt_sysctl_file; then
            persistent_restored=1
        fi
    elif [[ -n "$attempt_sysctl_file_backup" ]]; then
        rm -f "$attempt_sysctl_file_backup" || true
    fi
    # Restore the file before runtime values so a reload cannot reapply the
    # override between the two rollback steps.
    if [[ "$persistent_restored" -eq 1 && "$changed_sysctls" -eq 1 ]]; then
        if sudo sysctl -w "net.bridge.bridge-nf-call-iptables=${attempt_ipt}"; then
            ipt_restored=1
        fi
        if sudo sysctl -w "net.bridge.bridge-nf-call-ip6tables=${attempt_ip6}"; then
            ip6_restored=1
        fi
    fi
    # Remove a checkpoint created by this failed attempt only after its host
    # settings are known to be back at their original values. Preserve an
    # older checkpoint and any new one still needed for recovery.
    if [[ "$checkpoint_created" -eq 1 && "$persistent_restored" -eq 1 ]]; then
        if [[ "$changed_sysctls" -eq 0 || ( "$ipt_restored" -eq 1 && "$ip6_restored" -eq 1 ) ]]; then
            sudo rm -f "$STATE_FILE" || true
        fi
    fi
    exit "$status"
}
trap prepare_failed ERR EXIT
trap 'prepare_signal 129' HUP
trap 'prepare_signal 130' INT
trap 'prepare_signal 143' TERM

if ! command -v sudo >/dev/null 2>&1; then
    echo "ERROR: sudo is required to configure host bridges" >&2
    exit 1
fi

sudo modprobe br_netfilter
ensure_bridge_state_dir

for i in "${!BRIDGES[@]}"; do
    bridge="${BRIDGES[$i]}"
    veth="${VETHS[$i]}"
    if ! ip link show "$veth" >/dev/null 2>&1; then
        echo "ERROR: ${veth} does not exist. Deploy the containerlab topology first." >&2
        exit 1
    fi
    if ! ip link show "$bridge" >/dev/null 2>&1; then
        if bridge_is_recorded "$bridge"; then
            # The previous teardown removed this bridge but could not publish
            # the ledger update; retire that stale row before creating a new ID.
            if ! retire_bridge_record "$bridge"; then
                echo "ERROR: cannot clear the stale ownership record for absent ${bridge}." >&2
                exit 1
            fi
        else
            ledger_status=$?
            if [[ "$ledger_status" -ne 1 ]]; then
                exit 1
            fi
        fi
        info "Creating ${bridge}"
        owner_alias="osac-agentless-net:$(cat /proc/sys/kernel/random/uuid)"
        # Persist intent before ip runs so restore can find an untagged bridge
        # if a signal interrupts creation after the kernel adds the interface.
        if ! record_created_bridge "$bridge" "$owner_alias" pending; then
            echo "ERROR: could not record pending ownership for ${bridge}." >&2
            exit 1
        fi
        # Defer catchable signals until the new bridge has both its owner alias
        # and durable ledger row, so teardown can find it if rollback fails.
        BRIDGE_CREATE_IN_PROGRESS=1
        if sudo ip link add "$bridge" type bridge; then
            create_status=0
        else
            create_status=$?
        fi
        bridge_created_by_attempt=false
        if [[ "$create_status" -eq 0 ]]; then
            bridge_created_by_attempt=true
        elif ((create_status >= 128)) && bridge_is_present "$bridge"; then
            # Claim an interrupted create only if its live alias proves identity.
            if current_alias="$(bridge_alias "$bridge")" && [[ "$current_alias" == "$owner_alias" ]]; then
                bridge_created_by_attempt=true
            fi
        fi
        if [[ "$bridge_created_by_attempt" == true ]]; then
            PENDING_CREATED_BRIDGES+=("$bridge")
            PENDING_BRIDGE_ALIASES["$bridge"]="$owner_alias"
            if ! sudo ip link set dev "$bridge" alias "$owner_alias"; then
                echo "ERROR: could not set the ownership alias for ${bridge}; rollback will remove the uncommitted bridge." >&2
                exit 1
            fi
            if ! record_created_bridge "$bridge" "$owner_alias"; then
                echo "ERROR: could not record ownership of ${bridge}; rollback will remove the uncommitted bridge." >&2
                exit 1
            fi
            forget_pending_bridge "$bridge"
        else
            BRIDGE_CREATE_IN_PROGRESS=0
            if [[ "$create_status" -lt 128 && "$PENDING_PREPARE_SIGNAL" -eq 0 ]]; then
                if ! retire_bridge_record "$bridge"; then
                    echo "ERROR: could not clear the failed create intent for ${bridge}." >&2
                    exit 1
                fi
            fi
            if [[ "$PENDING_PREPARE_SIGNAL" -ne 0 ]]; then
                create_status="$PENDING_PREPARE_SIGNAL"
                PENDING_PREPARE_SIGNAL=0
                exit "$create_status"
            fi
            echo "ERROR: bridge creation failed with status ${create_status}; ownership of ${bridge} was not claimed." >&2
            exit "$create_status"
        fi
        # Process deferred signals only after the live alias and durable ledger
        # row exist, so cleanup can find the bridge if rollback fails.
        BRIDGE_CREATE_IN_PROGRESS=0
        if [[ "$PENDING_PREPARE_SIGNAL" -ne 0 ]]; then
            create_status="$PENDING_PREPARE_SIGNAL"
            PENDING_PREPARE_SIGNAL=0
            exit "$create_status"
        fi
        if [[ "$create_status" -ne 0 ]]; then
            echo "ERROR: bridge creation was interrupted with status ${create_status}; ${bridge} is recorded for teardown." >&2
            exit "$create_status"
        fi
    else
        if ! owner_alias="$(bridge_alias "$bridge")"; then
            exit 1
        fi
        if [[ "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
            # Recover an alias-tagged bridge left behind if the previous run
            # stopped between creating the bridge and writing its ledger row.
            if bridge_is_recorded "$bridge"; then
                recorded_state="$(bridge_recorded_state "$bridge")"
                recorded_alias="$(bridge_recorded_alias "$bridge")"
                if [[ "$recorded_state" == pending && "$recorded_alias" != "$owner_alias" ]]; then
                    echo "ERROR: ${bridge} does not match its pending create alias; refusing to reuse it." >&2
                    exit 1
                fi
            fi
            record_created_bridge "$bridge" "$owner_alias"
        elif bridge_is_recorded "$bridge"; then
            recorded_state="$(bridge_recorded_state "$bridge")"
            if [[ "$recorded_state" == pending ]]; then
                echo "ERROR: ${bridge} has an unresolved create intent without a matching owner alias; refusing to reuse it." >&2
                exit 1
            fi
            echo "WARN: ${bridge} has a legacy name-only record; this run will preserve it during teardown because its instance cannot be verified." >&2
        else
            ledger_status=$?
            if [[ "$ledger_status" -ne 1 ]]; then
                exit 1
            fi
        fi
    fi
    sudo ip link set "$veth" master "$bridge"
    sudo ip link set "$veth" up
    sudo ip link set "$bridge" up
    info "${veth} is a member of ${bridge}"
done

info "Disabling bridge netfilter so DHCP discovers are forwarded"
if sudo test -e "$STATE_FILE" || sudo test -L "$STATE_FILE"; then
    state_file_is_trusted
    validate_state_checkpoint
else
    # Store the original runtime settings and persistent override together so
    # retries and teardown can restore the host exactly as it was before setup.
    ipt="$(sudo sysctl -n net.bridge.bridge-nf-call-iptables)"
    ip6="$(sudo sysctl -n net.bridge.bridge-nf-call-ip6tables)"
    if [[ ! "$ipt" =~ ^[01]$ || ! "$ip6" =~ ^[01]$ ]]; then
        echo "ERROR: refusing to change bridge sysctls; current values are not 0 or 1." >&2
        exit 1
    fi
    file_existed=0
    file_mode=""
    file_uid=""
    file_gid=""
    file_base64=""
    if sudo test -L "$SYSCTL_FILE"; then
        echo "ERROR: ${SYSCTL_FILE} is a symlink; refusing to replace it." >&2
        exit 1
    fi
    if sudo test -e "$SYSCTL_FILE"; then
        if ! sudo test -f "$SYSCTL_FILE"; then
            echo "ERROR: ${SYSCTL_FILE} is not a regular file; refusing to replace it." >&2
            exit 1
        fi
        file_existed=1
        file_mode="$(sudo stat -c '%a' "$SYSCTL_FILE")"
        file_uid="$(sudo stat -c '%u' "$SYSCTL_FILE")"
        file_gid="$(sudo stat -c '%g' "$SYSCTL_FILE")"
        file_base64="$(sudo base64 "$SYSCTL_FILE" | tr -d '\n')"
    fi
    checkpoint_source_tmp="$(mktemp)"
    {
        printf 'state_version=2\n'
        printf 'net.bridge.bridge-nf-call-iptables=%s\n' "$ipt"
        printf 'net.bridge.bridge-nf-call-ip6tables=%s\n' "$ip6"
        printf 'sysctl_file_existed=%s\n' "$file_existed"
        if [[ "$file_existed" == "1" ]]; then
            printf 'sysctl_file_mode=%s\n' "$file_mode"
            printf 'sysctl_file_uid=%s\n' "$file_uid"
            printf 'sysctl_file_gid=%s\n' "$file_gid"
            printf 'sysctl_file_base64=%s\n' "$file_base64"
        fi
    } >"$checkpoint_source_tmp"
    checkpoint_pending="${STATE_FILE}.pending.$$"
    if sudo test -L "$checkpoint_pending"; then
        echo "ERROR: ${checkpoint_pending} is a symlink; refusing to publish the checkpoint." >&2
        exit 1
    fi
    if sudo test -e "$checkpoint_pending" && ! sudo rm -f "$checkpoint_pending"; then
        echo "ERROR: could not remove stale checkpoint staging file ${checkpoint_pending}." >&2
        exit 1
    fi
    if ! sudo install -m 600 -o root -g root "$checkpoint_source_tmp" "$checkpoint_pending"; then
        sudo rm -f "$checkpoint_pending" || echo "WARN: could not remove incomplete checkpoint staging file ${checkpoint_pending}." >&2
        echo "ERROR: could not stage the bridge sysctl checkpoint." >&2
        exit 1
    fi
    # Reserve rollback ownership before the atomic rename. TERM immediately
    # after publication must still remove this attempt's uncommitted checkpoint.
    checkpoint_created=1
    if ! sudo mv -f "$checkpoint_pending" "$STATE_FILE"; then
        sudo rm -f "$checkpoint_pending" || echo "WARN: could not remove unpublished checkpoint staging file ${checkpoint_pending}." >&2
        echo "ERROR: could not publish ${STATE_FILE}." >&2
        exit 1
    fi
    checkpoint_pending=""
    rm -f "$checkpoint_source_tmp"
    checkpoint_source_tmp=""
fi
# Save the values that this run will need for rollback before writing the
# persistent override, which could be reloaded into the live kernel.
attempt_ipt="$(sudo sysctl -n net.bridge.bridge-nf-call-iptables)"
attempt_ip6="$(sudo sysctl -n net.bridge.bridge-nf-call-ip6tables)"
if [[ ! "$attempt_ipt" =~ ^[01]$ || ! "$attempt_ip6" =~ ^[01]$ ]]; then
    echo "ERROR: refusing to change bridge sysctls; current values are not 0 or 1." >&2
    exit 1
fi
capture_attempt_sysctl_file
sysctl_file_written=1
# A failed tee can still publish the first setting before returning an error.
# Mark runtime state as potentially changed so the rollback restores both values.
changed_sysctls=1
sudo tee "$SYSCTL_FILE" >/dev/null <<'EOF'
# Host bridges br-host1 and br-host2 carry tenant DHCP. Bridged frames
# must not enter iptables; the FORWARD policy drops 0.0.0.0 -> 255.255.255.255.
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
EOF
sudo sysctl -w net.bridge.bridge-nf-call-iptables=0
sudo sysctl -w net.bridge.bridge-nf-call-ip6tables=0
preparation_committed=1
sysctl_file_written=0
# The file rollback marker is cleared only after the host settings are committed.
trap - ERR EXIT HUP INT TERM
if [[ -n "$attempt_sysctl_file_backup" ]]; then
    rm -f "$attempt_sysctl_file_backup" || echo "WARN: could not remove temporary sysctl backup ${attempt_sysctl_file_backup}." >&2
    attempt_sysctl_file_backup=""
fi
