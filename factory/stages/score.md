# Stage: Score

Evaluate the committed feature branch read-only against both scorers:

- [`code-quality`](../scorers/code-quality/scorer.md)
- [`spec-conformance`](../scorers/spec-conformance/scorer.md)

## Routing
- If either scorer returns `revise` or `block` (score `< 0.8`), route back to
  `implement` with concrete, file-referenced findings.
- When both scorers return `approve` (score `>= 0.8`), route to `handoff`.
