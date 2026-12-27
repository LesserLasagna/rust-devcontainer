# rust-devcontainer

A strict Rust development environment for AI coding agents and the humans
next to them. It has two halves:

- **The image** (`image/`). A prebuilt container image published to
  `ghcr.io/<owner>/rust-devcontainer` and pinned by digest. It holds the
  pinned toolchain with rustfmt, clippy, rust-src, rust-analyzer and
  llvm-tools, every gate tool, the linters, and an offline rust-analyzer MCP
  adapter. The toolchain is read-only, and the image runs as a non-root user.
- **The template** (`template/`). The files each project vendors through
  [copier](https://copier.readthedocs.io/). These are the devcontainer and
  compose stack that run the pinned image, the gate (`just gate`), preflight,
  git hooks, lint configs, `AGENTS.md`, the agent's LSP wiring and CI.

The image never contains the template, and the template pins the image. A
project moves to a new kit release with `copier update`.

## Quick start (a project)

```sh
# 1. Copy the template. copier runs in a container; nothing goes on the host.
scripts/install-into --vcs-ref v0.2.3 /path/to/project   # -d with_firewall=true ...

# 2. In the project: merge Cargo.lints.toml into Cargo.toml, commit a Cargo.lock.
docker login ghcr.io                     # only if the image package is private
scripts/in-container just preflight      # or open the folder in the devcontainer
scripts/in-container just gate
scripts/install-hooks
```

Copier asks for these values: `project_name`, `msrv` (clippy.toml),
`coverage_min` (the gate's floor, default 90), `with_firewall` (default false)
and `with_lsp` (default true).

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

1. Push `image-vX.Y.Z`. `.github/workflows/publish.yml` builds `image/`,
   pushes `ghcr.io/<owner>/rust-devcontainer:X.Y.Z` with the OCI version label,
   and prints the digest in the job summary.
2. Run `scripts/release VERSION [DIGEST] [--kit-version KVER] [--image ghcr.io/<owner>/rust-devcontainer] [--no-test]`.
   If `DIGEST` is omitted, the script resolves it from GHCR for `VERSION`.
   Pass `--kit-version KVER` for a template-only release that retains an
   existing OCI image `VERSION` and digest without pushing a new `image-v*`
   tag. It writes the pins into `template/.kit-image-digest` and
   `template/.devcontainer/compose.yaml.jinja`, runs `tests/run.sh core`
   against that exact image (unless `--no-test` is passed), and prints the
   commit, tag (`vKVER`, defaulting to `vVERSION`) and push commands. It runs
   none of them itself.

Until the first release, the template holds a placeholder,
`ghcr.io/OWNER/rust-devcontainer@sha256:000…`. kit-drift reports it as drift.

If a publish fails or a released image is bad, see the
[image release recovery runbook](docs/runbooks/image-release-recovery.md).

## What each file does

| Path | Purpose |
|---|---|
| `image/Dockerfile` | The image. Every base image is pinned by digest. The linters (shellcheck, hadolint, actionlint, editorconfig-checker, gitleaks, taplo) are copied from their own digest-pinned images. cargo-mutants is built with `cargo install --locked`. The toolchain is `chmod -R go-w`. `RUSTUP_AUTO_INSTALL=0`. The image runs as the non-root `dev` user (uid from `HOST_UID`, default 1000). |
| `image/tools.lock` | The single list of downloaded binaries: version, sha256, and where each hash was checked. |
| `image/install-tools.sh` | Build-time download and `sha256sum --check` of `tools.lock`. |
| `image/rust-lsp/` | The compatibility patch and its regression test for isaacphi/mcp-language-server v0.1.1. |
| `copier.yml` | Template questions, `_subdirectory: template`, and `_skip_if_exists` for the files a project owns (AGENTS.md, deny.toml, lints snippet, typos and gitleaks configs, nextest config, Claude settings). |
| `template/.devcontainer/` | `compose.yaml` with four services (`dev`, `fetch`, `gate`, `rust-lsp`), `devcontainer.json` (rust-analyzer settings and extensions), the opt-in `compose.debug.yaml` (ptrace and perf), and, optionally, the egress firewall. |
| `template/justfile`, `scripts/gate`, `scripts/check` | `just gate` and `just check`, plus the optional `audit`, `semver`, `mutants`, `hack` and `kit-status` recipes. |
| `template/scripts/preflight.sh` | Checks that the toolchain matches `rust-toolchain.toml`, that each listed component is installed, and that every tool is present. Then runs `cargo fetch --locked`, proves the workspace resolves offline, and runs kit-drift. It never installs anything. |
| `template/scripts/in-container` | Runs a command in the hardened `gate` service from the host: read-only tree, no network, after a networked `cargo fetch`. Inside the devcontainer it runs the command directly. |
| `template/.githooks/` | `commit-msg` enforces Conventional Commits and rejects AI attribution. `pre-commit` runs `just check` on the staged snapshot. `pre-push` runs `just gate` on each pushed tip. `scripts/install-hooks` refuses to replace an existing hooks setup. |
| `template/scripts/rust-lsp`, `.mcp.json`, `.claude/settings.json` | The agent's offline, read-only rust-analyzer over MCP. `edit_file` and `rename_symbol` are denied. `scripts/check-rust-lsp SYMBOL FILE` is the end-to-end smoke test. |
| `template/AGENTS.md.jinja`, `CLAUDE.md` | Agent rules covering preflight, the gate, lint policy, LSP use, pitfalls in tests that spawn processes, and parallel worktrees. |
| `template/*.toml`, `.editorconfig`, … | rustfmt (stable options only), clippy, deny, nextest, typos, taplo, gitleaks, hadolint. `Cargo.lints.toml` is a snippet to paste into Cargo.toml. |
| `examples/claude-stop-hook/` | An optional Claude Code Stop hook that runs `just check` before the agent may stop. It is not installed anywhere. |
| `tools/copier/Dockerfile` | Pinned copier (9.19.1) on a digest-pinned Python image, used by `install-into` and the self-test. |
| `.devcontainer/` | Lightweight maintainer dev container for developing this repository itself (distinct from `template/.devcontainer/`). |
| `justfile` | Root maintainer task runner orchestrating checks across the kit, `image/`, `tools/`, and generated docs (distinct from `template/justfile`). |
| `docs/reference.md` | Generated [repository reference](docs/reference.md) covering Copier options, pinned images, `image/tools.lock`, PR checks, and self-test stages (`scripts/generate-docs.py`). |
| `tests/run.sh` | The kit's self-test. See below. |

## Gate

`just gate` runs these steps in order:

1. fmt
2. taplo
3. typos
4. editorconfig-checker
5. gitleaks
6. clippy (`--workspace --all-targets --all-features --locked -- -D warnings`)
7. nextest under llvm-cov, plus doc tests
8. `cargo doc` with `-D warnings`
9. `cargo deny` (bans, licenses and sources, offline)
10. cargo-machete
11. the coverage floor
12. shellcheck, actionlint and hadolint, when the tree has files for them

It exits 0 only when every step ran and passed. A failing step exits 1. A step
that could not run makes the gate INCOMPLETE and exits 3; it is never reported
green. RustSec advisories need the network, so they run in `just audit`
(`scripts/in-container --network just audit` from the host) and in a separate
CI job, never in the gate.

## Security model

- Every service runs with `cap_drop: ALL`, `no-new-privileges`, Docker's
  default seccomp profile, a pids, memory and CPU limit, and a
  `nosuid,nodev` tmpfs on `/tmp`. `/tmp` is `exec`, so tests can run fake
  binaries. There is no sudo and no Docker socket in the container. ptrace and
  perf are available only through `compose.debug.yaml`.
- `gate` and `rust-lsp` run with no network, a read-only root filesystem, a
  read-only checkout, and `cargo-home` mounted read-only (with an ephemeral
  per-container `CARGO_HOME` keeping unpacked sources in each service's own
  target volume), as the host's uid. `fetch` is the only networked step, sees
  the checkout read-only, and also uses an ephemeral `CARGO_HOME` symlinking
  only `registry/cache`, `registry/index`, and `git/db` so no service can plant
  `config.toml` into `fetch`.
- The firewall (`with_firewall`) is opt-in. It is a root sidecar with
  `NET_ADMIN` that owns the network namespace `dev` joins. It restricts DNS
  (port 53) to the upstream resolvers configured in `/etc/resolv.conf`, plus
  HTTPS to crates.io, static.crates.io, index.crates.io, github.com and
  static.rust-lang.org (`RDC_FIREWALL_ALLOW`). Everything else is dropped,
  including IPv6, and its self-test refuses to start if example.com is
  reachable.
- The toolchain cannot be modified from inside the container (`go-w`). A
  missing toolchain is an error, not a download.

## Self-test

`tests/run.sh [core|lsp|firewall|distribution|lint|all]` runs on the host with
Docker. It builds `image/` locally, releases a throwaway git copy of the kit as
v0.1.0 with a fake digest, installs it into a copy of `tests/sample-crate`
through copier, and then checks the following:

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
  (restart the sidecar), and DNS remains an exfiltration channel.
- Several dev containers of one project share a target volume. Set
  `RDC_TARGET_VOLUME` per worktree when they build at the same time. The
  hooks' gate serializes itself with a lock and rebuilds the workspace crates.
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
