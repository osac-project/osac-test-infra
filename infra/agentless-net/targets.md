# Agentless-net targets

`INFRA=agentless-net`. The backend has a standalone CaaS flow with its own
workflow; it is not yet wired to the root orchestration targets.

Runs:

- Nightly: `.github/workflows/e2e-bmaas-agentless-net-full-install-caller.yml`,
  `15 3 * * *`, Slack only when that schedule fails.
- Pull requests: `/test bmaas-agentless`, which starts
  `e2e-pr-bmaas-agentless-net.yml`. The suite is `manual_only` in
  `.github/e2e-policy.yml`: it appears in the pull-request checkbox comment but
  is not selected automatically and does not join the required `E2E` total.

The management split provisions an ephemeral EC2 runner, stages the lab
secrets, boots the SNO management cluster, builds the OSAC component images,
and installs the `bmaas-ci` profile. It stops before deploying the containerlab
fabric or seeding provider networking. Those are the next split; BMI creation
remains a later PR.
