# Contributing to rust-devcontainer

Thank you for contributing to `rust-devcontainer`. This repository builds the
digest-pinned Rust toolchain OCI image (`image/`) and ships the Copier
devcontainer kit (`template/`, `copier.yml`). It is **not** a rendered Rust
project: downstream commands such as `just preflight` and `just gate` apply
inside generated consumer projects, while the root `justfile` and `scripts/`
run maintainer tasks on this checkout.

For terse agent and maintainer operational rules, see [AGENTS.md](AGENTS.md).
For generated inventories of Copier options, pinned digests, `image/tools.lock`
checksums, and CI jobs, see [docs/reference.md](docs/reference.md).
All participation in this repository is governed by our
[Code of Conduct](CODE_OF_CONDUCT.md).

## Repository layout and boundaries

Keep changes inside the right boundary so the image, rendered consumer kit,
and maintainer tooling stay cleanly decoupled:

| Path | Ownership & boundary |
| --- | --- |
| `image/` | Toolchain OCI image (`Dockerfile`, `tools.lock`, `install-tools.sh`) and the patched Go `rust-analyzer` MCP adapter (`image/rust-lsp/`). Never contains the Copier template. |
| `template/`, `copier.yml` | Consumer project files rendered by Copier. `copier.yml` defines prompts and `_skip_if_exists` (project-owned files never overwritten by `copier update`). Preserve the offline, read-only `gate` and `rust-lsp` services and their isolated Cargo homes. |
| `scripts/` | Repository maintainer CLIs, validators, doc/wiki generators, and release/rollout tools. Not rendered into consumer projects. |
| `tests/` | Fast host tests (`tests/test-*.sh`), Docker-backed render/lint/LSP checks, the containerized self-test harness (`tests/run.sh`), and the disposable `tests/sample-crate/` fixture. |

See [What each file does](README.md#what-each-file-does) for the full layout,
including `config/`, `docs/`, `factory/`, and `tools/copier/`.

### Pin parity and protected files

- **4-way Rust version parity:** Keep the Rust version aligned across
  `image/Dockerfile` (`AS mutants` and `AS dev`),
  `template/rust-toolchain.toml`, and the default `msrv` in `copier.yml`
  (verified by `python3 scripts/check-image-deps.py`).
- **Digest pinning and release age:** Pin every container base/linter image by
  `sha256` digest and record downloaded binaries with `AMD64` + `ARM64` SHA-256
  checksums in `image/tools.lock`, observing the seven-day release-age rule.
- **Protected files:** Do **not** edit `.github/workflows/publish.yml`,
  `.factory/readiness-report.json`, `.factory/hooks/protect-critical-files.sh`,
  or `.factory/settings.json` (and do not push `image-v*` release tags)
  during routine development without explicit maintainer authorization. A
  Factory agent `PreToolUse` hook (`.factory/hooks/protect-critical-files.sh`,
  registered in `.factory/settings.json`) blocks agent `Edit`/`Create`/`Write`
  tool calls on those four paths unless `RDC_ALLOW_PROTECTED_EDIT=1` is explicitly
  set; it does not block human editor edits or direct shell/Git commands.
  For intentional releases, follow the
  [maintainer release workflow](README.md#releasing-the-kit-maintainer).

## Quick maintainer setup

Run commands from the repository root.

1. **Check host tools (non-destructive dry run):**

   ```sh
   ./scripts/bootstrap-maintainer-host --dry-run
   ```

   This checks the required host tools for fast PR checks (`git`, `python3`,
   `shellcheck`, `jq`, `rg`, `just`, `gh`, `go`) and prints advisory status for
   `docker` and `gh auth`. On Debian/Ubuntu hosts, pass `--apply` to install
   missing `apt` packages, or `--apply --verify` to also run
   `./scripts/run-pr-checks.sh` and `python3 scripts/check-release-health.py`.
   A lightweight maintainer dev container also exists under `.devcontainer/`
   (distinct from `template/.devcontainer/`), preinstalled with `bash`, `curl`,
   `docker-ce-cli` + `docker-compose-plugin`, `gh`, `git`, `jq`, pinned
   `just`, `python3`, `ripgrep` (`rg`), and `shellcheck` (with a scoped
   `/usr/local/sbin/sync-docker-gid` helper for `/var/run/docker.sock`) to run
   `./scripts/run-pr-checks.sh` and non-Docker `just` recipes (`just docs`,
   `just docs-check`, `just wiki`, `just health`) directly; it omits host `go`
   and unrestricted `sudo`. Because `.devcontainer/` mounts the host
   `/var/run/docker.sock` while the checkout lives at `/workspace` inside the
   container, Docker-backed checks that bind-mount container-local paths
   (`tests/lint-workflows.sh`, `tests/lint-dockerfiles.sh`, `tests/render.sh`,
   `just check-kit`, `just check`, `tests/run.sh`) must still run on the host.

2. **Enable the optional maintainer pre-commit hook:**

   ```sh
   git config core.hooksPath .githooks
   ```

   This runs fast repo validators and `shellcheck` on staged shell scripts. It
   is separate from downstream `template/.githooks/` — never activate
   `template/.githooks/` on this checkout; test downstream hooks inside the
   disposable fixture via `./tests/run.sh core`.

3. **Docker requirement:**
   Fast host PR checks (`./scripts/run-pr-checks.sh`) require no Docker daemon.
   A running Docker Engine with the Compose plugin (`docker version`,
   `docker compose version`) is required for Copier render checks, workflow and
   Dockerfile lint containers, Go LSP adapter unit tests, local image builds
   (`docker build -t rust-devcontainer:dev image`), and all `./tests/run.sh`
   self-test stages. Docker supplies Copier and the Rust toolchain; no host
   Rust or Copier installation is required. First builds require network access
   for base images and pinned dependencies.

## Running checks locally

### Fast PR checks (host, no Docker)

Run before opening or updating any pull request:

```sh
./scripts/run-pr-checks.sh
```

This runs ShellCheck across all tracked shell scripts, `AGENTS.md` link/command
checks, the 1 MiB tracked file-size check, `docs/reference.md` freshness
(`python3 scripts/generate-docs.py --check`), debt-marker, duplicate-code, and
test-convention validators, image dependency/quality checks, feature-flag and
Open Factory Spec checks, contract/observability/supply-chain/PR-comment tests,
and deterministic Wiki build tests (`./scripts/test-build-wiki`).

If you change `copier.yml`, a Dockerfile, `image/tools.lock`,
`.github/workflows/pr-checks.yml`, or `tests/run.sh`, regenerate
`docs/reference.md` with `python3 scripts/generate-docs.py` (or `just docs`).

### Docker-backed PR checks (no full toolchain build)

Run the relevant checks matching the surfaces you changed (also available via
`just check`, `just check-kit`, and `just check-image`):

- `./tests/render.sh` — Copier render smoke across `default`, `nolsp`, and
  `firewall` variants.
- `./tests/lint-workflows.sh` — `actionlint` over `.github/workflows/` and
  `template/.github/workflows/`.
- `./tests/lint-dockerfiles.sh` — `hadolint` over all repository Dockerfiles.
- `./tests/test-lsp-adapter.sh` — Offline `go vet`, repeated unit tests for
  flake detection, and patched-function coverage checks for `image/rust-lsp/`.

### Targeted kit self-test stages (`./tests/run.sh`)

When changing `image/`, `template/`, hooks, sandbox services, or Copier
distribution behavior, run the smallest relevant stage (see
[Self-test](README.md#self-test) for details):

| Command | Proves |
| --- | --- |
| `./tests/run.sh core` | Preflight, `just gate` pass/fail/`INCOMPLETE` behavior, and downstream Git hooks |
| `./tests/run.sh lint` | ShellCheck, Hadolint, Actionlint, JSON, and rendered Compose validity |
| `./tests/run.sh distribution` | `copier copy`, `_skip_if_exists`, `copier update`, `kit-drift`, and `kit-status` |
| `./tests/run.sh lsp` | End-to-end `template/scripts/check-rust-lsp` smoke test over real MCP |
| `./tests/run.sh firewall` | Opt-in egress firewall allowlist and deny behavior |
| `./tests/run.sh all` | All five stages end to end |

Run **one** `./tests/run.sh` harness invocation at a time per Docker daemon: it
uses fixed Compose project and volume names. In your PR verification notes,
report what ran and whether it passed; a gate exit of `3` (`INCOMPLETE`) is
never green.

## Commit, PR, and review conventions

### Conventional Commits

Use [Conventional Commits](https://www.conventionalcommits.org/) for commit
subjects and pull request titles, for example `feat(template): …`,
`fix(lsp): …`, `docs: …`, or `chore(ci): …`. Automated PR labeling
(`.github/workflows/pr-review.yml` / `scripts/pr-labels.py`) infers `type:*`
and `breaking` labels from the PR title and `area:*` labels from changed paths.

### Code hygiene and test naming

- **Linked debt markers:** Every `TODO`, `FIXME`, `HACK`, or `XXX` marker in
  tracked code, script, or config files must link to a GitHub issue, e.g.
  `TODO(#123)` or a full issue URL (`python3 scripts/check-debt-markers.py`).
- **Test naming conventions** (enforced by
  `python3 scripts/check-test-conventions.py`):
  - Regular files directly under `tests/`: every regular file directly under
    `tests/` (not only shell tests) must be executable (`os.X_OK`) and match
    `tests/<kebab-case>.sh` (`^[a-z][a-z0-9-]*\.sh$`).
  - Rust tests under `tests/sample-crate/`: `snake_case` `#[test]` functions.
  - Go tests under `image/`: any `.go` file whose stem contains `test` or that
    declares a top-level function taking `*testing.T` must be named
    `<snake_case>_test.go`, and every top-level function taking `*testing.T`
    must match `^Test[A-Z][A-Za-z0-9_]*$`.
- **File size and duplication:** Keep tracked files within 1 MiB
  (`python3 scripts/check-large-files.py`) and avoid duplicated code blocks
  (`python3 scripts/check-duplicates.py`).

### Pull requests and review flow

1. **Open a ready PR targeting `main`** using
   [`.github/pull_request_template.md`](.github/pull_request_template.md).
   Include:
   - **What changed and why?** Link the tracked issue (e.g., `Closes #123`).
   - **Verification:** Exact checks run, observed outcomes, and any skipped
     checks with the reason.
   - **Release impact:** Note any image release, kit release, or pin update
     needed, or write `None`.
2. **Wait for GitHub Actions CI checks** to pass on the final head commit:
   - `PR checks` (`ShellCheck and maintainer guide`, `Copier render smoke`,
     `GitHub workflow lint`, `Dockerfile lint`, `Image LSP unit tests`)
   - `Automated PR review` (runs on same-repository branches only; skipped on
     fork PRs)
   - `CodeQL`
3. **Complete In Review pass and resolve comments:** When a PR enters
   **In Review**, if Claude Opus and `/lean-review` are available in the
   environment, run `/lean-review` to post review comments directly on the
   GitHub PR (see [factory/stages/handoff.md](factory/stages/handoff.md); if
   unavailable, note it without blocking required checks). Address valid
   findings from human or automated reviewers, resolve addressed review
   threads, and verify a clean review state before merging:

   ```sh
   ./scripts/check-pr-comments --pr <number>
   ```

   This exits `0` only when `0` unresolved active review threads and `0`
   `CHANGES_REQUESTED` reviews remain.

   For reviewing a batch of PRs from the project board, see the
   [review workflow runbook](docs/runbooks/review-workflow.md) and the
   review-only [CODING_STANDARDS.md](CODING_STANDARDS.md).
4. **Squash-merge policy:** Once all required checks pass and
   `./scripts/check-pr-comments --pr <number>` succeeds, squash-merge and
   delete the feature branch (`gh pr merge <number> --squash --delete-branch`).

## Reporting issues, security, and contract policy

- **Bug reports and feature proposals:** Use the issue templates in
  [`.github/ISSUE_TEMPLATE/bug_report.yml`](.github/ISSUE_TEMPLATE/bug_report.yml)
  and
  [`.github/ISSUE_TEMPLATE/feature_request.yml`](.github/ISSUE_TEMPLATE/feature_request.yml).
  Include the Copier kit version (`_commit` in `.copier-answers.yml`) and the
  Rust toolchain image tag or digest when reporting bugs. Never paste secrets,
  tokens, or private project details into public issues or pull requests.
- **Code of conduct:** All community interactions follow
  [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). Report unacceptable behavior to
  `github@lesserlasagna.com`.
- **Security and supply chain:** Report suspected security vulnerabilities
  privately following [SECURITY.md](SECURITY.md) (do not open public issues or
  pull requests for vulnerabilities). Review the
  [Security model](README.md#security-model),
  [Known limits](README.md#known-limits), and
  [docs/supply-chain.md](docs/supply-chain.md) (digest pinning, seven-day
  release-age rule, `image/tools.lock` SHA-256 verification, and OCI
  provenance/SBOM verification via `./scripts/verify-image-attestation`).
- **Public contract and compatibility:** Changes to `copier.yml` options,
  `_skip_if_exists`, `RDC_*` environment variables, or the local opt-in
  analytics JSONL schema must follow the frozen v1.0.0+ compatibility and
  deprecation policy in [docs/contract.md](docs/contract.md) (checked by
  `./tests/test-contract.sh`).
