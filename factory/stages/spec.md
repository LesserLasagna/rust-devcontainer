# Stage: Spec

Turn the triage assessment into a concise, verifiable implementation plan.

## Outputs
- Concrete file-ownership list respecting repository boundaries (`image/` vs
  `template/` vs maintainer tooling) and flagging any
  `board.concurrency.hotspotFiles` entries so concurrent tasks stay disjoint.
- Explicit invariants to preserve (offline read-only `gate` and `rust-lsp`,
  digest-pinned images, SHA-pinned Actions, zero leakage of maintainer files
  into Copier output).
- Exact test and lint commands covering positive, negative, and edge cases.

Advance to `implement` only after `gates.scope_approved` returns `approved`.
