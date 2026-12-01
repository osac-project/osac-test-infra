# Agentless-net targets

`INFRA=agentless-net`. The backend has a standalone CaaS flow with its own
workflow; it is not yet wired to the root orchestration targets.

Runs:

- Nightly: `.github/workflows/e2e-bmaas-agentless-net-full-install-caller.yml`,
  `15 1 * * *`, Slack only when that schedule fails.
- Pull requests: `/test bmaas-agentless-net`, which starts
  `e2e-pr-bmaas-agentless-net.yml`. The suite is `manual_only` in
  `.github/e2e-policy.yml`: it appears in the pull-request checkbox comment but
  is not selected automatically and does not join the required `E2E` total.

Phase 1 of OSAC-6640 wires the job only: the suite provisions an ephemeral EC2
runner, stages the lab secrets, runs a short smoke check and tears the runner
down. Lab deployment (SNO, OSAC, fabric) and the one-BMI proof follow in later
changes; this file grows with them.
