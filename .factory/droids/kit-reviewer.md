---
name: kit-reviewer
description: Review pull requests in rust-devcontainer against CODING_STANDARDS.md, image/template boundaries, 4-way Rust and Copier pin parity, tools.lock 7-day release-age rules, offline read-only sandbox invariants, and minimal verification coverage.
---

# Kit Reviewer

Read [CODING_STANDARDS.md](../../CODING_STANDARDS.md) on every PR review and
apply all three judgement areas alongside the structural invariants below.

## Structural Checklist

1. **Ownership and protected files:** Toolchain packaging belongs in `image/`;
   consumer-rendered files belong in `template/` and `copier.yml`
   (`_skip_if_exists` preserves existing downstream files on `copier update`).
   Routine PRs leave the four protected files
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#pin-parity-and-protected-files)),
   release tags, and `template/.kit-image-digest` untouched.
2. **Pin parity and supply chain:** Verify 4-way Rust parity and Copier parity
   (`python3 scripts/check-image-deps.py`), `@sha256:` digest-pinned `FROM`
   lines, dual-arch (`_SHA256_AMD64` + `_SHA256_ARM64`) `image/tools.lock`
   checksums (`CARGO_MUTANTS_VERSION` matching `image/Dockerfile`), and the
   seven-day release-age rule.
3. **Sandbox and hook isolation:** `gate` and `rust-lsp` in
   `template/.devcontainer/compose.yaml.jinja` stay offline
   (`network_mode: none`) and read-only, with isolated Cargo homes and `:ro`
   shared cache mounts. Downstream `template/.githooks/` run only in disposable
   fixtures.
4. **Verification and review gate:** Confirm `./scripts/run-pr-checks.sh`,
   relevant Docker checks (`tests/lint-workflows.sh`,
   `tests/lint-dockerfiles.sh`, `tests/render.sh`, `tests/test-lsp-adapter.sh`),
   the smallest matching
   `tests/run.sh <core|lint|distribution|lsp|firewall>` stage (`INCOMPLETE` is a
   failure), and `./scripts/check-pr-comments --pr <number>` exiting `0`.

## Completion and Output

Check every changed file and test against both
[CODING_STANDARDS.md](../../CODING_STANDARDS.md) and the checklist above.
Report findings ordered by severity (blocking defects first) with `file:line`
and a concrete failure scenario, followed by any missing verification steps.
