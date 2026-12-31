# Coding Standards (PR Review Only)

Read this file during **PR review** (not on implementation turns; implementation
agents follow [AGENTS.md](AGENTS.md)). It defines judgement standards beyond the
deterministic validators run by `./scripts/run-pr-checks.sh`.

**Completion criterion:** Check every changed code, script, workflow, test, and
doc hunk against every applicable rule below. Report each violation with
`file:line` and a concrete failure scenario.

## 1. Test discrimination and determinism

- **Failing-path proof:** Require a failing-path test for every new branch,
  guard, or error mode that goes *red* when the behavior regresses. Assert the
  specific error condition, output, or state transition so the test cannot pass
  by side effect.
- **Observable synchronization:** Synchronize concurrent, lock, or
  background-process tests on observable state (ready files, lock probes,
  process signals, or bounded state polling) rather than fixed wall-clock
  `sleep` races.
- **Independent boundaries:** Pin time, retry, and threshold assertions with
  literal boundary values computed independently of the constant under test so
  a wrong constant or off-by-one fails the test.
- **Adversarial inputs:** Exercise tricky inputs directly in the code path under
  test: relative `-dash` paths (unmasked by absolute prefixes), unfollowed
  symlinks, and root vs non-root execution. Keep Go LSP tests running without
  `t.Skip` branches, because `tests/test-lsp-adapter.sh` counts skipped runs as
  failures.

## 2. Doc-to-code fidelity

- **Exact behavioral match:** Verify every documented CLI flag, default value,
  exit code, ordering precondition, and environment variable against the exact
  implementation lines. Keep claims neither broader nor narrower than the code.
- **Security-scope parity:** Match security reporting instructions to
  [SECURITY.md](SECURITY.md#reporting-a-vulnerability) so every in-scope class
  (escapes in `gate`, `fetch`, `rust-lsp`, or `dev`, firewall bypasses, digest,
  `scripts/kit-drift`, checksum, or attestation flaws, secret or PII leakage,
  and high-severity pinned image/tool vulnerabilities) routes to a private
  advisory instead of a public issue.
- **Inventory alignment:** When adding, renaming, or changing files, protected
  paths, or required token scopes, confirm `README.md`
  ([What each file does](README.md#what-each-file-does)), runbooks under
  `docs/runbooks/`, skills under `.factory/skills/` and `.claude/skills/`, and
  [CONTRIBUTING.md](CONTRIBUTING.md) stay aligned with the single source of
  truth.

## 3. Trust boundaries and CI/shell side effects

- **Host-scoped credentials:** Bind auth tokens and credential forwarding
  strictly to the target registry or service host, checking the actual request
  host rather than trusting redirect targets or `WWW-Authenticate` `realm`
  parameters alone.
- **Verify before mutating tags:** Confirm published multi-arch manifests,
  digests, and attestations are intact before creating or moving public release
  tags (`image-v*` or `v*`).
- **Profile-faithful Compose validation:** Evaluate Compose configurations with
  the same `--profile` flags (`--profile tools`) and override files (such as
  `compose.firewall.yaml`) used at runtime so host validation matches live
  containers.
- **Filesystem replacement invariants:** For file writes (`temp + rename` vs
  direct `os.WriteFile`), verify parent-directory writability, stale-temp
  cleanup on failure, symlink semantics (target write vs link replacement), and
  root vs non-root behavior.
- **Workflow label and concurrency safety:** Preserve hand-applied GitHub labels
  when workflows react to title or body edits (removing only labels inferred
  from the replaced title), and serialize concurrency groups across all event
  triggers that share mutable state.
- **Safe Markdown handoff to `gh`:** In scripts, workflows, and PR/review
  operations, pass Markdown bodies via `--body-file` or a single-quoted stdin
  heredoc (`<<'EOF'`) so host shells never expand backticks or `$()`.
