#!/usr/bin/env bash
# Offline unit tests for scripts/pr-review-summary.py: root docs surface
# classification, protected-file flagging, and parity with scripts/pr-labels.py.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

python3 - "$root/scripts" <<'PY'
import importlib.util
import sys

scripts = sys.argv[1]
sys.path.insert(0, scripts)


def load_module(name, filename):
    spec = importlib.util.spec_from_file_location(name, f"{scripts}/{filename}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


prs = load_module("pr_review_summary", "pr-review-summary.py")
pr_labels = load_module("pr_labels", "pr-labels.py")

ROOT_DOC_FILES = [
    "README.md",
    "AGENTS.md",
    "CLAUDE.md",
    "CODING_STANDARDS.md",
    "CONTRIBUTING.md",
    "CODE_OF_CONDUCT.md",
    "SECURITY.md",
]

# Root Markdown docs classify into the docs/ surface instead of "other".
surfaces = prs.classify_surfaces(ROOT_DOC_FILES)
assert surfaces["docs/"] == ROOT_DOC_FILES, surfaces["docs/"]
assert surfaces["other"] == [], surfaces["other"]
for label, items in surfaces.items():
    if label != "docs/":
        assert items == [], (label, items)

# Root non-doc files still fall through to "other".
other = prs.classify_surfaces(["LICENSE", "justfile", "copier.yml"])["other"]
assert other == ["LICENSE", "justfile", "copier.yml"], other

# pr-labels.py and pr-review-summary.py agree on which root files are docs.
assert pr_labels.DOCS_EXACT == prs.ROOT_DOC_FILES == frozenset(ROOT_DOC_FILES), (
    pr_labels.DOCS_EXACT,
    prs.ROOT_DOC_FILES,
)

# The protected-file list matches the four files AGENTS.md guards.
assert prs.PROTECTED_FILES == (
    ".github/workflows/publish.yml",
    ".factory/readiness-report.json",
    ".factory/hooks/protect-critical-files.sh",
    ".factory/settings.json",
), prs.PROTECTED_FILES


def render(files):
    quality = {
        "ok": True,
        "files": [],
        "functions": [],
        "naming_violations": [],
        "complexity_violations": [],
        "max_complexity": 0,
        "max_allowed_complexity": 15,
        "avg_complexity": 0.0,
    }
    surfaces = prs.classify_surfaces(files)
    return prs.render_markdown(files, surfaces, True, {}, quality, True, "ok", True, "ok")


# A clean change set reports no protected files, and the old publish-only line is gone.
body = render(["scripts/pr-labels.py", "tests/test-labels.sh"])
assert "- **Protected files touched:** none" in body, body
assert "publish.yml` touched" not in body, body

# Every protected file is flagged with a maintainer sign-off warning.
body = render(list(prs.PROTECTED_FILES))
expected = (
    "- **Protected files touched:** "
    "`.github/workflows/publish.yml`, `.factory/readiness-report.json`, "
    "`.factory/hooks/protect-critical-files.sh`, `.factory/settings.json` "
    "(maintainer sign-off required)"
)
assert expected in body, body

# A single protected file is still called out.
body = render([".factory/settings.json"])
assert (
    "- **Protected files touched:** `.factory/settings.json` (maintainer sign-off required)" in body
), body
PY

printf 'pr-review-summary test OK: root docs surfaces and protected-file flagging verified\n'
