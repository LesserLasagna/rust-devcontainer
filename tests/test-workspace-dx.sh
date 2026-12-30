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

# 3b. Invalid RDC_CARGO_BUILD_JOBS must exit 2
set +e
bad_jobs_out=$(RDC_CARGO_BUILD_JOBS=0 "$ws/scripts/gate" check 2>&1)
bad_jobs_rc=$?
set -e
test "$bad_jobs_rc" -eq 2 || {
  echo "FAIL: RDC_CARGO_BUILD_JOBS=0 should exit 2, got $bad_jobs_rc ($bad_jobs_out)" >&2
  exit 1
}

# 3c. Unknown package in check mode must fail with available members
set +e
unknown_out=$("$ws/scripts/check" -p nonexistent 2>&1)
unknown_rc=$?
set -e
test "$unknown_rc" -eq 1 || {
  echo "FAIL: unknown package should exit 1, got $unknown_rc" >&2
  exit 1
}
printf '%s\n' "$unknown_out" | grep -q 'unknown workspace package nonexistent' || {
  echo "FAIL: missing unknown package error: $unknown_out" >&2
  exit 1
}

# 3d. Package-scoped check on lib crate ws-core: runs clippy, nextest, doc tests; caches metadata; honors jobs/incremental
: >"$log_file"
rm -f "$meta_count_file"
out_core=$(RDC_CARGO_BUILD_JOBS=2 "$ws/scripts/check" -p ws-core)
printf '%s\n' "$out_core" | grep -q 'check (packages: ws-core): passed' || {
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
printf '%s\n' "$out_cli" | grep -q 'check (packages: ws-cli): passed' || {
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
printf '%s\n' "$pf_ok" | grep -q 'multi-crate workspace (2 members): ws-core ws-cli' || {
  echo "FAIL: preflight did not report multi-crate workspace members: $pf_ok" >&2
  exit 1
}
printf '%s\n' "$pf_ok" | grep -q 'workspace package: ws-core' || {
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
printf '%s\n' "$pf_bad" | grep -q "workspace package 'missing-crate' not found" || {
  echo "FAIL: preflight did not report missing package: $pf_bad" >&2
  exit 1
}

# 3h. scripts/gate always acquires $target/.gate.lock even when GATE_SNAPSHOT=0
lock_target="$tmp/lock-target"
mkdir -p "$lock_target"
(
  flock -x 9
  set +e
  CARGO_TARGET_DIR="$lock_target" GATE_SNAPSHOT=0 GATE_LOCK_WAIT=1 "$ws/scripts/gate" check >/dev/null 2>&1
  locked_rc=$?
  set -e
  test "$locked_rc" -ne 0 || {
    echo "FAIL: GATE_SNAPSHOT=0 bypassed .gate.lock while lock was held" >&2
    exit 1
  }
) 9>"$lock_target/.gate.lock"
CARGO_TARGET_DIR="$lock_target" GATE_SNAPSHOT=0 "$ws/scripts/gate" check >/dev/null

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
  printf '%s\n' "$pf_multi" | grep -q "ok       component $comp" || {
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
printf '%s\n' "$pf_miss" | grep -q 'MISSING  component rust-analyzer' || {
  echo "FAIL: preflight did not report missing multiline component: $pf_miss" >&2
  exit 1
}

# Declared empty components = [] must fail loudly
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
printf '%s\n' "$pf_empty" | grep -q 'components in rust-toolchain.toml' || {
  echo "FAIL: preflight did not report empty components parse error: $pf_empty" >&2
  exit 1
}

# 4. Verify RUST-3 in-container Cargo.lock SHA-256 fetch-skip logic (named volume + bind override)
ic_proj="$tmp/ic-proj"
mkdir -p "$ic_proj/scripts" "$ic_proj/.devcontainer" "$tmp/ic-bin" "$tmp/ic-cache/cargo-home" "$tmp/ic-cache/gate-target"
cp "$root/template/scripts/in-container" "$ic_proj/scripts/in-container"
chmod +x "$ic_proj/scripts/in-container"
touch "$ic_proj/.devcontainer/compose.yaml"
git -C "$ic_proj" init -q -b main
printf 'lock-v1\n' >"$ic_proj/Cargo.lock"

docker_log="$tmp/docker.log"
vol_state="$tmp/vol.created"
cat >"$tmp/ic-bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >>"$docker_log"
if [ "\${1:-}" = "image" ] && [ "\${2:-}" = "inspect" ]; then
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
  for arg in "\$@"; do
    if [ "\$arg" = "--images" ]; then
      printf 'ghcr.io/example/rust-devcontainer@sha256:0000\n'
      exit 0
    fi
  done
  for arg in "\$@"; do
    if [ "\$arg" = "config" ]; then
      # Mirror real Docker Compose: profile-gated services (fetch, gate) are
      # omitted from docker compose config unless --profile tools is set.
      if [ "\$has_tools_profile" != 1 ]; then
        cat <<'YAML'
name: demo
services:
  dev:
    image: ghcr.io/example/rust-devcontainer@sha256:0000
YAML
      elif [ "\$has_override" = 1 ]; then
        cat "\$override_file"
      else
        cat <<'YAML'
name: demo
services:
  fetch:
    volumes:
      - type: volume
        source: cargo-home
        target: /cache/cargo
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

ic_run() {
  : >"$docker_log"
  PATH="$tmp/ic-bin:$PATH" "$@"
}

# 4a. First run on fresh volume triggers fetch
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: initial run should trigger fetch" >&2; exit 1; }
grep -q 'run --rm -T gate just gate' "$docker_log" || { echo "FAIL: initial run should run gate" >&2; exit 1; }

# 4b. Second run with unchanged Cargo.lock skips fetch
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: unchanged Cargo.lock should skip fetch" >&2
  cat "$docker_log" >&2
  exit 1
fi
grep -q 'run --rm -T gate just gate' "$docker_log" || { echo "FAIL: cached run should still run gate" >&2; exit 1; }

# 4c. Changed Cargo.lock triggers fetch again, then skips on next run
printf 'lock-v2\n' >"$ic_proj/Cargo.lock"
ic_run "$ic_proj/scripts/in-container" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: changed Cargo.lock should trigger fetch" >&2; exit 1; }
ic_run "$ic_proj/scripts/in-container" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: second run after Cargo.lock change should skip fetch" >&2
  exit 1
fi

# 4d. --force-fetch triggers fetch even when Cargo.lock matches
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

# 4g. PREFLIGHT_NO_FETCH=1 skips fetch even when Cargo.lock is missing or changed
ic_run env PREFLIGHT_NO_FETCH=1 "$ic_proj/scripts/in-container" just preflight
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: PREFLIGHT_NO_FETCH=1 should skip fetch" >&2
  exit 1
fi

# 4h. Bind-mount --compose-override stores stamp inside cargo-home cache dir
printf 'lock-v3\n' >"$ic_proj/Cargo.lock"
cat >"$tmp/compose.override.yaml" <<EOF
services:
  fetch:
    volumes:
      - type: bind
        source: "$tmp/ic-cache/cargo-home"
        target: /cache/cargo
EOF
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
grep -q 'run --rm -T fetch' "$docker_log" || { echo "FAIL: cold bind-mount cache should run fetch" >&2; exit 1; }
test -f "$tmp/ic-cache/cargo-home/.rdc-fetch.sha256" || { echo "FAIL: bind-mount fetch did not write .rdc-fetch.sha256" >&2; exit 1; }
ic_run "$ic_proj/scripts/in-container" --compose-override "$tmp/compose.override.yaml" just gate
if grep -q 'run --rm -T fetch' "$docker_log"; then
  echo "FAIL: warm bind-mount cache with matching Cargo.lock should skip fetch" >&2
  exit 1
fi

# 5. Verify #111 init-firewall.sh static & dynamic invariants and compose.firewall.yaml
fw_src="$root/template/.devcontainer/{% if with_firewall %}firewall{% endif %}/init-firewall.sh"
fw_compose="$root/template/.devcontainer/{% if with_firewall %}compose.firewall.yaml{% endif %}"
if grep -v '^[[:space:]]*#' "$fw_src" | grep -q 'OUTPUT ACCEPT'; then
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
cat >"$fw_dir/bin/iptables-restore" <<EOF
#!/usr/bin/env bash
printf 'iptables-restore\n' >>"$fw_events"
printf '=== COMMIT ===\n' >>"$fw_v4_rules"
cat >>"$fw_v4_rules"
EOF
cat >"$fw_dir/bin/ip6tables-restore" <<EOF
#!/usr/bin/env bash
printf 'ip6tables-restore\n' >>"$fw_events"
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
if printf '%s\n' "$glob_out" | grep -q 'glob-expanded-file'; then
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
printf '%s\n' "$ip6_err" | grep -q 'ip6tables unavailable while IPv6 is enabled' || {
  echo "FAIL: missing IPv6 refusal message: $ip6_err" >&2
  exit 1
}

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
    for rk_line in rk_m.group(1).splitlines():
        rk_expr = rk_line.strip()
        assert key_expr.startswith(rk_expr), (
            f"restore-key {rk_expr!r} is not a prefix of key {key_expr!r}"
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

# compose.yaml.jinja polish checks
compose_raw = (root / "template/.devcontainer/compose.yaml.jinja").read_text(encoding="utf-8")
assert 'name: "{{ project_slug }}"' in compose_raw, "compose.yaml.jinja must quote project_slug"
assert "Trust boundary: dev mounts cargo-home read-write" in compose_raw
assert "start dev with a different" in compose_raw
assert "/cache/target/..." in compose_raw

# AGENTS.md.jinja rendering with with_lsp=true/false and custom coverage_min
agents_raw = (root / "template/AGENTS.md.jinja").read_text(encoding="utf-8")
assert "default 90" not in agents_raw, "AGENTS.md.jinja must not hardcode default 90"
assert "{{ coverage_min }}" in agents_raw
assert "RDC_CARGO_INCREMENTAL" in agents_raw
assert "`push` to `main`, `pull_request`, and on a weekly schedule" in agents_raw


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
