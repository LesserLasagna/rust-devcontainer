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
meta_count_file="$tmp/meta.count"
cat >"$tmp/bin/cargo" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'JOBS=%s INC=%s ARGS=%s\n' "\${CARGO_BUILD_JOBS:-}" "\${CARGO_INCREMENTAL:-}" "\$*" >>"$log_file"
case "\${1:-}" in
  --version)
    printf 'cargo 1.100.1\n'
    ;;
  metadata)
    n=0
    [ -f "$meta_count_file" ] && n=\$(cat "$meta_count_file")
    printf '%d\n' "\$((n + 1))" >"$meta_count_file"
    cat <<'JSON'
{
  "packages": [
    {"name": "ws-core", "targets": [{"kind": ["lib"]}]},
    {"name": "ws-cli", "targets": [{"kind": ["bin"]}]}
  ]
}
JSON
    ;;
  fmt|clippy|nextest|test|clean|fetch|doc)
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

for tool in rustfmt cargo-clippy cargo-nextest cargo-llvm-cov cargo-deny cargo-machete \
  rust-analyzer just taplo typos gitleaks editorconfig-checker shellcheck actionlint hadolint; do
  cat >"$tmp/bin/$tool" <<EOF
#!/usr/bin/env bash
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
grep -q 'JOBS=2 INC=1 ARGS=clippy -p ws-core --all-targets --all-features --locked -- -D warnings' "$log_file" || {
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

# 3f. GATE_SNAPSHOT=1 batches cargo clean across all workspace members and sets CARGO_INCREMENTAL=0
: >"$log_file"
GATE_SNAPSHOT=1 "$ws/scripts/gate" check >/dev/null
clean_lines=$(grep -c 'ARGS=clean --locked --offline -p ws-core -p ws-cli' "$log_file" || true)
test "$clean_lines" -eq 1 || {
  echo "FAIL: expected 1 batched cargo clean call across workspace members, got $clean_lines" >&2
  cat "$log_file" >&2
  exit 1
}
grep -q 'INC=0 ARGS=clippy --workspace' "$log_file" || {
  echo "FAIL: expected CARGO_INCREMENTAL=0 under GATE_SNAPSHOT=1" >&2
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

printf 'PASS: multi-crate workspace DX, caching, and sandbox invariants verified\n'
