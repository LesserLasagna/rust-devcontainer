#!/usr/bin/env bash
# PreToolUse guardrail hook: block edits/writes to protected repository files
# unless RDC_ALLOW_PROTECTED_EDIT=1 is explicitly set.
set -euo pipefail

if [[ "${RDC_ALLOW_PROTECTED_EDIT:-}" == "1" ]]; then
  exit 0
fi

if ! command -v python3 >/dev/null 2>&1; then
  printf 'BLOCKED: python3 is required by protect-critical-files.sh to inspect PreToolUse payloads.\n' >&2
  exit 2
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel 2>/dev/null || (cd "$script_dir/../.." && pwd))

# Stream stdin directly to python3 instead of passing $payload via argv (avoids
# Linux MAX_ARG_STRLEN E2BIG failures on >128 KiB payloads and /proc cmdline exposure).
rc=0
python3 -I -c '
import json
import os
import posixpath
import sys

PROTECTED = (
    ".github/workflows/publish.yml",
    ".factory/readiness-report.json",
    ".factory/hooks/protect-critical-files.sh",
    ".factory/settings.json",
)


def strip_dot_slash(path: str) -> str:
    while path.startswith("./"):
        path = path.removeprefix("./")
    return path


def collect_candidates(raw_path: str, repo_root: str) -> list[str]:
    cleaned = raw_path.replace("\\", "/")
    normalized = strip_dot_slash(posixpath.normpath(cleaned))
    candidates = [normalized]

    abs_paths = [os.path.abspath(cleaned)]
    if not os.path.isabs(cleaned) and repo_root:
        abs_paths.append(os.path.abspath(os.path.join(repo_root, cleaned)))

    bases = []
    if repo_root:
        bases.append(os.path.abspath(repo_root).replace("\\", "/"))
        try:
            bases.append(os.path.realpath(repo_root).replace("\\", "/"))
        except OSError:
            pass

    for abs_path in abs_paths:
        variants = [abs_path]
        try:
            variants.append(os.path.realpath(abs_path))
        except OSError:
            pass
        for variant in variants:
            pv = variant.replace("\\", "/")
            candidates.append(pv)
            for base in bases:
                try:
                    rel = os.path.relpath(pv, base).replace("\\", "/")
                except ValueError:
                    continue
                if rel != ".." and not rel.startswith("../"):
                    candidates.append(strip_dot_slash(rel))
    return candidates


def main() -> int:
    repo_root = sys.argv[1] if len(sys.argv) > 1 else ""
    raw_stdin = sys.stdin.read()
    if not raw_stdin.strip():
        return 0

    try:
        data = json.loads(raw_stdin)
    except Exception as exc:
        print(
            f"BLOCKED: invalid JSON payload in protect-critical-files.sh ({exc}).",
            file=sys.stderr,
        )
        return 2

    if not isinstance(data, dict):
        print(
            "BLOCKED: invalid PreToolUse payload (expected JSON object) in protect-critical-files.sh.",
            file=sys.stderr,
        )
        return 2

    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0

    raw_paths = [
        value
        for key in ("file_path", "path")
        for value in (tool_input.get(key),)
        if isinstance(value, str) and value.strip()
    ]
    for raw_path in raw_paths:
        for candidate in collect_candidates(raw_path, repo_root):
            for protected in PROTECTED:
                if candidate == protected or candidate.endswith("/" + protected):
                    print(
                        f"BLOCKED: {protected} is a protected file. "
                        "Set RDC_ALLOW_PROTECTED_EDIT=1 only with explicit maintainer authorization.",
                        file=sys.stderr,
                    )
                    return 2
    return 0


try:
    sys.exit(main())
except Exception as exc:
    print(f"BLOCKED: protect-critical-files.sh failed closed ({exc}).", file=sys.stderr)
    sys.exit(2)
' "$repo_root" || rc=$?

if [[ "$rc" -ne 0 ]]; then
  if [[ "$rc" -ne 2 ]]; then
    printf 'BLOCKED: protect-critical-files.sh failed closed (exit %d).\n' "$rc" >&2
  fi
  exit 2
fi

exit 0
