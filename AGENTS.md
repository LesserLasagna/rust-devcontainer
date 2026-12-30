# Maintaining rust-devcontainer

This checkout builds the Rust toolchain image and ships the Copier kit. It is
not a generated Rust project: `just preflight`, `just gate`, and
`template/AGENTS.md.jinja` apply after rendering the kit into a project.

## Setup and checks

Run the commands below from the repository root. Use Bash, Git, and a running
Docker Engine with the Compose plugin (`docker version`, `docker compose version`).
Docker supplies Copier and the Rust tools (no host Rust or Copier install is
needed); fast host PR checks use local CLI utilities checked or installed by
`scripts/bootstrap-maintainer-host` (or run inside `.devcontainer/`).
First builds need network access for base images and pinned dependencies.

- Host bootstrap: `scripts/bootstrap-maintainer-host` checks required host
  maintainer tools (`git`, `python3`, `shellcheck`, `jq`, `rg`, `just`, `gh`,
  `go`) in dry-run mode by default; `--apply` installs missing apt packages,
  and `--apply --verify` also runs `./scripts/run-pr-checks.sh` and
  `python3 scripts/check-release-health.py` (in dry-run mode `--verify` only
  prints those verification commands).
- Shell edits: `shellcheck -x image/install-tools.sh scripts/install-into scripts/release tests/run.sh`
  is a quick host check if ShellCheck is installed. Include any other changed
  shell files in the check.
- Fast PR checks: run `./scripts/run-pr-checks.sh` locally without Docker or
  building the toolchain image (runs chunked ShellCheck, all Python validators
  including `check-image-deps.py`, `check-image-quality.py`, `check-agents.py`,
  `check-factory-spec.py`, `check-feature-flags.py`, `generate-docs.py --check`,
  `scripts/test-build-wiki`, and all offline `tests/test-<suite>.sh` suites in
  parallel). Add Docker-backed checks (`tests/lint-workflows.sh`,
  `tests/lint-dockerfiles.sh`, `tests/render.sh`) as needed, or use the root
  `justfile`: `just check-kit` delegates to `scripts/run-pr-checks.sh` plus
  `tests/lint-workflows.sh` and `tests/render.sh`, `just check` adds
  `tests/lint-dockerfiles.sh`, and `just docs-check` checks `docs/reference.md`
  freshness (`just docs` regenerates it). `.devcontainer/` provides a
  maintainer dev container with Docker CLI/Compose, pinned `just`, `gh`, `rg`,
  `jq`, `python3`, and `shellcheck` for fast checks (`./scripts/run-pr-checks.sh`)
  and non-Docker `just` recipes (run Docker-backed bind-mount checks such as
  `tests/lint-workflows.sh`, `tests/lint-dockerfiles.sh`, `tests/render.sh`,
  `just check-kit`, `just check`, and `tests/run.sh` on the host). For an
  opt-in maintainer pre-commit hook
  on this checkout (distinct from downstream `template/.githooks`), run
  `git config core.hooksPath .githooks`.
- Toolchain or image changes: `docker build -t rust-devcontainer:dev image`
  builds locally without publishing. Run `tests/test-lsp-adapter.sh` for fast
  LSP adapter unit tests (`-race` + coverage/timing metrics), and
  `scripts/profile-lsp-adapter.sh` for CPU/memory `pprof` profiles.
- Choose the smallest relevant kit self-test:

  | Command | Use for |
  | --- | --- |
  | `tests/run.sh core` | Preflight, gate, or Git hook behavior |
  | `tests/run.sh lint` | Shell, Dockerfile, workflow, JSON, or rendered Compose lint |
  | `tests/run.sh distribution` | Copier rendering, update, or image-pin drift |
  | `tests/run.sh lsp` | End-to-end MCP and rust-analyzer behavior |
  | `tests/run.sh firewall` | Opt-in firewall behavior |

The harness builds the image and renders the kit into a disposable copy of
`tests/sample-crate/`. Run one harness at a time per Docker daemon: it uses
fixed container project and volume names. See [Self-test](README.md#self-test)
for what each stage proves. Report what ran and whether it passed; a gate
reported as `INCOMPLETE` did not pass.

## Boundaries and conventions

- Edit toolchain packaging under `image/`; edit generated project files under
  `template/`. `copier.yml` defines what rendering preserves in consumer
  projects. See [What each file does](README.md#what-each-file-does) and
  [CONTRIBUTING.md](CONTRIBUTING.md).
- Keep **4-way Rust toolchain pin parity** across `image/Dockerfile`
  (`AS mutants` and `AS dev`), `template/rust-toolchain.toml` (`channel`), and
  `copier.yml` (default `msrv`), and keep Copier pin parity across
  `tools/copier/Dockerfile`, `tools/copier/requirements.txt` (hash-pinned
  wheels), and `template/scripts/kit-status`, all verified by
  `python3 scripts/check-image-deps.py`. Keep base images digest-pinned and
  follow `image/tools.lock` for binary versions, dual-arch (`_SHA256_AMD64` and
  `_SHA256_ARM64`) verified checksums, and the seven-day release-age rule.
- Preserve the offline, read-only `gate` and `rust-lsp` services, including
  their isolated Cargo homes and read-only shared cache mounts. On the host,
  `template/scripts/in-container` skips `cargo fetch --locked` (printing a
  stderr hint) when the cache stamp matches both the `Cargo.lock` SHA-256 and
  the resolved image (reference and local image ID, plus volume name and
  `CreatedAt` for named volumes); `--force-fetch` forces a refresh, while
  `PREFLIGHT_NO_FETCH=1` silently skips the host-side fetch for every
  `template/scripts/in-container` call (including `template/.githooks/` hooks)
  unless `--force-fetch` is passed.
  Review [Security model](README.md#security-model),
  [Known limits](README.md#known-limits),
  [docs/supply-chain.md](docs/supply-chain.md), and [SECURITY.md](SECURITY.md)
  before changing sandbox or host-executed files.
- Match the repository's Conventional Commit subjects, such as
  `fix(lsp): …`. Exercise hooks in the disposable fixture, not by activating
  downstream hooks on this checkout. Before merging a PR, run
  `scripts/check-pr-comments --pr <number>` to verify 0 unresolved active
  review threads and 0 `CHANGES_REQUESTED` reviews remain.
- Link every code or script debt marker (`TODO`, `FIXME`, `HACK`, `XXX`) to a
  GitHub issue (`TODO(#123)` or issue URL), verified by
  `python3 scripts/check-debt-markers.py`. Follow test naming conventions
  verified by `python3 scripts/check-test-conventions.py`: executable (`0755`)
  `tests/<kebab-case>.sh` scripts, `snake_case` Rust `#[test]` functions under
  `tests/sample-crate/`, and `<snake_case>_test.go` / `Test*` Go tests under
  `image/`.
- For releases, follow the [maintainer release workflow](README.md#releasing-the-kit-maintainer)
  and [docs/contract.md](docs/contract.md). Image publication and kit pinning
  use separate tags. Keep pin changes and publishing out of routine development
  checks. Use `scripts/rollback-pin` (dry-run by default; `--apply` to write)
  when reverting template pins, `python3 scripts/check-release-health.py`
  (supports `--no-docker`, `--require-platforms linux/amd64,linux/arm64`,
  `--check-github`, `--offline`) to verify pinned release health,
  `scripts/verify-image-attestation` (`--verify --require-sbom` for live OCI
  SLSA/SBOM verification without Docker) to check supply-chain attestations,
  and `python3 scripts/track-build-perf.py` to record build/check timing
  budgets.
- Feature flags, rollout channels, and board sync: declare flags in
  `config/feature-flags.json` (verified by `python3 scripts/check-feature-flags.py`),
  manage canary/beta/stable rings in `config/rollout-channels.json` with
  `scripts/promote-channel`, and sync Project #5 with `scripts/sync-project-board`.
- Repo-local agent helpers and guardrails:
  - `.factory/droids/kit-reviewer.md` (PR review droid)
  - `.factory/skills/release-kit/SKILL.md` (release, health-check, and rollback skill)
  - `.factory/skills/canonical-board/SKILL.md` and `scripts/bootstrap-project-board` (canonical GitHub Project v2 board kit)
  - `.factory/hooks/protect-critical-files.sh` (registered in `.factory/settings.json`; blocks agent edits to `.github/workflows/publish.yml`, `.factory/readiness-report.json`, `.factory/hooks/protect-critical-files.sh`, and `.factory/settings.json` unless `RDC_ALLOW_PROTECTED_EDIT=1` is explicitly authorized)
  - `.claude/skills/kit-maintenance/SKILL.md` (Claude Code maintenance skill)
