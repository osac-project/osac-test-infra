#!/usr/bin/env bash
#
# Attach the containerlab host veths to dedicated BMaaS bridges. Allow only
# bridged traffic on those two fabric ports through the host FORWARD policy.
#
# Idempotent. Called after containerlab has created leaf1-swp2 and leaf2-swp2.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGES=(br-bmaas1 br-bmaas2)
LEGACY_BRIDGES=(br-host1 br-host2)
ALL_BRIDGES=("${BRIDGES[@]}" "${LEGACY_BRIDGES[@]}")
VETHS=(leaf1-swp2 leaf2-swp2)
# This file is read only when restoring a checkpoint created by an older
# revision that changed host-wide bridge netfilter sysctls.
SYSCTL_FILE=/etc/sysctl.d/99-osac-host-bridges.conf
# The root-owned directory keeps bridge ownership records private while still
# allowing the scoped runner to check known paths during teardown.
STATE_DIR=/var/lib/osac-host-bridges
STATE_FILE=/var/lib/osac-host-bridges/sysctl.prior
BRIDGE_STATE_FILE=/var/lib/osac-host-bridges/bridges.created
BMAAS_FORWARD_COMMENT=osac-agentless-net-bmaas-bridge
BMAAS_FORWARD_RULE_ARGS=()

# shellcheck source=infra/agentless-net/scripts/host-bridge-lock.sh
source "${SCRIPT_DIR}/host-bridge-lock.sh"
# shellcheck source=infra/agentless-net/scripts/setup-caas-lib.sh
source "${SCRIPT_DIR}/setup-caas-lib.sh"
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

bridge_alias() {
    local bridge="$1" alias_file="/sys/class/net/${1}/ifalias"
    if ! sudo test -r "$alias_file"; then
        echo "ERROR: cannot read the ownership alias for ${bridge}." >&2
        return 1
    fi
    sudo cat "$alias_file"
}

bridge_is_recorded() {
    local bridge="$1" result
    if [[ -L "$BRIDGE_STATE_FILE" ]]; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is a symlink; refusing to inspect it." >&2
        return 2
    fi
    if [[ ! -e "$BRIDGE_STATE_FILE" ]]; then
        return 1
    fi
    if [[ ! -f "$BRIDGE_STATE_FILE" ]]; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is not a regular file." >&2
        return 2
    fi
    if ! result="$(sudo awk -F'|' -v name="$bridge" \
        '$1 == name { found = 1 } END { if (found) print "found"; else print "absent" }' \
        "$BRIDGE_STATE_FILE" 2>/dev/null)"; then
        echo "ERROR: could not read ${BRIDGE_STATE_FILE}." >&2
        return 2
    fi
    case "$result" in
        found) return 0 ;;
        absent) return 1 ;;
        *) echo "ERROR: ${BRIDGE_STATE_FILE} returned an invalid lookup result." >&2; return 2 ;;
    esac
}

bridge_recorded_alias() {
    local bridge="$1" result
    if [[ -L "$BRIDGE_STATE_FILE" || ! -f "$BRIDGE_STATE_FILE" ]]; then
        echo "ERROR: ${BRIDGE_STATE_FILE} cannot be read as a regular ledger file." >&2
        return 1
    fi
    if ! result="$(sudo awk -F'|' -v name="$bridge" \
        '$1 == name { print "found|" $2; found = 1; exit } END { if (!found) exit 3 }' \
        "$BRIDGE_STATE_FILE" 2>/dev/null)"; then
        echo "ERROR: could not read the recorded owner for ${bridge}." >&2
        return 1
    fi
    case "$result" in
        found\|*) printf '%s\n' "${result#found|}" ;;
        *) echo "ERROR: ${BRIDGE_STATE_FILE} returned an invalid owner record." >&2; return 1 ;;
    esac
}

record_created_bridge() {
    local bridge="$1" owner_alias="$2" recorded_alias record_status replace_existing=0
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
    if bridge_is_recorded "$bridge"; then
        if [[ "$recorded_alias" == "$owner_alias" ]]; then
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
    publish_bridge_state_contents "$updated"
}

retire_bridge_record() {
    local bridge="$1" contents filtered
    if [[ -L "$BRIDGE_STATE_FILE" ]]; then
        echo "ERROR: ${BRIDGE_STATE_FILE} is a symlink; refusing to retire an ownership record." >&2
        return 1
    fi
    if [[ ! -e "$BRIDGE_STATE_FILE" ]]; then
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

# Match only bridged frames arriving on or leaving the two BMaaS fabric ports.
# These rules let DHCP and tenant traffic cross the lab ports without changing
# bridge filtering for the runner or the separate CaaS br-host1/br-host2 bridges.
bmaas_forward_rule_args() {
    local veth="$1" direction="$2"
    BMAAS_FORWARD_RULE_ARGS=(-m physdev "$direction" "$veth" --physdev-is-bridged
        -m comment --comment "$BMAAS_FORWARD_COMMENT" -j ACCEPT)
}

forward_rule_is_listed() {
    local veth="$1" direction="$2" rules line index comment
    local -a fields=()
    if ! rules="$(sudo iptables -w -S FORWARD)"; then
        echo "ERROR: could not inspect the host FORWARD chain." >&2
        return 2
    fi
    while IFS= read -r line; do
        fields=()
        read -r -a fields <<<"$line"
        [[ "${fields[0]:-}" == "-A" && "${fields[1]:-}" == "FORWARD" ]] || continue
        local has_physdev=0 has_port=0 has_bridged=0 has_comment=0 has_accept=0
        for ((index = 0; index < ${#fields[@]}; index++)); do
            if [[ "${fields[$index]}" == "-m" && "${fields[$((index + 1))]:-}" == "physdev" ]]; then
                has_physdev=1
            elif [[ "${fields[$index]}" == "$direction" && "${fields[$((index + 1))]:-}" == "$veth" ]]; then
                has_port=1
            elif [[ "${fields[$index]}" == "--physdev-is-bridged" ]]; then
                has_bridged=1
            elif [[ "${fields[$index]}" == "--comment" ]]; then
                comment="${fields[$((index + 1))]:-}"
                comment="${comment#\"}"
                comment="${comment%\"}"
                [[ "$comment" == "$BMAAS_FORWARD_COMMENT" ]] && has_comment=1
            elif [[ "${fields[$index]}" == "-j" && "${fields[$((index + 1))]:-}" == "ACCEPT" ]]; then
                has_accept=1
            fi
        done
        if [[ "$has_physdev" -eq 1 && "$has_port" -eq 1 && "$has_bridged" -eq 1 &&
            "$has_comment" -eq 1 && "$has_accept" -eq 1 ]]; then
            return 0
        fi
    done <<<"$rules"
    return 1
}

forward_rule_exists() {
    local veth="$1" direction="$2" check_status
    bmaas_forward_rule_args "$veth" "$direction"
    if sudo iptables -w -C FORWARD "${BMAAS_FORWARD_RULE_ARGS[@]}" >/dev/null 2>&1; then
        return 0
    else
        check_status=$?
    fi
    # iptables emits stderr for a normal no-match; status 1 is the documented signal.
    if [[ "$check_status" -ne 1 ]]; then
        echo "ERROR: iptables could not check the BMaaS forwarding rule for ${veth}." >&2
        return 2
    fi
    # Re-read the chain after a non-match to distinguish absence from a failed check.
    if forward_rule_is_listed "$veth" "$direction"; then
        echo "ERROR: iptables listed the BMaaS rule for ${veth} although its check failed." >&2
        return 2
    else
        check_status=$?
    fi
    [[ "$check_status" -eq 1 ]] || return 2
    return 1
}

add_bmaas_forward_rule() {
    local veth="$1" direction="$2" rule_status
    if forward_rule_exists "$veth" "$direction"; then
        return 0
    else
        rule_status=$?
    fi
    if [[ "$rule_status" -ne 1 ]]; then
        return 1
    fi
    # Register rollback ownership before insertion so TERM cannot leave an
    # accepted rule behind between iptables returning and the bookkeeping append.
    ADDED_FORWARD_RULES+=("${veth}|${direction}")
    if ! sudo iptables -w -I FORWARD 1 "${BMAAS_FORWARD_RULE_ARGS[@]}"; then
        echo "ERROR: could not add the BMaaS firewall rule for ${veth}." >&2
        return 1
    fi
}

remove_bmaas_forward_rule() {
    local veth="$1" direction="$2" rule_status
    bmaas_forward_rule_args "$veth" "$direction"
    while :; do
        if forward_rule_exists "$veth" "$direction"; then
            if ! sudo iptables -w -D FORWARD "${BMAAS_FORWARD_RULE_ARGS[@]}"; then
                echo "ERROR: could not remove the BMaaS firewall rule for ${veth}." >&2
                return 1
            fi
        else
            rule_status=$?
            [[ "$rule_status" -eq 1 ]] && return 0
            return 1
        fi
    done
}

ensure_bmaas_forward_rules() {
    local veth direction
    for veth in "${VETHS[@]}"; do
        for direction in --physdev-in --physdev-out; do
            add_bmaas_forward_rule "$veth" "$direction"
        done
    done
}

rollback_added_bmaas_forward_rules() {
    local entry veth direction rollback_failed=0
    for entry in "${ADDED_FORWARD_RULES[@]}"; do
        IFS='|' read -r veth direction <<<"$entry"
        if ! remove_bmaas_forward_rule "$veth" "$direction"; then
            echo "ERROR: could not remove the temporary BMaaS firewall rule for ${veth}." >&2
            rollback_failed=1
        fi
    done
    return "$rollback_failed"
}

remove_bmaas_forward_rules() {
    local veth direction cleanup_failed=0
    for veth in "${VETHS[@]}"; do
        for direction in --physdev-in --physdev-out; do
            if ! remove_bmaas_forward_rule "$veth" "$direction"; then
                echo "ERROR: could not remove the BMaaS firewall rule for ${veth}." >&2
                cleanup_failed=1
            fi
        done
    done
    return "$cleanup_failed"
}

has_bmaas_forward_rule() {
    local veth direction rule_status
    for veth in "${VETHS[@]}"; do
        for direction in --physdev-in --physdev-out; do
            if forward_rule_exists "$veth" "$direction"; then
                return 0
            else
                rule_status=$?
            fi
            [[ "$rule_status" -eq 1 ]] || return 2
        done
    done
    return 1
}

forward_rule_state() {
    local status
    command -v iptables >/dev/null 2>&1 || return 2
    if has_bmaas_forward_rule; then
        return 0
    else
        status=$?
    fi
    [[ "$status" -eq 1 ]] && return 1
    return 2
}

remove_created_bridges() {
    local bridge veth members owner_alias verified_alias links cleanup_failed=0 bridge_status record_status
    local ledger_exists=0 contents=""
    BRIDGE_CLEANUP_ACTIVE=1
    if ! command -v ip >/dev/null 2>&1; then
        echo "ERROR: ip is unavailable; cannot confirm that the AgentlessNet fabric is detached." >&2
        return 1
    fi
    # Enumerate links successfully before deciding that the fabric is detached.
    if ! links="$(ip -o link show 2>/dev/null)"; then
        echo "ERROR: could not enumerate host links; leaving bridge and firewall cleanup pending." >&2
        return 1
    fi
    for veth in "${VETHS[@]}"; do
        if link_output_contains "$links" "$veth"; then
            echo "ERROR: ${veth} still exists; leaving host bridges and firewall rules for the active fabric." >&2
            return 1
        fi
    done
    BRIDGE_CLEANUP_ACTIVE=0
    if [[ -e "$BRIDGE_STATE_FILE" || -L "$BRIDGE_STATE_FILE" ]]; then
        bridge_state_file_is_trusted || return 1
        ledger_exists=1
        if ! contents="$(sudo cat "$BRIDGE_STATE_FILE")"; then
            echo "ERROR: could not read ${BRIDGE_STATE_FILE}; leaving recorded bridges in place." >&2
            return 1
        fi
        while IFS='|' read -r bridge owner_alias; do
            [[ -n "$bridge" ]] || continue
            case "$bridge" in
                br-bmaas1|br-bmaas2|br-host1|br-host2) ;;
                *)
                    echo "ERROR: ${BRIDGE_STATE_FILE} contains an unknown bridge name; refusing cleanup." >&2
                    return 1
                    ;;
            esac
            if [[ -n "$owner_alias" && ! "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
                echo "ERROR: ${BRIDGE_STATE_FILE} contains an invalid owner token for ${bridge}." >&2
                return 1
            fi
        done <<< "$contents"
    fi

    for bridge in "${ALL_BRIDGES[@]}"; do
        if bridge_is_present "$bridge"; then
            bridge_status=0
        else
            bridge_status=$?
        fi
        if [[ "$bridge_status" -eq 1 ]]; then
            if [[ "$ledger_exists" -eq 1 ]]; then
                if bridge_is_recorded "$bridge"; then
                    if ! retire_bridge_record "$bridge"; then
                        cleanup_failed=1
                        continue
                    fi
                    info "The recorded lab bridge ${bridge} is already absent."
                else
                    record_status=$?
                    if [[ "$record_status" -ne 1 ]]; then
                        cleanup_failed=1
                        continue
                    fi
                fi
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
        if [[ ! "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
            if [[ "$ledger_exists" -eq 1 ]]; then
                if bridge_is_recorded "$bridge"; then
                    if ! recorded_alias="$(bridge_recorded_alias "$bridge")"; then
                        cleanup_failed=1
                        continue
                    fi
                    if [[ -n "$recorded_alias" && "$recorded_alias" != "$owner_alias" ]]; then
                        echo "WARN: ${bridge} is a replacement for the recorded lab bridge; preserving the replacement and retiring the old record." >&2
                        if ! retire_bridge_record "$bridge"; then
                            cleanup_failed=1
                        fi
                    else
                        echo "WARN: ${bridge} has a legacy name-only record; preserving the bridge because its instance cannot be verified." >&2
                        cleanup_failed=1
                    fi
                else
                    record_status=$?
                    if [[ "$record_status" -ne 1 ]]; then
                        cleanup_failed=1
                        continue
                    fi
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
            echo "ERROR: ${bridge} still has attached interfaces after fabric teardown; preserving it for a later cleanup." >&2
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

host_bridge_state_is_pending() {
    local owner mode bridge alias_file owner_alias rule_status
    # A leftover firewall rule also needs cleanup when bridge creation failed
    # before its ownership record was published.
    if [[ ! -e "$STATE_DIR" && ! -L "$STATE_DIR" ]]; then
        command -v iptables >/dev/null 2>&1 || return 1
        if forward_rule_state; then
            return 0
        else
            rule_status=$?
        fi
        [[ "$rule_status" -eq 1 ]] || return 2
        return 1
    fi
    if [[ -L "$STATE_DIR" || ! -d "$STATE_DIR" ]]; then
        echo "ERROR: ${STATE_DIR} is not a trusted state directory." >&2
        return 2
    fi
    owner="$(stat -c '%u' "$STATE_DIR")"
    mode="$(stat -c '%a' "$STATE_DIR")"
    if [[ "$owner" != "0" || ( "$mode" != "711" && ( "$EUID" -ne 0 || "$mode" != "700" ) ) ]]; then
        echo "ERROR: cannot safely inspect bridge state in ${STATE_DIR}; ensure it is root-owned mode 711 (or run teardown as root)." >&2
        return 2
    fi
    if [[ -e "$STATE_FILE" || -L "$STATE_FILE" || -s "$BRIDGE_STATE_FILE" || -L "$BRIDGE_STATE_FILE" ]]; then
        return 0
    fi
    # A failed rollback can leave an alias-tagged bridge before its ledger row
    # was published. Treat that interface as pending state so teardown retries.
    for bridge in "${ALL_BRIDGES[@]}"; do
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
    if forward_rule_state; then
        return 0
    else
        rule_status=$?
    fi
    [[ "$rule_status" -eq 1 ]] || return 2
    return 1
}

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

state_value() {
    local key="$1"
    sudo sed -n "s/^${key}=//p" "$STATE_FILE" | head -n 1
}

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

restore_host_bridge_state() {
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
    # Restore old global sysctl checkpoints only for hosts prepared by a prior
    # revision; current BMaaS setup changes only its port-scoped firewall rules.
    local has_sysctl_state=0 bridge_cleanup_status=0 firewall_cleanup_status=0
    if [[ -e "$STATE_FILE" || -L "$STATE_FILE" ]]; then
        has_sysctl_state=1
        if ! state_file_is_trusted; then
            return 1
        fi
        if ! validate_state_checkpoint; then
            return 1
        fi
    fi
    # Remove owned bridges and scoped rules only after confirming fabric veths are gone.
    remove_created_bridges || bridge_cleanup_status=$?
    if [[ "$BRIDGE_CLEANUP_ACTIVE" -eq 1 ]]; then
        return 1
    fi
    remove_bmaas_forward_rules || firewall_cleanup_status=$?
    if [[ "$has_sysctl_state" -eq 0 ]]; then
        if [[ "$bridge_cleanup_status" -ne 0 || "$firewall_cleanup_status" -ne 0 ]]; then
            echo "ERROR: host bridge or firewall cleanup failed; retry teardown after resolving the reported issue." >&2
            return 1
        fi
        return 0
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
    info "Restored legacy bridge netfilter state from the prior revision"
    if [[ "$bridge_cleanup_status" -ne 0 || "$firewall_cleanup_status" -ne 0 ]]; then
        echo "ERROR: legacy host settings were restored, but bridge or firewall cleanup failed; retry teardown." >&2
        return 1
    fi
}

if [[ "${1:-}" == "restore" ]]; then
    restore_host_bridge_state || exit $?
    exit 0
fi

preparation_committed=0
# Roll back only firewall rules this attempt inserted; rules from an earlier
# successful setup remain in place if a later idempotent run fails.
ADDED_FORWARD_RULES=()
# Track only bridges this attempt created until their alias and ledger row are
# committed, so a cancellation cannot leave a new, untagged host bridge.
PENDING_CREATED_BRIDGES=()
declare -A PENDING_BRIDGE_ALIASES=()
BRIDGE_CREATE_IN_PROGRESS=0
PENDING_PREPARE_SIGNAL=0

forget_pending_bridge() {
    local wanted="$1" bridge
    local remaining=()
    for bridge in "${PENDING_CREATED_BRIDGES[@]}"; do
        [[ "$bridge" == "$wanted" ]] || remaining+=("$bridge")
    done
    PENDING_CREATED_BRIDGES=("${remaining[@]}")
    unset 'PENDING_BRIDGE_ALIASES[$wanted]'
}

rollback_pending_bridges() {
    local bridge expected_alias current_alias members cleanup_status=0 present_status
    for bridge in "${PENDING_CREATED_BRIDGES[@]}"; do
        # Distinguish a failed link listing from confirmed absence so an
        # inspection error cannot drop the only ownership record for a bridge
        # that create finished but alias/ledger commit never committed.
        present_status=0
        bridge_is_present "$bridge" || present_status=$?
        if [[ "$present_status" -eq 1 ]]; then
            continue
        fi
        if [[ "$present_status" -ne 0 ]]; then
            echo "ERROR: could not inspect unfinished bridge ${bridge}; preserving it for manual cleanup." >&2
            cleanup_status=1
            continue
        fi
        expected_alias="${PENDING_BRIDGE_ALIASES[$bridge]:-}"
        if ! current_alias="$(bridge_alias "$bridge")"; then
            echo "ERROR: could not verify the unfinished bridge ${bridge}; preserving it for manual cleanup." >&2
            cleanup_status=1
            continue
        fi
        if [[ -z "$current_alias" ]]; then
            # A successful create call owns this bridge; retry its tag before
            # cleanup so a failed delete leaves state that teardown can find.
            if ! sudo ip link set dev "$bridge" alias "$expected_alias"; then
                echo "ERROR: could not tag the unfinished bridge ${bridge}; preserving it for manual cleanup." >&2
                cleanup_status=1
                continue
            fi
            if ! current_alias="$(bridge_alias "$bridge")"; then
                echo "ERROR: could not verify the recovered owner alias for ${bridge}." >&2
                cleanup_status=1
                continue
            fi
        fi
        if [[ "$current_alias" != "$expected_alias" ]]; then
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

prepare_signal() {
    local status="$1"
    if [[ "$BRIDGE_CREATE_IN_PROGRESS" -eq 1 ]]; then
        PENDING_PREPARE_SIGNAL="$status"
        return 0
    fi
    exit "$status"
}

prepare_failed() {
    local status=$?
    trap - ERR EXIT
    trap '' HUP INT TERM
    if [[ "$preparation_committed" -eq 1 ]]; then
        exit "$status"
    fi
    rollback_added_bmaas_forward_rules || echo "ERROR: one or more temporary BMaaS firewall rules need later cleanup." >&2
    rollback_pending_bridges || echo "ERROR: one or more uncommitted bridges need later cleanup." >&2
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

# Fail before creating host bridges if the scoped firewall rules cannot be managed.
if ! command -v iptables >/dev/null 2>&1 || ! sudo iptables -w -S FORWARD >/dev/null; then
    echo "ERROR: iptables access is required to set up BMaaS bridge forwarding safely." >&2
    exit 1
fi

# Load support for bridged packet filtering without changing its global sysctls.
sudo modprobe br_netfilter
ensure_bridge_state_dir

# Under the shared lock, refuse to move either uplink if any still belongs to a
# live CaaS bridge. Check both before changing either so a partial move cannot
# disconnect CaaS hosts.
for veth in "${VETHS[@]}"; do
    if ! link_info="$(ip -o link show "$veth" 2>/dev/null)"; then
        echo "ERROR: ${veth} does not exist. Deploy the containerlab topology first." >&2
        exit 1
    fi
    bmaas_veth_is_safe_to_attach "$veth" "$link_info" || exit 1
done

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
        # Defer cancellation until the successful create has an ownership alias
        # and ledger row, so teardown can find it if rollback cannot delete it.
        BRIDGE_CREATE_IN_PROGRESS=1
        if sudo ip link add "$bridge" type bridge; then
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
            BRIDGE_CREATE_IN_PROGRESS=0
        else
            create_status=$?
            # A failed add can mean another actor already owns this name; do not
            # claim or delete an interface this invocation did not create.
            BRIDGE_CREATE_IN_PROGRESS=0
            if [[ "$PENDING_PREPARE_SIGNAL" -ne 0 ]]; then
                create_status="$PENDING_PREPARE_SIGNAL"
            fi
            exit "$create_status"
        fi
        if [[ "$PENDING_PREPARE_SIGNAL" -ne 0 ]]; then
            create_status="$PENDING_PREPARE_SIGNAL"
            PENDING_PREPARE_SIGNAL=0
            exit "$create_status"
        fi
        forget_pending_bridge "$bridge"
    else
        if ! owner_alias="$(bridge_alias "$bridge")"; then
            exit 1
        fi
        if [[ "$owner_alias" =~ ^osac-agentless-net:[[:xdigit:]-]+$ ]]; then
            # Recover an alias-tagged bridge left behind if the previous run
            # stopped between creating the bridge and writing its ledger row.
            record_created_bridge "$bridge" "$owner_alias"
        elif bridge_is_recorded "$bridge"; then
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

# Keep the runner's existing bridge filtering settings. These accepts are limited
# to the dedicated BMaaS switch ports, so CaaS bridges and unrelated host traffic
# continue through the existing firewall policy unchanged.
info "Adding port-scoped BMaaS bridge forwarding rules"
ensure_bmaas_forward_rules
preparation_committed=1
trap - ERR EXIT HUP INT TERM
info "Prepared dedicated BMaaS host bridges and forwarding rules"
