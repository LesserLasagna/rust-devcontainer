#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source-path=SCRIPTDIR source=../scripts/lsp-adapter-env.sh
. "$root/scripts/lsp-adapter-env.sh"

lsp_adapter_resolve_pins "$root"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/rdc-lsp-test.XXXXXX")
trap 'chmod -R u+w -- "$scratch" 2>/dev/null || true; rm -rf -- "$scratch"' EXIT

lsp_adapter_resolve_cache_dirs "$scratch"
mkdir -p "$scratch/src" "$scratch/out"

# Container 1 (networked): fetch pinned module + transitive dependencies into cache.
lsp_adapter_fetch_source "$scratch" "$LSP_GOMODCACHE" "$LSP_GOCACHE"

# Container 2 (offline): apply compatibility patch, verify gofmt, run go vet + go test -race.
patch_cmd=$(lsp_adapter_patch_snippet)
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
  --user "$(id -u):$(id -g)" --workdir /work \
  --tmpfs '/tmp:rw,nosuid,nodev,exec' \
  --env HOME=/tmp --env GOTOOLCHAIN=local --env GOPATH=/tmp/gopath \
  --env GOMODCACHE=/gomodcache --env GOCACHE=/gocache \
  --mount "type=bind,src=$scratch/src,dst=/work" \
  --mount "type=bind,src=$LSP_GOMODCACHE,dst=/gomodcache,readonly" \
  --mount "type=bind,src=$LSP_GOCACHE,dst=/gocache" \
  --mount "type=bind,src=$scratch/out,dst=/out" \
  --mount "type=bind,src=$root/image/rust-lsp/compatibility.patch,dst=/patch/compatibility.patch,readonly" \
  --mount "type=bind,src=$root/image/rust-lsp/observability.go,dst=/patch/observability.go,readonly" \
  --mount "type=bind,src=$root/image/rust-lsp/transport_test.go,dst=/patch/transport_test.go,readonly" \
  "$LSP_GO_IMAGE" bash -euo pipefail -c "$patch_cmd"'
    go vet ./...
    set +e
    go test -race -json -coverprofile=/out/cover.out -count=5 ./internal/lsp \
      -run "TestConcurrentFramesStayAtomic|TestSavedChangesNotifyCheckOnSave|TestObservability|TestAnalyticsEventRecording" \
      > /out/test-events.json
    test_status=$?
    set -e
    if [[ -s /out/cover.out ]]; then
      go tool cover -func=/out/cover.out > /out/cover-func.txt
    fi
    printf "%d\n" "$test_status" > /out/test-exit-code.txt
  '

python3 - "$scratch/out" "$LSP_MOD_REF" "${RDC_IMAGE_COV_MIN:-75}" "${RDC_REPORT_DIR:-}" "${GITHUB_STEP_SUMMARY:-}" <<'PY'
import json
from pathlib import Path
import sys

out_dir = Path(sys.argv[1])
mod_ref = sys.argv[2]
cov_min = float(sys.argv[3])
report_dir = sys.argv[4]
summary_file = sys.argv[5]

go_test_exit = int((out_dir / "test-exit-code.txt").read_text(encoding="utf-8").strip())
events_path = out_dir / "test-events.json"
cover_path = out_dir / "cover-func.txt"

runs_by_test = {}
for raw in events_path.read_text(encoding="utf-8", errors="replace").splitlines():
    if not raw.strip():
        continue
    ev = json.loads(raw)
    test_name = ev.get("Test")
    action = ev.get("Action")
    if test_name and action in ("pass", "fail", "skip"):
        runs_by_test.setdefault(test_name, []).append(
            {"outcome": action, "elapsed_s": float(ev.get("Elapsed", 0.0))}
        )

if not runs_by_test:
    print("test-lsp-adapter: no Go test results recorded", file=sys.stderr)
    sys.exit(1)

test_metrics = {}
has_failure_or_flake = False
for name in sorted(runs_by_test):
    entries = runs_by_test[name]
    outcomes = {item["outcome"] for item in entries}
    times = [item["elapsed_s"] for item in entries]
    if outcomes == {"pass"}:
        status = "pass"
    elif "pass" in outcomes and "fail" in outcomes:
        status = "flaky"
        has_failure_or_flake = True
    else:
        status = "fail"
        has_failure_or_flake = True
    test_metrics[name] = {
        "status": status,
        "runs": len(entries),
        "min_s": round(min(times), 4),
        "mean_s": round(sum(times) / len(times), 4),
        "max_s": round(max(times), 4),
        "total_s": round(sum(times), 4),
    }

# Measure coverage on the patched internal/lsp functions exercised by the tests.
patched_targets = {
    ("internal/lsp/transport.go", "WriteMessage"),
    ("internal/lsp/client.go", "NotifyChange"),
}
patched_coverage = {}
total_pkg_cov = None
if cover_path.is_file():
    for line in cover_path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) < 3 or not parts[-1].endswith("%"):
            continue
        pct = float(parts[-1].rstrip("%"))
        if parts[0] == "total:":
            total_pkg_cov = pct
            continue
        loc = parts[0].split(":", 1)[0]
        func_name = parts[1]
        for suffix, target_fn in patched_targets:
            if loc.endswith(suffix) and func_name == target_fn:
                patched_coverage[f"{suffix}:{func_name}"] = pct

if len(patched_coverage) != len(patched_targets):
    missing = sorted(
        f"{s}:{f}" for s, f in patched_targets if f"{s}:{f}" not in patched_coverage
    )
    print(f"test-lsp-adapter: missing coverage entries for {missing}", file=sys.stderr)
    sys.exit(1)

min_patched_cov = min(patched_coverage.values())
mean_patched_cov = round(sum(patched_coverage.values()) / len(patched_coverage), 2)
cov_passed = min_patched_cov >= cov_min

report = {
    "module": mod_ref,
    "go_test_exit_code": go_test_exit,
    "tests": test_metrics,
    "coverage": {
        "floor_pct": cov_min,
        "min_patched_pct": min_patched_cov,
        "mean_patched_pct": mean_patched_cov,
        "package_total_pct": total_pkg_cov,
        "patched_functions": patched_coverage,
        "passed": cov_passed,
    },
    "passed": (go_test_exit == 0) and (not has_failure_or_flake) and cov_passed,
}

if report_dir:
    target_dir = Path(report_dir)
    target_dir.mkdir(parents=True, exist_ok=True)
    report_path = target_dir / "image-test-report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

lines = [
    "### Image LSP Adapter Test Summary",
    "",
    f"- Module: `{mod_ref}`",
    f"- Patched function coverage: min `{min_patched_cov:.1f}%`, mean `{mean_patched_cov:.1f}%` (floor `{cov_min:.1f}%`)",
    "",
    "| Test | Status | Runs | Min (s) | Mean (s) | Max (s) | Total (s) |",
    "| --- | --- | ---: | ---: | ---: | ---: | ---: |",
]
for name, m in test_metrics.items():
    lines.append(
        f"| `{name}` | `{m['status']}` | {m['runs']} | {m['min_s']:.4f} | "
        f"{m['mean_s']:.4f} | {m['max_s']:.4f} | {m['total_s']:.4f} |"
    )
lines.extend(["", "| Patched Function | Coverage |", "| --- | ---: |"])
for fn_key in sorted(patched_coverage):
    lines.append(f"| `{fn_key}` | `{patched_coverage[fn_key]:.1f}%` |")

summary_md = "\n".join(lines) + "\n"
if summary_file:
    with open(summary_file, "a", encoding="utf-8") as handle:
        handle.write("\n" + summary_md)

for name, m in test_metrics.items():
    print(
        f"test-lsp-adapter: {name}: {m['status']} ({m['runs']} runs, "
        f"min={m['min_s']}s mean={m['mean_s']}s max={m['max_s']}s)"
    )
for fn_key in sorted(patched_coverage):
    print(f"test-lsp-adapter: coverage {fn_key} = {patched_coverage[fn_key]:.1f}%")

if has_failure_or_flake or go_test_exit != 0:
    print("test-lsp-adapter: FAILED (test failure or flakiness detected)", file=sys.stderr)
    sys.exit(1)
if not cov_passed:
    print(
        f"test-lsp-adapter: FAILED (min patched coverage {min_patched_cov:.1f}% "
        f"< floor {cov_min:.1f}%)",
        file=sys.stderr,
    )
    sys.exit(1)

print(
    f"test-lsp-adapter: OK (all tests stable, min patched coverage "
    f"{min_patched_cov:.1f}% >= {cov_min:.1f}%)"
)
PY
