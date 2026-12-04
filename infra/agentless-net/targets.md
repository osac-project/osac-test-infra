# Agentless-net targets

`INFRA=agentless-net`. The backend has a standalone CaaS flow with its own
workflow; it is not yet wired to the root orchestration targets.

Runs:

- Nightly: `.github/workflows/e2e-bmaas-agentless-net-full-install-caller.yml`,
  `15 3 * * *`, Slack only when that schedule fails.
- Pull requests: `/test bmaas-agentless-net`, which starts
  `e2e-pr-bmaas-agentless-net.yml`. The suite is `manual_only` in
  `.github/e2e-policy.yml`: it appears in the pull-request checkbox comment but
  is not selected automatically and does not join the required `E2E` total.

What the suite runs today: it provisions an ephemeral EC2 runner, stages the
lab secrets on it, deploys the lab in this order -- `setup-infra`,
`deploy-ocp` (SNO from the cached snapshot), `deploy-osac` (OSAC with
`values-overlay.yaml`), `deploy-fabric` (containerlab topology and switches) --
confirms from that box that OSAC and the fabric are up, and tears the runner
down. Each stage is its own step with its own time limit, and its output is
kept, so a failed run shows which stage stopped it and why.

It creates no BMI and runs no BMaaS test yet. Those steps are added on top,
and this file grows with them.
