# rust-devcontainer Open Factory Spec

This directory defines the [Open Factory Spec](https://github.com/warpdotdev/open-factory-spec)
(`schemaVersion: "0.1"`) manifest for `LesserLasagna/rust-devcontainer`, which
builds the digest-pinned multi-arch Rust toolchain OCI image (`image/`) and
ships the Copier devcontainer kit (`template/`, `copier.yml`).

## Layout

- [factory.yaml](factory.yaml) — Root manifest, repository scope, runner
  defaults, 5-stage blueprint (`triage -> spec -> implement -> score -> handoff`),
  and label-driven board mapping aligned with [`.github/labels.tsv`](../.github/labels.tsv).
- [runners/maintainer-docker.yaml](runners/maintainer-docker.yaml) — Maintainer
  runner environment matching [`.devcontainer/Dockerfile`](../.devcontainer/Dockerfile)
  with Docker Engine and Compose plugin access (no host Rust or Copier install required).
- `workers/` — Role contracts (`foreman`, `architect`, `implementer`, `reviewer`)
  scoped to `image/`, `template/`, `copier.yml`, `config/`, `scripts/`, `tests/`, and `.github/`.
- `stages/` — Stage prompt contracts (`triage`, `spec`, `implement`, `score`, `handoff`)
  mapped to `stage:*` labels.
- `scorers/` — Evaluation rubrics (`code-quality`, `spec-conformance`) with a
  `0.8` passing bar.
- `automations/` — Declarative GitHub issue triggers (`issue-triage`,
  `feature-pipeline`) aligned with `scripts/audit-labels`.

## Verification and Guardrails

Validate the manifest and all cross-file/label references offline with:

```sh
python3 scripts/check-factory-spec.py
```

`scripts/run-pr-checks.sh` runs this check in parallel alongside chunked
ShellCheck, `scripts/check-shell-patterns.py`, `AGENTS.md` and Markdown
link/command checks, file-size checks, `docs/reference.md` freshness,
debt-marker, duplicate, test-convention, feature-flag
(`scripts/check-feature-flags.py`), and image dependency/quality checks,
deterministic wiki build tests (`scripts/test-build-wiki`), and all offline
`tests/test-*.sh` suites (contract, supply-chain, observability, analytics,
feature flags, progressive rollout, factory hooks, labels, project sync,
workspace DX, release scripts, PR comments, and checker negative regressions).
Locally, `just check-kit` delegates directly to `scripts/run-pr-checks.sh` and
adds `tests/lint-workflows.sh` and `tests/render.sh`, while `just check` runs
`just check-kit` plus `tests/lint-dockerfiles.sh` (and `just check-image`
covers `image/` checks and `tests/test-lsp-adapter.sh`). On pull requests,
`.github/workflows/pr-checks.yml` runs `scripts/run-pr-checks.sh` plus separate
jobs for workflow lint, Dockerfile lint, Copier variant rendering
(`tests/render.sh`), and Go LSP adapter unit tests
(`tests/test-lsp-adapter.sh`). Changes to `image/`, `template/`, or sandbox
services additionally run the relevant `./tests/run.sh <stage|all>` self-test
stage(s). When a pull request enters **In Review** during `handoff`, if
**Claude Opus** and `/lean-review` are available, Claude Opus runs
`/lean-review` and posts review comments directly on the GitHub PR; before
merge, the reviewer/handoff CLI gate `scripts/check-pr-comments --pr <number>`
(invoked by maintainers or handoff agents rather than as a GitHub Actions
required check) verifies that 0 unresolved active review threads and 0
`CHANGES_REQUESTED` reviews remain, while unavailability of Claude Opus or
`/lean-review` is noted without blocking required checks.

Standing repository guardrails apply to every worker and automation:

- Do not edit protected files (`.github/workflows/publish.yml`,
  `.factory/readiness-report.json`, `.factory/hooks/protect-critical-files.sh`,
  `.factory/settings.json`), create release tags, or trigger image publication
  during routine feature or maintenance runs.
- Keep **4-way Rust toolchain pin parity** across `image/Dockerfile`
  (`AS mutants` and `AS dev`), `template/rust-toolchain.toml` (`channel`), and
  `copier.yml` (default `msrv`) — along with Copier pin parity across
  `tools/copier/Dockerfile`, `tools/copier/requirements.txt`, and
  `template/scripts/kit-status` — verified by
  `python3 scripts/check-image-deps.py`. Keep base images digest-pinned and
  enforce dual-arch (`_SHA256_AMD64` and `_SHA256_ARM64`) `image/tools.lock`
  checksums and the seven-day release-age rule.
- Preserve the offline, read-only `gate` and `rust-lsp` services and their
  isolated Cargo caches, and keep opt-in observability/analytics strictly local
  with zero network calls: shell CLIs sourcing `scripts/lib/log.sh` /
  `scripts/lib/analytics.sh` (`release`, `install-into`, `promote-channel`,
  `rollback-pin`) use `RDC_TRACE_ID`, `RDC_LOG_FORMAT`, `RDC_METRICS_FILE`,
  `RDC_ERROR_REPORT_FILE`, and `RDC_ANALYTICS_FILE`, while the Go `rust-lsp`
  adapter uses `RDC_TRACE_ID`, `RDC_LSP_METRICS_FILE`,
  `RDC_LSP_ERROR_REPORT_FILE`, and `RDC_LSP_ANALYTICS_FILE`.
- Declare feature flags in `config/feature-flags.json`, manage progressive
  rollout channels (`canary`, `beta`, `stable`) in `config/rollout-channels.json`
  via `scripts/promote-channel`, and keep GitHub Project #5 status synchronized
  via `scripts/sync-project-board`.

## Concurrency and File Ownership

`factory/factory.yaml` allows up to `board.maxInFlight: 3` concurrent issues
under a lightweight per-task file-ownership contract (chosen over heavier
external proposal frameworks to stay aligned with the existing `spec` stage):

- **Workspace & CPU hygiene:** Each concurrent worker uses its own isolated
  clone or worktree and bounds parallel local checks with
  `PR_CHECKS_JOBS=3 ./scripts/run-pr-checks.sh`.
- **Hotspot reservation:** `board.concurrency.hotspotFiles` lists shared
  merge-conflict hotspots (`README.md`, `scripts/run-pr-checks.sh`,
  `tests/test-checkers.sh`, `AGENTS.md`,
  `template/.devcontainer/compose.yaml.jinja`, and generated
  `docs/reference.md`). At most one in-flight task may reserve any hotspot
  file at a time; overlapping hotspot edits serialize.
- **Exclusive Docker E2E:** Only one `./tests/run.sh` harness runs at a time
  per Docker daemon (`board.concurrency.exclusiveDockerHarness: true`).
- **Modular validator tests:** `scripts/run-pr-checks.sh` auto-discovers
  every `tests/test-*.sh` script (except `tests/test-lsp-adapter.sh`;
  `scripts/check-test-conventions.py` enforces the executable bit).
  Add new validator test suites as standalone `tests/test-<validator>.sh`
  files (for example `tests/test-factory-spec.sh`) rather than appending to
  `tests/test-checkers.sh`, eliminating contention on both files.
- **Review bar:** Reviewers evaluate diffs against
  [`CODING_STANDARDS.md`](../CODING_STANDARDS.md) alongside automated checks.

## Consumer Copier Template Scope (`with_factory`)

Downstream consumer scaffolding (such as an optional `with_factory` prompt in
`copier.yml` to generate starter `factory/` files inside consumer Rust projects)
is intentionally deferred. Keeping `factory/` repository-scoped avoids expanding
`copier.yml` prompts and ensures consumer projects rendered by `copier copy`
stay minimal and decoupled from this repository's maintainer workflow.
