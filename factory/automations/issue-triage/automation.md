---
name: GitHub Issue Triage
description: Validates and triages incoming GitHub issues against the rust-devcontainer label taxonomy without advancing them into the feature pipeline.
triggers:
  - type: github_issue
    events:
      - opened
      - labeled
    label: needs-triage
blueprint:
  start: triage
  stopAfter: triage
  advanceRequiresLabel: feature-pipeline
---

When an issue is opened or labeled `needs-triage` in `LesserLasagna/rust-devcontainer`:

1. Run `scripts/audit-labels --issue <number>` to verify canonical labels from
   [`.github/labels.tsv`](../../../.github/labels.tsv). While `needs-triage` is
   present (without a priority label), missing `area: *` is permitted until
   triage classifies the issue.
2. Classify missing `area: *` and priority (`P0`–`P3`) labels, removing
   `needs-triage` once prioritized, and re-run `scripts/audit-labels --issue <number>`.
3. Verify affected boundaries (`image/`, `template/`, `config/`, `scripts/`, `tests/`,
   `.github/`, `docs/`, `factory/`) and record the smallest relevant verification plan.
4. **Respect `board.triggerLabel` (`feature-pipeline`):** stop after `triage` and
   do **not** transition the issue to `spec` (`stage:spec`) or start
   implementation unless `feature-pipeline` is explicitly applied (handled by
   [Feature Pipeline](../feature-pipeline/automation.md)).
