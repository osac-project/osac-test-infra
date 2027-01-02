#!/bin/bash

# GitHub Actions Runner Setup Script for OSAC
# Sets up self-hosted org-level runners for e2e testing
#
# USAGE:
#   1. Get a registration token from GitHub:
#      - Go to: https://github.com/organizations/osac-project/settings/actions/runners/new
#      - Or via API: gh api -X POST orgs/osac-project/actions/runners/registration-token --jq .token
#   2. Run this script:
#      ./action-runners-setup.sh <TOKEN> [NUM_RUNNERS]
#
# EXAMPLE:
#   ./action-runners-setup.sh AABBCCDDEE112233445566 2
#
# RUN AS ROOT (recommended on a host set up by machine-init.sh): github-runner's sudo is scoped to the e2e commands and
# does not include the runner's own "svc.sh install|start", so as github-runner this script stops at the service
# install. Run it as root instead (ssh root@<host>): the downloads, config.sh and the runner files then belong to
# RUNNER_USER (default github-runner, via runuser) and only svc.sh runs as root. Run as a normal user it behaves as
# before, calling "sudo ./svc.sh".
#
# LABELS, BASE_DIR, and RUNNER_NAME_PREFIX can be overridden via env vars to
# register a dedicated runner (distinct name/directory, so it doesn't
# collide with or replace the default e2e runners) for a different purpose
# -- e.g. the monitoring-central runner used by OSAC-2204:
#   LABELS="self-hosted,monitoring-central" \
#   BASE_DIR="$HOME/action-runners-monitoring" \
#   RUNNER_NAME_PREFIX="monitoring" \
#     ./action-runners-setup.sh <TOKEN> 1

set -euo pipefail

# --- Configuration ---
RESET="\e[0m"
BOLD="\e[1m"
GREEN="\e[32m"
RED="\e[31m"
YELLOW="\e[33m"

TOKEN="${1:-}"
NUM_RUNNERS="${2:-1}"
URL="https://github.com/osac-project"
RUNNER_VERSION="2.339.1"
# The user the runners run as. As root that is RUNNER_USER (default github-runner); otherwise whoever runs the script.
if [ "$(id -u)" -eq 0 ]; then
    RUN_AS_USER="${RUNNER_USER:-github-runner}"
    if ! id "$RUN_AS_USER" >/dev/null 2>&1; then
        echo -e "${RED}${BOLD}ERROR: user $RUN_AS_USER does not exist (run scripts/machine-init.sh first).${RESET}"
        exit 1
    fi
    RUNNER_HOME="$(getent passwd "$RUN_AS_USER" | cut -d: -f6)"
    # config.sh refuses to run as root. It records its PATH in .path, which becomes the PATH of every job, so give
    # it the runner user's login PATH (with ~/.local/bin, where "pip install --user" tools such as sushy-emulator
    # live) rather than root's.
    RUNNER_LOGIN_PATH="$(runuser -l "$RUN_AS_USER" -c 'echo $PATH')"
    AS_RUNNER=(runuser -u "$RUN_AS_USER" -- env "PATH=$RUNNER_LOGIN_PATH")
    SVC_SUDO=()                               # already root
else
    RUN_AS_USER="$(whoami)"
    RUNNER_HOME="$HOME"
    AS_RUNNER=()
    SVC_SUDO=(sudo)
fi
BASE_DIR="${BASE_DIR:-$RUNNER_HOME/action-runners}"
LABELS="${LABELS:-self-hosted,osac-ci}"
RUNNER_NAME_PREFIX="${RUNNER_NAME_PREFIX:-runner}"
HOST_PREFIX=$(hostname -s)

if [ -z "$TOKEN" ]; then
    echo -e "${RED}${BOLD}ERROR: GitHub registration token is required!${RESET}"
    echo ""
    echo "To get a token:"
    echo "  1. Go to: https://github.com/organizations/osac-project/settings/actions/runners/new"
    echo "  2. Or run: gh api -X POST orgs/osac-project/actions/runners/registration-token --jq .token"
    echo "  3. Run: $0 <TOKEN> [NUM_RUNNERS]"
    echo ""
    echo "Note: Tokens expire in 1 hour!"
    exit 1
fi

echo -e "${BOLD}GitHub Actions Runner Setup (OSAC)${RESET}"
echo -e "${GREEN}Organization: $URL${RESET}"
echo -e "${GREEN}Hostname prefix: $HOST_PREFIX${RESET}"
echo -e "${GREEN}Runners to create: $NUM_RUNNERS${RESET}"
echo -e "${GREEN}Labels: $LABELS${RESET}"
echo -e "${GREEN}Base directory: $BASE_DIR${RESET}"
echo -e "${GREEN}Runs as: $RUN_AS_USER${RESET}"
echo ""

# Ensure base directory exists
"${AS_RUNNER[@]}" mkdir -p "$BASE_DIR"
cd "$BASE_DIR" || { echo -e "${RED}Failed to access $BASE_DIR${RESET}"; exit 1; }

# Download runner tarball
TARBALL="actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"

if [ -f "$TARBALL" ]; then
    echo -e "${YELLOW}Removing existing tarball to ensure fresh download...${RESET}"
    "${AS_RUNNER[@]}" rm -f "$TARBALL"
fi

echo -e "${GREEN}Downloading runner v${RUNNER_VERSION}...${RESET}"
if "${AS_RUNNER[@]}" curl -o "$TARBALL" -L "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${TARBALL}"; then
    if tar -tzf "$TARBALL" > /dev/null 2>&1; then
        echo -e "${GREEN}Download verified${RESET}"
    else
        echo -e "${RED}Tarball is corrupted!${RESET}"
        rm -f "$TARBALL"
        exit 1
    fi
else
    echo -e "${RED}Failed to download runner tarball${RESET}"
    exit 1
fi

echo ""

# Create runners. NUM_RUNNERS is the *target total* (1..N), not an
# increment -- re-running with a higher count (e.g. going from 5 to 10) must
# leave already-registered, already-running runners untouched rather than
# rm -rf'ing their directory out from under a live systemd service.
for i in $(seq 1 "$NUM_RUNNERS"); do
    RUNNER_NAME="${HOST_PREFIX}-${RUNNER_NAME_PREFIX}-$(printf "%02d" "$i")"
    RUNNER_DIR="$BASE_DIR/${RUNNER_NAME_PREFIX}-$i"

    echo -e "${BOLD}--- Setting up $RUNNER_NAME ($i/$NUM_RUNNERS) ---${RESET}"

    if [ -d "$RUNNER_DIR" ]; then
        if [ -f "$RUNNER_DIR/.service" ] && systemctl is-active --quiet "$(cat "$RUNNER_DIR/.service")" 2>/dev/null; then
            echo -e "${GREEN}$RUNNER_NAME is already registered and running, skipping${RESET}"
            echo ""
            continue
        fi

        echo -e "${YELLOW}Removing existing (inactive) runner directory...${RESET}"
        (cd "$RUNNER_DIR" && "${SVC_SUDO[@]}" ./svc.sh stop 2>/dev/null || true)
        (cd "$RUNNER_DIR" && "${SVC_SUDO[@]}" ./svc.sh uninstall 2>/dev/null || true)
        rm -rf "$RUNNER_DIR"
    fi

    "${AS_RUNNER[@]}" mkdir -p "$RUNNER_DIR"
    echo -e "${GREEN}Extracting runner files...${RESET}"
    if ! "${AS_RUNNER[@]}" tar xzf "$BASE_DIR/$TARBALL" -C "$RUNNER_DIR"; then
        echo -e "${RED}Failed to extract runner${RESET}"
        exit 1
    fi

    cd "$RUNNER_DIR" || { echo -e "${RED}Failed to cd to $RUNNER_DIR${RESET}"; exit 1; }

    echo -e "${GREEN}Configuring runner...${RESET}"
    if ! "${AS_RUNNER[@]}" ./config.sh --url "$URL" \
                --token "$TOKEN" \
                --name "$RUNNER_NAME" \
                --labels "$LABELS" \
                --unattended \
                --replace; then
        echo -e "${RED}Configuration failed. Token may have expired (1h limit).${RESET}"
        exit 1
    fi

    echo -e "${GREEN}Installing systemd service...${RESET}"
    if ! "${SVC_SUDO[@]}" ./svc.sh install "$RUN_AS_USER"; then
        echo -e "${RED}Service installation failed${RESET}"
        exit 1
    fi

    if ! "${SVC_SUDO[@]}" ./svc.sh start; then
        echo -e "${RED}Service start failed${RESET}"
        exit 1
    fi

    cd "$BASE_DIR" || { echo -e "${RED}Failed to cd back to $BASE_DIR${RESET}"; exit 1; }

    echo -e "${GREEN}$RUNNER_NAME ready!${RESET}"
    echo ""
done

echo -e "\n${GREEN}${BOLD}========================================${RESET}"
echo -e "${GREEN}${BOLD}Successfully set up $NUM_RUNNERS runner(s)!${RESET}"
echo -e "${GREEN}${BOLD}========================================${RESET}"
echo ""
echo "Check status:"
echo "  sudo systemctl status 'actions.runner.osac-project-*'"
echo ""
echo "View logs:"
echo "  sudo journalctl -u 'actions.runner.osac-project-*' -f"
echo ""
echo "Verify in GitHub:"
echo "  https://github.com/organizations/osac-project/settings/actions/runners"
