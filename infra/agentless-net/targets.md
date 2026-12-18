# Agentless-net targets

`INFRA=agentless-net`. The backend has its own workflow and is not yet wired
to the root orchestration targets. It supports two deployment shapes,
`DEPLOY_SUITE=caas` (the CaaS flow) and `DEPLOY_SUITE=bmaas` (this suite).

Runs:

- Nightly: `.github/workflows/e2e-bmaas-agentless-net-full-install-caller.yml`,
  `15 3 * * *`, Slack only when that schedule fails.
- Pull requests: `/test bmaas-agentless`, which starts
  `e2e-pr-bmaas-agentless-net.yml`. The suite is `manual_only` in
  `.github/e2e-policy.yml`: it appears in the pull-request checkbox comment but
  is not selected automatically and does not join the required `E2E` total.

What the suite runs today, with `DEPLOY_SUITE=bmaas`: it provisions an
ephemeral EC2 runner, stages the lab secrets on it, and deploys the lab in this
order -- `setup-infra`, `deploy-ocp` (SNO from the cached snapshot),
`build-osac-images` (the four OSAC components built at this commit and loaded
onto the node), `deploy-osac` (the `bmaas-ci` profile plus
`values-bmaas-overlay.yaml`, so OSAC and the bare-metal fulfillment operator
run), `deploy-fabric` (the containerlab topology, dedicated BMaaS host bridges,
local FRR zebra/staticd, a net-node supervisord scaffold for the later BMH DHCP
path, and password-free AAP inventory and SSH credential in
`network-fulfillment-ig`), and `prepare-bmaas-networking` (a shared
ExternalIPPool and the installation tenant's `DefaultNetworkingReady`
condition) -- then it confirms tenant default-network readiness and all four
fabric containers. OSAC and the `bmf` deployment are already waited in
`deploy-osac`. Setup installs and verifies the OpenShift client, Helm, and the
pinned `cluster-tool` release before booting SNO. Each stage is its own step
with its own time limit, and its output is kept, so a failed run shows which
stage stopped it and why.

The lab it leaves behind is one bare-metal host:

    One bare-metal host
    +-- SNO management cluster
    |   +-- OSAC + osac-operator + AAP + BMaaS components
    +-- Containerlab fabric
        +-- Cumulus leaf-1
        +-- Cumulus leaf-2
        +-- Linux net-node
        +-- upstream-router

It creates no virtual BMH and no BMI yet. Those steps are added on top, and
this file grows with them.

The host bootstrap is shared: both variants need `cluster-tool`, `oc`, and
Helm to boot SNO and install OSAC. Go, grpcurl and uv are installed only for
the BMaaS flow. BMaaS uses dedicated `br-bmaas1` and `br-bmaas2` bridges with
forwarding rules limited to the two switch-facing ports; it leaves global
bridge-filter settings and the CaaS `br-host1`/`br-host2` bridges unchanged.
The BMaaS net-node runs local FRR zebra/staticd for provider-owned ExternalIP
routes. The upstream router has iptables for egress NAT and a static return
route for the shared ExternalIPPool through the net-node. This deployment
stage does not configure upstream BGP.
