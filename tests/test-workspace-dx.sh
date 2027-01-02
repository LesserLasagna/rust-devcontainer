#!/usr/bin/env bash
# Verify multi-crate workspace optimizations in template/scripts/{gate,check,preflight.sh},
# template/justfile, and offline/read-only sandbox invariants in compose.yaml.jinja.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. Verify template/justfile, template/scripts/check, and template/AGENTS.md.jinja wiring
grep -qE '^check \*args:' "$root/template/justfile" || {
  echo "FAIL: template/justfile missing variadic check recipe" >&2
  exit 1
}
grep -qE '^check-pkg pkg:' "$root/template/justfile" || {
  echo "FAIL: template/justfile missing check-pkg recipe" >&2
  exit 1
}
grep -qE '^preflight \*args:' "$root/template/justfile" || {
  echo "FAIL: template/justfile missing variadic preflight recipe" >&2
  exit 1
}
grep -qE '^preflight-pkg pkg:' "$root/template/justfile" || {
  echo "FAIL: template/justfile missing preflight-pkg recipe" >&2
  exit 1
}
grep -q 'scripts/gate full' "$root/template/justfile" || {
  echo "FAIL: template/justfile gate recipe must invoke scripts/gate full" >&2
  exit 1
}
grep -q 'gate" check "\$@"' "$root/template/scripts/check" || {
  echo "FAIL: template/scripts/check must forward arguments to scripts/gate check" >&2
  exit 1
}
grep -q 'just check-pkg' "$root/template/AGENTS.md.jinja" || {
  echo "FAIL: template/AGENTS.md.jinja should document just check-pkg" >&2
  exit 1
}
grep -q 'just preflight-pkg' "$root/template/AGENTS.md.jinja" || {
  echo "FAIL: template/AGENTS.md.jinja should document just preflight-pkg" >&2
  exit 1
}

# 2. Verify offline/read-only sandbox invariants in template/.devcontainer/compose.yaml.jinja
python3 - "$root/template/.devcontainer/compose.yaml.jinja" <<'PY'
from pathlib import Path
import re
import sys

raw = Path(sys.argv[1]).read_text(encoding="utf-8")
rendered = raw.replace("{{ project_slug }}", "demo-ws").replace("{{ coverage_min }}", "90")
rendered = re.sub(r"\{%-?\s*if\s+with_lsp\s*%\}", "", rendered)
rendered = re.sub(r"\{%-?\s*if\s+with_firewall\s*%\}", "", rendered)
rendered = re.sub(r"\{%-?\s*endif\s*%\}", "", rendered)
lines = rendered.splitlines()


def extract_block(header_pattern, start_idx=0, indent=0):
    prefix = " " * indent
    for idx in range(start_idx, len(lines)):
        if re.match(header_pattern, lines[idx]):
            block = []
            for j in range(idx + 1, len(lines)):
                line = lines[j]
                if line.strip() and not line.lstrip().startswith("#"):
                    lead = len(line) - len(line.lstrip(" "))
                    if lead <= indent:
                        break
                block.append(line)
            return "\n".join(block)
    raise AssertionError(f"missing block matching {header_pattern!r}")


hardening = extract_block(r"^x-hardening:")
assert "cap_drop: [ALL]" in hardening, "x-hardening must drop all capabilities"
assert 'security_opt: ["no-new-privileges:true"]' in hardening, "x-hardening must set no-new-privileges"

offline_ep = extract_block(r"^x-offline-cargo-entrypoint:")
assert "CARGO_HOME=/tmp/cargo-home" in offline_ep, "offline entrypoint must isolate CARGO_HOME in /tmp"
assert "/cache/target/.cargo-src" in offline_ep, "offline entrypoint must keep unpacked sources in target volume"
assert "/cache/target/.cargo-git-checkouts" in offline_ep, "offline entrypoint must keep git checkouts in target volume"

services_idx = next(i for i, l in enumerate(lines) if l == "services:")
for svc_name, target_vol in (("gate", "gate-target"), ("rust-lsp", "lsp-target")):
    block = extract_block(rf"^  {re.escape(svc_name)}:\s*$", start_idx=services_idx, indent=2)
    assert "*hardening" in block, f"{svc_name}: must inherit *hardening"
    assert "*offline-cargo-entrypoint" in block, f"{svc_name}: must inherit *offline-cargo-entrypoint"
    assert re.search(r"^\s+network_mode:\s*none\s*$", block, re.M), f"{svc_name}: network_mode must be none"
    assert re.search(r"^\s+read_only:\s*true\s*$", block, re.M), f"{svc_name}: read_only must be true"
    assert re.search(r'^\s+CARGO_NET_OFFLINE:\s*"true"\s*$', block, re.M), f"{svc_name}: CARGO_NET_OFFLINE must be true"
    assert re.search(r"^\s+-\s+cargo-home:/cache/cargo:ro\s*$", block, re.M), f"{svc_name}: cargo-home must be mounted :ro"
    assert re.search(rf"^\s+-\s+{re.escape(target_vol)}:/cache/target\s*$", block, re.M), (
        f"{svc_name}: must mount {target_vol}:/cache/target"
    )
    # Bind mount must include read_only: true
    assert re.search(r"type:\s*bind[\s\S]*?read_only:\s*true", block), f"{svc_name}: workspace bind mount must be read_only"

fetch_block = extract_block(r"^  fetch:\s*$", start_idx=services_idx, indent=2)
assert re.search(r"^\s+read_only:\s*true\s*$", fetch_block, re.M), "fetch: read_only must be true"
assert re.search(r"type:\s*bind[\s\S]*?read_only:\s*true", fetch_block), "fetch: workspace bind mount must be read_only"
assert "CARGO_HOME=/tmp/cargo-home" in fetch_block, "fetch: must isolate CARGO_HOME in /tmp"

volumes_block = extract_block(r"^volumes:\s*$")
for expected in (
    "name: ${RDC_CARGO_HOME_VOLUME:-demo-ws-cargo-home}",
    "name: ${RDC_TARGET_VOLUME:-demo-ws-target}",
    "name: ${RDC_GATE_TARGET_VOLUME:-demo-ws-gate-target}",
    "name: ${RDC_LSP_TARGET_VOLUME:-demo-ws-lsp-target}",
):
    assert expected in volumes_block, f"volumes: missing {expected!r}"

xenv_block = extract_block(r"^x-env:")
assert re.search(r"^\s+GATE_COVERAGE_IGNORE_REGEX:\s+\$\{GATE_COVERAGE_IGNORE_REGEX:-\}\s*$", xenv_block, re.M), (
    "x-env must forward GATE_COVERAGE_IGNORE_REGEX with an empty default"
)
PY

# 3. Exercise multi-crate virtual workspace fixture without Docker
ws="$tmp/workspace"
mkdir -p "$ws/scripts" "$ws/crates/ws-core/src" "$ws/crates/ws-cli/src" "$tmp/bin" "$tmp/target"
cp "$root/template/scripts/gate" "$root/template/scripts/check" "$root/template/scripts/preflight.sh" "$ws/scripts/"
chmod +x "$ws/scripts/gate" "$ws/scripts/check" "$ws/scripts/preflight.sh"

cat >"$ws/Cargo.toml" <<'TOML'
[workspace]
members = ["crates/ws-core", "crates/ws-cli"]
resolver = "2"
TOML
touch "$ws/Cargo.lock"
cat >"$ws/rust-toolchain.toml" <<'TOML'
[toolchain]
channel = "1.100.1"
components = ["rustfmt", "clippy"]
TOML

# Fake tool shims that record cargo invocations and emit realistic multi-crate metadata
log_file="$tmp/cargo.log"
step_log="$tmp/steps.log"
meta_count_file="$tmp/meta.count"
meta_mode_file="$tmp/meta.mode"
printf 'with-id\n' >"$meta_mode_file"
cat >"$tmp/bin/cargo" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'JOBS=%s INC=%s DEBUG=%s ARGS=%s\n' "\${CARGO_BUILD_JOBS:-}" "\${CARGO_INCREMENTAL:-}" "\${CARGO_PROFILE_DEV_DEBUG:-}" "\$*" >>"$log_file"
case "\${1:-}" in
  --version)
    printf 'cargo 1.100.1\n'
    ;;
  metadata)
    n=0
    [ -f "$meta_count_file" ] && n=\$(cat "$meta_count_file")
    printf '%d\n' "\$((n + 1))" >"$meta_count_file"
    if [ "\$(cat "$meta_mode_file")" = "version-only" ]; then
      cat <<'JSON'
{
  "packages": [
    {"name": "ws-core", "version": "0.1.0", "targets": [{"kind": ["lib"]}]},
    {"name": "ws-cli", "version": "0.2.0", "targets": [{"kind": ["bin"]}]}
  ]
}
JSON
    else
      cat <<'JSON'
{
  "packages": [
    {"id": "path+file:///ws/crates/ws-core#0.1.0", "name": "ws-core", "version": "0.1.0", "targets": [{"kind": ["lib"]}]},
    {"id": "path+file:///ws/crates/ws-cli#0.2.0", "name": "ws-cli", "version": "0.2.0", "targets": [{"kind": ["bin"]}]}
  ]
}
JSON
    fi
    ;;
  deny)
    printf 'deny\n' >>"$step_log"
    [ "\${FAKE_DENY_FAIL:-0}" != 1 ]
    ;;
  machete)
    printf 'machete\n' >>"$step_log"
    ;;
  clippy)
    printf 'clippy\n' >>"$step_log"
    ;;
  llvm-cov)
    printf 'llvm-cov:%s\n' "\${2:-}" >>"$step_log"
    ;;
  doc)
    printf 'doc\n' >>"$step_log"
    ;;
  fmt|nextest|test|clean|fetch)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$tmp/bin/cargo"

mkdir -p "$tmp/sysroot/lib/rustlib/src/rust/library/core"
cat >"$tmp/bin/rustc" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  --version) printf 'rustc 1.100.1 (test)\n' ;;
  -vV) printf 'host: x86_64-unknown-linux-gnu\n' ;;
  --print) printf '%s\n' "$tmp/sysroot" ;;
esac
EOF
chmod +x "$tmp/bin/rustc"

cat >"$tmp/bin/rustup" <<'EOF'
#!/usr/bin/env bash
printf 'rustfmt-x86_64-unknown-linux-gnu\nclippy-x86_64-unknown-linux-gnu\n'
EOF
chmod +x "$tmp/bin/rustup"

sc_log="$tmp/shellcheck.log"
hl_log="$tmp/hadolint.log"
for tool in rustfmt rustdoc cargo-clippy cargo-nextest cargo-llvm-cov cargo-deny cargo-machete \
  rust-analyzer just taplo typos gitleaks editorconfig-checker shellcheck actionlint hadolint; do
  cat >"$tmp/bin/$tool" <<EOF
#!/usr/bin/env bash
if [ "$tool" = "shellcheck" ] && [ "\${1:-}" != "--version" ]; then
  printf 'shellcheck\n' >>"$step_log"
  printf '%s\n' "\$@" >>"$sc_log"
elif [ "$tool" = "hadolint" ] && [ "\${1:-}" != "--version" ]; then
  printf 'hadolint\n' >>"$step_log"
  printf '%s\n' "\$@" >>"$hl_log"
elif [ "$tool" = "actionlint" ] && [ "\${1:-}" != "--version" ]; then
  printf 'actionlint\n' >>"$step_log"
fi
printf '%s 1.0.0\n' "$tool"
EOF
  chmod +x "$tmp/bin/$tool"
done

export PATH="$tmp/bin:$PATH"
export CARGO_TARGET_DIR="$tmp/target"
export RUSTUP_AUTO_INSTALL=0

# 3a. Full gate must reject package scoping (-p)
set +e
full_scoped_out=$("$ws/scripts/gate" full -p ws-core 2>&1)
full_scoped_rc=$?
set -e
test "$full_scoped_rc" -eq 2 || {
  echo "FAIL: full gate with -p should exit 2, got $full_scoped_rc ($full_scoped_out)" >&2
  exit 1
}

# 3b. Invalid RDC_CARGO_BUILD_JOBS and GATE_LOCK_WAIT must exit 2
set +e
bad_jobs_out=$(RDC_CARGO_BUILD_JOBS=0 "$ws/scripts/gate" check 2>&1)
bad_jobs_rc=$?
set -e
test "$bad_jobs_rc" -eq 2 || {
  echo "FAIL: RDC_CARGO_BUILD_JOBS=0 should exit 2, got $bad_jobs_rc ($bad_jobs_out)" >&2
  exit 1
}
for bad_wait in abc -1 1.2.3 .; do
  set +e
  bad_wait_out=$(GATE_LOCK_WAIT="$bad_wait" "$ws/scripts/gate" check 2>&1)
  bad_wait_rc=$?
  set -e
  test "$bad_wait_rc" -eq 2 || {
    echo "FAIL: GATE_LOCK_WAIT=$bad_wait should exit 2, got $bad_wait_rc ($bad_wait_out)" >&2
    exit 1
  }
done

# 3c. Unknown package in check mode must fail with available members
set +e
unknown_out=$("$ws/scripts/check" -p nonexistent 2>&1)
unknown_rc=$?
set -e
test "$unknown_rc" -eq 1 || {
  echo "FAIL: unknown package should exit 1, got $unknown_rc" >&2
  exit 1
}
grep -q 'unknown workspace package nonexistent' <<<"$unknown_out" || {
  echo "FAIL: missing unknown package error: $unknown_out" >&2
  exit 1
}

# 3d. Package-scoped check on lib crate ws-core: runs clippy, nextest, doc tests; caches metadata; honors jobs/incremental
: >"$log_file"
rm -f "$meta_count_file"
out_core=$(RDC_CARGO_BUILD_JOBS=2 "$ws/scripts/check" -p ws-core)
grep -q 'check (packages: ws-core): passed' <<<"$out_core" || {
  echo "FAIL: expected scoped summary for ws-core: $out_core" >&2
  exit 1
}
grep -q 'JOBS=2 INC=1 DEBUG= ARGS=clippy -p ws-core --all-targets --all-features --locked -- -D warnings' "$log_file" || {
  echo "FAIL: clippy did not run scoped with JOBS=2 INC=1" >&2
  cat "$log_file" >&2
  exit 1
}
grep -q 'ARGS=nextest run .* -p ws-core --all-features --locked' "$log_file" || {
  echo "FAIL: nextest did not run scoped to ws-core" >&2
  cat "$log_file" >&2
  exit 1
}
grep -q 'ARGS=test --doc -p ws-core --all-features --locked' "$log_file" || {
  echo "FAIL: doc tests did not run for lib crate ws-core" >&2
  cat "$log_file" >&2
  exit 1
}
test "$(cat "$meta_count_file")" -eq 1 || {
  echo "FAIL: expected cargo metadata to be cached (1 call), got $(cat "$meta_count_file")" >&2
  exit 1
}

# 3e. Package-scoped check on bin-only crate ws-cli: skips doc tests
: >"$log_file"
out_cli=$("$ws/scripts/check" -p ws-cli)
grep -q 'check (packages: ws-cli): passed' <<<"$out_cli" || {
  echo "FAIL: expected scoped summary for ws-cli: $out_cli" >&2
  exit 1
}
grep -q 'ARGS=clippy -p ws-cli --all-targets --all-features --locked -- -D warnings' "$log_file" || {
  echo "FAIL: clippy did not run scoped to ws-cli" >&2
  exit 1
}
if grep -q 'ARGS=test --doc' "$log_file"; then
  echo "FAIL: doc tests should be skipped for bin-only crate ws-cli" >&2
  cat "$log_file" >&2
  exit 1
fi

# 3f. GATE_SNAPSHOT=1 uses unambiguous package specs in clean_local, sets INC=0 and DEBUG=line-tables-only
: >"$log_file"
GATE_SNAPSHOT=1 "$ws/scripts/gate" check >/dev/null
clean_lines=$(grep -c 'ARGS=clean --locked --offline -p path+file:///ws/crates/ws-core#0.1.0 -p path+file:///ws/crates/ws-cli#0.2.0' "$log_file" || true)
test "$clean_lines" -eq 1 || {
  echo "FAIL: expected 1 batched cargo clean call with unambiguous pkgid specs, got $clean_lines" >&2
  cat "$log_file" >&2
  exit 1
}
grep -q 'INC=0 DEBUG=line-tables-only ARGS=clippy --workspace' "$log_file" || {
  echo "FAIL: expected CARGO_INCREMENTAL=0 and CARGO_PROFILE_DEV_DEBUG=line-tables-only under GATE_SNAPSHOT=1" >&2
  cat "$log_file" >&2
  exit 1
}

# Fallback to name@version when metadata omits .id, and respect user CARGO_PROFILE_DEV_DEBUG override
printf 'version-only\n' >"$meta_mode_file"
: >"$log_file"
GATE_SNAPSHOT=1 CARGO_PROFILE_DEV_DEBUG=2 "$ws/scripts/gate" check >/dev/null
grep -q 'ARGS=clean --locked --offline -p ws-core@0.1.0 -p ws-cli@0.2.0' "$log_file" || {
  echo "FAIL: expected name@version fallback in clean_local" >&2
  cat "$log_file" >&2
  exit 1
}
grep -q 'INC=0 DEBUG=2 ARGS=clippy --workspace' "$log_file" || {
  echo "FAIL: user CARGO_PROFILE_DEV_DEBUG override was not preserved" >&2
  cat "$log_file" >&2
  exit 1
}
printf 'with-id\n' >"$meta_mode_file"

# Interactive GATE_SNAPSHOT=0 must leave CARGO_PROFILE_DEV_DEBUG untouched
: >"$log_file"
env -u CARGO_PROFILE_DEV_DEBUG GATE_SNAPSHOT=0 "$ws/scripts/gate" check >/dev/null
grep -q 'INC=1 DEBUG= ARGS=clippy --workspace' "$log_file" || {
  echo "FAIL: GATE_SNAPSHOT=0 should leave CARGO_PROFILE_DEV_DEBUG unset" >&2
  cat "$log_file" >&2
  exit 1
}

# 3g. preflight.sh reports multi-crate workspace members and validates -p PKG
pf_ok=$(PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh" -p ws-core)
grep -q 'multi-crate workspace (2 members): ws-core ws-cli' <<<"$pf_ok" || {
  echo "FAIL: preflight did not report multi-crate workspace members: $pf_ok" >&2
  exit 1
}
grep -q 'workspace package: ws-core' <<<"$pf_ok" || {
  echo "FAIL: preflight did not confirm workspace package ws-core: $pf_ok" >&2
  exit 1
}

set +e
pf_bad=$(PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh" -p missing-crate 2>&1)
pf_bad_rc=$?
set -e
test "$pf_bad_rc" -eq 1 || {
  echo "FAIL: preflight with unknown package should exit 1, got $pf_bad_rc" >&2
  exit 1
}
grep -q "workspace package 'missing-crate' not found" <<<"$pf_bad" || {
  echo "FAIL: preflight did not report missing package: $pf_bad" >&2
  exit 1
}

# 3h. scripts/gate always acquires $target/.gate.lock even when GATE_SNAPSHOT=0,
# prints a waiting notice, accepts whole or fractional GATE_LOCK_WAIT seconds,
# and exits 3 (INCOMPLETE) with a clear message on timeout.
lock_target="$tmp/lock-target"
mkdir -p "$lock_target"
(
  flock -x 9
  for wait_val in 0.05 1; do
    set +e
    locked_out=$(CARGO_TARGET_DIR="$lock_target" GATE_SNAPSHOT=0 GATE_LOCK_WAIT="$wait_val" "$ws/scripts/gate" check 2>&1)
    locked_rc=$?
    set -e
    test "$locked_rc" -eq 3 || {
      echo "FAIL: gate lock timeout (GATE_LOCK_WAIT=$wait_val) should exit 3 (INCOMPLETE), got $locked_rc ($locked_out)" >&2
      exit 1
    }
    grep -q 'gate: waiting for another gate run' <<<"$locked_out" || {
      echo "FAIL: gate lock timeout output missing waiting notice: $locked_out" >&2
      exit 1
    }
    grep -q "gate: INCOMPLETE, timed out after ${wait_val}s waiting for" <<<"$locked_out" || {
      echo "FAIL: gate lock timeout output missing INCOMPLETE timeout message for ${wait_val}s: $locked_out" >&2
      exit 1
    }
    grep -q 'GATE_LOCK_WAIT' <<<"$locked_out" || {
      echo "FAIL: gate lock timeout output should mention GATE_LOCK_WAIT: $locked_out" >&2
      exit 1
    }
  done
) 9>"$lock_target/.gate.lock"
# Lock released while waiting: deterministic ready/waiting/release handshake
# (no timing assumptions under CI load).
lock_ready="$tmp/lock-ready"
lock_release="$tmp/lock-release"
wait_ok_log="$tmp/wait-ok.log"
rm -f "$lock_ready" "$lock_release" "$wait_ok_log"
(
  flock -x 9
  : >"$lock_ready"
  ticks=0
  while [ "$ticks" -lt 200 ] && [ ! -f "$lock_release" ]; do
    sleep 0.05
    ticks=$((ticks + 1))
  done
) 9>"$lock_target/.gate.lock" &
holder_pid=$!
ticks=0
while [ "$ticks" -lt 200 ] && [ ! -f "$lock_ready" ]; do
  sleep 0.05
  ticks=$((ticks + 1))
done
test -f "$lock_ready" || {
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  echo "FAIL: lock holder did not acquire .gate.lock before gate started" >&2
  exit 1
}
CARGO_TARGET_DIR="$lock_target" GATE_SNAPSHOT=0 GATE_LOCK_WAIT=10 "$ws/scripts/gate" check >"$wait_ok_log" 2>&1 &
gate_pid=$!
ticks=0
while [ "$ticks" -lt 200 ]; do
  grep -q 'gate: waiting for another gate run' "$wait_ok_log" 2>/dev/null && break
  kill -0 "$gate_pid" 2>/dev/null || break
  sleep 0.05
  ticks=$((ticks + 1))
done
: >"$lock_release"
wait "$holder_pid"
set +e
wait "$gate_pid"
wait_ok_rc=$?
set -e
wait_ok_out=$(cat "$wait_ok_log")
test "$wait_ok_rc" -eq 0 || {
  echo "FAIL: gate did not exit 0 after lock release (exit $wait_ok_rc): $wait_ok_out" >&2
  exit 1
}
grep -q 'gate: waiting for another gate run' <<<"$wait_ok_out" || {
  echo "FAIL: gate did not print waiting notice when lock was briefly held: $wait_ok_out" >&2
  exit 1
}
grep -q 'check: passed' <<<"$wait_ok_out" || {
  echo "FAIL: gate did not pass after lock release: $wait_ok_out" >&2
  exit 1
}

# 3i. tree_files prunes ./-prefixed CARGO_TARGET_DIR and nested Cargo target/ dirs (CACHEDIR.TAG)
# without hiding tracked source directories named `target`.
mkdir -p "$ws/custom-target" "$ws/crates/ws-core/target/debug" "$ws/deploy/target" "$ws/tools/target"
printf 'Signature: 8a477f597d28d172789f06886806bc55\n' >"$ws/crates/ws-core/target/CACHEDIR.TAG"
printf '#!/usr/bin/env bash\necho ok\n' >"$ws/scripts/good.sh"
printf '#!/usr/bin/env bash\necho custom\n' >"$ws/custom-target/bad-custom.sh"
printf '#!/usr/bin/env bash\necho nested\n' >"$ws/crates/ws-core/target/debug/bad-nested.sh"
printf 'FROM scratch\n' >"$ws/crates/ws-core/target/Dockerfile"
printf '#!/usr/bin/env bash\necho tracked\n' >"$ws/tools/target/install.sh"
printf 'FROM scratch\n' >"$ws/deploy/target/Dockerfile"
: >"$sc_log"
: >"$hl_log"
: >"$step_log"
CARGO_TARGET_DIR=./custom-target "$ws/scripts/gate" full >/dev/null
grep -q 'scripts/good.sh' "$sc_log" || {
  echo "FAIL: shellcheck did not receive scripts/good.sh" >&2
  cat "$sc_log" >&2
  exit 1
}
grep -q 'tools/target/install.sh' "$sc_log" || {
  echo "FAIL: tree_files unexpectedly pruned tracked tools/target/install.sh" >&2
  cat "$sc_log" >&2
  exit 1
}
if grep -qE 'bad-custom\.sh|bad-nested\.sh' "$sc_log"; then
  echo "FAIL: tree_files failed to prune ./custom-target or nested Cargo target/ for shellcheck" >&2
  cat "$sc_log" >&2
  exit 1
fi
grep -q 'deploy/target/Dockerfile' "$hl_log" || {
  echo "FAIL: tree_files unexpectedly pruned tracked deploy/target/Dockerfile" >&2
  cat "$hl_log" >&2
  exit 1
}
if grep -q 'crates/ws-core/target/Dockerfile' "$hl_log"; then
  echo "FAIL: tree_files failed to prune nested Cargo target/Dockerfile for hadolint" >&2
  cat "$hl_log" >&2
  exit 1
fi
rm -rf "$ws/deploy" "$ws/tools"

# 3j. RUST-5: fast static checks (deny, machete, shellcheck) run before clippy / llvm-cov, and fail fast
python3 - "$step_log" <<'PY'
from pathlib import Path
import sys

steps = [line.strip() for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines() if line.strip()]
for fast in ("deny", "machete", "shellcheck"):
    assert fast in steps, f"missing fast step {fast!r} in {steps}"
    assert steps.index(fast) < steps.index("clippy"), f"{fast!r} ran after clippy: {steps}"
assert steps.index("clippy") < steps.index("llvm-cov:nextest"), f"clippy must precede llvm-cov: {steps}"
PY

: >"$step_log"
set +e
FAKE_DENY_FAIL=1 "$ws/scripts/gate" full >/dev/null 2>&1
deny_fail_rc=$?
set -e
test "$deny_fail_rc" -eq 1 || {
  echo "FAIL: expected exit 1 when cargo deny fails, got $deny_fail_rc" >&2
  exit 1
}
if grep -qE '^clippy$|^llvm-cov:' "$step_log"; then
  echo "FAIL: clippy or llvm-cov ran after fast static deny failure" >&2
  cat "$step_log" >&2
  exit 1
fi

# GATE_COVERAGE_IGNORE_REGEX: both llvm-cov report calls gain the same
# --ignore-filename-regex argument when set; unset or empty keeps the args
# unchanged (Compose x-env forwards an empty string by default).
: >"$log_file"
env -u GATE_COVERAGE_IGNORE_REGEX "$ws/scripts/gate" full >/dev/null
if grep -q 'ARGS=llvm-cov report .*--ignore-filename-regex' "$log_file"; then
  echo "FAIL: unset GATE_COVERAGE_IGNORE_REGEX must not pass --ignore-filename-regex" >&2
  cat "$log_file" >&2
  exit 1
fi
grep -q 'ARGS=llvm-cov report --lcov --output-path' "$log_file" || {
  echo "FAIL: lcov coverage report call missing without ignore regex" >&2
  cat "$log_file" >&2
  exit 1
}
grep -q 'ARGS=llvm-cov report --summary-only --fail-under-lines 90' "$log_file" || {
  echo "FAIL: summary coverage report call missing without ignore regex" >&2
  cat "$log_file" >&2
  exit 1
}
: >"$log_file"
GATE_COVERAGE_IGNORE_REGEX='' "$ws/scripts/gate" full >/dev/null
if grep -q 'ARGS=llvm-cov report .*--ignore-filename-regex' "$log_file"; then
  echo "FAIL: empty GATE_COVERAGE_IGNORE_REGEX must not pass --ignore-filename-regex" >&2
  cat "$log_file" >&2
  exit 1
fi
: >"$log_file"
GATE_COVERAGE_IGNORE_REGEX='(examples|tests?)/.*' "$ws/scripts/gate" full >/dev/null
cov_suffix=' --ignore-filename-regex (examples|tests?)/.*'
lcov_line=$(grep -m1 'ARGS=llvm-cov report --lcov' "$log_file" || true)
summary_line=$(grep -m1 'ARGS=llvm-cov report --summary-only' "$log_file" || true)
case "$lcov_line" in
  *"$cov_suffix") ;;
  *)
    echo "FAIL: lcov report missing consistent --ignore-filename-regex: $lcov_line" >&2
    exit 1
    ;;
esac
case "$summary_line" in
  *"$cov_suffix") ;;
  *)
    echo "FAIL: summary report missing consistent --ignore-filename-regex: $summary_line" >&2
    exit 1
    ;;
esac

# 3k. preflight.sh parses multiline & single-quoted components and fails on empty/malformed declarations
cat >"$ws/rust-toolchain.toml" <<'TOML'
[toolchain]
channel = '1.100.1'
components = [
  "rustfmt",   # formatter
  'clippy',
  # comment inside multiline array
  "llvm-tools-preview",
]
TOML
cat >"$tmp/bin/rustup" <<'EOF'
#!/usr/bin/env bash
printf 'rustfmt-x86_64-unknown-linux-gnu\nclippy-x86_64-unknown-linux-gnu\nllvm-tools-x86_64-unknown-linux-gnu\n'
EOF
chmod +x "$tmp/bin/rustup"
pf_multi=$(PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh")
for comp in rustfmt clippy llvm-tools; do
  grep -q "ok       component $comp" <<<"$pf_multi" || {
    echo "FAIL: preflight did not verify multiline component $comp: $pf_multi" >&2
    exit 1
  }
done

# Missing component inside a multiline array must fail preflight
cat >"$ws/rust-toolchain.toml" <<'TOML'
[toolchain]
channel = "1.100.1"
components = [
  "rustfmt",
  'rust-analyzer',
]
TOML
set +e
pf_miss=$(PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh" 2>&1)
pf_miss_rc=$?
set -e
test "$pf_miss_rc" -eq 1 || {
  echo "FAIL: preflight should fail for missing multiline component, got $pf_miss_rc" >&2
  exit 1
}
grep -q 'MISSING  component rust-analyzer' <<<"$pf_miss" || {
  echo "FAIL: preflight did not report missing multiline component: $pf_miss" >&2
  exit 1
}

# Declared empty components = [] must fail loudly with an accurate empty-list message
# (not claiming it could not parse).
cat >"$ws/rust-toolchain.toml" <<'TOML'
[toolchain]
channel = "1.100.1"
components = []
TOML
set +e
pf_empty=$(PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh" 2>&1)
pf_empty_rc=$?
set -e
test "$pf_empty_rc" -eq 1 || {
  echo "FAIL: preflight should fail on empty components = [], got $pf_empty_rc" >&2
  exit 1
}
grep -q 'components in rust-toolchain.toml is empty' <<<"$pf_empty" || {
  echo "FAIL: preflight did not report empty components list clearly: $pf_empty" >&2
  exit 1
}
if grep -q 'could not parse' <<<"$pf_empty"; then
  echo "FAIL: components = [] should not report 'could not parse': $pf_empty" >&2
  exit 1
fi

# Malformed components declaration must fail with a parse error
cat >"$ws/rust-toolchain.toml" <<'TOML'
[toolchain]
channel = "1.100.1"
components = [rustfmt]
TOML
set +e
pf_malformed=$(PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh" 2>&1)
pf_malformed_rc=$?
set -e
test "$pf_malformed_rc" -eq 1 || {
  echo "FAIL: preflight should fail on malformed components, got $pf_malformed_rc" >&2
  exit 1
}
grep -q 'could not parse' <<<"$pf_malformed" || {
  echo "FAIL: malformed components should report 'could not parse': $pf_malformed" >&2
  exit 1
}

# Omitting components key altogether must succeed (and safely handle empty components array)
cat >"$ws/rust-toolchain.toml" <<'TOML'
[toolchain]
channel = "1.100.1"
TOML
PREFLIGHT_NO_FETCH=1 "$ws/scripts/preflight.sh" >/dev/null

# 4. Verify RUST-3/#125/#126 in-container fetch-skip logic (no-override, image-aware stamp, skip hint, bind override)
ic_proj="$tmp/ic-proj"
mkdir -p "$ic_proj/scripts" "$ic_proj/.devcontainer" "$tmp/ic-bin" "$tmp/ic-cache/cargo-home" "$tmp/ic-cache/gate-target"
cp "$root/template/scripts/in-container" "$ic_proj/scripts/in-container"
chmod +x "$ic_proj/scripts/in-container"
touch "$ic_proj/.devcontainer/compose.yaml"
git -C "$ic_proj" init -q -b main
printf 'lock-v1\n' >"$ic_proj/Cargo.lock"

docker_log="$tmp/docker.log"
vol_state="$tmp/vol.created"
img_state="$tmp/img.ref"
img_id_state="$tmp/img.id"
printf 'ghcr.io/example/rust-devcontainer@sha256:aaaa\n' >"$img_state"
printf 'sha256:1111\n' >"$img_id_state"
cat >"$tmp/ic-bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >>"$docker_log"
if [ "\${1:-}" = "image" ] && [ "\${2:-}" = "inspect" ]; then
  if [ "\${3:-}" = "--format" ]; then
    [ -s "$img_id_state" ] && cat "$img_id_state"
  fi
  exit 0
fi
if [ "\${1:-}" = "volume" ] && [ "\${2:-}" = "inspect" ]; then
  [ -s "$vol_state" ] || exit 1
  cat "$vol_state"
  exit 0
fi
if [ "\${1:-}" = "compose" ]; then
  has_override=0
  has_tools_profile=0
  override_file=
  args=("\$@")
  for ((i=0; i<\${#args[@]}; i++)); do
    if [ "\${args[i]}" = "-f" ] && [ "\${args[i+1]}" != "$ic_proj/.devcontainer/compose.yaml" ]; then
      has_override=1
      override_file="\${args[i+1]}"
    fi
    if [ "\${args[i]}" = "--profile" ] && [ "\${args[i+1]:-}" = "tools" ]; then
      has_tools_profile=1
    fi
  done
  cur_img=\$(cat "$img_state")
  for arg in "\$@"; do
    if [ "\$arg" = "--images" ]; then
      printf '%s\n' "\$cur_img"
      exit 0
    fi
  done
  for arg in "\$@"; do
    if [ "\$arg" = "config" ]; then
      # Mirror real Docker Compose v2: profile-gated services (fetch, gate) are
      # omitted from docker compose config unless --profile tools is set, and
      # volume entries serialize keys alphabetically with nested bind/volume maps.
      if [ "\$has_tools_profile" != 1 ]; then
        cat <<YAML
name: demo
services:
  dev:
    image: \$cur_img
YAML
      elif [ "\$has_override" = 1 ]; then
        cat "\$override_file"
      else
        cat <<YAML
name: demo
services:
  dev:
    image: \$cur_img
  fetch:
    entrypoint:
      - bash
      - -euo
      - pipefail
      - -c
      - |
        mkdir -p /tmp/cargo-home/registry /tmp/cargo-home/git
        exec "\\\$@"
      - _
    image: \$cur_img
    volumes:
      - read_only: true
        source: $ic_proj
        target: /workspace
        type: bind
        bind:
          create_host_path: true
      - source: cargo-home
        target: /cache/cargo
        type: volume
        volume: {}
    working_dir: /workspace
volumes:
  cargo-home:
    name: demo-cargo-home
YAML
      fi
      exit 0
    fi
  done
  for arg in "\$@"; do
    if [ "\$arg" = "fetch" ]; then
      if [ "\$has_override" = 1 ]; then
        mkdir -p "$tmp/ic-cache/cargo-home/registry"
      elif [ ! -s "$vol_state" ]; then
        printf '2026-12-30T10:00:00Z\n' >"$vol_state"
      fi
      exit 0
    fi
  done
  exit 0
fi
exit 0
EOF
chmod +x "$tmp/ic-bin/docker"

ic_stdout="$tmp/ic.stdout"
ic_stderr="$tmp/ic.stderr"
ic_run() {
  : >"$docker_log"
  : >"$ic_stdout"
  : >"$ic_stderr"
  PATH="$tmp/ic-bin:$PATH" "$@" >"$ic_stdout" 2>"$ic_stderr"
}

# 4a. First run without --compose-override on fresh volume triggers fetch without unbound-variable error
ic_run "$ic_proj/scripts/in-container" just gate
if grep -qi 'unbound variable' "$ic_stderr"; then
  echo "FAIL: scripts/in-container without --compose-override hit unbound variable: $(cat "$ic_stderr")" >&2
  exit 1
fi
if grep -q -- '-f .*-f ' "$docker_log"; then
  echo "FAIL: scripts/in-container without --compose-override unexpectedly passed an override -f: $(cat "$docker_log")" >&2
  exit 1
fi
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: initial run should trigger fetch" >&2; exit 1; }
grep -q 'run --rm -T gate just gate' "$docker_log" || { echo "FAIL: initial run should run gate" >&2; exit 1; }
if grep -q 'skipping cargo fetch' "$ic_stderr"; then
  echo "FAIL: initial fetch run should not print skip hint: $(cat "$ic_stderr")" >&2
  exit 1
fi

# 4b. Second run with unchanged Cargo.lock and image skips fetch and prints --force-fetch hint to stderr only
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: unchanged Cargo.lock and image should skip fetch" >&2
  cat "$docker_log" >&2
  exit 1
fi
grep -q 'run --rm -T gate just gate' "$docker_log" || { echo "FAIL: cached run should still run gate" >&2; exit 1; }
grep -q -- '--force-fetch' "$ic_stderr" || {
  echo "FAIL: skipped fetch should print a --force-fetch hint to stderr: $(cat "$ic_stderr")" >&2
  exit 1
}
if [ -s "$ic_stdout" ]; then
  echo "FAIL: fetch-skip hint should not pollute stdout: $(cat "$ic_stdout")" >&2
  exit 1
fi

# 4c. Changed Cargo.lock triggers fetch again, then skips on next run
printf 'lock-v2\n' >"$ic_proj/Cargo.lock"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: changed Cargo.lock should trigger fetch" >&2; exit 1; }
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: second run after Cargo.lock change should skip fetch" >&2
  exit 1
fi

# 4c2. Changed image digest invalidates named-volume stamp even when Cargo.lock is unchanged
printf 'ghcr.io/example/rust-devcontainer@sha256:bbbb\n' >"$img_state"
printf 'sha256:2222\n' >"$img_id_state"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || {
  echo "FAIL: changed image digest should invalidate named-volume stamp and trigger fetch" >&2
  exit 1
}
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: second run after image digest change should skip fetch" >&2
  exit 1
fi

# 4c3. Rebuilding a mutable tag (same tag string, new local image ID) invalidates named-volume stamp
printf 'rdc:dev\n' >"$img_state"
printf 'sha256:dev1\n' >"$img_id_state"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || {
  echo "FAIL: switching to mutable tag should trigger fetch" >&2
  exit 1
}
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: unchanged mutable tag and image ID should skip fetch" >&2
  exit 1
fi
printf 'sha256:dev2\n' >"$img_id_state"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || {
  echo "FAIL: rebuilt mutable tag (new image ID under same tag) should invalidate named-volume stamp" >&2
  exit 1
}
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: second run after mutable tag rebuild should skip fetch" >&2
  exit 1
fi

# 4d. --force-fetch triggers fetch even when Cargo.lock and image match
ic_run "$ic_proj/scripts/in-container" --force-fetch just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: --force-fetch should run fetch" >&2; exit 1; }

# 4e. Recreated Docker volume invalidates stamp and triggers fetch
printf '2026-12-30T11:00:00Z\n' >"$vol_state"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: recreated volume should trigger fetch" >&2; exit 1; }

# 4f. Missing Cargo.lock always triggers fetch
rm -f "$ic_proj/Cargo.lock"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: missing Cargo.lock should trigger fetch" >&2; exit 1; }

# 4g. PREFLIGHT_NO_FETCH=1 skips fetch silently even when Cargo.lock is missing, while --force-fetch overrides it
ic_run env PREFLIGHT_NO_FETCH=1 "$ic_proj/scripts/in-container" just preflight
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: PREFLIGHT_NO_FETCH=1 should skip fetch" >&2
  exit 1
fi
if [ -s "$ic_stderr" ]; then
  echo "FAIL: PREFLIGHT_NO_FETCH=1 skip should be silent on stderr: $(cat "$ic_stderr")" >&2
  exit 1
fi
ic_run env PREFLIGHT_NO_FETCH=1 "$ic_proj/scripts/in-container" --force-fetch just preflight
grep -q 'run --rm -T fetch' "$docker_log" || {
  echo "FAIL: --force-fetch should override PREFLIGHT_NO_FETCH=1" >&2
  exit 1
}

# 4h. Bind-mount --compose-override stores image-aware stamp (ref + local image ID) inside cargo-home cache dir
printf 'lock-v3\n' >"$ic_proj/Cargo.lock"
cat >"$tmp/compose.override.yaml" <<EOF
services:
  fetch:
    volumes:
      - bind:
          create_host_path: true
        source: "$tmp/ic-cache/cargo-home"
        target: /cache/cargo
        type: bind
EOF
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: cold bind-mount cache should run fetch" >&2; exit 1; }
test -f "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256" || { echo "FAIL: bind-mount fetch did not write .rdc-fetch.sha256" >&2; exit 1; }
grep -q 'rdc:dev sha256:dev2' "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256" || {
  echo "FAIL: bind-mount stamp should include resolved image ref and ID: $(cat "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256")" >&2
  exit 1
}
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: warm bind-mount cache with matching Cargo.lock and image should skip fetch" >&2
  exit 1
fi
grep -q -- '--force-fetch' "$ic_stderr" || {
  echo "FAIL: bind-mount skipped fetch should print --force-fetch hint: $(cat "$ic_stderr")" >&2
  exit 1
}
# Rebuilding the same mutable tag (new image ID, same tag string) must invalidate the bind-mount stamp
printf 'sha256:dev3\n' >"$img_id_state"
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
grep -q 'run --rm -T fetch' "$docker_log" || {
  echo "FAIL: rebuilt mutable tag should invalidate bind-mount stamp and trigger fetch" >&2
  exit 1
}
grep -q 'rdc:dev sha256:dev3' "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256" || {
  echo "FAIL: bind-mount stamp was not updated with rebuilt image ID: $(cat "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256")" >&2
  exit 1
}
# Changing the digest-pinned reference (even if image inspect --format returns empty fallback) invalidates the bind-mount stamp
printf 'ghcr.io/example/rust-devcontainer@sha256:cccc\n' >"$img_state"
: >"$img_id_state"
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
grep -q 'run --rm -T fetch' "$docker_log" || {
  echo "FAIL: changed image digest should invalidate bind-mount stamp and trigger fetch" >&2
  exit 1
}
grep -q '^bind ghcr.io/example/rust-devcontainer@sha256:cccc ' "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256" || {
  echo "FAIL: bind-mount stamp fallback should record image ref cleanly: $(cat "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256")" >&2
  exit 1
}
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: warm bind-mount cache with fallback image-ref stamp should skip fetch" >&2
  exit 1
fi

# 5. Verify #111 init-firewall.sh static & dynamic invariants and compose.firewall.yaml
fw_src="$root/template/.devcontainer/{% if with_firewall %}firewall{% endif %}/init-firewall.sh"
fw_compose="$root/template/.devcontainer/{% if with_firewall %}compose.firewall.yaml{% endif %}"
fw_uncommented=$(grep -v '^[[:space:]]*#' "$fw_src" || true)
if grep -q 'OUTPUT ACCEPT' <<<"$fw_uncommented"; then
  echo "FAIL: init-firewall.sh must not set OUTPUT ACCEPT" >&2
  exit 1
fi
if grep -q 'curl -fsS' "$fw_src"; then
  echo "FAIL: init-firewall.sh must use curl -sS (not -fsS) on reachability checks" >&2
  exit 1
fi
grep -q '\[ ! -d /proc/sys/net/ipv6 \]' "$fw_src" || {
  echo "FAIL: init-firewall.sh must handle ipv6.disable=1 (missing /proc/sys/net/ipv6)" >&2
  exit 1
}
grep -q -- '--force-recreate firewall dev' "$fw_compose" || {
  echo "FAIL: compose.firewall.yaml should recommend up -d --force-recreate firewall dev" >&2
  exit 1
}
if grep -q 'restart firewall dev' "$fw_compose"; then
  echo "FAIL: compose.firewall.yaml must not recommend restart firewall dev" >&2
  exit 1
fi

# Dynamic behavioral check of init-firewall.sh with stubbed iptables-restore/ip6tables-restore/getent/curl/sleep
fw_dir="$tmp/fw-test"
mkdir -p "$fw_dir/bin" "$fw_dir/cwd" "$fw_dir/proc-enabled/conf/all"
printf '0\n' >"$fw_dir/proc-enabled/conf/all/disable_ipv6"
touch "$fw_dir/cwd/glob-expanded-file"
printf 'nameserver 1.1.1.1\n' >"$fw_dir/resolv.conf"
fw_events="$fw_dir/events.log"
fw_v4_rules="$fw_dir/v4.rules"
fw_v6_rules="$fw_dir/v6.rules"
cat >"$fw_dir/bin/iptables-restore" <<EOF
#!/usr/bin/env bash
printf 'iptables-restore\n' >>"$fw_events"
printf '=== COMMIT ===\n' >>"$fw_v4_rules"
cat >>"$fw_v4_rules"
EOF
cat >"$fw_dir/bin/ip6tables-restore" <<EOF
#!/usr/bin/env bash
printf 'ip6tables-restore\n' >>"$fw_events"
printf '=== COMMIT ===\n' >>"$fw_v6_rules"
cat >>"$fw_v6_rules"
[ "\${FAKE_IP6_FAIL:-0}" != 1 ]
EOF
cat >"$fw_dir/bin/getent" <<EOF
#!/usr/bin/env bash
host="\${!#}"
printf 'getent:%s\n' "\$host" >>"$fw_events"
case "\$host" in
  index.crates.io) printf '198.51.100.10 STREAM index.crates.io\n' ;;
  crates.io) printf '198.51.100.20 STREAM crates.io\n' ;;
  *) exit 2 ;;
esac
EOF
cat >"$fw_dir/bin/curl" <<EOF
#!/usr/bin/env bash
printf 'curl:%s\n' "\$*" >>"$fw_events"
case "\$*" in
  *https://example.com*) exit 7 ;;
  *) exit 0 ;;
esac
EOF
cat >"$fw_dir/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$fw_dir/bin/"*

make_fw_copy() {
  local dst=$1 ready_path=$2 proc6_path=$3
  python3 - "$fw_src" "$dst" "$ready_path" "$fw_dir/resolv.conf" "$proc6_path" <<'PY'
from pathlib import Path
import sys
src, dst, ready, resolv, proc6 = sys.argv[1:]
text = Path(src).read_text(encoding="utf-8")
text = text.replace("ready=/run/firewall-ready", f"ready={ready}")
text = text.replace("/etc/resolv.conf", resolv)
text = text.replace("/proc/sys/net/ipv6", proc6)
Path(dst).write_text(text, encoding="utf-8")
PY
  chmod +x "$dst"
}

make_fw_copy "$fw_dir/init-firewall-disabled6.sh" "$fw_dir/ready" "$fw_dir/proc-missing"
make_fw_copy "$fw_dir/init-firewall-enabled6.sh" "$fw_dir/ready6" "$fw_dir/proc-enabled"

# 5a. Normal start with ipv6.disable=1 (missing /proc/sys/net/ipv6) + ip6tables-restore failing
: >"$fw_events"
: >"$fw_v4_rules"
(cd "$fw_dir/cwd" && PATH="$fw_dir/bin:$PATH" FAKE_IP6_FAIL=1 \
  RDC_FIREWALL_ALLOW=$'  index.crates.io\tcrates.io\n' "$fw_dir/init-firewall-disabled6.sh" 2>/dev/null)
test -f "$fw_dir/ready" || { echo "FAIL: init-firewall did not mark ready when ipv6.disable=1" >&2; exit 1; }
python3 - "$fw_events" "$fw_v4_rules" <<'PY'
from pathlib import Path
import sys

events = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
v4_commits = [c.strip() for c in Path(sys.argv[2]).read_text(encoding="utf-8").split("=== COMMIT ===") if c.strip()]
assert len(v4_commits) == 2, f"expected 2 atomic iptables-restore commits, got {len(v4_commits)}"
first_v4_idx = events.index("iptables-restore")
first_getent_idx = next(i for i, e in enumerate(events) if e.startswith("getent:"))
assert first_v4_idx < first_getent_idx, f"iptables-restore must lock down before getent: {events}"
for commit in v4_commits:
    assert ":OUTPUT DROP [0:0]" in commit, f"missing OUTPUT DROP in commit:\n{commit}"
    assert "OUTPUT ACCEPT" not in commit, f"unexpected OUTPUT ACCEPT in commit:\n{commit}"
    assert "-A OUTPUT -d 1.1.1.1 -p udp --dport 53 -j ACCEPT" in commit
    assert "-A OUTPUT -j REJECT --reject-with icmp-admin-prohibited" in commit
final = v4_commits[1]
assert final.index("198.51.100.10") < final.index("-A OUTPUT -j REJECT"), final
assert final.index("198.51.100.20") < final.index("-A OUTPUT -j REJECT"), final
curl_calls = [e for e in events if e.startswith("curl:")]
assert len(curl_calls) == 2 and all("-sS" in c and "-fsS" not in c for c in curl_calls), curl_calls
PY

# 5b. Glob metacharacters in RDC_FIREWALL_ALLOW must not expand against cwd
: >"$fw_events"
set +e
glob_out=$(cd "$fw_dir/cwd" && PATH="$fw_dir/bin:$PATH" FAKE_IP6_FAIL=1 \
  RDC_FIREWALL_ALLOW='*' "$fw_dir/init-firewall-disabled6.sh" 2>&1)
glob_rc=$?
set -e
test "$glob_rc" -eq 1 || { echo "FAIL: glob allowlist should fail resolution, got $glob_rc" >&2; exit 1; }
grep -qxF 'getent:*' "$fw_events" || {
  echo "FAIL: pathname globbing expanded * in RDC_FIREWALL_ALLOW: $(cat "$fw_events")" >&2
  exit 1
}
if grep -q 'glob-expanded-file' <<<"$glob_out"; then
  echo "FAIL: glob expanded filename leaked into firewall output: $glob_out" >&2
  exit 1
fi

# 5c. IPv6 enabled (disable_ipv6=0) with failing ip6tables-restore must refuse to start
set +e
ip6_err=$(PATH="$fw_dir/bin:$PATH" FAKE_IP6_FAIL=1 RDC_FIREWALL_ALLOW='index.crates.io' \
  "$fw_dir/init-firewall-enabled6.sh" 2>&1)
ip6_rc=$?
set -e
test "$ip6_rc" -eq 1 || { echo "FAIL: expected exit 1 when ip6tables fails with IPv6 enabled" >&2; exit 1; }
grep -q 'ip6tables unavailable while IPv6 is enabled' <<<"$ip6_err" || {
  echo "FAIL: missing IPv6 refusal message: $ip6_err" >&2
  exit 1
}

# 5d. IPv6 enabled (disable_ipv6=0) with working ip6tables-restore applies exact drop-all-except-loopback ruleset
: >"$fw_events"
: >"$fw_v4_rules"
: >"$fw_v6_rules"
rm -f "$fw_dir/ready6"
(cd "$fw_dir/cwd" && PATH="$fw_dir/bin:$PATH" FAKE_IP6_FAIL=0 \
  RDC_FIREWALL_ALLOW='index.crates.io' "$fw_dir/init-firewall-enabled6.sh" 2>/dev/null)
test -f "$fw_dir/ready6" || { echo "FAIL: init-firewall did not mark ready when IPv6 is enabled" >&2; exit 1; }
python3 - "$fw_events" "$fw_v6_rules" <<'PY'
from pathlib import Path
import sys

events = Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
v6_commits = [c.strip() for c in Path(sys.argv[2]).read_text(encoding="utf-8").split("=== COMMIT ===") if c.strip()]
assert len(v6_commits) == 1, f"expected 1 atomic ip6tables-restore commit, got {len(v6_commits)}"
ip6_idx = events.index("ip6tables-restore")
first_getent_idx = next(i for i, e in enumerate(events) if e.startswith("getent:"))
assert ip6_idx < first_getent_idx, f"ip6tables-restore must lock down before getent: {events}"
expected_lines = [
    "*filter",
    ":INPUT DROP [0:0]",
    ":FORWARD DROP [0:0]",
    ":OUTPUT DROP [0:0]",
    "-A INPUT -i lo -j ACCEPT",
    "-A OUTPUT -o lo -j ACCEPT",
    "COMMIT",
]
actual_lines = v6_commits[0].splitlines()
assert actual_lines == expected_lines, f"unexpected IPv6 ruleset:\n{v6_commits[0]}"
PY

# 6. Verify RUST-1 gate.yml, TASK-88 P1-9/P2 polish (deny.toml, rust-toolchain.toml, .editorconfig, compose.yaml.jinja, AGENTS.md.jinja)
python3 - "$root" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])

# gate.yml checks
gate_yml = (root / "template/.github/workflows/gate.yml").read_text(encoding="utf-8")
cache_pins = re.findall(r"uses:\s*actions/cache@([0-9a-f]{40})\b", gate_yml)
assert len(cache_pins) == 2, f"expected 2 SHA-pinned actions/cache steps in gate.yml, got {cache_pins}"
assert "github.event_name" in gate_yml and "github.event.pull_request.number || github.ref" in gate_yml, (
    "gate.yml concurrency group must include event_name and PR number/ref"
)
assert "cancel-in-progress: ${{ github.event_name != 'schedule' }}" in gate_yml, (
    "gate.yml concurrency must not cancel scheduled advisories runs"
)
assert gate_yml.count("scripts/in-container") == 1, (
    f"gate.yml should merge duplicate in-container calls (found {gate_yml.count('scripts/in-container')})"
)
assert "--compose-override" in gate_yml and "scripts/kit-drift && just gate" in gate_yml
assert re.search(r"gate:\s*\n\s+volumes:[\s\S]*?target:\s*/cache/cargo\s*\n\s+read_only:\s*true", gate_yml), (
    "gate.yml CI override must preserve /cache/cargo read_only: true on gate"
)
assert 'GATE_SNAPSHOT: "1"' in gate_yml and "KIT_DRIFT: strict" in gate_yml
expected_runs_on = "runs-on: ${{ fromJSON(vars.GATE_RUNS_ON || '[\"ubuntu-latest\"]') }}"
assert gate_yml.count(expected_runs_on) == 2, (
    "gate.yml must configure runs-on for both the gate and advisories jobs via vars.GATE_RUNS_ON"
)
assert "GATE_COVERAGE_IGNORE_REGEX: ${{ vars.GATE_COVERAGE_IGNORE_REGEX }}" in gate_yml, (
    "gate.yml must forward vars.GATE_COVERAGE_IGNORE_REGEX to the gate job"
)
# Verify every actions/cache restore-keys entry is a literal prefix of its step's key
cache_blocks = re.findall(
    r"uses:\s*actions/cache@[0-9a-f]{40}[^\n]*\n\s+with:\n([\s\S]*?)(?=\n\s+-\s|\Z)",
    gate_yml,
)
assert len(cache_blocks) == 2, f"expected 2 cache with: blocks, got {len(cache_blocks)}"
for block in cache_blocks:
    key_m = re.search(r"^\s+key:\s*(.+)$", block, re.M)
    rk_m = re.search(r"^\s+restore-keys:\s*\|\n((?:\s+\S.+\n?)+)", block, re.M)
    assert key_m and rk_m, f"missing key or restore-keys in cache block:\n{block}"
    key_expr = key_m.group(1).strip()
    assert "hashFiles('.kit-image-digest', 'rust-toolchain.toml')" in key_expr, (
        f"cache key must include .kit-image-digest and rust-toolchain.toml: {key_expr!r}"
    )
    assert "hashFiles('Cargo.lock')" in key_expr, (
        f"cache key must include Cargo.lock: {key_expr!r}"
    )
    for rk_line in rk_m.group(1).splitlines():
        rk_expr = rk_line.strip()
        assert key_expr.startswith(rk_expr), (
            f"restore-key {rk_expr!r} is not a prefix of key {key_expr!r}"
        )

# #125 heuristic guard: for template scripts/hooks running under `set -u`, check
# that expansions of arrays first initialized as `name=()` have a nearby length
# or `+`/`-` parameter-expansion guard (catches common bash < 4.4 empty-array
# bugs; unconditionally populated arrays are listed explicitly below).
for script_path in sorted(
    list((root / "template/scripts").rglob("*"))
    + list((root / "template/.githooks").rglob("*"))
    + list((root / "template/.devcontainer").rglob("*.sh"))
):
    if script_path.is_symlink() or not script_path.is_file():
        continue
    text = script_path.read_text(encoding="utf-8")
    if not re.search(r"^\s*set\s+-[a-zA-Z]*u", text, re.M):
        continue
    rel = script_path.relative_to(root).as_posix()
    lines = text.splitlines()
    first_assign: dict[str, str] = {}
    for m in re.finditer(r"^\s*(?:local\s+)?([A-Za-z_][A-Za-z0-9_]*)=\(([^)]*)\)", text, re.M):
        first_assign.setdefault(m.group(1), m.group(2).strip())
    empty_arrays = {name for name, val in first_assign.items() if val == ""}
    for arr in sorted(empty_arrays):
        exp_pat = re.compile(rf'"\$\{{{re.escape(arr)}\[[@*]\]\}}"')
        guard_pat = re.compile(
            rf'\$\{{#{re.escape(arr)}\[[@*]\]\}}|\$\{{{re.escape(arr)}\[[@*]\]\+|\$\{{{re.escape(arr)}\[[@*]\]-'
        )
        for idx, line in enumerate(lines):
            if line.lstrip().startswith("#") or not exp_pat.search(line):
                continue
            # These arrays are populated unconditionally before the expansion point.
            if ("check-rust-lsp" in rel and arr == "passed") or (
                rel == "template/scripts/gate" and arr == "results"
            ) or (rel.endswith("init-firewall.sh") and arr == "https_rules"):
                continue
            window = "\n".join(lines[max(0, idx - 12) : idx + 1])
            assert guard_pat.search(window), (
                f"{rel}:{idx + 1}: expansion of empty-initialized array {arr!r} lacks a bash < 4.4 guard:\n{line}"
            )

# #125/#130: host-run scripts (in-container, preflight, kit helpers, git hooks)
# must remain compatible with macOS /bin/bash 3.2 (no bash 4+ builtins/syntax).
host_bash32_scripts = [
    root / "template/scripts/in-container",
    root / "template/scripts/preflight.sh",
    root / "template/scripts/kit-status",
    root / "template/scripts/kit-drift",
    root / "template/scripts/install-hooks",
    root / "template/scripts/check",
    root / "template/scripts/{% if with_lsp %}rust-lsp{% endif %}",
    *sorted(p for p in (root / "template/.githooks").rglob("*") if p.is_file() and not p.is_symlink()),
]
bash4_only_patterns = [
    ("mapfile/readarray", re.compile(r"\b(?:mapfile|readarray)\b")),
    ("associative array", re.compile(r"\bdeclare\s+-[a-zA-Z]*A")),
    ("dynamic fd allocation", re.compile(r"\bexec\s+\{[A-Za-z_][A-Za-z0-9_]*\}[<>]")),
    ("coproc", re.compile(r"\bcoproc\b")),
    ("case modification", re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*(?:\^\^|,,|\^|,)\}")),
]
for script_path in host_bash32_scripts:
    assert script_path.is_file(), f"expected host script to exist: {script_path}"
    rel = script_path.relative_to(root).as_posix()
    for lineno, line in enumerate(script_path.read_text(encoding="utf-8").splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        for label, pat in bash4_only_patterns:
            assert not pat.search(line), (
                f"{rel}:{lineno}: host-run script uses bash 4+ construct ({label}): {line.strip()}"
            )

# deny.toml aarch64 + x86_64 targets
deny_toml = (root / "template/deny.toml").read_text(encoding="utf-8")
assert '"x86_64-unknown-linux-gnu"' in deny_toml and '"aarch64-unknown-linux-gnu"' in deny_toml, (
    "template/deny.toml must include both x86_64 and aarch64 Linux targets"
)

# kit-status binary-only pip install hardening
kit_status = (root / "template/scripts/kit-status").read_text(encoding="utf-8")
assert re.search(r"pip install[^\n]*--only-binary=:all:[^\n]*copier==", kit_status), (
    "template/scripts/kit-status must pass --only-binary=:all: to pip install"
)

# rust-toolchain.toml and .editorconfig comments
tc_toml = (root / "template/rust-toolchain.toml").read_text(encoding="utf-8")
assert "image/Dockerfile" in tc_toml and ".devcontainer/Dockerfile" not in tc_toml
editorconfig = (root / "template/.editorconfig").read_text(encoding="utf-8")
assert ".devcontainer/rust-lsp/" not in editorconfig

# compose.yaml.jinja polish and env passthrough checks
compose_raw = (root / "template/.devcontainer/compose.yaml.jinja").read_text(encoding="utf-8")
assert 'name: "{{ project_slug }}"' in compose_raw, "compose.yaml.jinja must quote project_slug"
assert "Trust boundary: dev mounts cargo-home read-write" in compose_raw
assert "start dev with a different" in compose_raw
assert "/cache/target/..." in compose_raw
gate_service_m = re.search(r"^  gate:\n([\s\S]*?)(?=^  \S|\Z)", compose_raw, re.M)
assert gate_service_m is not None, "compose.yaml.jinja missing gate service definition"
gate_env_m = re.search(r"^    environment:\n([\s\S]*?)(?=^    \S|\Z)", gate_service_m.group(1), re.M)
assert gate_env_m is not None, "compose.yaml.jinja gate service missing environment block"
assert re.search(r"^\s+GATE_LOCK_WAIT:\s+\$\{GATE_LOCK_WAIT:-1800\}\s*$", gate_env_m.group(1), re.M), (
    "compose.yaml.jinja gate service must forward GATE_LOCK_WAIT: ${GATE_LOCK_WAIT:-1800}"
)
xenv_raw_m = re.search(r"^x-env: &env\n([\s\S]*?)(?=^\S|\Z)", compose_raw, re.M)
assert xenv_raw_m is not None, "compose.yaml.jinja missing x-env block"
assert re.search(r"^\s+GATE_COVERAGE_IGNORE_REGEX:\s+\$\{GATE_COVERAGE_IGNORE_REGEX:-\}\s*$", xenv_raw_m.group(1), re.M), (
    "compose.yaml.jinja x-env must forward GATE_COVERAGE_IGNORE_REGEX with an empty default"
)

# AGENTS.md.jinja rendering with with_lsp=true/false and custom coverage_min
agents_raw = (root / "template/AGENTS.md.jinja").read_text(encoding="utf-8")
assert "default 90" not in agents_raw, "AGENTS.md.jinja must not hardcode default 90"
assert "{{ coverage_min }}" in agents_raw
assert "RDC_CARGO_INCREMENTAL" in agents_raw
assert "`push` to `main`, `pull_request`, and on a weekly schedule" in agents_raw
assert "CODING_STANDARDS.md" in agents_raw, "AGENTS.md.jinja must point PR review at CODING_STANDARDS.md"


def render_agents(with_lsp: bool, coverage_min: int) -> str:
    text = agents_raw.replace("{{ coverage_min }}", str(coverage_min))
    if with_lsp:
        text = re.sub(r"\{%-?\s*if\s+with_lsp\s*-?%\}", "", text)
        text = re.sub(r"\{%-?\s*endif\s*-?%\}", "", text)
    else:
        text = re.sub(r"\{%-?\s*if\s+with_lsp\s*-?%\}[\s\S]*?\{%-?\s*endif\s*-?%\}", "", text)
    return text


rendered_lsp = render_agents(True, 85)
assert "default 85" in rendered_lsp
assert "RDC_LSP_TARGET_VOLUME" in rendered_lsp
assert "Code intelligence (LSP)" in rendered_lsp

rendered_nolsp = render_agents(False, 75)
assert "default 75" in rendered_nolsp
assert "RDC_LSP_TARGET_VOLUME" not in rendered_nolsp
assert "Code intelligence (LSP)" not in rendered_nolsp
assert "{{" not in rendered_nolsp and "{%" not in rendered_nolsp
for label, rendered in (("with_lsp=true", rendered_lsp), ("with_lsp=false", rendered_nolsp)):
    rendered_lines = len(rendered.splitlines())
    assert rendered_lines <= 100, (
        f"rendered AGENTS.md ({label}) exceeds the 100-line budget: {rendered_lines} lines"
    )

# Guard against literal Jinja-like delimiters in non-.jinja template files
# (matching tests/render.sh and tests/run.sh leftover-Jinja scanners).
jinja_re = re.compile(r"\{\{|\{%")
jinja_skip = {"justfile", ".github/workflows/gate.yml"}
stray = []
for path in sorted((root / "template").rglob("*")):
    if path.is_symlink() or not path.is_file() or path.name.endswith(".jinja"):
        continue
    rel = path.relative_to(root / "template").as_posix()
    if rel in jinja_skip:
        continue
    if jinja_re.search(path.read_text(encoding="utf-8", errors="replace")):
        stray.append(rel)
assert not stray, f"literal Jinja-like markers found in non-.jinja template files: {stray}"
PY

printf 'PASS: multi-crate workspace DX, caching, firewall hardening, and template invariants verified\n'
