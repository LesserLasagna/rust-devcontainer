---
name: kit-maintenance
description: Maintain rust-devcontainer when changing image/ toolchain pins or the Go LSP adapter, editing template/ or copier.yml, updating maintainer CI or hooks, or selecting tests/run.sh verification stages.
---

# Kit Maintenance

Follow these four steps in order, using [AGENTS.md](../../../AGENTS.md) and
[CONTRIBUTING.md](../../../CONTRIBUTING.md) as the single source of truth.

## 1. Classify the change surface

Map every planned edit before modifying files: `image/` (toolchain packaging
and Go MCP adapter), `template/` + `copier.yml` (consumer files; `_skip_if_exists`
entries are preserved on `copier update`), or maintainer tooling (`.github/`,
`scripts/`, `tests/`, `.githooks/`, docs, skills). Leave the four protected
files ([CONTRIBUTING.md](../../../CONTRIBUTING.md#pin-parity-and-protected-files))
and release tags untouched in routine PRs (use
[Releasing](../../../README.md#releasing-the-kit-maintainer) only for
intentional releases).

## 2. Confirm touched invariants

Verify each applicable invariant in
[AGENTS.md](../../../AGENTS.md#boundaries-and-conventions): 4-way Rust and
Copier parity (`python3 scripts/check-image-deps.py`), `@sha256:` digest-pinned
`FROM` lines, dual-arch (`_SHA256_AMD64` + `_SHA256_ARM64`) `image/tools.lock`
checksums and the 7-day release-age rule, offline read-only `gate`/`rust-lsp`
isolation, and disposable-fixture testing for `template/.githooks/`.

## 3. Run the smallest sufficient verification

1. **Fast host suite:** `./scripts/run-pr-checks.sh`.
2. **Targeted Docker checks** ([CONTRIBUTING.md](../../../CONTRIBUTING.md#docker-backed-pr-checks-no-full-toolchain-build)):
   `tests/lint-workflows.sh`, `tests/lint-dockerfiles.sh`, or `tests/render.sh`
   for matching surfaces; `tests/test-lsp-adapter.sh` for `image/rust-lsp/`
   (applies `compatibility.patch`, runs `go vet` and `go test -race -count=5`
   with patched-function coverage and timing metrics).
3. **Self-test stages:** smallest matching `tests/run.sh <stage>` from
   [AGENTS.md](../../../AGENTS.md#setup-and-checks), one harness per Docker
   daemon.

## 4. Completion criteria

Report work complete only when every check for the touched surface exited `0`
after the final edit (`INCOMPLETE`, exit `3` in `template/scripts/gate`, is a
failure), every cited path, flag, and stage matches current code, and no
unintended pin drift or protected-file edits occurred. Before merging a PR,
also verify `./scripts/check-pr-comments --pr <number>` exits `0`.
