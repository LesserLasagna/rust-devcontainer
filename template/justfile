# Project tasks. `just gate` is the one gate that hooks, CI and agents run;
# `just check` is its fast subset for the inner loop. Both run where the
# tools are: inside the dev container, or from the host through
# `scripts/in-container just gate`.

set shell := ["bash", "-euo", "pipefail", "-c"]

# Line-coverage floor for `just gate`, in percent.
coverage_min := env("GATE_COVERAGE_MIN", "90")

# The fast inner loop: fmt, taplo, typos, gitleaks, clippy, tests.
default: check

# Fast inner loop (no coverage, doc, deny, machete or linters).
check:
    scripts/check

# The full gate. Not green unless every step ran and passed.
gate:
    GATE_COVERAGE_MIN={{ coverage_min }} scripts/gate full

# Toolchain, tools and offline readiness, before trusting anything else.
preflight:
    scripts/preflight.sh

# Format Rust and TOML in place.
fmt:
    cargo fmt --all
    taplo fmt

# RustSec advisories (network: fetches the advisory database). From the host:
# scripts/in-container --network just audit.
audit:
    cargo deny check advisories

# Public API breakage against a git revision (default: the crates.io release).
semver baseline="":
    cargo semver-checks --workspace {{ if baseline == "" { "" } else { "--baseline-rev " + baseline } }}

# Mutation testing of the lines changed since BASE.
mutants base="origin/main":
    git diff "{{ base }}...HEAD" >"${CARGO_TARGET_DIR:-target}/mutants.diff"
    cargo mutants --workspace --in-diff "${CARGO_TARGET_DIR:-target}/mutants.diff" --output "${CARGO_TARGET_DIR:-target}"

# Every feature combination compiles (cargo-hack powerset).
hack:
    cargo hack check --workspace --feature-powerset --all-targets --locked

# Is a newer kit release available? Host only, networked; never in the gate.
kit-status:
    scripts/kit-status

# Use the repository's git hooks (refuses to replace another hooks setup).
hooks:
    scripts/install-hooks
