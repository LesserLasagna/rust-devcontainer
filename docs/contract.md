# Public Contract and v1.0.0 Compatibility Policy

This document freezes the public interfaces of `rust-devcontainer` starting at
`v1.0.0`: the Copier answer schema, `RDC_*` and consumer-facing environment
variables, the local opt-in analytics JSONL schema, and the release, upgrade,
and semantic versioning policy for consumer repositories.

Automated drift detection (`tests/test-contract.sh`, wired into
`scripts/run-pr-checks.sh`) verifies that every public `copier.yml` question,
every `RDC_*` environment variable referenced in `template/`, `image/`,
`scripts/`, and `.factory/`, and every required analytics JSONL field stays
documented here.

## 1. Copier Answer Schema (`copier.yml`)

Consumer projects render the kit with `copier copy` (or `scripts/install-into`)
and upgrade with `copier update`. Copier stores answers in
`.copier-answers.yml` and requires Copier `>= 9.4.0` (`_min_copier_version:
"9.4.0"`, `_subdirectory: template`, `_templates_suffix: .jinja`).

### Public Questions

| Key | Type | Default | Prompted | Validation | Purpose |
| --- | --- | --- | --- | --- | --- |
| `project_name` | `str` | `my-project` | yes | `^[A-Za-z0-9][A-Za-z0-9._ -]*$` | Project name; also prefixes Compose project, image-cache, and volume names. |
| `project_slug` | `str` | `{{ project_name \| lower \| replace(' ', '-') \| replace('_', '-') \| replace('.', '-') }}` | no (`when: false`) | Derived from `project_name` | Normalized slug used for Docker Compose `name:` and default volume names. |
| `msrv` | `str` | `1.100.1` | yes | `^1\.[0-9]+(\.[0-9]+)?$` | Minimum supported Rust version written to `clippy.toml`. |
| `coverage_min` | `int` | `90` | yes | `0 <= coverage_min <= 100` | Line-coverage percentage floor enforced by `just gate`. |
| `with_firewall` | `bool` | `false` | yes | Boolean | Render the opt-in egress firewall sidecar (`compose.firewall.yaml` and `.devcontainer/firewall/`). |
| `with_lsp` | `bool` | `true` | yes | Boolean | Render the offline `rust-analyzer` MCP server (`.mcp.json`, `scripts/rust-lsp`, `rust-lsp` Compose service). |

### File Ownership and Preservation (`_skip_if_exists` and `_exclude`)

- **Project-owned files (`_skip_if_exists`):** Copied once during initial
  `copier copy` and never overwritten by `copier update`:
  - `AGENTS.md`
  - `CLAUDE.md`
  - `CODING_STANDARDS.md`
  - `Cargo.lints.toml`
  - `deny.toml`
  - `_typos.toml`
  - `.gitleaks.toml`
  - `.config/nextest.toml`
  - `.claude/settings.json`
  - `.gitignore`

  Existing consumer projects that preserved their own `AGENTS.md` keep it
  after `copier update` and receive `CODING_STANDARDS.md` as a new file (it
  did not exist before, so nothing is skipped); their preserved `AGENTS.md`
  does not reference it until the project adds the pointer itself.
- **Kit-owned files:** All other files under `template/` are managed by the kit
  and updated via Copier's three-way merge during `copier update`. Local edits
  in consumer repositories are preserved as merge conflicts rather than
  silently overwritten.
- **Excluded paths (`_exclude`):** `copier.yml`, `.git`, and `**/.DS_Store` are
  never rendered into consumer projects.

## 2. `RDC_*` Environment Variables

Kit-namespaced public environment variables use the `RDC_` prefix; consumer
projects also rely on a small set of non-prefixed gate, preflight, and Compose
variables listed in
[Consumer-Facing Non-`RDC_*` Environment Variables](#consumer-facing-non-rdc_-environment-variables).
Consumer-facing variables are stable under the `v1.0.0` compatibility policy;
maintainer-only variables apply to repository maintenance scripts, image builds,
and hooks; test-harness and internal shell state variables are listed for
completeness and are not public consumer inputs.

### Consumer-Facing Runtime, Compose, Workspace, LSP, and Firewall Variables

| Variable | Scope | Default | Stability | Description |
| --- | --- | --- | --- | --- |
| `RDC_IMAGE` | Compose (`compose.yaml`), kit-drift, release/verify scripts | Digest-pinned `ghcr.io/<owner>/rust-devcontainer@sha256:...` | Stable | Override the pinned OCI image reference (for example, with a local build). Flagged as drift by `scripts/kit-drift`. |
| `RDC_IMAGE_REF` | Compose container env (`dev`, `fetch`, `gate`), `scripts/kit-drift` | `${RDC_IMAGE:-pinned}` | Stable | Injected by Compose into `dev`, `fetch`, and `gate` containers so `scripts/kit-drift` can detect an `RDC_IMAGE` override. |
| `RDC_PIDS_LIMIT` | Compose (`x-hardening`) | `4096` | Stable | Maximum process count (`pids_limit`) for kit container services (`dev`, `fetch`, `gate`, `rust-lsp`). |
| `RDC_MEM_LIMIT` | Compose (`x-hardening`) | `8g` | Stable | Memory limit (`mem_limit`) for kit container services. |
| `RDC_CPUS` | Compose (`x-hardening`) | `4` | Stable | CPU quota (`cpus`) for kit container services. Lower on hosts with fewer CPUs. |
| `RDC_TMP_SIZE` | Compose (`x-hardening`) | `2g` | Stable | Size of the `rw,exec,nosuid,nodev` `/tmp` tmpfs mount on kit container services. |
| `RDC_CARGO_BUILD_JOBS` | Compose (`x-env`), `scripts/gate` | Unset | Stable | Positive integer forwarded to `CARGO_BUILD_JOBS` in `scripts/gate` when `CARGO_BUILD_JOBS` is unset; bounds parallel `rustc` jobs in large workspaces. |
| `RDC_CARGO_INCREMENTAL` | Compose (`x-env`), `scripts/gate` | Unset (`0` in `full`/snapshot, `1` in interactive `check`) | Stable | Forwarded to `CARGO_INCREMENTAL` in `scripts/gate` when `CARGO_INCREMENTAL` is unset. |
| `RDC_CARGO_HOME_VOLUME` | Compose (`volumes.cargo-home`) | `<project_slug>-cargo-home` | Stable | Docker volume name for the shared Cargo registry/git download cache. |
| `RDC_TARGET_VOLUME` | Compose (`volumes.cargo-target`) | `<project_slug>-target` | Stable | Docker volume name for the `dev` service target directory. Override per worktree when multiple dev containers build concurrently. |
| `RDC_GATE_TARGET_VOLUME` | Compose (`volumes.gate-target`) | `<project_slug>-gate-target` | Stable | Docker volume name for the offline `gate` service target directory. |
| `RDC_LSP_TARGET_VOLUME` | Compose (`volumes.lsp-target`, when `with_lsp=true`) | `<project_slug>-lsp-target` | Stable | Docker volume name for the offline `rust-lsp` service target directory. |
| `RDC_TREE` | `scripts/in-container`, Compose (`fetch`, `gate`) | `..` | Stable | Host checkout path bind-mounted read-only at `/workspace` for `fetch` and `gate`. Exported automatically by `scripts/in-container`. |
| `RDC_LSP_ROOT` | `scripts/rust-lsp`, Compose (`rust-lsp`, when `with_lsp=true`) | `..` (source) / `/workspace` (target) | Stable | Host checkout path mounted read-only at the identical absolute path inside `rust-lsp` so MCP file paths need no translation. Exported by `scripts/rust-lsp`. |
| `RDC_FIREWALL_ALLOW` | Compose (`compose.firewall.yaml`), `init-firewall.sh` (when `with_firewall=true`) | `index.crates.io static.crates.io crates.io github.com static.rust-lang.org` | Stable | Space-separated HTTPS hostnames resolved once at firewall startup and permitted out of the `dev` network namespace. |
| `RDC_TRACE_ID` | Compose (`rust-lsp`), `image/rust-lsp`, `scripts/lib/log.sh` callers (`release`, `install-into`, `promote-channel`, `rollback-pin`), `image/install-tools.sh` | Auto-generated 32-hex ID | Stable | Correlation trace ID propagated across logs, metrics, error reports, and local analytics events. |
| `RDC_LSP_METRICS_FILE` | Compose (`rust-lsp`), `image/rust-lsp/observability.go` | Unset (disabled) | Stable | Optional container-resolved file path for Prometheus/OpenMetrics counters (`rdc_lsp_messages_total`, `rdc_lsp_write_errors_total`) written by `rust-lsp` (use `/cache/target/...` in host container mode). |
| `RDC_LSP_ERROR_REPORT_FILE` | Compose (`rust-lsp`), `image/rust-lsp/observability.go` | Unset (disabled) | Stable | Optional container-resolved file path for JSON write-error reports (breadcrumbs, `trace_id`, Go stack) from `rust-lsp` (use `/cache/target/...` in host container mode). |
| `RDC_LSP_ANALYTICS_FILE` | Compose (`rust-lsp`), `image/rust-lsp/observability.go` | Unset (strict no-op) | Stable | Optional container-resolved file path for opt-in JSONL analytics events emitted by `rust-lsp` (use `/cache/target/...` in host container mode). |

**`RDC_LSP_*_FILE` paths in host container mode:** When `scripts/rust-lsp` runs
from the host, `rust-lsp` launches with `docker compose run --rm`,
`read_only: true`, and the repository bind-mounted `:ro`. Paths are resolved
inside the container: writing to the root filesystem or checkout fails with
`EROFS` (logged to stderr), and `/tmp` paths disappear when the `--rm`
container exits. To persist output across runs in host container mode, point
`RDC_LSP_METRICS_FILE`, `RDC_LSP_ERROR_REPORT_FILE`, and
`RDC_LSP_ANALYTICS_FILE` under `/cache/target/...` (the persistent writable
`lsp-target` volume). Metrics and error-report writes are serialized via a
dedicated mutex and written atomically via temp-file/rename, falling back to an
in-place write for pre-created writable regular files (such as single-file bind
mounts or writable files inside a read-only parent directory). Inside the `dev`
container, any writable path works.

### Consumer-Facing Non-`RDC_*` Environment Variables

Consumer scripts, `template/justfile`, and `compose.yaml` also expose these
stable non-prefixed environment variables:

| Variable | Scope | Default | Stability | Description |
| --- | --- | --- | --- | --- |
| `GATE_COVERAGE_MIN` | Compose (`x-env`), `template/justfile`, `scripts/gate` | `{{ coverage_min }}` in Compose (`90` default in `copier.yml` / `justfile` / `scripts/gate`) | Stable | Line-coverage percentage floor enforced by `just gate`. |
| `GATE_COVERAGE_IGNORE_REGEX` | Compose (`x-env`), `scripts/gate`, `template/.github/workflows/gate.yml` (from the `GATE_COVERAGE_IGNORE_REGEX` repository variable) | Unset | Stable | Optional regex passed to both `cargo llvm-cov report` invocations via `--ignore-filename-regex`, excluding matched source paths (for example display/GUI-bound entrypoints that cannot run headless) from the lcov report and the line-coverage floor. Unset or empty keeps coverage over every workspace file. |
| `GATE_KEEP_GOING` | Compose (`gate`), `scripts/gate` | `0` | Stable | Set to `1` to run every gate step even after an earlier step fails. |
| `GATE_LOCK_WAIT` | Compose (`gate`), `scripts/gate` | `1800` | Stable | Non-negative number of seconds (whole or decimal) `scripts/gate` waits on `$target/.gate.lock` when another gate run holds the lock before printing an error and exiting `3` (`INCOMPLETE`; invalid values exit `2`). |
| `GATE_SNAPSHOT` | Compose (`gate`), `scripts/gate`, hooks/CI | `0` | Stable | Set to `1` when checking an exported tree (hooks, CI): cleans/rebuilds local workspace crates (`clean-local`), defaults `CARGO_INCREMENTAL=0`, and defaults `CARGO_PROFILE_DEV_DEBUG=line-tables-only` when unset. |
| `KIT_DRIFT` | Compose (`gate`), `scripts/kit-drift`, `scripts/preflight.sh` | `warn` | Stable | Kit pin-drift enforcement mode: `warn` prints mismatches and exits `0`, `strict` exits `1` on drift (used in CI), `off` skips the check and exits `0`; any other value exits `2`. |
| `PREFLIGHT_NO_FETCH` | `scripts/preflight.sh`, `scripts/in-container` | Unset (`0`) | Stable | Set to `1` to skip `cargo fetch --locked` in `scripts/preflight.sh` and for every host `scripts/in-container` invocation (including git hooks via `.githooks/lib.sh`) unless `--force-fetch` is passed, while still running offline metadata resolution. |
| `HOST_UID`, `HOST_GID` | Compose (`fetch`, `gate`, `rust-lsp`), `scripts/in-container`, `scripts/rust-lsp`, `image/Dockerfile` build args | `$(id -u)` / `$(id -g)` via `scripts/in-container` and `scripts/rust-lsp`; `1000`, `1000` in bare Compose / `image/Dockerfile` builds | Stable | Numeric host UID/GID used by tool services (and build-time `dev` user creation, where `0` is rejected). |
| `RUST_DEVCONTAINER` | `image/Dockerfile` (`ENV`), `scripts/in-container` | `1` inside the image; unset on host | Stable | Sentinel indicating execution inside the dev container so `scripts/in-container` runs commands directly instead of invoking Compose. |

### GitHub Actions Runner and Coverage Variables (Repository Settings)

The kit-owned `.github/workflows/gate.yml` rendered into consumer projects
reads two optional GitHub Actions repository variables (repository Settings ->
Secrets and variables -> Actions -> Variables), so private or self-hosted
repositories configure CI without patching kit-owned workflow files. The
labels in `GATE_RUNS_ON` apply to every workflow run, including
`pull_request` runs from forks, so public repositories should keep
GitHub-hosted labels:

| Variable | Default | Description |
| --- | --- | --- |
| `GATE_RUNS_ON` | `["ubuntu-latest"]` | JSON array of runner labels applied to the `gate` and `advisories` jobs via `runs-on: ${{ fromJSON(vars.GATE_RUNS_ON \|\| '["ubuntu-latest"]') }}`. The value must be valid JSON or `fromJSON` fails the workflow: use `["self-hosted", "linux"]`, or a quoted string like `"self-hosted"` for a single label (never a bare unquoted word). Set it on repositories without GitHub-hosted runners; on public repositories keep GitHub-hosted labels, since these also apply to `pull_request` runs from forks. |
| `GATE_COVERAGE_IGNORE_REGEX` | Unset | Forwarded to the `gate` job as the `GATE_COVERAGE_IGNORE_REGEX` environment variable. Set it to the same regex used for local gate runs so CI and local coverage scopes stay identical. |

### Maintainer CLI, Image-Build, and Hook Variables

These variables configure kit maintainer scripts (`scripts/`), image build
tooling (`image/install-tools.sh` when invoked directly outside `docker build`,
as `image/Dockerfile` does not forward them as `ARG`/`ENV`), and
repository-local hooks (`.factory/`). They are not required by consumer
projects. The `scripts/lib/log.sh` and `scripts/lib/analytics.sh` variables
below apply specifically to the four shell CLIs that source those libraries
(`scripts/release`, `scripts/install-into`, `scripts/promote-channel`,
`scripts/rollback-pin`) plus standalone `image/install-tools.sh` runs.

| Variable | Scope | Default | Description |
| --- | --- | --- | --- |
| `RDC_LOG_FORMAT` | `scripts/lib/log.sh` (`release`, `install-into`, `promote-channel`, `rollback-pin`), `image/install-tools.sh` | `text` | Structured logging format (`text` or `json`) written to stderr. |
| `RDC_METRICS_FILE` | `scripts/lib/log.sh` (`release`, `install-into`, `promote-channel`, `rollback-pin`), `image/install-tools.sh` | Unset (disabled) | Optional local file path for Prometheus/OpenMetrics counter/gauge output. |
| `RDC_ERROR_REPORT_FILE` | `scripts/lib/log.sh` (`release`, `install-into`, `promote-channel`, `rollback-pin`), `image/install-tools.sh` | Unset (disabled) | Optional local file path for contextual JSON error reports (breadcrumbs, `trace_id`, Bash call stack). |
| `RDC_ANALYTICS_FILE` | `scripts/lib/analytics.sh` (`release`, `install-into`, `promote-channel`, `rollback-pin`), `image/install-tools.sh` | Unset (strict no-op) | Optional local file path for opt-in JSONL usage events from those four shell CLIs and standalone `image/install-tools.sh` runs. |
| `RDC_FLAGS_FILE` | `scripts/lib/flags.sh` | `<repo>/config/feature-flags.json` | Override path to the declarative feature-flag registry. |
| `RDC_FLAG_<UPPER>` | `scripts/lib/flags.sh`, `scripts/install-into` | Value from `config/feature-flags.json` | Per-flag environment override (`1`/`true` enables, `0`/`false` disables). For example, setting `RDC_FLAG_CANARY_RING_CHANNEL` to `1` enables `--channel canary` in `scripts/install-into`. |
| `RDC_ROLLOUT_CHANNELS_FILE` | `scripts/install-into`, `scripts/promote-channel` | `<repo>/config/rollout-channels.json` | Override path to the progressive rollout channel manifest. |
| `RDC_RETRY_MAX` | `scripts/lib/retry.sh` | `3` | Total attempts per retried command invocation (integer `>= 1`; invalid values exit `2`). |
| `RDC_RETRY_BASE_DELAY` | `scripts/lib/retry.sh` | `1` | Initial exponential backoff delay in seconds (base-10 integer `>= 0`; invalid values exit `2`). |
| `RDC_RETRY_MAX_DELAY` | `scripts/lib/retry.sh` | `8` | Maximum exponential backoff delay in seconds (base-10 integer `>= 0`; invalid values exit `2`). |
| `RDC_BREAKER_THRESHOLD` | `scripts/lib/retry.sh` | `3` | Consecutive failed invocations before opening the circuit breaker (integer `>= 1`; invalid values exit `2`). |
| `RDC_BREAKER_STATE_FILE` | `scripts/lib/retry.sh` | Unset (in-memory) | Optional file path to persist circuit-breaker failure counts across subshells. |
| `RDC_PERF_REPORT` | `scripts/track-build-perf.py` | `.reports/build-perf.json` | Default JSON report path when `--report` is omitted. |
| `RDC_ALLOW_PROTECTED_EDIT` | `.factory/hooks/protect-critical-files.sh` | Unset (blocked) | Set to `1` only with explicit maintainer authorization to edit protected files (`.github/workflows/publish.yml`, `.factory/readiness-report.json`, `.factory/hooks/protect-critical-files.sh`, `.factory/settings.json`). |

### Maintainer Test-Harness Variables (Non-Contract)

Used only by repository test harnesses (`tests/`) and CI workflows (outside the
`template/`, `image/`, `scripts/`, and `.factory/` contract scan):

- `RDC_SKIP_NETWORK` (`tests/run.sh`): set to `1` to skip network-dependent
  assertions in the containerized self-test harness.
- `RDC_REPORT_DIR` (`tests/test-lsp-adapter.sh`, `.github/workflows/pr-checks.yml`,
  `.github/workflows/health-monitor.yml`): output directory for Go LSP adapter
  coverage and timing reports.
- `RDC_IMAGE_COV_MIN` (`tests/test-lsp-adapter.sh`): minimum patched-function
  coverage percentage floor for `image/rust-lsp/` (default `75`).

### Internal Shell State Variables (Non-Public)

The following variables are internal runtime state managed by `scripts/lib/`
and are not part of the public configuration contract:

- `RDC_BREADCRUMBS` (`scripts/lib/log.sh`): in-process Bash array of scrubbed error breadcrumbs.
- `RDC_ERROR_COMPONENT` (`scripts/lib/log.sh`): component name captured by `rdc_enable_error_context`.
- `_RDC_BREAKER_FAILURES` (`scripts/lib/retry.sh`): in-memory consecutive failure counter.

## 3. Local Opt-In Analytics JSONL Schema

Analytics in `rust-devcontainer` is strictly opt-in, local-only, and never
makes network calls. When `RDC_ANALYTICS_FILE` (for shell CLIs and
`image/install-tools.sh`) or `RDC_LSP_ANALYTICS_FILE` (for `rust-lsp`) is unset
or empty, every emitter is a strict no-op.

### Unified Record Schema

All three emitters (`scripts/lib/analytics.sh`, `image/install-tools.sh`, and
`image/rust-lsp/observability.go`) append one UTF-8 JSON object per line
(JSONL) with the exact same five required top-level fields:

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `timestamp` | `string` | yes | UTC RFC 3339 timestamp (`YYYY-MM-DDTHH:MM:SSZ`). |
| `component` | `string` | yes | Emitting component identifier (`install-into`, `release`, `rollback-pin`, `promote-channel`, `install-tools`, `rust-lsp`). |
| `event` | `string` | yes | `snake_case` event name (for example, `kit_installed`, `kit_installed_with_conflicts`, `kit_install_failed`, `release_invoked`, `rollback_invoked`, `channel_promote`, `channel_rollback`, `tool_installed`, `lsp_write_message`, `lsp_write_error`). |
| `trace_id` | `string` | yes | 32-hex correlation trace ID from `RDC_TRACE_ID` or auto-generated per invocation/process. |
| `properties` | `object` (`map<string, string>`) | yes | Flat string-to-string key-value map of event metadata (always a JSON object, `{}` if empty; `install-tools` and `rust-lsp` emit `{"detail":"<value>"}`). |

Example JSONL lines:

```json
{"timestamp":"2026-12-29T15:00:00Z","component":"install-into","event":"kit_installed","trace_id":"abcdef0123456789abcdef0123456789","properties":{"project":"my-project","status":"0"}}
{"timestamp":"2026-12-29T15:00:01Z","component":"install-tools","event":"tool_installed","trace_id":"abcdef0123456789abcdef0123456789","properties":{"detail":"cargo-deny"}}
{"timestamp":"2026-12-29T15:00:02Z","component":"rust-lsp","event":"lsp_write_message","trace_id":"abcdef0123456789abcdef0123456789","properties":{"detail":"textDocument/definition"}}
```

### Privacy and Security Guarantees

- **Opt-in only:** Nothing is written unless the caller explicitly configures
  `RDC_ANALYTICS_FILE` or `RDC_LSP_ANALYTICS_FILE`.
- **Local file sink only:** Events are appended only to the caller-specified
  local path; no telemetry endpoint exists in the kit or image.
- **No PII and automatic secret scrubbing:** Shell emitters scrub keys and
  values through `rdc_scrub` / `scrub_text` (redacting `*TOKEN*`, `*SECRET*`,
  `*PASSWORD*`, `Authorization: Bearer ...`, `x-access-token:...`, and GitHub
  `ghp_`/`gho_`/`ghs_`/`ghu_`/`ghr_`/`github_pat_` tokens to `[REDACTED]`).
  `rust-lsp` records only LSP JSON-RPC method names, never source code, file
  paths, or symbol contents.

## 4. Release, Upgrade, and Compatibility Policy (`v1.0.0+`)

### Kit vs. OCI Image Decoupling

Releases use two independent tag namespaces so template pins never point at
themselves:

- **OCI image tags (`image-vX.Y.Z`):** Trigger `.github/workflows/publish.yml`
  to build natively for `linux/amd64` and `linux/arm64` and publish a merged
  multi-arch OCI image index at `ghcr.io/<owner>/rust-devcontainer:X.Y.Z` with
  an immutable `sha256` digest and BuildKit SLSA provenance v1 and SPDX SBOM
  attestations.
- **Kit template tags (`vX.Y.Z`):** Written by `scripts/release`, pinning the
  image digest and versions in `template/.kit-image-digest` and
  `template/.devcontainer/compose.yaml.jinja`. Template-only releases can
  advance `vX.Y.Z` (`--kit-version`) while retaining an existing OCI image
  digest.
- **Offline drift detection:** Consumer projects run `scripts/kit-drift` during
  `just preflight` (`KIT_DRIFT=warn`) and in CI (`KIT_DRIFT=strict`), verifying
  that `.kit-image-digest`, `.devcontainer/compose.yaml`, `.copier-answers.yml`
  (`_commit`), `/etc/rust-devcontainer/version`, and `RDC_IMAGE_REF` all match.

### `copier update` Preservation and Upgrade Verification

Consumer upgrades follow a four-step contract:

1. Start from a clean Git working tree outside an active agent session and run
   `copier update`.
2. Verify that project-owned files (`_skip_if_exists`) are untouched and
   resolve any three-way merge conflicts in kit-owned files.
3. Recreate or reopen containers so Docker pulls the new pinned image digest.
4. Run `just gate` and verify exit status `0` (exit `3` / `INCOMPLETE` is never
   green).

By default, `scripts/release` gates every `v1.0.0+` release by running
`tests/run.sh core distribution` against the exact pinned OCI image
(`RDC_IMAGE=<ref>`), verifying preflight, `just gate`, downstream hooks,
`copier copy`, `_skip_if_exists` preservation, `copier update`,
`copier check-update`, and `scripts/kit-drift` end to end. Passing `--no-test`
skips that automatic run (for example when cutting a template-only release
before running the full suite separately), so maintainers must still run
`tests/run.sh core distribution` (or `tests/run.sh all`) against the pinned
image before tagging `vX.Y.Z`; GitHub Actions PR CI does not run `tests/run.sh`.

### Progressive Rollout Channels

`config/rollout-channels.json` defines three progressive promotion rings
managed by `scripts/promote-channel`:

| Channel | Target Rollout | Minimum Soak | Access |
| --- | --- | --- | --- |
| `canary` | 10% | 24 hours | Opt-in via `RDC_FLAG_CANARY_RING_CHANNEL=1` (`scripts/install-into --channel canary`) |
| `beta` | 50% | 72 hours | `scripts/install-into --channel beta` |
| `stable` | 100% | 0 hours | `scripts/install-into --channel stable` |

`scripts/promote-channel <channel> v<kit-version> --apply` updates `kit_ref`
and records `previous_ref` after verifying three preconditions: the target Git
tag exists (override with `--skip-tag-check`), the upstream channel is already
on the target `kit_ref` (`canary` must already be on the target ref before
promoting `beta`, and `beta` before `stable` — a hard ring-ordering rule not
overridden by `--force` or `--skip-tag-check`), and the upstream channel's
minimum soak window has elapsed (override with `--force`). Pass `--file <path>`
to target an alternate manifest (run `--help` for full usage);
`scripts/promote-channel --rollback <channel> --apply` reverts to
`previous_ref`.

### Semantic Versioning and Deprecation Window

Starting at `v1.0.0`, kit releases (`vX.Y.Z`) follow Semantic Versioning 2.0.0:

- **MAJOR (`v2.0.0`, ...):** Any breaking change to the frozen public contract:
  removing or renaming a `copier.yml` question, changing a question's type or
  tightening its validator so previously valid answers fail, removing a file
  from `_skip_if_exists`, removing or renaming a stable consumer-facing
  environment variable (`RDC_*` or non-prefixed) or changing its default in an
  incompatible way, or removing/retyping a required top-level analytics JSONL
  field.
- **MINOR (`v1.X.0`):** Backward-compatible additions: new optional
  `copier.yml` questions with safe defaults, new optional `RDC_*` environment
  variables, new analytics event names or optional `properties` keys, new
  `_skip_if_exists` entries, or toolchain/linter bumps in a new `image-v*`
  release (with any `msrv` default change called out in release notes).
- **PATCH (`v1.X.Y`):** Backward-compatible bug fixes in template scripts or
  configs, security/linter patch updates, and documentation fixes with no
  public schema or environment-variable contract changes.
- **Deprecation policy:** Before removing or breaking any stable `copier.yml`
  key, stable consumer-facing environment variable, or analytics JSONL field,
  maintainers must:
  1. Mark the item deprecated in `docs/contract.md` and the release notes,
     naming the replacement and migration steps.
  2. Keep the deprecated behavior working (with a warning where practical) for
     at least **one full minor release cycle and at least 30 calendar days**.
  3. Remove the deprecated item only in the next **MAJOR** release.
