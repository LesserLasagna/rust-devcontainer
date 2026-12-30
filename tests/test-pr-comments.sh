#!/usr/bin/env bash
# Offline unit tests for scripts/check-pr-comments.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
checker="$root/scripts/check-pr-comments"
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

# 1. --help exits 0 and documents key options
help_out=$("$checker" --help)
grep -q -- '--pr' <<<"$help_out"
grep -q -- '--input-json' <<<"$help_out"
grep -q -- '--json' <<<"$help_out"

# 2. Passing fixture: 0 unresolved threads, 0 CHANGES_REQUESTED
cat >"$tmp_dir/pass.json" <<'JSON'
{
  "data": {
    "repository": {
      "pullRequest": {
        "number": 103,
        "title": "Clean PR",
        "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/103",
        "reviewThreads": {
          "nodes": []
        },
        "latestReviews": {
          "nodes": [
            {
              "state": "APPROVED",
              "author": {"login": "claude-opus"},
              "body": "Looks good.",
              "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/103#pullrequestreview-1"
            }
          ]
        }
      }
    }
  }
}
JSON

pass_out=$("$checker" --input-json "$tmp_dir/pass.json")
grep -q 'check-pr-comments OK' <<<"$pass_out"
pass_json=$("$checker" --input-json "$tmp_dir/pass.json" --json)
python3 - "$pass_json" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["status"] == "pass", data
assert data["unresolved_count"] == 0, data
assert data["changes_requested_count"] == 0, data
PY

# 3. Failing fixture: unresolved active review thread reports path, line, author, excerpt
cat >"$tmp_dir/unresolved.json" <<'JSON'
{
  "data": {
    "repository": {
      "pullRequest": {
        "number": 104,
        "title": "PR with unresolved thread",
        "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/104",
        "reviewThreads": {
          "nodes": [
            {
              "id": "PRRT_1",
              "isResolved": false,
              "isOutdated": false,
              "path": "factory/stages/handoff.md",
              "line": 18,
              "originalLine": 18,
              "comments": {
                "nodes": [
                  {
                    "author": {"login": "claude-opus"},
                    "body": "Run scripts/check-pr-comments before approving merge.",
                    "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/104#discussion_r1"
                  }
                ]
              }
            }
          ]
        },
        "latestReviews": {
          "nodes": []
        }
      }
    }
  }
}
JSON

set +e
unresolved_out=$("$checker" --input-json "$tmp_dir/unresolved.json" 2>&1)
unresolved_rc=$?
set -e
if [[ "$unresolved_rc" -ne 1 ]]; then
  echo "expected exit 1 for unresolved thread, got $unresolved_rc" >&2
  exit 1
fi
grep -q 'factory/stages/handoff.md:18' <<<"$unresolved_out"
grep -q '@claude-opus' <<<"$unresolved_out"
grep -q 'Run scripts/check-pr-comments before approving merge.' <<<"$unresolved_out"

# 4. Failing fixture: CHANGES_REQUESTED review exits 1
cat >"$tmp_dir/changes-requested.json" <<'JSON'
{
  "data": {
    "repository": {
      "pullRequest": {
        "number": 105,
        "title": "PR with changes requested",
        "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/105",
        "reviewThreads": {
          "nodes": []
        },
        "latestReviews": {
          "nodes": [
            {
              "state": "CHANGES_REQUESTED",
              "author": {"login": "reviewer-bot"},
              "body": "Please fix the error handling before merge.",
              "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/105#pullrequestreview-2"
            }
          ]
        }
      }
    }
  }
}
JSON

set +e
cr_out=$("$checker" --input-json "$tmp_dir/changes-requested.json" 2>&1)
cr_rc=$?
set -e
if [[ "$cr_rc" -ne 1 ]]; then
  echo "expected exit 1 for CHANGES_REQUESTED review, got $cr_rc" >&2
  exit 1
fi
grep -q 'CHANGES_REQUESTED' <<<"$cr_out"
grep -q '@reviewer-bot' <<<"$cr_out"

# 5. Passing fixture: threads that are resolved or outdated do not block
cat >"$tmp_dir/resolved-outdated.json" <<'JSON'
{
  "data": {
    "repository": {
      "pullRequest": {
        "number": 106,
        "title": "PR with resolved and outdated threads",
        "url": "https://github.com/LesserLasagna/rust-devcontainer/pull/106",
        "reviewThreads": {
          "nodes": [
            {
              "id": "PRRT_2",
              "isResolved": true,
              "isOutdated": false,
              "path": "factory/factory.yaml",
              "line": 88,
              "originalLine": 88,
              "comments": {
                "nodes": [
                  {
                    "author": {"login": "claude-opus"},
                    "body": "Addressed in follow-up commit."
                  }
                ]
              }
            },
            {
              "id": "PRRT_3",
              "isResolved": false,
              "isOutdated": true,
              "path": "factory/README.md",
              "line": null,
              "originalLine": 45,
              "comments": {
                "nodes": [
                  {
                    "author": {"login": "human-reviewer"},
                    "body": "Superseded by newer diff."
                  }
                ]
              }
            }
          ]
        },
        "latestReviews": {
          "nodes": [
            {
              "state": "COMMENTED",
              "author": {"login": "github-actions[bot]"},
              "body": "Automated summary."
            }
          ]
        }
      }
    }
  }
}
JSON

ro_out=$("$checker" --input-json "$tmp_dir/resolved-outdated.json")
grep -q 'check-pr-comments OK' <<<"$ro_out"

echo "PASS: check-pr-comments unit tests verified"
