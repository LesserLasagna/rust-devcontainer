#!/usr/bin/env bash
# PreToolUse guardrail hook: block edits/writes to protected repository files
# unless RDC_ALLOW_PROTECTED_EDIT=1 is explicitly set.
set -euo pipefail

if [[ "${RDC_ALLOW_PROTECTED_EDIT:-}" == "1" ]]; then
  exit 0
fi

payload=$(cat)
if [[ -z "${payload//[[:space:]]/}" ]]; then
  exit 0
fi

matched=$(python3 - "$payload" <<'PY'
import json
import os
import sys

PROTECTED = (
    ".github/workflows/publish.yml",
    ".factory/readiness-report.json",
)

try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)

if not isinstance(data, dict):
    sys.exit(0)

tool_input = data.get("tool_input")
if not isinstance(tool_input, dict):
    sys.exit(0)

raw_path = tool_input.get("file_path") or tool_input.get("path") or ""
if not isinstance(raw_path, str) or not raw_path.strip():
    sys.exit(0)

candidates = []
normalized = os.path.normpath(raw_path.replace("\\", "/")).lstrip("./")
candidates.append(normalized)
try:
    resolved = os.path.realpath(raw_path).replace("\\", "/")
    candidates.append(resolved)
except OSError:
    pass

for candidate in candidates:
    for protected in PROTECTED:
        if candidate == protected or candidate.endswith("/" + protected):
            print(protected)
            sys.exit(0)
PY
)

if [[ -n "$matched" ]]; then
  printf 'BLOCKED: %s is a protected file. Set RDC_ALLOW_PROTECTED_EDIT=1 only with explicit maintainer authorization.\n' "$matched" >&2
  exit 2
fi

exit 0
