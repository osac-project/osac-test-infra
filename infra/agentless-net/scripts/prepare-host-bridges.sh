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

BRIDGES=(br-host1 br-host2)
VETHS=(leaf1-swp2 leaf2-swp2)
SYSCTL_FILE=/etc/sysctl.d/99-osac-host-bridges.conf
# Previous runtime values. A second prepare keeps this file so teardown
# restores the values from before the first change, not the zeros we set.
# /var/tmp is writable by every user, so a planted file could skip the real
# save or be restored later. Keep the prior values in a root-owned directory.
STATE_DIR=/var/lib/osac-host-bridges
STATE_FILE=/var/lib/osac-host-bridges/sysctl.prior

info() { echo "==> $*"; }

ensure_private_state_dir() {
    # sudo test: the caller is not root, and a 700 directory is invisible to [[ -e ]].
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
        if [[ "$owner" != "0" || "$mode" != "700" ]]; then
            echo "ERROR: ${STATE_DIR} is not a root-owned private directory." >&2
            return 1
        fi
        return 0
    fi
    sudo install -d -m 700 -o root -g root "$STATE_DIR"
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
        rm -f "$attempt_sysctl_file_backup"
        attempt_sysctl_file_backup=""
        echo "ERROR: could not back up ${SYSCTL_FILE} for this preparation attempt." >&2
        return 1
    fi
}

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

restore_host_bridge_sysctls() {
    trap - ERR
    if ! sudo -n true; then
        echo "ERROR: cannot inspect ${STATE_FILE}; sudo is required." >&2
        return 1
    fi
    if ! sudo test -e "$STATE_FILE" && ! sudo test -L "$STATE_FILE"; then
        return 0
    fi
    if ! state_file_is_trusted; then
        return 1
    fi
    if ! validate_state_checkpoint; then
        return 1
    fi
    local ipt ip6
    ipt="$(sudo sed -n 's/^net.bridge.bridge-nf-call-iptables=//p' "$STATE_FILE")"
    ip6="$(sudo sed -n 's/^net.bridge.bridge-nf-call-ip6tables=//p' "$STATE_FILE")"
    if [[ ! "$ipt" =~ ^[01]$ || ! "$ip6" =~ ^[01]$ ]]; then
        echo "ERROR: ${STATE_FILE} has no saved bridge sysctl values; leaving the runtime settings unchanged." >&2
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
    # Restore the previous file contents, or remove our override if there was no file before.
    if ! restore_persistent_sysctl_file; then
        return 1
    fi
    if ! sudo rm -f "$STATE_FILE"; then
        echo "ERROR: restored the runtime sysctls but could not remove ${STATE_FILE}." >&2
        return 1
    fi
    info "Restored bridge netfilter sysctls"
}

if [[ "${1:-}" == "restore" ]]; then
    restore_host_bridge_sysctls || exit $?
    exit 0
fi

# Roll back only sysctls this attempt changed. A retry that fails before
# those writes must not restore the original checkpoint over a running lab.
changed_sysctls=0
checkpoint_created=0
attempt_ipt=0
attempt_ip6=0
sysctl_file_written=0
attempt_sysctl_file_existed=0
attempt_sysctl_file_mode=""
attempt_sysctl_file_uid=""
attempt_sysctl_file_gid=""
attempt_sysctl_file_backup=""
prepare_failed() {
    local status=$?
    local ipt_restored=0
    local ip6_restored=0
    local persistent_restored=1
    if [[ "$changed_sysctls" -eq 1 ]]; then
        if sudo sysctl -w "net.bridge.bridge-nf-call-iptables=${attempt_ipt}"; then
            ipt_restored=1
        fi
        if sudo sysctl -w "net.bridge.bridge-nf-call-ip6tables=${attempt_ip6}"; then
            ip6_restored=1
        fi
    fi
    if [[ "$sysctl_file_written" -eq 1 ]]; then
        persistent_restored=0
        if restore_attempt_sysctl_file; then
            persistent_restored=1
        fi
    elif [[ -n "$attempt_sysctl_file_backup" ]]; then
        rm -f "$attempt_sysctl_file_backup" || true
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
trap prepare_failed ERR

if ! command -v sudo >/dev/null 2>&1; then
    echo "ERROR: sudo is required to configure host bridges" >&2
    exit 1
fi

sudo modprobe br_netfilter

for i in "${!BRIDGES[@]}"; do
    bridge="${BRIDGES[$i]}"
    veth="${VETHS[$i]}"
    if ! ip link show "$veth" >/dev/null 2>&1; then
        echo "ERROR: ${veth} does not exist. Deploy the containerlab topology first." >&2
        exit 1
    fi
    if ! ip link show "$bridge" >/dev/null 2>&1; then
        info "Creating ${bridge}"
        sudo ip link add "$bridge" type bridge
    fi
    sudo ip link set "$veth" master "$bridge"
    sudo ip link set "$veth" up
    sudo ip link set "$bridge" up
    info "${veth} is a member of ${bridge}"
done

info "Disabling bridge netfilter so DHCP discovers are forwarded"
ensure_private_state_dir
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
    state_tmp="$(mktemp)"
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
    } >"$state_tmp"
    sudo install -m 600 -o root -g root "$state_tmp" "$STATE_FILE"
    checkpoint_created=1
    rm -f "$state_tmp"
fi
capture_attempt_sysctl_file
sysctl_file_written=1
sudo tee "$SYSCTL_FILE" >/dev/null <<'EOF'
# Host bridges br-host1 and br-host2 carry tenant DHCP. Bridged frames
# must not enter iptables; the FORWARD policy drops 0.0.0.0 -> 255.255.255.255.
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
EOF
attempt_ipt="$(sudo sysctl -n net.bridge.bridge-nf-call-iptables)"
attempt_ip6="$(sudo sysctl -n net.bridge.bridge-nf-call-ip6tables)"
if [[ ! "$attempt_ipt" =~ ^[01]$ || ! "$attempt_ip6" =~ ^[01]$ ]]; then
    echo "ERROR: refusing to change bridge sysctls; current values are not 0 or 1." >&2
    exit 1
fi
changed_sysctls=1
sudo sysctl -w net.bridge.bridge-nf-call-iptables=0
sudo sysctl -w net.bridge.bridge-nf-call-ip6tables=0
sysctl_file_written=0
if [[ -n "$attempt_sysctl_file_backup" ]]; then
    rm -f "$attempt_sysctl_file_backup" || echo "WARN: could not remove temporary sysctl backup ${attempt_sysctl_file_backup}." >&2
    attempt_sysctl_file_backup=""
fi
