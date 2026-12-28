#!/usr/bin/env bash
# Verify feature-flag evaluation (defaults, RDC_FLAG_* overrides, unknown flags)
# and dead-flag detection in scripts/check-feature-flags.py.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. Defaults, overrides, and unknown flag behavior
(
  # shellcheck source=scripts/lib/flags.sh
  . "$root/scripts/lib/flags.sh"
  unset RDC_FLAG_PROM_METRICS_EXPORT RDC_FLAG_CANARY_RING_CHANNEL RDC_FLAGS_FILE

  rdc_flag_enabled prom_metrics_export || { printf 'FAIL: expected prom_metrics_export default true\n' >&2; exit 1; }
  if rdc_flag_enabled canary_ring_channel; then
    printf 'FAIL: expected canary_ring_channel default false\n' >&2
    exit 1
  fi
  if rdc_flag_enabled nonexistent_flag; then
    printf 'FAIL: expected unknown flag to return 1\n' >&2
    exit 1
  fi

  RDC_FLAG_PROM_METRICS_EXPORT=0 rdc_flag_enabled prom_metrics_export && {
    printf 'FAIL: expected RDC_FLAG_PROM_METRICS_EXPORT=0 override to disable flag\n' >&2
    exit 1
  }
  RDC_FLAG_CANARY_RING_CHANNEL=true rdc_flag_enabled canary_ring_channel || {
    printf 'FAIL: expected RDC_FLAG_CANARY_RING_CHANNEL=true override to enable flag\n' >&2
    exit 1
  }
)

# 2. Positive check on real repo
python3 "$root/scripts/check-feature-flags.py" --root "$root" >/dev/null

# 3. Negative check: dead flag must fail with exit 1
mkdir -p "$tmp/dead/config" "$tmp/dead/scripts"
cat >"$tmp/dead/config/feature-flags.json" <<'JSON'
{
  "flags": {
    "orphan_flag": {
      "default": false,
      "status": "active",
      "owner": "maintainers",
      "added_on": "2026-12-28",
      "description": "Unreferenced test flag."
    }
  }
}
JSON
printf '#!/usr/bin/env bash\necho ok\n' >"$tmp/dead/scripts/demo.sh"
if python3 "$root/scripts/check-feature-flags.py" --root "$tmp/dead" >/dev/null 2>&1; then
  printf 'FAIL: expected dead flag check to exit non-zero\n' >&2
  exit 1
fi

printf 'feature-flags test OK: defaults, env overrides, unknown flags, and dead-flag detector verified\n'
