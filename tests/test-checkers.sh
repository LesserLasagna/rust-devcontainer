#!/usr/bin/env bash
# Negative regression tests for repository validator scripts.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

base="$tmp/base"
work="$tmp/work"
mkdir -p "$base"
git -C "$root" archive HEAD | tar -x -C "$base"

expect_fail() {
  local label=$1
  shift
  if "$@" >/dev/null 2>&1; then
    printf 'FAIL: expected non-zero exit for %s\n' "$label" >&2
    exit 1
  fi
}

reset_work() {
  rm -rf "$work"
  cp -a "$base" "$work"
}

# 1. check-agents.py: missing bare script reference
reset_work
cat <<'EOF' >>"$work/AGENTS.md"

- Missing bare script: `tests/does-not-exist.sh`
EOF
expect_fail "check-agents missing bare script" python3 "$root/scripts/check-agents.py" --root "$work"

# 2. check-agents.py: missing python3 script reference
reset_work
cat <<'EOF' >>"$work/AGENTS.md"

- Missing python checker: `python3 scripts/missing-checker.py`
EOF
expect_fail "check-agents missing python3 script" python3 "$root/scripts/check-agents.py" --root "$work"

# 3. check-image-deps.py: Rust version drift in template/rust-toolchain.toml
reset_work
python3 - "$work/template/rust-toolchain.toml" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(re.sub(r'channel\s*=\s*"[^"]+"', 'channel = "1.0.0"', p.read_text(encoding="utf-8")), encoding="utf-8")
PY
expect_fail "check-image-deps Rust drift" python3 "$root/scripts/check-image-deps.py" --root "$work"

# 4. check-image-deps.py: Copier pin drift in template/scripts/kit-status
reset_work
python3 - "$work/template/scripts/kit-status" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(re.sub(r'copier_version=[0-9.]+', 'copier_version=0.0.1', p.read_text(encoding="utf-8")), encoding="utf-8")
PY
expect_fail "check-image-deps Copier drift" python3 "$root/scripts/check-image-deps.py" --root "$work"

# 5. check-feature-flags.py: dead/unreferenced flag in config/feature-flags.json
reset_work
python3 - "$work/config/feature-flags.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
data["flags"]["dead_regression_flag"] = {
    "default": False,
    "status": "active",
    "owner": "maintainers",
    "added_on": "2026-12-28",
    "description": "Unreferenced flag for negative test"
}
p.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY
expect_fail "check-feature-flags dead flag" python3 "$root/scripts/check-feature-flags.py" --root "$work"

printf 'PASS: negative regression suite verified all 5 validator failure modes\n'
