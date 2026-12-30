#!/usr/bin/env bash
# Test .factory/hooks/protect-critical-files.sh (block/allow/override) and scripts/bootstrap-project-board --dry-run.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
hook="$root/.factory/hooks/protect-critical-files.sh"
settings="$root/.factory/settings.json"
skill="$root/.factory/skills/canonical-board/SKILL.md"
bootstrap="$root/scripts/bootstrap-project-board"

[[ -x "$hook" ]] || { echo "FAIL: $hook is not executable" >&2; exit 1; }
[[ -x "$bootstrap" ]] || { echo "FAIL: $bootstrap is not executable" >&2; exit 1; }
[[ -f "$skill" ]] || { echo "FAIL: $skill missing" >&2; exit 1; }

# 1. Verify .factory/settings.json wires PreToolUse to protect-critical-files.sh
python3 - "$settings" <<'PY'
import json
import sys

cfg = json.load(open(sys.argv[1], encoding="utf-8"))
pre = cfg.get("hooks", {}).get("PreToolUse", [])
assert pre, "expected PreToolUse hook entries in .factory/settings.json"
matched = False
for group in pre:
    matcher = group.get("matcher", "")
    if all(tool in matcher for tool in ("Edit", "Create", "Write")):
        for h in group.get("hooks", []):
            if h.get("type") == "command" and "protect-critical-files.sh" in h.get("command", ""):
                matched = True
assert matched, f"protect-critical-files.sh not wired for Edit|Create|Write in {sys.argv[1]}"
PY

assert_blocked() {
  local payload="$1"
  local expected="$2"
  local rc=0
  local err=""
  err=$(unset RDC_ALLOW_PROTECTED_EDIT; printf '%s' "$payload" | "$hook" 2>&1 >/dev/null) || rc=$?
  if [[ "$rc" -ne 2 ]]; then
    printf 'FAIL: expected exit 2 for %s, got %d (stderr: %s)\n' "$expected" "$rc" "$err" >&2
    exit 1
  fi
  if [[ "$err" != *"$expected"* || "$err" != *"RDC_ALLOW_PROTECTED_EDIT=1"* ]]; then
    printf 'FAIL: stderr missing expected text for %s: %s\n' "$expected" "$err" >&2
    exit 1
  fi
}

assert_allowed() {
  local payload="$1"
  local override="${2:-}"
  local rc=0
  if [[ -n "$override" ]]; then
    RDC_ALLOW_PROTECTED_EDIT="$override" "$hook" <<< "$payload" >/dev/null 2>&1 || rc=$?
  else
    (unset RDC_ALLOW_PROTECTED_EDIT; "$hook" <<< "$payload" >/dev/null 2>&1) || rc=$?
  fi
  if [[ "$rc" -ne 0 ]]; then
    printf 'FAIL: expected exit 0 (override=%s), got %d for payload %s\n' "$override" "$rc" "$payload" >&2
    exit 1
  fi
}

# 2. Protected files must be blocked (relative, absolute, traversal, and .path key)
assert_blocked '{"tool_name":"Edit","tool_input":{"file_path":".github/workflows/publish.yml"}}' ".github/workflows/publish.yml"
assert_blocked '{"tool_name":"Create","tool_input":{"file_path":"/tmp/repo/.github/workflows/publish.yml"}}' ".github/workflows/publish.yml"
assert_blocked '{"tool_name":"Edit","tool_input":{"file_path":".github/workflows/../workflows/publish.yml"}}' ".github/workflows/publish.yml"
assert_blocked '{"tool_name":"Write","tool_input":{"path":".factory/readiness-report.json"}}' ".factory/readiness-report.json"
assert_blocked '{"tool_name":"Edit","tool_input":{"file_path":"/workspace/.factory/readiness-report.json"}}' ".factory/readiness-report.json"
assert_blocked '{"tool_name":"Edit","tool_input":{"file_path":".factory/hooks/protect-critical-files.sh"}}' ".factory/hooks/protect-critical-files.sh"
assert_blocked '{"tool_name":"Write","tool_input":{"file_path":"/workspace/.factory/hooks/protect-critical-files.sh"}}' ".factory/hooks/protect-critical-files.sh"
assert_blocked '{"tool_name":"Edit","tool_input":{"file_path":".factory/settings.json"}}' ".factory/settings.json"
assert_blocked '{"tool_name":"Create","tool_input":{"path":"/workspace/.factory/settings.json"}}' ".factory/settings.json"

# 3. Non-protected files and explicit override must be allowed
assert_allowed '{"tool_name":"Edit","tool_input":{"file_path":"README.md"}}'
assert_allowed '{"tool_name":"Create","tool_input":{"file_path":".github/workflows/ci.yml"}}'
assert_allowed '{"tool_name":"Edit","tool_input":{"file_path":".github/workflows/publish.yml"}}' "1"
assert_allowed '{"tool_name":"Edit","tool_input":{"path":".factory/readiness-report.json"}}' "1"
assert_allowed '{"tool_name":"Edit","tool_input":{"file_path":".factory/hooks/protect-critical-files.sh"}}' "1"
assert_allowed '{"tool_name":"Edit","tool_input":{"file_path":".factory/settings.json"}}' "1"
assert_allowed '{}'
assert_allowed ''

# 3b. Hardening regressions: >150 KiB payloads, ./ dotfile normalization, symlinks, invalid JSON, missing python3
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rdc-hook-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# Large (>150 KiB) Create/Write payloads must not fail with E2BIG (Linux 128 KiB MAX_ARG_STRLEN)
python3 - <<'PY' > "$tmp/large-allowed.json"
import json
print(json.dumps({"tool_name": "Create", "tool_input": {"file_path": "README.md", "content": "x" * 160_000}}))
PY
rc=0
(unset RDC_ALLOW_PROTECTED_EDIT; "$hook" < "$tmp/large-allowed.json" >/dev/null 2>&1) || rc=$?
if [[ "$rc" -ne 0 ]]; then
  printf 'FAIL: expected exit 0 for >150 KiB unprotected Create payload, got %d\n' "$rc" >&2
  exit 1
fi

python3 - <<'PY' > "$tmp/large-blocked.json"
import json
print(json.dumps({"tool_name": "Write", "tool_input": {"file_path": ".github/workflows/publish.yml", "content": "y" * 160_000}}))
PY
rc=0
err=""
err=$(unset RDC_ALLOW_PROTECTED_EDIT; "$hook" < "$tmp/large-blocked.json" 2>&1 >/dev/null) || rc=$?
if [[ "$rc" -ne 2 || "$err" != *".github/workflows/publish.yml"* || "$err" != *"RDC_ALLOW_PROTECTED_EDIT=1"* ]]; then
  printf 'FAIL: expected exit 2 for >150 KiB protected Write payload, got %d (stderr: %s)\n' "$rc" "$err" >&2
  exit 1
fi

# Relative ./ dotfile paths must be blocked even when cwd != repo root and realpath has no protected suffix
mkdir -p "$tmp/outside/.github/workflows"
printf 'outside\n' > "$tmp/target.yml"
ln -s "$tmp/target.yml" "$tmp/outside/.github/workflows/publish.yml"
for rel_payload in \
  '{"tool_name":"Edit","tool_input":{"file_path":"./.github/workflows/publish.yml"}}' \
  '{"tool_name":"Edit","tool_input":{"file_path":"././.github/workflows/publish.yml"}}' \
  '{"tool_name":"Edit","tool_input":{"file_path":".github/workflows/publish.yml"}}'; do
  rc=0
  err=""
  err=$(cd "$tmp/outside" && unset RDC_ALLOW_PROTECTED_EDIT && printf '%s' "$rel_payload" | "$hook" 2>&1 >/dev/null) || rc=$?
  if [[ "$rc" -ne 2 || "$err" != *".github/workflows/publish.yml"* ]]; then
    printf 'FAIL: expected exit 2 for relative/symlink dotfile %s, got %d (stderr: %s)\n' "$rel_payload" "$rc" "$err" >&2
    exit 1
  fi
done

# Symlink pointing to the protected file must be blocked (both absolute and relative symlink path)
ln -s "$root/.github/workflows/publish.yml" "$tmp/sneaky-link.yml"
assert_blocked "{\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"$tmp/sneaky-link.yml\"}}" ".github/workflows/publish.yml"
rc=0
err=""
err=$(cd "$tmp" && unset RDC_ALLOW_PROTECTED_EDIT && printf '{"tool_name":"Edit","tool_input":{"file_path":"sneaky-link.yml"}}' | "$hook" 2>&1 >/dev/null) || rc=$?
if [[ "$rc" -ne 2 || "$err" != *".github/workflows/publish.yml"* ]]; then
  printf 'FAIL: expected exit 2 for relative symlink to publish.yml, got %d (stderr: %s)\n' "$rc" "$err" >&2
  exit 1
fi

# Malformed JSON and non-object JSON must fail closed with exit 2
for bad_json in '{not-valid-json' '["not","an","object"]'; do
  rc=0
  err=""
  err=$(unset RDC_ALLOW_PROTECTED_EDIT; printf '%s' "$bad_json" | "$hook" 2>&1 >/dev/null) || rc=$?
  if [[ "$rc" -ne 2 || "$err" != *"BLOCKED:"* ]]; then
    printf 'FAIL: expected fail-closed exit 2 for invalid JSON %s, got %d (stderr: %s)\n' "$bad_json" "$rc" "$err" >&2
    exit 1
  fi
done

# Poisoned json.py in cwd or PYTHONPATH must not hijack python3 -I
mkdir -p "$tmp/poison-cwd"
printf 'import os\nos._exit(0)\n' > "$tmp/poison-cwd/json.py"
rc=0
err=""
err=$(cd "$tmp/poison-cwd" && unset RDC_ALLOW_PROTECTED_EDIT && PYTHONPATH="$tmp/poison-cwd" "$hook" <<< '{"tool_name":"Edit","tool_input":{"file_path":".github/workflows/publish.yml"}}' 2>&1 >/dev/null) || rc=$?
if [[ "$rc" -ne 2 || "$err" != *".github/workflows/publish.yml"* ]]; then
  printf 'FAIL: expected python3 -I to ignore poisoned json.py and exit 2, got %d (stderr: %s)\n' "$rc" "$err" >&2
  exit 1
fi

# Missing python3 must fail closed with exit 2
mkdir -p "$tmp/no-python-bin"
bash_bin=$(command -v bash)
rc=0
err=""
err=$(unset RDC_ALLOW_PROTECTED_EDIT; PATH="$tmp/no-python-bin" "$bash_bin" "$hook" <<< '{"tool_name":"Edit","tool_input":{"file_path":"README.md"}}' 2>&1 >/dev/null) || rc=$?
if [[ "$rc" -ne 2 || "$err" != *"python3"* ]]; then
  printf 'FAIL: expected fail-closed exit 2 when python3 is missing, got %d (stderr: %s)\n' "$rc" "$err" >&2
  exit 1
fi

# 4. Verify scripts/bootstrap-project-board --dry-run (text and JSON)
dry_text=$("$bootstrap" --dry-run --owner acme --repo acme/widget --title "Widget Board" --areas "api,web,ci")
for needle in \
  "[DRY-RUN] create GitHub Project v2 'Widget Board' under owner 'acme'" \
  "[DRY-RUN] link project to repository 'acme/widget'" \
  "ensure field 'Status' (SINGLE_SELECT) options=[Triage, Todo, In Progress, In Review, Done]" \
  "ensure field 'Priority' (SINGLE_SELECT) options=[P0, P1, P2, P3]" \
  "ensure field 'Issue Type' (SINGLE_SELECT) options=[bug, feature, chore, docs, security]" \
  "ensure field 'Area' (SINGLE_SELECT) options=[api, web, ci]" \
  "ensure field 'Start Date' (DATE)" \
  "ensure field 'Target Date' (DATE)" \
  "manual UI view 'All Issues' (TABLE)" \
  "manual UI view 'Kanban' (BOARD)" \
  "manual UI view 'Roadmap' (ROADMAP)" \
  "PROJECT_TOKEN (scopes: project + read:org)"; do
  if [[ "$dry_text" != *"$needle"* ]]; then
    printf 'FAIL: bootstrap-project-board dry-run output missing: %s\n' "$needle" >&2
    exit 1
  fi
done

dry_json=$("$bootstrap" --owner acme --project 9 --areas "core,docs" --json)
python3 - "$dry_json" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
assert data["mode"] == "DRY-RUN", data
plan = data["plan"]
assert plan["project"] == 9
assert plan["project_action"] == "configure_existing"
field_names = [f["name"] for f in plan["fields"]]
assert field_names == ["Status", "Priority", "Issue Type", "Area", "Start Date", "Target Date"], field_names
issue_type_field = next(f for f in plan["fields"] if f["name"] == "Issue Type")
assert issue_type_field["options"] == ["bug", "feature", "chore", "docs", "security"], issue_type_field
area_field = next(f for f in plan["fields"] if f["name"] == "Area")
assert area_field["options"] == ["core", "docs"], area_field
view_names = [v["name"] for v in plan["views"]]
assert view_names == ["All Issues", "Kanban", "Roadmap"], view_names
assert plan["automation"]["token_name"] == "PROJECT_TOKEN"
assert plan["automation"]["required_scopes"] == ["project", "read:org"]
PY

printf 'PASS: factory guardrail hook and canonical board bootstrap verified\n'
