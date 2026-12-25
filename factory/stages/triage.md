# Stage: Triage

Inspect the assigned GitHub issue, verify its labels conform to
[`.github/labels.tsv`](../../.github/labels.tsv) via `scripts/audit-labels`, and
classify the change across `rust-devcontainer` surfaces.

## Outputs
- Canonical `type: *`, `area: *`, and priority (`P0`–`P3`) labels verified.
- Affected paths (`image/`, `template/`, `copier.yml`, `scripts/`, `tests/`,
  `.github/`, `docs/`) and whether consumer Copier rendering is impacted.
- Key security or release guardrails triggered (sandbox mounts, `image/tools.lock`
  seven-day age rule, digest pinning, `.github/workflows/publish.yml` exclusion).
- Selected verification stages (`scripts/run-pr-checks.sh`, `tests/render.sh`,
  `tests/test-lsp-adapter.sh`, `./tests/run.sh core|lint|distribution|lsp|firewall|all`).

Always transition to `spec` before making code changes.
