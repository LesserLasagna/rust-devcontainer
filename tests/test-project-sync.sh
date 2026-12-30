#!/usr/bin/env bash
# Offline unit tests for scripts/sync-project-board field extraction, canonical stage:* mapping,
# case-insensitive option lookup, and GraphQL cursor pagination (>500 items).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

python3 - "$root" <<'PY'
import importlib.machinery
import importlib.util
from pathlib import Path
import sys
from unittest import mock

root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
from _labels import load_catalog  # noqa: E402

script_path = str(root / "scripts" / "sync-project-board")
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

# Draft PR maps to In Progress; ready PR takes precedence over draft PR
assert mod.extract_fields(review_issue, set(), {20})["Status"] == "In Progress"
assert mod.extract_fields(review_issue, {20}, {20})["Status"] == "In Review"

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

# 1b. Canonical stage:* label mappings and removal of non-canonical status: in-progress
catalog_stage_labels = {
    entry.name for entry in load_catalog(root / ".github" / "labels.tsv") if entry.name.startswith("stage:")
}
assert set(mod.STAGE_STATUS_MAP.keys()) == catalog_stage_labels, (
    f"STAGE_STATUS_MAP drift vs .github/labels.tsv: {sorted(mod.STAGE_STATUS_MAP)} != {sorted(catalog_stage_labels)}"
)

expected_open_stage_statuses = {
    "stage:triage": "Triage",
    "stage:spec": "In Progress",
    "stage:implement": "In Progress",
    "stage:score": "In Progress",
    "stage:blocked": "In Progress",
    "stage:handoff": "In Review",
}
for stage_lbl, expected_status in expected_open_stage_statuses.items():
    issue = {
        "number": 60,
        "state": "OPEN",
        "labels": [{"name": "P2"}, {"name": stage_lbl}],
        "assignees": [],
    }
    got = mod.extract_fields(issue, set())["Status"]
    assert got == expected_status, f"expected {stage_lbl} -> {expected_status}, got {got}"

closed_stage_done = {
    "number": 60,
    "state": "CLOSED",
    "labels": [{"name": "P2"}, {"name": "stage:done"}],
    "assignees": [],
}
assert mod.extract_fields(closed_stage_done, set())["Status"] == "Done"

# Reopened OPEN issue carrying stale stage:done must not map to Done
reopened_stage_done = {
    "number": 62,
    "state": "OPEN",
    "labels": [{"name": "P2"}, {"name": "stage:done"}],
    "assignees": [],
}
assert mod.extract_fields(reopened_stage_done, set())["Status"] == "Todo"
assert mod.extract_fields(reopened_stage_done, {62})["Status"] == "In Review"
assert mod.extract_fields(reopened_stage_done, set(), {62})["Status"] == "In Progress"

non_canonical_issue = {
    "number": 61,
    "state": "OPEN",
    "labels": [{"name": "P2"}, {"name": "status: in-progress"}],
    "assignees": [],
}
assert mod.extract_fields(non_canonical_issue, set())["Status"] == "Todo", (
    "non-canonical status: in-progress must not map to In Progress"
)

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

# 4. GraphQL cursor pagination past 500 items for load_project_items, load_issues, and collect_pr_issue_links
total_items = 550
page_size = 100
seen_item_cursors = []


def fake_project_items_gql(query, variables):
    cursor = variables.get("cursor")
    seen_item_cursors.append(cursor)
    start = 0 if cursor is None else int(cursor.split("-")[1])
    end = min(start + page_size, total_items)
    nodes = [
        {
            "id": f"PVTI_{idx}",
            "content": {
                "__typename": "Issue",
                "number": idx,
                "repository": {"nameWithOwner": "LesserLasagna/rust-devcontainer"},
            },
            "fieldValues": {
                "nodes": [
                    {"name": "Todo", "field": {"name": "Status"}},
                    {"name": "P2", "field": {"name": "Priority"}},
                ]
            },
        }
        for idx in range(start + 1, end + 1)
    ]
    if start == 0:
        nodes.append({"id": "PVTI_PR", "content": {"__typename": "PullRequest", "number": 999}})
        nodes.append(
            {
                "id": "PVTI_OTHER",
                "content": {
                    "__typename": "Issue",
                    "number": 9999,
                    "repository": {"nameWithOwner": "OtherOrg/other-repo"},
                },
            }
        )
    has_next = end < total_items
    return {
        "node": {
            "items": {
                "pageInfo": {"hasNextPage": has_next, "endCursor": f"cur-{end}" if has_next else None},
                "nodes": nodes,
            }
        }
    }


with mock.patch.object(mod, "gh_graphql", side_effect=fake_project_items_gql):
    items = mod.load_project_items(
        "LesserLasagna", 5, project_id="PVT_test", repo="LesserLasagna/rust-devcontainer"
    )
assert len(items) == total_items, f"expected {total_items} paginated items, got {len(items)}"
assert len(seen_item_cursors) == 6, f"expected 6 pages, got {seen_item_cursors}"
assert items[1]["Status"] == "Todo" and items[550]["Priority"] == "P2"
assert 999 not in items and 9999 not in items

seen_issue_cursors = []


def fake_issues_gql(query, variables):
    cursor = variables.get("cursor")
    seen_issue_cursors.append(cursor)
    start = 0 if cursor is None else int(cursor.split("-")[1])
    end = min(start + page_size, total_items)
    nodes = [
        {
            "number": idx,
            "state": "OPEN" if idx % 2 else "CLOSED",
            "url": f"https://github.com/LesserLasagna/rust-devcontainer/issues/{idx}",
            "labels": {"nodes": [{"name": "P2"}, {"name": "type: chore"}, {"name": "area: ci"}]},
            "assignees": {"nodes": []},
        }
        for idx in range(start + 1, end + 1)
    ]
    has_next = end < total_items
    return {
        "repository": {
            "issues": {
                "pageInfo": {"hasNextPage": has_next, "endCursor": f"ic-{end}" if has_next else None},
                "nodes": nodes,
            }
        }
    }


with mock.patch.object(mod, "gh_graphql", side_effect=fake_issues_gql):
    all_issues = mod.load_issues("LesserLasagna/rust-devcontainer", None)
assert len(all_issues) == total_items, f"expected {total_items} paginated issues, got {len(all_issues)}"
assert len(seen_issue_cursors) == 6, f"expected 6 issue pages, got {seen_issue_cursors}"
assert all_issues[0]["number"] == 1 and all_issues[-1]["number"] == total_items

seen_pr_cursors = []


def fake_prs_gql(query, variables):
    cursor = variables.get("cursor")
    seen_pr_cursors.append(cursor)
    if cursor is None:
        return {
            "repository": {
                "pullRequests": {
                    "pageInfo": {"hasNextPage": True, "endCursor": "pr-p1"},
                    "nodes": [
                        {"number": 1, "body": "Closes #101", "isDraft": False},
                        {"number": 2, "body": "Fixes #102", "isDraft": True},
                    ],
                }
            }
        }
    return {
        "repository": {
            "pullRequests": {
                "pageInfo": {"hasNextPage": False, "endCursor": None},
                "nodes": [
                    {"number": 3, "body": "Resolves #103", "isDraft": False},
                    {"number": 4, "body": "Closes #102", "isDraft": False},
                ],
            }
        }
    }


with mock.patch.object(mod, "gh_graphql", side_effect=fake_prs_gql):
    ready_prs, draft_prs = mod.collect_pr_issue_links("LesserLasagna/rust-devcontainer")
assert seen_pr_cursors == [None, "pr-p1"], seen_pr_cursors
assert ready_prs == {101, 102, 103}, ready_prs
assert draft_prs == set(), draft_prs

# Stalled pagination guard
def fake_stalled_gql(query, variables):
    return {
        "repository": {
            "issues": {
                "pageInfo": {"hasNextPage": True, "endCursor": variables.get("cursor")},
                "nodes": [],
            }
        }
    }


with mock.patch.object(mod, "gh_graphql", side_effect=fake_stalled_gql):
    try:
        mod.load_issues("LesserLasagna/rust-devcontainer", None)
    except RuntimeError as exc:
        assert "stalled" in str(exc).lower(), exc
    else:
        raise AssertionError("expected RuntimeError on stalled GraphQL pagination")

print("PASS: sync-project-board unit tests verified")
PY
