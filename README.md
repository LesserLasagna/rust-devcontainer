# rust-devcontainer

A strict Rust development environment for AI coding agents and the humans
next to them. It has two halves:

- **The image** (`image/`). A prebuilt multi-arch (`linux/amd64`,
  `linux/arm64`) container image published to
  `ghcr.io/<owner>/rust-devcontainer` with BuildKit SLSA provenance v1 and
  SPDX SBOM OCI attestations, pinned by digest. It holds the pinned toolchain
  with rustfmt, clippy, rust-src, rust-analyzer and llvm-tools, every gate
  tool, static `mold` for fast ARM64 linking, the linters, and an offline
  rust-analyzer MCP adapter. The toolchain is read-only, and the image runs as
  a non-root user.
- **The template** (`template/`). The files each project vendors through
  [copier](https://copier.readthedocs.io/). These are the devcontainer and
  compose stack that run the pinned image, the gate (`just gate`), preflight,
  git hooks, lint configs, `AGENTS.md`, the agent's LSP wiring and CI.

The image never contains the template, and the template pins the image. A
project moves to a new kit release with `copier update`.

## Quick start (a project)

```sh
# 1. Copy the template. copier runs in a container; nothing goes on the host.
scripts/install-into --vcs-ref v1.1.0 /path/to/project   # add -d with_firewall=true etc.

# Or install from a rollout channel (canary is on v1.1.0; beta/stable stay on v0.3.0 until promoted):
scripts/install-into --channel stable /path/to/project
RDC_FLAG_CANARY_RING_CHANNEL=1 scripts/install-into --channel canary /path/to/project

# 2. In the project: merge Cargo.lints.toml into Cargo.toml, commit a Cargo.lock.
docker login ghcr.io                     # only if the image package is private
scripts/in-container just preflight      # or open the folder in the devcontainer
scripts/in-container just gate
scripts/install-hooks
```

Without `--vcs-ref` or `--channel`, `scripts/install-into` defaults to
Copier's latest release tag. Copier asks for these values: `project_name`,
`msrv` (clippy.toml), `coverage_min` (the gate's floor, default 90),
`with_firewall` (default false) and `with_lsp` (default true).

**Updating** a project to a new kit release:

1. On a clean tree, outside any agent session, run `copier update`.
2. Review the diff and resolve any conflicts.
3. Reopen or recreate the containers so the new digest is pulled.
4. Run `just gate`.

`just kit-status` runs `copier check-update` on the host. It needs the network
and is never part of the gate. `scripts/kit-drift` runs offline in preflight
(and with `KIT_DRIFT=strict` in CI). It compares four things:

- the digest, image `version`, and `kit_version` in `.kit-image-digest`;
- the image in `.devcontainer/compose.yaml`;
- `_commit` in `.copier-answers.yml` (compared against `v<kit_version>`);
- the image version baked into the running image, at `/etc/rust-devcontainer/version` (compared against `version`).

It also flags an `RDC_IMAGE` override.

## Releasing the kit (maintainer)

There are two tags, so nothing points at itself:

1. Push `image-vX.Y.Z`. `.github/workflows/publish.yml` builds `image/`
   natively for `linux/amd64` (`ubuntu-latest`) and `linux/arm64`
   (`ubuntu-24.04-arm`) with per-arch GHCR BuildKit registry caching,
   `--provenance=mode=max`, and `--sbom=true`, pushes each platform by digest,
   merges them into a single multi-arch OCI index at
   `ghcr.io/<owner>/rust-devcontainer:X.Y.Z` via `docker buildx imagetools create`,
   and prints the merged index digest in the job summary.
2. Run `scripts/release VERSION [DIGEST] [--kit-version KVER] [--image ghcr.io/<owner>/rust-devcontainer] [--no-test]`.
   If `DIGEST` is omitted, the script resolves it from GHCR for `VERSION`.
   Pass `--kit-version KVER` for a template-only release that retains an
   existing OCI image `VERSION` and digest without pushing a new `image-v*`
   tag. Pass `--image ghcr.io/<owner>/rust-devcontainer` once when
   bootstrapping a fork under a new GHCR owner (`scripts/kit-drift` flags any
   placeholder or mismatched digest as drift). It writes the pins atomically
   into `template/.kit-image-digest` and
   `template/.devcontainer/compose.yaml.jinja`, runs
   `tests/run.sh core distribution` against that exact image (unless
   `--no-test` is passed; if `--no-test` is used, run
   `tests/run.sh core distribution` or `tests/run.sh all` against the pinned
   image before tagging), and prints the commit, tag (`vKVER`, defaulting to
   `vVERSION`) and push commands. It runs none of them itself.

After tagging and publishing, verify multi-arch manifest health and BuildKit
attestations, then promote the release across the progressive rollout channels
(`canary`, `beta`, `stable`) in `config/rollout-channels.json`:

- `python3 scripts/check-release-health.py --no-docker --require-platforms linux/amd64,linux/arm64 --check-github`
- `scripts/verify-image-attestation --verify --require-sbom`
- `scripts/promote-channel <channel> v<kit-version> [--apply]` (dry-run by
  default; enforces ring ordering — `canary` before `beta`, `beta` before
  `stable` — and checks Git tag existence and upstream soak windows, where
  `--skip-tag-check` overrides only the tag check and `--force` overrides only
  the soak window; pass `--rollback <channel> [--apply]` to revert to
  `previous_ref`; see `--help`).

If a publish fails or a released image is bad, see the
[image release recovery runbook](docs/runbooks/image-release-recovery.md).

## What each file does

| Path | Purpose |
|---|---|
| `image/Dockerfile` | Multi-arch (`linux/amd64`, `linux/arm64`) dev image. Every `FROM` is digest-pinned. `lsp-adapter` cross-compiles natively on `$BUILDPLATFORM`; linters (shellcheck, hadolint, actionlint, editorconfig-checker, gitleaks, taplo) come from digest-pinned images; `cargo-mutants` builds with `cargo install --locked`. Toolchain files are `go-w`, `RUSTUP_AUTO_INSTALL=0`, `HOST_UID`/`HOST_GID` reject `0`, and `aarch64-unknown-linux-gnu` links with static `mold` via `CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=/usr/local/bin/rdc-mold-cc` (`x86_64` defaults to `rust-lld`). |
| `image/tools.lock` | Single multi-arch binary lockfile: version, dual-arch `_SHA256_AMD64` and `_SHA256_ARM64` checksums (including static `mold`), `CARGO_MUTANTS_VERSION`, and upstream hash provenance under the seven-day release-age rule. |
| `image/install-tools.sh` | Build-time architecture selection (`amd64`/`arm64`), `sha256sum --check`, `tar --no-same-owner` extraction of `tools.lock`, and `/usr/local/bin/rdc-mold-cc` wrapper installation. |
| `image/rust-lsp/` | `compatibility.patch`, `observability.go` (synchronized atomic trace, Prometheus counters, JSON error reports, and opt-in JSONL analytics), and `transport_test.go` (`go test -race`) for `isaacphi/mcp-language-server` v0.1.1. |
| `copier.yml` | Template questions, `_subdirectory: template`, and `_skip_if_exists` for the ten project-owned files (`AGENTS.md`, `CLAUDE.md`, `CODING_STANDARDS.md`, `Cargo.lints.toml`, `deny.toml`, `_typos.toml`, `.gitleaks.toml`, `.config/nextest.toml`, `.claude/settings.json`, `.gitignore`). |
| `template/.devcontainer/` | `compose.yaml` with four services (`dev`, `fetch`, `gate`, `rust-lsp`), `devcontainer.json` (rust-analyzer settings and extensions), opt-in `compose.debug.yaml` (ptrace and perf), and opt-in `compose.firewall.yaml` + `firewall/`. |
| `template/justfile`, `scripts/gate`, `scripts/check` | `just gate` (always full-workspace) and `just check` / `just check-pkg PKG` (fast inner loop, optionally package-scoped for multi-crate workspaces), plus `fmt`, `preflight-pkg`, `audit`, `semver`, `mutants`, `hack`, `kit-status`, and `hooks` recipes. |
| `template/scripts/preflight.sh` | Checks that the toolchain matches `rust-toolchain.toml`, that each listed component is installed, and that every tool is present. Then runs `cargo fetch --locked` (unless `PREFLIGHT_NO_FETCH=1`, which also skips host-side fetches in `scripts/in-container` including git hooks unless `--force-fetch` is passed), proves the workspace resolves offline, and runs `scripts/kit-drift`. Never installs anything. |
| `template/scripts/in-container` | Runs a command in the hardened `gate` service from the host (read-only tree, no network) after a networked `cargo fetch --locked`. Skips the fetch when the active cache stamp matches both the `Cargo.lock` SHA-256 and the resolved image (reference and local image ID, plus volume name and `CreatedAt` for named volumes), printing a `--force-fetch` hint to stderr, or silently when `--no-fetch` or `PREFLIGHT_NO_FETCH=1` is set (affecting every host `in-container` call, including git hooks). Pass `--force-fetch` to refresh a pruned or stale cache (overrides both the stamp and `PREFLIGHT_NO_FETCH=1`); also supports `--network` and `--compose-override FILE`. Runs directly inside the devcontainer (`RUST_DEVCONTAINER=1`). |
| `template/.githooks/` | `commit-msg` enforces Conventional Commits and rejects AI attribution. `pre-commit` runs `just check` on the staged snapshot. `pre-push` runs `just gate` on each pushed tip. `scripts/install-hooks` refuses to replace an existing hooks setup. |
| `template/scripts/rust-lsp`, `.mcp.json`, `.claude/settings.json` | The agent's offline, read-only rust-analyzer over MCP. `edit_file` and `rename_symbol` are denied. `scripts/check-rust-lsp SYMBOL FILE` is the end-to-end smoke test. |
| `template/AGENTS.md.jinja`, `CLAUDE.md`, `CODING_STANDARDS.md` | Agent rules covering preflight, the gate, lint policy, LSP use, workspace DX env vars, and parallel worktrees; `CODING_STANDARDS.md` holds the PR-review-only judgement standards. |
| `template/*.toml`, `.editorconfig`, … | rustfmt (stable options only), clippy, deny (`x86_64` and `aarch64` targets), nextest, typos, taplo, gitleaks, hadolint. `Cargo.lints.toml` is a snippet to paste into `Cargo.toml`. |
| `examples/claude-stop-hook/` | An optional Claude Code Stop hook that runs `just check` before the agent may stop. Not installed anywhere by default. |
| `tools/copier/Dockerfile`, `tools/copier/requirements.txt` | Hash-pinned Copier (`9.19.1`) and its transitive Python wheel closure (`--require-hashes --only-binary=:all:`) on a digest-pinned Python image, used by `install-into` and the self-test. |
| `.devcontainer/` | Lightweight maintainer dev container with Docker CLI and Compose plugin, pinned `just`, `gh`, `rg`, `jq`, `python3`, and `shellcheck` for fast checks and non-Docker `just` recipes (distinct from `template/.devcontainer/`; run Docker-backed bind-mount checks on the host). |
| `justfile` | Root maintainer task runner (`check`, `check-kit`, `check-image`, `check-tools`, `docs`, `docs-check`, `wiki`, `health`, `selftest`) delegating fast checks to `scripts/run-pr-checks.sh` (distinct from `template/justfile`). |
| `config/` | Declarative `feature-flags.json` (checked by `scripts/check-feature-flags.py`) and `rollout-channels.json` (`canary`/`beta`/`stable` rings managed by `scripts/promote-channel`). |
| `factory/` | [Open Factory Spec](factory/README.md) manifest, workers, stages, scorers, and automations (`scripts/check-factory-spec.py`). |
| `.factory/` | Repo-local agent helpers: `droids/kit-reviewer.md` (PR review droid), `skills/release-kit/SKILL.md` (release, health-check, and rollback skill), `skills/canonical-board/SKILL.md` (Project v2 board skill), `hooks/protect-critical-files.sh`, and `settings.json`. |
| `.claude/skills/kit-maintenance/` | Claude Code maintainer skill covering ownership boundaries, pin parity, and minimal verification selection. |
| `scripts/` (checks & review) | `run-pr-checks.sh` (parallel fast PR validation suite), `bootstrap-maintainer-host` (host tool check/install), `check-pr-comments` (pre-merge PR thread/review gate), `check-image-deps.py`, `check-agents.py`, `build-wiki` / `test-build-wiki`. |
| `scripts/` (release & board) | `release`, `promote-channel`, `rollback-pin`, `check-release-health.py` (`--no-docker`, `--require-platforms`, `--check-github`), `verify-image-attestation` (OCI provenance/SBOM verifier), `bootstrap-project-board`, and `sync-project-board`. |
| `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md` | [Contributor and maintainer guide](CONTRIBUTING.md), [code of conduct](CODE_OF_CONDUCT.md), and [security policy / vulnerability reporting](SECURITY.md). |
| `CODING_STANDARDS.md` | [Review-only coding standards](CODING_STANDARDS.md) covering judgement rules for test discrimination, doc-to-code fidelity, and trust boundaries/CI side effects (read during PR review, not implementation). |
| `docs/contract.md` | Frozen [public contract and v1.0.0 compatibility policy](docs/contract.md) covering `copier.yml`, `RDC_*` and consumer env vars, analytics JSONL schema, and upgrade/deprecation guarantees. |
| `docs/supply-chain.md` | [Supply-chain security and OCI attestations guide](docs/supply-chain.md) covering digest pinning, dual-arch `image/tools.lock`, BuildKit SLSA/SBOM attestations, and `scripts/verify-image-attestation`. |
| `docs/runbooks/image-release-recovery.md` | [Image release recovery runbook](docs/runbooks/image-release-recovery.md) for diagnosing bad releases, rolling back pins/channels, and restoring consumer projects. |
| `docs/runbooks/review-workflow.md` | [Maintainer PR review workflow runbook](docs/runbooks/review-workflow.md) for reviewing **In Review** pull requests on Project #5, verifying findings, and filing issues. |
| `docs/reference.md` | Generated [repository reference](docs/reference.md) covering Copier options, pinned images, `image/tools.lock`, PR checks, and self-test stages (`scripts/generate-docs.py`). |
| `tests/run.sh` | The kit's containerized self-test harness. See below. |

## Observability, feature flags, and rollout channels

- **Maintainer CLI observability:** Shell CLIs that source `scripts/lib/log.sh`
  (`scripts/release`, `scripts/install-into`, `scripts/promote-channel`,
  `scripts/rollback-pin`) and standalone `image/install-tools.sh` runs propagate
  `RDC_TRACE_ID` (32-hex, auto-generated if unset), support
  `RDC_LOG_FORMAT=text|json`, emit Prometheus/OpenMetrics gauges when
  `RDC_METRICS_FILE=<path>` is set, and write contextual JSON error reports
  (breadcrumbs, trace ID, Bash stack) when `RDC_ERROR_REPORT_FILE=<path>` is
  set. Other scripts under `scripts/` (such as Python validators,
  `verify-image-attestation`, `check-pr-comments`, `sync-project-board`, and
  `bootstrap-maintainer-host`) do not read these variables.
- **Go LSP adapter observability:** `rust-lsp` (`image/rust-lsp/observability.go`)
  propagates `RDC_TRACE_ID`, emits Prometheus/OpenMetrics counters
  (`rdc_lsp_messages_total`, `rdc_lsp_write_errors_total`) when
  `RDC_LSP_METRICS_FILE=<path>` is set, and writes contextual JSON write-error
  reports (breadcrumbs, trace ID, Go stack) when
  `RDC_LSP_ERROR_REPORT_FILE=<path>` is set. It does **not** read
  `RDC_LOG_FORMAT`, `RDC_METRICS_FILE`, `RDC_ERROR_REPORT_FILE`, or
  `RDC_ANALYTICS_FILE`. In host container mode (`read_only: true`, `--rm`,
  checkout `:ro`), point `RDC_LSP_*_FILE` under `/cache/target/...` to persist
  output across runs (see
  [docs/contract.md](docs/contract.md#2-rdc_-environment-variables)).
- **Opt-in local analytics:** Set `RDC_ANALYTICS_FILE=<path>` for shell CLIs
  that source `scripts/lib/analytics.sh` (`scripts/release`,
  `scripts/install-into`, `scripts/promote-channel`, `scripts/rollback-pin`) or
  standalone `image/install-tools.sh` runs, or `RDC_LSP_ANALYTICS_FILE=<path>`
  for the Go LSP adapter, to record local JSONL usage events. When unset,
  analytics is a strict no-op with zero network calls.
- **Feature flags:** Flags are declared in `config/feature-flags.json` and
  validated (including dead-flag detection) by `python3 scripts/check-feature-flags.py`.
- **Rollout channels:** `config/rollout-channels.json` defines `canary`, `beta`,
  and `stable` kit refs (`canary` tracks `v1.1.0`, while `beta` and `stable`
  remain on `v0.3.0` until promoted). Consumers can install from `beta` or
  `stable` with `scripts/install-into --channel <beta|stable> /path/to/project`,
  or opt into `canary` with
  `RDC_FLAG_CANARY_RING_CHANNEL=1 scripts/install-into --channel canary /path/to/project`.
  Maintainers promote or roll back rings with `scripts/promote-channel`
  (dry-run by default; `--apply` to write; strictly enforces ring ordering
  `canary` -> `beta` -> `stable`, while `--force` overrides only the upstream
  soak window and `--skip-tag-check` overrides only Git tag verification).
- **Project board sync:** `scripts/sync-project-board` synchronizes repository
  issues onto GitHub Project #5 (`Status`, `Priority`, `Issue Type`, and `Area`
  fields) using cursor-paginated GraphQL, deriving `Status` from issue state,
  canonical `stage:*` labels (`stage:triage`, `stage:spec`, `stage:implement`,
  `stage:score`, `stage:handoff`, `stage:done`, `stage:blocked`), assignees,
  and linked open PRs (distinguishing ready vs draft PRs). It reads `stage:*`
  labels and linked PRs rather than mutating labels or adding PR items directly.
  For `.github/workflows/project-board.yml` in GitHub Actions, set repository
  secret `PROJECT_TOKEN` to a Personal Access Token with both `project` and
  `read:org` scopes (`gh project view --owner` fails with `unknown owner type`
  without `read:org`).
- **PR review gate:** `scripts/check-pr-comments --pr <number>` is the
  maintainer/handoff CLI gate that checks a pull request for unresolved active
  review threads and `CHANGES_REQUESTED` reviews before merge.

## Gate

`just gate` runs these steps in order (fast static checks first, followed by
compilation, tests, docs, and coverage):

1. `fmt` (`cargo fmt --all --check`)
2. `taplo` (`taplo fmt --check`)
3. `typos`
4. `editorconfig-checker`
5. `gitleaks`
6. `cargo deny` (`bans`, `licenses`, and `sources`, offline)
7. `cargo-machete`
8. `shellcheck`, `actionlint`, and `hadolint`, when the tree has files for them
9. `clean-local` (when `GATE_SNAPSHOT=1`, as in hooks and CI; in scoped `check -p PKG` mode, `packages` validates member names first)
10. `clippy` (`--workspace --all-targets --all-features --locked -- -D warnings`)
11. `nextest` under `llvm-cov`, plus doc tests
12. `cargo doc` with `-D warnings`
13. `coverage` (the line-coverage floor, `GATE_COVERAGE_MIN`; an optional `GATE_COVERAGE_IGNORE_REGEX` excludes matched paths, for example GUI entrypoints that cannot run headless, from both `cargo llvm-cov report` calls)

Exit codes:

- `0`: every step ran and passed.
- `1`: a step failed.
- `2`: usage or configuration error (for example, unknown flags, `-p`/`--package` in `full` mode, or an invalid `GATE_COVERAGE_MIN`, `GATE_LOCK_WAIT`, or `RDC_CARGO_BUILD_JOBS`).
- `3`: `INCOMPLETE` (a step could not run, e.g. its tool is missing, or waiting on `.gate.lock` timed out after `GATE_LOCK_WAIT` seconds); never reported green.

RustSec advisories need the network, so they run in `just audit`
(`scripts/in-container --network just audit` from the host) and in a separate
CI job, never in the gate.

The rendered `.github/workflows/gate.yml` runs its `gate` and `advisories` jobs
on `["ubuntu-latest"]` by default. Private repositories on self-hosted runners
set the GitHub Actions repository variable `GATE_RUNS_ON` (a JSON array of
runner labels; a single label is a quoted JSON string such as
`"self-hosted"`, never a bare unquoted word, or `fromJSON` fails the
workflow) instead of patching the kit-owned workflow. The repository variable
`GATE_COVERAGE_IGNORE_REGEX` forwards the exclusion regex to CI; set it to
the value used for local gate runs so both coverage scopes match. Public
repositories should keep GitHub-hosted labels, since `GATE_RUNS_ON` also
applies to `pull_request` runs from forks.

## Security model

- Every kit service (`dev`, `fetch`, `gate`, `rust-lsp`) runs with
  `cap_drop: ALL`, `no-new-privileges`, Docker's default seccomp profile, a
  pids, memory and CPU limit, and a `nosuid,nodev` tmpfs on `/tmp`. `/tmp` is
  `exec`, so tests can run fake binaries. There is no sudo and no Docker
  socket in the container. ptrace and perf are available only through
  `compose.debug.yaml`.
- `gate` and `rust-lsp` run with no network, a read-only root filesystem, a
  read-only checkout, and `cargo-home` mounted read-only (with an ephemeral
  per-container `CARGO_HOME` keeping unpacked sources in each service's own
  target volume), as the host's uid. `fetch` is the only networked step, sees
  the checkout read-only, and also uses an ephemeral `CARGO_HOME` symlinking
  only `registry/cache`, `registry/index`, and `git/db` so no service can plant
  `config.toml` into `fetch`. `dev` mounts `cargo-home` read-write so
  interactive commands warm the shared cache; set a distinct
  `RDC_CARGO_HOME_VOLUME` for `dev` if you want to isolate `dev` from host
  `scripts/in-container` and hook runs.
- The firewall (`with_firewall`) is opt-in. It is a root sidecar with
  `cap_drop: [ALL]`, `cap_add: [NET_ADMIN, NET_RAW]`, `no-new-privileges`,
  `read_only: true`, `pids_limit: 64`, `mem_limit: 64m` (no `cpus` limit), and
  a `noexec,nosuid,nodev` tmpfs on `/run` (no `/tmp` tmpfs) that owns the
  network namespace `dev` joins. It commits rules atomically via
  `iptables-restore` / `ip6tables-restore`, restricting DNS (port 53) to the
  upstream resolvers configured in `/etc/resolv.conf`, plus HTTPS to
  crates.io, static.crates.io, index.crates.io, github.com and
  static.rust-lang.org (`RDC_FIREWALL_ALLOW`). Everything else is dropped,
  including IPv6, and its self-test refuses to start if `https://example.com`
  returns any HTTP response.
- The toolchain cannot be modified from inside the container (`go-w`). A
  missing toolchain is an error, not a download.
- For digest pinning, the seven-day release-age rule, dual-arch SHA-256
  verification in `image/tools.lock`, hash-pinned Copier builds, and OCI
  provenance/SBOM attestation verification (`scripts/verify-image-attestation`),
  see [Supply-chain security and OCI attestations](docs/supply-chain.md).

## Self-test

`tests/run.sh [core|lsp|firewall|distribution|lint|all]` runs on the host with
Docker (set `RDC_SKIP_NETWORK=1` to skip networked assertions; Go LSP unit
tests in `tests/test-lsp-adapter.sh` accept `RDC_REPORT_DIR` and
`RDC_IMAGE_COV_MIN`). It builds `image/` locally, releases a throwaway git
copy of the kit as v0.1.0 with a fake digest, installs it into a copy of
`tests/sample-crate` through copier, and then checks the following:

- preflight and the gate pass;
- a one-line `unwrap` makes the gate fail at clippy (`unwrap_used`);
- a missing tool makes the gate INCOMPLETE;
- the hooks behave as described;
- the LSP smoke test passes over real MCP;
- the firewall allows crates.io and blocks other hosts;
- copier copy, `_skip_if_exists`, update and check-update all work;
- kit-drift catches a stale image and a stale digest;
- shellcheck, hadolint, actionlint and the JSON and compose checks pass over
  everything.

## Known limits

- The firewall resolves its allowlist once, at start. CDN addresses can move
  (recreate both containers with
  `docker compose -f compose.yaml -f compose.firewall.yaml up -d --force-recreate firewall dev`;
  avoid `restart`, which skips `condition: service_healthy`), and DNS remains
  an exfiltration channel.
- Several dev containers of one project share a target volume. Override
  `RDC_TARGET_VOLUME` per worktree when they build at the same time; you can
  also tune workspace caching and build parallelism with
  `RDC_CARGO_HOME_VOLUME`, `RDC_GATE_TARGET_VOLUME`, `RDC_LSP_TARGET_VOLUME`,
  `RDC_CARGO_BUILD_JOBS`, and `RDC_CARGO_INCREMENTAL` (see
  [docs/contract.md](docs/contract.md#2-rdc_-environment-variables)).
  `scripts/gate` serializes concurrent runs per target directory with `flock`
  on `.gate.lock` (waiting up to `GATE_LOCK_WAIT` seconds, default `1800`,
  before printing an error and exiting `3` / `INCOMPLETE`), and hooks/CI
  (`GATE_SNAPSHOT=1`) clean and rebuild the workspace's own crates.
- The published image's `dev` user is uid 1000. The devcontainer remaps it
  with `updateRemoteUserUID`, and the tool services run with `user: HOST_UID`.
- The image is about 4 GB.
- Default limits are 8 GB of memory and 4 CPUs (set `RDC_MEM_LIMIT` and
  `RDC_CPUS`). `cpus: 4` fails on a host with fewer CPUs.
- VS Code extensions are not version-pinned.
- The firewall's own image is built locally from the vendored
  `.devcontainer/firewall/` (debian digest-pinned), with a fixed local tag.
  Use `up --build` after a kit update.
- The `dev` service mounts the checkout read-write so you and the agent can
  edit code, including host-executed or sandbox-defining files
  (`.githooks/`, `.devcontainer/`, `scripts/`, `.mcp.json`, `.git/config`).
  Review changes to those paths before running host git commands,
  `scripts/in-container`, `scripts/rust-lsp`, or reopening the devcontainer
  after working with untrusted code.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for repository boundaries, maintainer
host setup, local checks, commit and PR conventions, and the review flow. All
participation follows [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). For supported
versions and private vulnerability reporting, see [SECURITY.md](SECURITY.md).
