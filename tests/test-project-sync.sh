#!/usr/bin/env bash
# Offline unit tests for scripts/sync-project-board field extraction and case-insensitive option lookup.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

python3 - "$root/scripts/sync-project-board" <<'PY'
import importlib.machinery
import importlib.util
import sys

script_path = sys.argv[1]
loader = importlib.machinery.SourceFileLoader("sync_project_board", script_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

# 1. Status & field extraction
closed_issue = {
    "number": 10,
    "state": "CLOSED",
    "labels": [{"name": "P2"}, {"name": "type: bug"}, {"name": "area: ci"}],
    "assignees": [],
}
assert mod.extract_fields(closed_issue, set()) == {
    "Status": "Done",
    "Priority": "P2",
    "Issue Type": "bug",
    "Area": "ci",
}, f"unexpected closed_issue fields: {mod.extract_fields(closed_issue, set())}"

review_issue = {
    "number": 20,
    "state": "OPEN",
    "labels": [{"name": "P1"}, {"name": "type: feature"}, {"name": "area: template"}],
    "assignees": [],
}
assert mod.extract_fields(review_issue, {20})["Status"] == "In Review"

in_progress_issue = {
    "number": 30,
    "state": "OPEN",
    "labels": [{"name": "P2"}],
    "assignees": [{"login": "octocat"}],
}
assert mod.extract_fields(in_progress_issue, set())["Status"] == "In Progress"

triage_issue = {
    "number": 40,
    "state": "OPEN",
    "labels": [{"name": "type: docs"}],
    "assignees": [],
}
assert mod.extract_fields(triage_issue, set()) == {
    "Status": "Triage",
    "Issue Type": "docs",
}

todo_issue = {
    "number": 50,
    "state": "OPEN",
    "labels": [{"name": "P3"}, {"name": "type: chore"}, {"name": "area: image"}],
    "assignees": [],
}
assert mod.extract_fields(todo_issue, set()) == {
    "Status": "Todo",
    "Priority": "P3",
    "Issue Type": "chore",
    "Area": "image",
}

# 2. Case-insensitive option lookup
opts = {"Bug": "opt_bug", "CI": "opt_ci", "P2": "opt_p2"}
assert mod.resolve_option(opts, "Bug") == ("Bug", "opt_bug")
assert mod.resolve_option(opts, "bug") == ("Bug", "opt_bug")
assert mod.resolve_option(opts, "ci") == ("CI", "opt_ci")
assert mod.resolve_option(opts, "p2") == ("P2", "opt_p2")
assert mod.resolve_option(opts, "unknown") is None

# 3. PR closing reference regex
body = "Closes #12, fixes #34, and resolves #56."
found = {int(m.group(1)) for m in mod.CLOSE_RE.finditer(body)}
assert found == {12, 34, 56}, f"unexpected CLOSE_RE matches: {found}"

print("PASS: sync-project-board unit tests verified")
PY
