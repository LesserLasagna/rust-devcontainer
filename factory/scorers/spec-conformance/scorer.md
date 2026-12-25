---
name: Spec Conformance
description: Evaluates whether the implementation satisfies issue requirements and verification gates.
stages:
  - score
labels:
  - value: approve
    score: 1.0
    description: Every acceptance criterion, variant, and verification stage is satisfied with direct observed evidence.
  - value: revise
    score: 0.5
    description: Primary path works, but a Copier variant, negative test case, or documentation update is missing.
  - value: block
    score: 0.0
    description: Diverges from issue scope, leaves a gate INCOMPLETE, or skips required verification.
passingScore: 0.8
samplingRate: 100
---

# Rubric

Evaluate the branch against the issue description, triage/spec outputs, and
observed command results:
1. Every requirement and checklist item in the linked GitHub issue is either
   implemented or explicitly accounted for with clear rationale.
2. `tests/render.sh` confirms all Copier variants (`default`, `nolsp`,
   `firewall`) render cleanly with valid Compose configs and zero maintainer
   file leakage.
3. Changes touching `image/`, `template/`, or sandbox configs include passing
   `tests/test-lsp-adapter.sh` and targeted `./tests/run.sh <stage|all>`
   evidence with zero `INCOMPLETE` gates.
4. Related repository references (`.github/labels.tsv`, `justfile`, `AGENTS.md`,
   `docs/reference.md`) remain consistent.
