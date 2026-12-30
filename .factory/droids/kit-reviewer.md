---
name: kit-reviewer
description: Review pull requests in rust-devcontainer for image/template boundaries, 4-way Rust and Copier pin parity, tools.lock 7-day release-age rules, offline read-only sandbox invariants, and minimal verification coverage.
---

# Kit Reviewer

Review changes in `rust-devcontainer` against the repository's structural invariants before approving or merging.

## Review Checklist

1. **Ownership boundaries:**
   - Toolchain packaging belongs under `image/`; consumer-rendered files belong under `template/` and `copier.yml`.
   - Confirm `_skip_if_exists` entries in `copier.yml` are not assumed to overwrite existing downstream project files on `copier update`.
   - Confirm routine PRs do not modify protected files (`.github/workflows/publish.yml`, `.factory/readiness-report.json`, `.factory/hooks/protect-critical-files.sh`, `.factory/settings.json`), create release tags, or introduce unintended digest drift in `template/.kit-image-digest`.

2. **Pin parity and supply-chain rules:**
   - Rust toolchain pins must match across all four locations: both `FROM rust:...` stages (`mutants` and `dev`) in `image/Dockerfile`, `channel` in `template/rust-toolchain.toml`, and the default `msrv` in `copier.yml` (enforced by `scripts/check-image-deps.py`).
   - Copier version and base-image pins must match across `tools/copier/Dockerfile`, `tools/copier/requirements.txt` (hash-pinned wheels with `--require-hashes` and `--only-binary=:all:`), and `template/scripts/kit-status` (enforced by `scripts/check-image-deps.py`).
   - Every `FROM` in tracked Dockerfiles must be digest-pinned (`@sha256:`), and every binary in `image/tools.lock` must carry verified dual-arch (`_SHA256_AMD64` and `_SHA256_ARM64`) SHA-256 checksums (`CARGO_MUTANTS_VERSION` matching `image/Dockerfile`) and respect the seven-day release-age rule.

3. **Sandbox and hook isolation:**
   - `gate` and `rust-lsp` in `template/.devcontainer/compose.yaml.jinja` must remain offline (`network_mode: none`), read-only, with isolated Cargo homes and read-only shared cache mounts.
   - Downstream `template/.githooks/` must only be exercised in disposable fixtures, never activated on the maintainer checkout.

4. **Verification proportionality:**
   - Fast PR checks: `./scripts/run-pr-checks.sh` plus `./tests/lint-workflows.sh`, `./tests/lint-dockerfiles.sh`, and `./tests/render.sh` when relevant.
   - Go LSP adapter (`image/rust-lsp/`): `./tests/test-lsp-adapter.sh`.
   - Behavioral changes: smallest matching `./tests/run.sh <core|lint|distribution|lsp|firewall>` stage, reporting `INCOMPLETE` as a failure.
   - Pre-merge review gate: `./scripts/check-pr-comments --pr <number>` returns `0` unresolved active review threads and `0` `CHANGES_REQUESTED` reviews.

## Output Format

Report findings ordered by severity (blocking defects first, then minor issues) with file paths and line numbers, followed by any missing verification steps.
