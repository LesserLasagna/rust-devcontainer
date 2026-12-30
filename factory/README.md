# rust-devcontainer Open Factory Spec

This directory defines the [Open Factory Spec](https://github.com/warpdotdev/open-factory-spec)
(`schemaVersion: "0.1"`) manifest for `LesserLasagna/rust-devcontainer`, which
builds the digest-pinned Rust toolchain OCI image (`image/`) and ships the
Copier devcontainer kit (`template/`, `copier.yml`).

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

`scripts/run-pr-checks.sh` runs this check alongside ShellCheck, `AGENTS.md`
and file-size checks, `docs/reference.md` freshness, debt-marker, duplicate,
test-convention, and feature-flag (`scripts/check-feature-flags.py`) checks,
checker negative regressions (`tests/test-checkers.sh`), image
dependency/quality checks, label taxonomy tests, and wiki build tests. Locally, `just check-kit` adds
`tests/lint-workflows.sh` and `tests/render.sh`, while `just check` also runs
`tests/lint-dockerfiles.sh` (and `just check-image` covers `image/` checks and
`tests/test-lsp-adapter.sh`). On pull requests, `.github/workflows/pr-checks.yml`
runs `scripts/run-pr-checks.sh` plus separate jobs for workflow lint,
Dockerfile lint, Copier variant rendering (`tests/render.sh`), and Go LSP
adapter unit tests (`tests/test-lsp-adapter.sh`). Changes to `image/`,
`template/`, or sandbox services additionally run the relevant
`./tests/run.sh <stage|all>` self-test stage(s). When a pull request enters
**In Review** during `handoff`, if **Claude Opus** and `/lean-review` are
available, Claude Opus runs `/lean-review` and posts review comments directly
on the GitHub PR; `scripts/check-pr-comments --pr <number>` deterministically
blocks merge until all active review threads are resolved and no
`CHANGES_REQUESTED` reviews remain, while unavailability of Claude Opus or
`/lean-review` is noted without blocking required checks.

Standing repository guardrails apply to every worker and automation:

- Do not edit `.github/workflows/publish.yml`, create release tags, or trigger
  image publication during routine feature or maintenance runs.
- Bump `image/Dockerfile` and `template/rust-toolchain.toml` together, keep
  base images digest-pinned, and enforce `image/tools.lock` checksums and the
  seven-day release-age rule.
- Preserve the offline, read-only `gate` and `rust-lsp` services and their
  isolated Cargo caches, and keep opt-in observability/analytics
  (`RDC_TRACE_ID`, `RDC_METRICS_FILE`, `RDC_ERROR_REPORT_FILE`,
  `RDC_ANALYTICS_FILE`) strictly local with zero network calls.
- Declare feature flags in `config/feature-flags.json`, manage progressive
  rollout channels (`canary`, `beta`, `stable`) in `config/rollout-channels.json`
  via `scripts/promote-channel`, and keep GitHub Project #5 status synchronized
  via `scripts/sync-project-board`.

## Consumer Copier Template Scope (`with_factory`)

Downstream consumer scaffolding (such as an optional `with_factory` prompt in
`copier.yml` to generate starter `factory/` files inside consumer Rust projects)
is intentionally deferred. Keeping `factory/` repository-scoped avoids expanding
`copier.yml` prompts and ensures consumer projects rendered by `copier copy`
stay minimal and decoupled from this repository's maintainer workflow.
