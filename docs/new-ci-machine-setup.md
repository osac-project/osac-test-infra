# New CI Machine Setup

Step-by-step guide for adding a new bare-metal machine as an OSAC e2e CI runner.

## Prerequisites

- RHEL/CentOS/Fedora bare-metal machine with root access
- SSH access to the machine
- GitHub organization admin access (for runner registration tokens)

## Steps

### 1. Machine initialization

**Preferred: the fleet playbook.** It runs these steps with the tool versions the fleet is pinned to (`osac_version`,
`oc_version`, `vault_version` and `cluster_tool_version` in `fleet/inventory/group_vars/all.yml`), so a new host matches
the others instead of getting whatever is "latest" that day, and it adds the `osac-ci-1` entry to `/etc/hosts`. Add the
host to `fleet/inventory/hosts.yml` (with its public IP as `ansible_host` if it has no DNS record), accept its SSH host
key once, then run `ansible-playbook fleet/playbooks/site.yml --limit <host>` and
`ansible-playbook fleet/playbooks/verify.yml --limit <host>` (see `fleet/README.md`). The rest of this step is the same
thing done by hand.

SSH into the new machine as root and clone the repo:

```bash
git clone https://github.com/osac-project/osac-test-infra.git
cd osac-test-infra
```

Run the initialization script:

```bash
sudo ./scripts/machine-init.sh
```

This runs all steps in order:

| Step | What it does |
|------|-------------|
| `packages` | Install system packages: libvirt, qemu-kvm, podman, haproxy, pigz, skopeo, jq, etc. Holds libvirt at 12.8 and crun at 1.28 (`scripts/pin-packages.sh`): libvirt 12.9+ writes dnsmasq files that dnsmasq cannot read, so cluster clones never get their address (jobs fail at "Boot cluster clone"), and crun 1.31 fails containers started with `--cap-drop all` (caas and bmaas jobs fail at "Setup virtual BareMetalHosts"). |
| `runner-user` | Create `github-runner` user with libvirt group, passwordless sudo, and SSH keys |
| `services` | Enable libvirtd, haproxy (SNI config), podman.socket; open firewall ports |
| `oc` | Install OpenShift CLI from official mirror |
| `osac` | Install osac CLI from latest GitHub release |
| `cluster-tool` | Clone repo, install binary, configure local-mode, SSH keypair, data dirs, DNS |
| `vault` | Install Vault CLI from HashiCorp repo |
| `verify` | Show installed versions and check all components |

To specify a custom storage path (default: auto-detects largest partition):

```bash
sudo ./scripts/machine-init.sh --data-path /data/cluster-tool
```

To run specific steps only:

```bash
sudo ./scripts/machine-init.sh packages runner-user services
```

### 2. Vault setup

**This step only applies to the one designated central Vault host (currently
`osac-ci-1`).** Every other fleet machine (which is what you're setting up if
you're following this doc for a new machine) should skip straight to
"2b. Vault setup for additional hosts (agent mode)" below.

Switch to the `github-runner` user and run the Vault setup script:

```bash
su - github-runner
cd osac-test-infra
./vault/scripts/vault-setup.sh
```

This deploys a local Vault instance via Podman Quadlet with 11 phases:
- Initializes Vault (3 key shares, threshold 2)
- Configures GitHub OIDC JWT auth
- Creates the `osac-e2e` policy and role
- Enables AppRole auth and writes credentials to `~/.vault-server/.approle/`
- Enables backup timer

After completion:

1. **Back up** `~/.vault-server/.vault-init.json` securely (copy it off the machine)
2. **Verify** with `vault/scripts/vault-health-check.sh`

### 2b. Vault setup for additional hosts (agent mode)

Every fleet host other than the central one needs to be a Vault **agent**: it
tunnels via SSH into the central Vault and fetches its own AppRole
`role-id`/`secret-id`. As `github-runner`:

```bash
cd osac-test-infra
export VAULT_TOKEN='<central vault root token>'   # from the backup of the central vault's init output (see below)
./vault/scripts/vault-setup.sh --agent osac-ci-1.redhat.com
```

**The root token.** On `osac-ci-1` the central Vault is a container run by root and the init file is *not* on the
machine, so there is no `~/.vault-server/.vault-init.json` to read there; use the backup copy that was taken when the
central Vault was initialized. Do not put the token on a command line or in a file on the agent: pass it on stdin
(`ssh root@<host> 'IFS= read -r VAULT_TOKEN; export VAULT_TOKEN; runuser -l github-runner -w VAULT_TOKEN -c ...'`).

**The tunnel key.** The script generates `~/.vault-server/.ssh/vault_tunnel_ed25519` (comment `vault-tunnel@<hostname>`)
and then waits for you to authorize it on the central host. Authorize it in `github-runner`'s `authorized_keys` on
`osac-ci-1` with exactly the options every existing agent has, so the key can do nothing but forward to Vault:

```
restrict,port-forwarding,permitopen="127.0.0.1:8200",permitopen="localhost:8200",command="/bin/false" ssh-ed25519 AAAA... vault-tunnel@<hostname>
```

To set up several hosts without the pause, create the key on each (`ssh-keygen -t ed25519 -N '' -f ~/.vault-server/.ssh/vault_tunnel_ed25519 -C
"vault-tunnel@$(hostname)"` as `github-runner`), authorize them all on the central host, then run the script with
`VAULT_AGENT_KEY_AUTHORIZED=1`.

**Before running this**, make sure `osac-ci-1.redhat.com` resolves to the
central host's **public** IP in this machine's `/etc/hosts` (check an
existing agent host's `/etc/hosts` for the entry to copy) -- not its private
IP. This fleet relies
on manually-synced `/etc/hosts` entries for inter-host name resolution rather
than real DNS, and osac-ci-1 in particular sits in a **different IBM Cloud
account and datacenter** than the rest of the fleet. The private cross-account
network path between them has been observed to silently block *new* SSH
connections (existing tunnels keep working, but a fresh one will hang and
eventually fail in Phase 4 waiting for the tunnel) -- every existing agent
host already points at osac-ci-1's public IP for exactly this reason. The
script itself will fail fast in a preflight check with a pointer to this if
`osac-ci-1.redhat.com` doesn't resolve to something reachable.

After completion, verify with `vault/scripts/vault-health-check.sh` -- note
that in agent mode, several checks (JWT auth method, `osac-e2e` role/policy,
KV v2 engine, AppRole auth method) will show `[FAIL]` because they query Vault
admin endpoints that require a root token, which agents don't have. That's
expected; the checks that matter for an agent are "AppRole credentials
present", "AppRole login succeeds", and the `vault-tunnel.service` checks.

### 3. Migrate secrets from an existing Vault

Run from a machine that can SSH into both the source and destination hosts:

```bash
./vault/scripts/vault-migrate-secrets.sh \
    github-runner@<source-host> /path/to/source-vault-init.json \
    github-runner@<new-host>    /path/to/new-vault-init.json
```

Example:

```bash
./vault/scripts/vault-migrate-secrets.sh \
    github-runner@osac-ci-1.redhat.com  ~/vaults/osac-ci-1.vault-init.json \
    github-runner@osac-10.redhat.com    ~/vaults/osac-10-vault-init.json
```

This copies all KV v2 secrets (e.g., `secret/osac/e2e/pull-secret`, `secret/osac/e2e/aap-license`) from the source to the destination Vault.

### 4. Podman setup for runners

Back on the new machine, configure the system podman socket (as root):

```bash
sudo bash scripts/runners/setup-runner-podman.sh
```

This creates the `/var/run/docker.sock` symlink to the podman socket so GitHub Actions container jobs work transparently.

### 5. Install GitHub Actions runners

Get a registration token (expires in 1 hour):

```bash
# Via GitHub UI:
#   https://github.com/organizations/osac-project/settings/actions/runners/new
#
# Or via API:
gh api -X POST orgs/osac-project/actions/runners/registration-token --jq .token
```

Install the runners **as root** (`ssh root@<host>`), 5 per host like the rest of the fleet:

```bash
LABELS="self-hosted,osac-<N>" ./scripts/runners/action-runners-setup.sh <TOKEN> 5
```

The script then does the work that needs no privilege as `github-runner` (the download, `config.sh`, the runner files,
via `runuser`) and only `svc.sh install|start` as root. That is needed because `github-runner`'s `sudo` is scoped to
the e2e commands (see Troubleshooting below) and does not include the runner's own `svc.sh`, so run as
`github-runner` the script stops at the service install. Run as an ordinary user it still calls `sudo ./svc.sh`.

Each runner gets:
- Labels: `LABELS` plus the `Linux` and `X64` labels `config.sh` always adds. Without `LABELS` the script uses
  `self-hosted,osac-ci` (matches `runs-on: osac-ci` in workflows), which makes the machine take e2e jobs at once. To
  register a machine that must not take jobs yet, label it only with its own name (`osac-<N>`) and add `osac-ci` in the
  runners settings of the organization when it should start.
- Name: `<hostname>-runner-01`, `<hostname>-runner-02`, etc.
- Base directory: `~github-runner/action-runners/runner-N/`

### 6. Re-run podman setup

After installing runners, re-run the podman script as root:

```bash
sudo bash scripts/runners/setup-runner-podman.sh
```

This second run detects the newly created runner systemd services and configures them with the `DOCKER_HOST` environment variable.

### 7. Pull cluster flavors

The flavors in use are `sno-4-22` (the default of the full-install workflows) and `mno-3node-24gb` (the large VMaaS
runs). The repository `quay.io/osac-project/cluster-flavors` is private, so the pull needs a quay login, which the
workflows set up themselves; a host without the flavors pulls them on its first job. Together they take about 130 GB.

Once the host has its Vault agent (step 2b), `sudo scripts/runners/pull-cluster-flavors.sh` pulls both with the login the jobs use
(the CI quay robot account from Vault) and removes the login again; the commands below are the same thing by hand.

As `github-runner`, pull the required cluster flavors:

```bash
su - github-runner
sudo python3 /usr/local/bin/cluster-tool pull quay.io/osac-project/cluster-flavors:sno-4-22
sudo python3 /usr/local/bin/cluster-tool pull quay.io/osac-project/cluster-flavors:mno-3node-24gb
```

This creates the `state.json` file that the e2e workflow checks during its preflight.

### 8. Verify

```bash
# Check runner services are active (run as root directly, not via
# github-runner's sudo -- these aren't part of its scoped allowlist)
systemctl status 'actions.runner.osac-project-*'

# Check runner logs
journalctl -u 'actions.runner.osac-project-*' -f

# Verify in GitHub UI
# https://github.com/organizations/osac-project/settings/actions/runners

# Test a cluster boot
sudo python3 /usr/local/bin/cluster-tool boot --flavor vmaas-helm --name test-1
KUBECONFIG=~/.kube/test-1.kubeconfig oc get nodes
sudo python3 /usr/local/bin/cluster-tool destroy test-1
```

Once the machine is up as a runner, add it to CI monitoring — see
[`monitoring/README.md`](../monitoring/README.md#provisioning-a-new-agent-machine)
for provisioning it as a monitoring agent and wiring it into the central
Prometheus via an SSH tunnel.

## Cleanup / Removing runners

To remove all runners from a machine:

```bash
# With GitHub unregistration (preferred)
./scripts/runners/action-runners-cleanup.sh <TOKEN>

# Local cleanup only (runners appear offline in GitHub)
./scripts/runners/action-runners-cleanup.sh
```

## Troubleshooting

**Note:** `github-runner`'s `sudo` access is scoped to exactly the commands
routine e2e CI invokes (`cluster-tool flavors/pull/destroy/boot/cleanup-haproxy`,
compact boot through the local-only `cluster-tool-compact-boot` wrapper,
selected compact boot diagnostics through `osac-compact-boot-diagnostics`,
cluster-tool upgrades through `osac-install-cluster-tool vX.Y.Z` (see
`fleet/README.md`, "Releasing a new cluster-tool version"),
`ip link` on `br-*` bridges, and the `auth.json`/SNO/compact kubeconfig plumbing
(MNO staging uses the validating `osac-compact-kubeconfig` helper) -- see
`/etc/sudoers.d/github-runner`, generated by `scripts/machine-init.sh`).
Administrative commands below that aren't part of that allowlist (managing
the runner systemd services, editing `/opt/cluster-tool`, re-running
`setup-runner-podman.sh` as `github-runner`) will no longer work via `sudo`
from a `su - github-runner` shell. **Run those directly as root instead**
(`ssh root@<host>`), not `su - github-runner` first -- `cluster-tool
pull/boot/destroy` calls themselves are unaffected and still work as
`github-runner`, since those match the allowlist exactly. Compact boot runs
through its wrapper, which fixes the host to `local`.

### "cluster-tool not configured" in workflow

The workflow runs cluster-tool via `sudo`, which looks for config under `/root/.config/cluster-tool/`. Verify the symlink exists:

```bash
ls -la /root/.config/cluster-tool
# Should show: cluster-tool -> /home/github-runner/.config/cluster-tool
```

If missing, create it (as root directly -- not part of `github-runner`'s
scoped sudo allowlist):

```bash
ln -sfn /home/github-runner/.config/cluster-tool /root/.config/cluster-tool
```

### "No server specified" from cluster-tool

The `servers.json` file is missing. Create it:

```bash
mkdir -p ~/.config/cluster-tool
cat > ~/.config/cluster-tool/servers.json <<'EOF'
{"servers": {"local": {"host": "local"}}, "default": "local"}
EOF
```

### Vault AppRole errors ("Input required: roleId")

AppRole credentials are missing. Verify they exist:

```bash
ls -la ~/.vault-server/.approle/
```

If missing, re-run `vault-setup.sh` or create them manually:

```bash
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN=<root-token>
vault auth enable approle 2>/dev/null || true
vault write auth/approle/role/osac-e2e token_policies=osac-e2e token_ttl=10m token_max_ttl=30m
ROLE_ID=$(vault read -field=role_id auth/approle/role/osac-e2e/role-id)
SECRET_ID=$(vault write -field=secret_id -f auth/approle/role/osac-e2e/secret-id)
mkdir -p ~/.vault-server/.approle
echo "$ROLE_ID" > ~/.vault-server/.approle/role-id
echo "$SECRET_ID" > ~/.vault-server/.approle/secret-id
chmod 700 ~/.vault-server/.approle
chmod 600 ~/.vault-server/.approle/{role-id,secret-id}
```

### Podman "permission denied" in container jobs

Re-run podman setup:

```bash
sudo bash scripts/runners/setup-runner-podman.sh
```

### QEMU machine type error on RHEL 10 / Fedora

If `virsh define` fails with `unsupported machine type 'pc-i440fx-rhel7.6.0'`, update cluster-tool to the `fix-machine-type-detection` branch (as root directly -- editing `/opt/cluster-tool` and replacing the deployed binary aren't part of `github-runner`'s scoped sudo allowlist):

```bash
git -C /opt/cluster-tool remote add eliorerz https://github.com/eliorerz/cluster-tool.git 2>/dev/null || true
git -C /opt/cluster-tool fetch eliorerz fix-machine-type-detection
git -C /opt/cluster-tool checkout fix-machine-type-detection
cp /opt/cluster-tool/cluster-tool /usr/local/bin/cluster-tool
```

## Related: on-demand EC2 bare-metal runner

Tests that need a genuinely bare (no-hypervisor) machine the persistent fleet
above can't provide use a separate, ephemeral EC2 flow instead of this
machine-init process -- see
[`docs/ec2-ephemeral-runner-setup.md`](ec2-ephemeral-runner-setup.md).
