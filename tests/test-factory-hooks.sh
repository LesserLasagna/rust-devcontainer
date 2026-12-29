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

# 3. Non-protected files and explicit override must be allowed
assert_allowed '{"tool_name":"Edit","tool_input":{"file_path":"README.md"}}'
assert_allowed '{"tool_name":"Create","tool_input":{"file_path":".github/workflows/ci.yml"}}'
assert_allowed '{"tool_name":"Edit","tool_input":{"file_path":".github/workflows/publish.yml"}}' "1"
assert_allowed '{"tool_name":"Edit","tool_input":{"path":".factory/readiness-report.json"}}' "1"
assert_allowed '{}'

# 4. Verify scripts/bootstrap-project-board --dry-run (text and JSON)
dry_text=$("$bootstrap" --dry-run --owner acme --repo acme/widget --title "Widget Board" --areas "api,web,ci")
for needle in \
  "[DRY-RUN] create GitHub Project v2 'Widget Board' under owner 'acme'" \
  "[DRY-RUN] link project to repository 'acme/widget'" \
  "ensure field 'Status' (SINGLE_SELECT) options=[Triage, Todo, In Progress, In Review, Done]" \
  "ensure field 'Priority' (SINGLE_SELECT) options=[P0, P1, P2, P3]" \
  "ensure field 'Issue Type' (SINGLE_SELECT)" \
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
area_field = next(f for f in plan["fields"] if f["name"] == "Area")
assert area_field["options"] == ["core", "docs"], area_field
view_names = [v["name"] for v in plan["views"]]
assert view_names == ["All Issues", "Kanban", "Roadmap"], view_names
assert plan["automation"]["token_name"] == "PROJECT_TOKEN"
assert plan["automation"]["required_scopes"] == ["project", "read:org"]
PY

printf 'PASS: factory guardrail hook and canonical board bootstrap verified\n'
