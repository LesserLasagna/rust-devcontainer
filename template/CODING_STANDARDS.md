# Coding Standards (PR Review Only)

Read this file during **PR review** (not on implementation turns; implementation
agents follow `AGENTS.md`). It defines judgement standards beyond the
deterministic checks enforced by `just gate` (`rustfmt`, `clippy`, `taplo`,
`typos`, `gitleaks`, `cargo-deny`, `cargo-machete`).

**Completion criterion:** Check every changed code, script, workflow, test, and
doc hunk against every applicable rule below. Report each violation with
`file:line` and a concrete failure scenario.

## 1. Test discrimination, determinism, and process/signal safety

- **Failing-path proof:** Require a failing-path test for every new branch,
  guard, or error mode that goes *red* when the behavior regresses. Assert the
  specific error condition, output, or state transition so the test cannot pass
  by side effect.
- **Observable synchronization:** Synchronize concurrent, lock, or
  background-process tests on observable state (ready files, lock probes,
  pidfiles, channels, or bounded state polling) rather than fixed wall-clock
  `sleep` races.
- **Independent boundaries:** Pin time, retry, and threshold assertions with
  literal boundary values computed independently of the constant under test so
  a wrong constant or off-by-one fails the test.
- **Process-spawning hygiene:** Avoid `ETXTBSY` ("Text file busy") flakes in
  multi-threaded test binaries by copying fake executables through a child
  process (`cp`) instead of executing paths written via `std::fs::write`. Steer
  fakes with files beside the script rather than process-global env vars, and
  bound every external command (spawn + `try_wait` deadline + kill, instead of
  unbounded `.output()`).
- **Signal and child-lifecycle safety:** Spawn worker children in their own
  process group (`process_group(0)`), clear recorded PIDs before waiting to
  avoid signalling a recycled PID, check cancellation before and after spawn,
  and latch termination only after delivering a signal. In real-signal
  integration tests, isolate sessions with `setsid` (`// SAFETY:` comment where
  permitted), wait for a pidfile before signalling, space repeated signals by a
  few ms, reap children before reading piped stderr, and count forced-exit
  interrupts atomically while cleaning only temporary files this run created.

## 2. Error handling, API boundaries, and doc-to-code fidelity

- **Contextual errors, no silent swallowing:** Verify fallible paths propagate
  typed, contextual errors rather than silently falling back, discarding error
  details, or masking failures as defaults.
- **Justified lint expectations:** Any `#[expect(lint_name, reason = "...")]`
  must target the narrowest item with a concrete invariant explanation, never a
  broad suppression hiding real bugs.
- **Public API contracts:** Confirm public docs accurately state `# Errors` and
  `# Panics` conditions and that documented CLI flags, defaults, exit codes,
  and environment variables match the exact implementation.

## 3. Trust boundaries, filesystem invariants, and supply-chain discipline

- **Filesystem replacement invariants:** For file writes (`temp + rename` vs
  direct write), verify parent-directory writability, stale-temp cleanup on
  failure, symlink semantics (target write vs link replacement), and non-root
  behavior.
- **Honest gate and coverage scope:** Confirm no check, lint, or coverage floor
  was weakened without explicit justification. When `GATE_COVERAGE_IGNORE_REGEX`
  is set, verify the pattern excludes only genuinely untestable display, GUI,
  or entrypoint glue rather than core business logic.
- **Host-scoped credentials and dependencies:** Bind auth tokens strictly to
  intended hosts, keep secrets out of logs and error reports, and verify newly
  added crate releases are justified and at least seven days old.
