---
name: Feature Pipeline
description: Walks issues labeled feature-pipeline through the 5-stage rust-devcontainer blueprint.
triggers:
  - type: github_issue
    events:
      - labeled
    label: feature-pipeline
blueprint:
  start: triage
---

When an open issue receives `feature-pipeline` in `LesserLasagna/rust-devcontainer`:

1. Confirm `scripts/audit-labels --issue <number>` passes, fewer than
   `board.maxInFlight` (`3`) issues are actively in flight, and no other
   in-flight issue reserves overlapping `board.concurrency.hotspotFiles`.
2. Advance through `stage:triage -> stage:spec -> stage:implement -> stage:score
   -> stage:handoff -> stage:done` (or `stage:blocked` on an unresolved blocker).
3. Require passing PR checks (`scripts/run-pr-checks.sh`, `tests/render.sh`,
   `tests/lint-workflows.sh`, `tests/lint-dockerfiles.sh`,
   `tests/test-lsp-adapter.sh`), `Automated PR review`, CodeQL, and
   `./tests/run.sh all` when image or template behavior changes before merge.
4. Keep `.github/workflows/publish.yml`, release tags, and digest pins out of
   automated feature runs.
