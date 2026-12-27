---
name: kit-maintenance
description: Maintain rust-devcontainer when changing image/ toolchain pins or the Go LSP adapter, editing template/ or copier.yml, updating maintainer CI or hooks, or selecting tests/run.sh verification stages.
---

# Kit Maintenance

Follow these four steps in order when changing this repository. Each step complements `AGENTS.md` with maintainer invariants and check selection.

## 1. Classify the change surface

Map every planned edit to its ownership boundary before modifying files:

- **Toolchain image (`image/`):** base images, `image/tools.lock`, `image/install-tools.sh`, and the Go MCP adapter under `image/rust-lsp/`.
- **Consumer template (`template/` and `copier.yml`):** files rendered into downstream projects via `_subdirectory: template`. Check `_skip_if_exists` in `copier.yml` before editing a template file: listed files are copied once and never overwritten by `copier update`, while all other `template/` files are kit-owned and three-way merged on update.
- **Maintainer tooling (`.github/`, `scripts/`, `tests/`, `.githooks/`, `.claude/skills/`):** repository-only automation and docs that do not render into consumer projects. Keep routine changes out of `.github/workflows/publish.yml` and release tags (follow `scripts/release` and `README.md#releasing-the-kit-maintainer` only for intentional releases).

## 2. Verify pin and sandbox invariants

Confirm every invariant touched by your surface before running tests:

- **Rust version alignment:** bump both `FROM rust:...` stages (`AS mutants` and `AS dev`) in `image/Dockerfile`, `channel` in `template/rust-toolchain.toml`, and the default `msrv` in `copier.yml` together.
- **Immutable pins and release age:** keep every `FROM` line in `image/Dockerfile` pinned by `@sha256:` digest, and keep every binary entry in `image/tools.lock` backed by a verified upstream SHA-256 checksum and the seven-day release-age rule.
- **Offline read-only isolation:** preserve `--network none` / `network_mode: none`, read-only root filesystems, isolated Cargo homes, and read-only shared cache mounts for the `gate` and `rust-lsp` services in `template/.devcontainer/compose.yaml.jinja`.
- **Hook separation:** keep `template/.githooks/` off this checkout's `core.hooksPath` (exercise downstream hooks only in disposable rendered fixtures). Use `.githooks/pre-commit` only as an opt-in maintainer hook (`git config core.hooksPath .githooks`).

## 3. Run the smallest sufficient verification

Start with fast host checks, then run only the container stages that cover your change:

1. **Fast host and PR checks** (always run relevant ones first, no toolchain image build needed):
   - Full fast PR suite: `scripts/run-pr-checks.sh` (or `just check` to also run workflow, Dockerfile, and Copier render checks).
   - Shell scripts touched: `shellcheck -x` over changed scripts (or all tracked shell scripts).
   - `AGENTS.md` or referenced scripts touched: `python3 scripts/check-agents.py`.
   - Any tracked/staged file changes: `python3 scripts/check-large-files.py`.
   - Workflows under `.github/workflows/` or `template/.github/workflows/`: `tests/lint-workflows.sh`.
   - Any tracked Dockerfile (`image/Dockerfile`, `tools/copier/Dockerfile`, `.devcontainer/Dockerfile`, `template/.devcontainer/{% if with_firewall %}firewall{% endif %}/Dockerfile`) or `template/.hadolint.yaml`: `tests/lint-dockerfiles.sh`.
   - `template/` or `copier.yml` changes: `tests/render.sh`.
2. **Go LSP adapter changes (`image/rust-lsp/`):** run `tests/test-lsp-adapter.sh` (or `docker build --target lsp-adapter image`) to verify `image/rust-lsp/compatibility.patch` applies cleanly and `image/rust-lsp/transport_test.go` passes its `-count=100` regression run without building the full Rust image.
3. **Full harness stages (`tests/run.sh`):** run one harness invocation at a time per Docker daemon (fixed project and volume names), choosing only the stages covering the change:
   - `tests/run.sh core` — preflight, `just gate`, and downstream Git hooks
   - `tests/run.sh lint` — ShellCheck, Hadolint, Actionlint, JSON, and rendered Compose validation
   - `tests/run.sh distribution` — Copier render, `_skip_if_exists`, `copier update`, and image-pin drift
   - `tests/run.sh lsp` — end-to-end `scripts/check-rust-lsp` over MCP
   - `tests/run.sh firewall` — opt-in firewall allowlist and capability checks

## 4. Completion criteria

Work is ready to report or merge only when all of the following hold:

- Every check matching the touched surface ran after the final edit and exited `0` (a gate status of `INCOMPLETE`, exit `3` in `template/scripts/gate`, is a failure).
- Every file path, stage name, and command cited in modified docs, workflows, or skills exists in the repository and matches current behavior.
- No unintended image-pin drift, tag creation, or `.github/workflows/publish.yml` edits were introduced.
