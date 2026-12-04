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
lab secrets on it, checks that the runner and the secrets are usable, and tears
the runner down. It does not deploy SNO, OSAC or the containerlab fabric, and
does not create a BMI; those steps are added on top, and this file grows with
them.
