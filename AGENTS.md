# Maintaining rust-devcontainer

This checkout builds the Rust toolchain image and ships the Copier kit. It is
not a generated Rust project: `just preflight`, `just gate`, and
`template/AGENTS.md.jinja` apply after rendering the kit into a project.

## Setup and checks

Run the commands below from the repository root. Use Bash, Git, and a running
Docker Engine with the Compose plugin (`docker version`, `docker compose version`).
Docker supplies Copier and the Rust tools; no host installation is needed.
First builds need network access for base images and pinned dependencies.

- Host bootstrap: `scripts/bootstrap-maintainer-host` checks required maintainer tools (dry-run by default; `--apply` installs missing apt packages, `--verify` runs PR checks).
- Shell edits: `shellcheck -x image/install-tools.sh scripts/install-into scripts/release tests/run.sh`
  is a quick host check if ShellCheck is installed. Include any other changed
  shell files in the check.
- Fast PR checks: run `tests/render.sh`, `tests/test-labels.sh`,
  `scripts/test-build-wiki`, `tests/lint-workflows.sh`,
  `tests/lint-dockerfiles.sh`, `python3 scripts/check-large-files.py`,
  `python3 scripts/check-factory-spec.py`, and
  `python3 scripts/generate-docs.py --check` locally without building the
  toolchain image (or `just check` / `just docs` via the root `justfile`, and
  `.devcontainer/` for a maintainer dev container). For an opt-in maintainer
  pre-commit hook on this checkout (distinct from downstream
  `template/.githooks`), run `git config core.hooksPath .githooks`.
- Toolchain or image changes: `docker build -t rust-devcontainer:dev image`
  builds locally without publishing. Run `tests/test-lsp-adapter.sh` for fast
  LSP adapter unit tests with coverage/timing metrics, and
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
  projects. See [What each file does](README.md#what-each-file-does).
- Bump the Rust image base and `template/rust-toolchain.toml` together.
  Keep base images digest-pinned and follow `image/tools.lock` for binary
  versions, verified checksums, and the seven-day release-age rule.
- Preserve the offline, read-only `gate` and `rust-lsp` services, including
  their isolated Cargo homes and read-only shared cache mounts. Review
  [Security model](README.md#security-model) and [Known limits](README.md#known-limits)
  before changing sandbox or host-executed files.
- Match the repository's Conventional Commit subjects, such as
  `fix(lsp): …`. Exercise hooks in the disposable fixture, not by activating
  downstream hooks on this checkout.
- Link every code or script debt marker (`TODO`, `FIXME`, `HACK`, `XXX`) to a
  GitHub issue (`TODO(#123)` or issue URL), verified by
  `python3 scripts/check-debt-markers.py`. Follow test naming conventions
  verified by `python3 scripts/check-test-conventions.py`: executable (`0755`)
  `tests/<kebab-case>.sh` scripts, `snake_case` Rust `#[test]` functions under
  `tests/sample-crate/`, and `<snake_case>_test.go` / `Test*` Go tests under
  `image/`.
- For releases, follow the [maintainer release workflow](README.md#releasing-the-kit-maintainer).
  Image publication and kit pinning use separate tags. Keep pin changes and
  publishing out of routine development checks. Use `scripts/rollback-pin`
  (dry-run by default; `--apply` to write) when reverting template pins,
  `python3 scripts/check-release-health.py` to verify pinned release health,
  and `python3 scripts/track-build-perf.py` to record build/check timing budgets.
- Feature flags, rollout channels, and board sync: declare flags in
  `config/feature-flags.json` (verified by `python3 scripts/check-feature-flags.py`),
  manage canary/beta/stable rings in `config/rollout-channels.json` with
  `scripts/promote-channel`, and sync Project #5 with `scripts/sync-project-board`.
- Repo-local agent helpers: `.factory/droids/kit-reviewer.md` (PR review droid)
  and `.factory/skills/release-kit/SKILL.md` (template-only release skill).
- Canonical GitHub Project v2 board kit: `.factory/skills/canonical-board/SKILL.md` and `scripts/bootstrap-project-board`.
