---
name: Code Quality and Maintainer Hygiene
description: Evaluates whether changes follow rust-devcontainer coding, security, and linting standards.
stages:
  - score
labels:
  - value: approve
    score: 1.0
    description: Diff is scoped, passes all fast checks and linters, preserves security invariants, and uses Conventional Commits.
  - value: revise
    score: 0.5
    description: Core behavior works but has lint suppressions, duplicated code, missing docs, or weak edge-case tests.
  - value: block
    score: 0.0
    description: Fails checks, weakens sandbox/pinning guardrails, edits publish.yml unrequested, or introduces secrets/unlinked debt.
passingScore: 0.8
samplingRate: 100
---

# Rubric

Evaluate the branch diff read-only as a maintainer of `rust-devcontainer`:
1. Scope is minimal and respects `image/` vs `template/` vs maintainer boundaries.
2. `scripts/run-pr-checks.sh` passes cleanly: ShellCheck (`-x`),
   `check-shell-patterns.py`, `AGENTS.md` and doc link/command checks,
   file-size limits, `docs/reference.md` parity, zero unlinked debt markers,
   zero code duplicates, test naming conventions, image dependency/quality
   checks, label tests, and `check-factory-spec.py`, while adhering to
   [`CODING_STANDARDS.md`](../../../CODING_STANDARDS.md).
3. `tests/lint-workflows.sh` and `tests/lint-dockerfiles.sh` pass with zero
   warnings; GitHub Actions remain SHA-pinned with minimal permissions and base
   images remain digest-pinned.
4. Offline, read-only `gate` and `rust-lsp` invariants and release guardrails
   (`.github/workflows/publish.yml`, tags, pins) remain intact.
