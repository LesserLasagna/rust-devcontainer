# Stage: Implement

Implement the approved specification cleanly on a dedicated feature branch from
current `origin/main`.

## Procedure
1. Work inside an isolated clone or worktree, make minimal, idiomatic edits
   matching [`AGENTS.md`](../../AGENTS.md), and touch only files within the
   approved ownership scope (use bounded `PR_CHECKS_JOBS=3` when sharing a
   host and run `./tests/run.sh` exclusively per Docker daemon).
2. Keep `docs/reference.md` synchronized (`python3 scripts/generate-docs.py`)
   whenever `copier.yml`, Dockerfiles, `image/tools.lock`, `pr-checks.yml`, or
   `tests/run.sh` changes.
3. Run fast maintainer checks (`scripts/run-pr-checks.sh`,
   `tests/lint-workflows.sh`, `tests/lint-dockerfiles.sh`, `tests/render.sh`)
   plus `tests/test-lsp-adapter.sh` and the targeted `./tests/run.sh <stage|all>`
   stage(s) when `image/`, `template/`, or sandbox configs change.
4. Commit using Conventional Commit subjects with the configured Git identity.

Route to `score` once all required local checks pass.
