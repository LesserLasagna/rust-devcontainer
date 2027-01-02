# Maintaining rust-devcontainer

This checkout builds the Rust toolchain OCI image and ships the Copier kit; it
is not a rendered Rust project (`just preflight`, `just gate`, and
`template/AGENTS.md.jinja` apply inside generated consumer projects).

## Setup and checks

Run from the repository root with Bash, Git, and Docker + Compose
([host setup](CONTRIBUTING.md#quick-maintainer-setup)).

- **Fast PR checks (no Docker):** `./scripts/run-pr-checks.sh` (ShellCheck,
  validators, `docs/reference.md`, `scripts/test-build-wiki`, offline tests).
- **Docker checks:** `tests/lint-workflows.sh`, `tests/lint-dockerfiles.sh`,
  `tests/render.sh`, `docker build -t rust-devcontainer:dev image`,
  `tests/test-lsp-adapter.sh` (or root `justfile`).
- **Kit self-test stages:** run the smallest stage, **one harness per Docker
  daemon** (fixed project/volume names); a gate `INCOMPLETE` (exit `3` in
  `template/scripts/gate`) is a failure.

  | Command | Covers |
  | --- | --- |
  | `tests/run.sh core` | Preflight, gate, and downstream Git hooks |
  | `tests/run.sh lint` | Shell, Dockerfile, workflow, JSON, and Compose lint |
  | `tests/run.sh distribution` | Copier render, update, and image-pin drift |
  | `tests/run.sh lsp` | End-to-end MCP and rust-analyzer smoke test |
  | `tests/run.sh firewall` | Opt-in egress firewall allowlist and capabilities |

## Boundaries and conventions

- **Ownership:** Edit `image/` for toolchain packaging and `template/` for
  consumer files; `copier.yml` `_skip_if_exists` lists preserved downstream files.
- **Pin parity and supply chain:** Maintain **4-way Rust parity**
  (`image/Dockerfile` `mutants` + `dev`, `template/rust-toolchain.toml`,
  `copier.yml` `msrv`) and Copier parity (`tools/copier/Dockerfile`,
  `tools/copier/requirements.txt`, `template/scripts/kit-status`), verified by
  `python3 scripts/check-image-deps.py`. Keep every `FROM` `@sha256:` pinned
  and `image/tools.lock` backed by dual-arch (`_SHA256_AMD64` + `_SHA256_ARM64`)
  checksums and the 7-day release-age rule.
- **Sandbox and hooks:** Keep `gate` and `rust-lsp` offline
  (`network_mode: none`) and read-only, with isolated Cargo homes and `:ro`
  cache mounts. Exercise `template/.githooks/` only in disposable fixtures;
  for an opt-in maintainer pre-commit hook on this checkout, run
  `git config core.hooksPath .githooks`.
- **Protected files and releases:** Leave `.github/workflows/publish.yml`,
  `.factory/readiness-report.json`, `.factory/hooks/protect-critical-files.sh`,
  and `.factory/settings.json` untouched without explicit maintainer sign-off.
  Image (`image-v*`) and kit (`v*`) tags are separate; keep pin bumps and
  publishing out of routine PRs.
- **Commits and PR handoff:** Use Conventional Commits (`fix(lsp): ...`),
  pass Markdown `gh` bodies via `--body-file` or a quoted `<<'EOF'` heredoc,
  and require `scripts/check-pr-comments --pr <number>` exit `0` before merge.
- **Multi-agent concurrency:** Up to `board.maxInFlight: 3` tasks may run in
  parallel in isolated clones/worktrees using bounded
  `PR_CHECKS_JOBS=3 ./scripts/run-pr-checks.sh`. Reserve disjoint ownership on
  hotspots (`README.md`, `scripts/run-pr-checks.sh`, `tests/test-checkers.sh`,
  `AGENTS.md`, `template/.devcontainer/compose.yaml.jinja`, `docs/reference.md`),
  serialize overlapping hotspot edits and Docker E2E runs (`tests/run.sh`), and
  put new validator suites in standalone `tests/test-*.sh` files (auto-discovered
  by `scripts/run-pr-checks.sh`) instead of extending `tests/test-checkers.sh`.

## Context pointers

- **Setup, hygiene, and PR flow:** [CONTRIBUTING.md](CONTRIBUTING.md)
- **Layout, channels, security, self-test, releases:**
  [Layout](README.md#what-each-file-does),
  [Channels](README.md#observability-feature-flags-and-rollout-channels),
  [Security](README.md#security-model), [Limits](README.md#known-limits),
  [Self-test](README.md#self-test),
  [Releasing](README.md#releasing-the-kit-maintainer)
- **Public contract & SemVer:** [docs/contract.md](docs/contract.md) (`copier.yml`, `RDC_*`, analytics)
- **Supply-chain attestations:** [docs/supply-chain.md](docs/supply-chain.md)
- **Security reporting:** [SECURITY.md](SECURITY.md)
- **Runbooks:** [PR board review](docs/runbooks/review-workflow.md),
  [release recovery](docs/runbooks/image-release-recovery.md)
- **PR review only:** [CODING_STANDARDS.md](CODING_STANDARDS.md),
  [kit-reviewer](.factory/droids/kit-reviewer.md) (skip in implementation)
- **Skills:** [release-kit](.factory/skills/release-kit/SKILL.md),
  [canonical-board](.factory/skills/canonical-board/SKILL.md),
  [kit-maintenance](.claude/skills/kit-maintenance/SKILL.md)
