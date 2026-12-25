# Maintainer tasks for the rust-devcontainer repository itself (kit, image/,
# and tools/). Distinct from template/justfile, which Copier renders into
# consumer Rust projects.

set shell := ["bash", "-euo", "pipefail", "-c"]

# Show available maintainer recipes.
default:
    @just --list

# Fast maintainer checks across kit scripts, workflows, Dockerfiles, and docs.
check: docs-check check-kit
    tests/lint-dockerfiles.sh

# Kit unit checks: shellcheck, AGENTS.md, file sizes, workflows, Copier render.
check-kit:
    bash -c 'mapfile -d "" -t files < <(git ls-files -z); scripts=(); for f in "${files[@]}"; do [[ -f "$f" && ! -L "$f" ]] || continue; if [[ "$f" == *.sh ]]; then scripts+=("$f"); continue; fi; IFS= read -r first < "$f" || continue; case "$first" in "#!/usr/bin/env bash"|"#!/bin/bash"|"#!/usr/bin/env sh"|"#!/bin/sh") scripts+=("$f") ;; esac; done; shellcheck -x -- "${scripts[@]}"'
    python3 scripts/check-agents.py
    python3 scripts/check-large-files.py
    python3 scripts/check-debt-markers.py
    python3 scripts/check-duplicates.py
    python3 scripts/check-test-conventions.py
    tests/test-labels.sh
    python3 scripts/check-factory-spec.py
    scripts/test-build-wiki
    tests/lint-workflows.sh
    tests/render.sh

# Image unit checks: lint Dockerfiles, check image deps/quality, and run Go LSP tests.
check-image:
    tests/lint-dockerfiles.sh
    python3 scripts/check-image-deps.py
    python3 scripts/check-image-quality.py
    tests/test-lsp-adapter.sh

# Profile the patched Go LSP adapter tests with pprof (writes to .reports/lsp-pprof).
profile-image out=".reports/lsp-pprof":
    scripts/profile-lsp-adapter.sh {{ out }}

# Track render smoke timing against the CI performance budget.
perf-render budget="180":
    python3 scripts/track-build-perf.py --name copier-render --budget-seconds {{ budget }} -- tests/render.sh

# Check pinned release consistency and live GHCR manifest availability.
health:
    python3 scripts/check-release-health.py

# Tools unit checks: lint tools/copier/Dockerfile with repository Hadolint config.
check-tools:
    tests/lint-dockerfiles.sh

# Regenerate docs/reference.md from authoritative repository files.
docs:
    python3 scripts/generate-docs.py

# Fail if docs/reference.md is out of date.
docs-check:
    python3 scripts/generate-docs.py --check

# Generate GitHub Wiki Markdown pages deterministically.
wiki out=".reports/wiki":
    scripts/build-wiki {{ out }}

# Run the containerized kit self-test harness (core|lsp|firewall|distribution|lint|all).
selftest stage="all":
    tests/run.sh {{ stage }}
