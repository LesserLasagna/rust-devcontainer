---
name: GitHub Issue Triage
description: Validates and triages incoming GitHub issues against the rust-devcontainer label taxonomy.
triggers:
  - type: github_issue
    events:
      - opened
      - labeled
    label: needs-triage
blueprint:
  start: triage
---

When an issue is opened or labeled `needs-triage` in `LesserLasagna/rust-devcontainer`:

1. Run `scripts/audit-labels --issue <number>` to verify canonical labels from
   [`.github/labels.tsv`](../../../.github/labels.tsv).
2. Classify missing `area: *` and priority (`P0`–`P3`) labels, removing
   `needs-triage` once prioritized.
3. Verify affected boundaries (`image/`, `template/`, `config/`, `scripts/`, `tests/`,
   `.github/`, `docs/`) before queuing for `feature-pipeline`.
