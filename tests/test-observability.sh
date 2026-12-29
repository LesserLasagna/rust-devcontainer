#!/usr/bin/env bash
# Verify CLI/kit observability primitives: RDC_TRACE_ID propagation,
# Prometheus metric emission, track-build-perf.py --prom-out, and
# contextualized error reporting with secret scrubbing.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. Trace ID generation + propagation (text and JSON log formats)
(
  # shellcheck source=scripts/lib/log.sh
  . "$root/scripts/lib/log.sh"
  unset RDC_TRACE_ID
  rdc_init_trace
  [[ "$RDC_TRACE_ID" =~ ^[0-9a-f]{32}$ ]] || {
    printf 'FAIL: expected 32-hex RDC_TRACE_ID, got %s\n' "${RDC_TRACE_ID:-<empty>}" >&2
    exit 1
  }
  parent_trace=$RDC_TRACE_ID
  text_line=$(RDC_LOG_FORMAT=text rdc_log INFO obs-test "hello trace" 2>&1)
  grep -qF "trace_id=${parent_trace}" <<<"$text_line" || {
    printf 'FAIL: text log missing trace_id: %s\n' "$text_line" >&2
    exit 1
  }
  json_line=$(RDC_LOG_FORMAT=json rdc_log INFO obs-test "child trace" 2>&1)
  python3 - "$json_line" "$parent_trace" <<'PY'
import json, sys
rec = json.loads(sys.argv[1])
assert rec["trace_id"] == sys.argv[2], f"trace mismatch: {rec}"
assert rec["component"] == "obs-test"
assert rec["level"] == "INFO"
assert rec["msg"] == "child trace"
PY
)

# 2. Prometheus metric emission via rdc_metric_emit (and no-op when unset)
(
  # shellcheck source=scripts/lib/log.sh
  . "$root/scripts/lib/log.sh"
  unset RDC_METRICS_FILE
  rdc_metric_emit rdc_noop_metric gauge 1 "should not write"

  prom_file="$tmp/kit.prom"
  export RDC_METRICS_FILE="$prom_file"
  rdc_metric_emit rdc_test_duration_seconds gauge 1.25 "Test duration in seconds" 'component="obs-test"'
  rdc_metric_emit rdc_test_duration_seconds gauge 2.50 "Test duration in seconds" 'component="obs-test-2"'
  [ "$(grep -c '^# HELP rdc_test_duration_seconds ' "$prom_file")" -eq 1 ] || {
    printf 'FAIL: duplicate # HELP header in %s\n' "$prom_file" >&2
    exit 1
  }
  [ "$(grep -c '^# TYPE rdc_test_duration_seconds ' "$prom_file")" -eq 1 ] || {
    printf 'FAIL: duplicate # TYPE header in %s\n' "$prom_file" >&2
    exit 1
  }
  grep -q '^rdc_test_duration_seconds{component="obs-test"} 1\.25$' "$prom_file"
  grep -q '^rdc_test_duration_seconds{component="obs-test-2"} 2\.50$' "$prom_file"
)

# 3. scripts/track-build-perf.py --prom-out
perf_json="$tmp/perf.json"
perf_prom="$tmp/perf.prom"
python3 "$root/scripts/track-build-perf.py" \
  --name obs-step \
  --budget-seconds 30 \
  --report "$perf_json" \
  --prom-out "$perf_prom" \
  -- true >/dev/null
grep -q '^# TYPE rdc_build_step_duration_seconds gauge$' "$perf_prom"
grep -q '^rdc_build_step_duration_seconds{step="obs-step"} ' "$perf_prom"
grep -q '^rdc_build_step_exit_code{step="obs-step"} 0$' "$perf_prom"
grep -q '^rdc_build_step_within_budget{step="obs-step"} 1$' "$perf_prom"

# 4. Contextualized error capture (breadcrumbs + Bash stack + trace_id + secret scrubbing)
err_json="$tmp/error.json"
set +e
bash -euo pipefail -c '
  source "$1/scripts/lib/log.sh"
  export RDC_ERROR_REPORT_FILE="$2"
  rdc_init_trace
  rdc_enable_error_context obs-err-test
  rdc_breadcrumb init "starting with ghp_1234567890abcdef1234567890abcdef1234"
  failing_step() {
    rdc_breadcrumb inner "about to fail"
    false
  }
  failing_step
' -- "$root" "$err_json" 2>"$tmp/err.stderr"
rc=$?
set -e
[ "$rc" -ne 0 ] || {
  printf 'FAIL: expected non-zero exit from failing_step\n' >&2
  exit 1
}
[ -s "$err_json" ] || {
  printf 'FAIL: expected non-empty error report at %s\n' "$err_json" >&2
  exit 1
}
! grep -q 'ghp_1234567890abcdef1234567890abcdef1234' "$err_json" "$tmp/err.stderr" || {
  printf 'FAIL: raw secret leaked in error report or stderr\n' >&2
  exit 1
}
python3 - "$err_json" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    rec = json.load(fh)
assert re.fullmatch(r"[0-9a-f]{32}", rec["trace_id"]), rec
assert rec["component"] == "obs-err-test", rec
assert rec["exit_code"] == 1, rec
assert len(rec["breadcrumbs"]) == 2, rec
assert "[REDACTED]" in rec["breadcrumbs"][0], rec
assert any("failing_step" in frame for frame in rec["stack"]), rec
PY

# 5. Every RDC_LSP_* env var referenced in image/rust-lsp/*.go is forwarded in compose.yaml.jinja
python3 - "$root" <<'PY'
import re, sys
from pathlib import Path

root = Path(sys.argv[1])
go_vars = set()
for go_file in sorted((root / "image" / "rust-lsp").glob("*.go")):
    go_vars.update(re.findall(r"\bRDC_LSP_[A-Z0-9_]+\b", go_file.read_text(encoding="utf-8")))

assert go_vars, "expected at least one RDC_LSP_* env var in image/rust-lsp/*.go"
compose_text = (root / "template" / ".devcontainer" / "compose.yaml.jinja").read_text(encoding="utf-8")
missing = sorted(
    v for v in go_vars
    if not re.search(rf"^\s+{re.escape(v)}:\s*\$\{{{re.escape(v)}:-", compose_text, re.MULTILINE)
)
assert not missing, f"RDC_LSP_* env vars missing from compose.yaml.jinja: {missing}"
PY

printf 'observability test OK: trace propagation, Prometheus metrics, contextual error capture, and LSP env parity verified\n'
