"""Infer canonical GitHub PR labels from Conventional Commit titles and changed paths."""

import argparse
import json
from pathlib import Path
import re
import sys

from _git_checks import git_stdout, repo_root
from _labels import default_labels_path, load_catalog


CONVENTIONAL_RE = re.compile(r"^([a-zA-Z][a-zA-Z0-9-]*)(!)?(?:\(([^)]+)\))?(!)?:\s*")
JINJA_COND_RE = re.compile(r"\{%-?\s*(?:if\b[^%]*|endif)\s*-?%\}")

TITLE_TYPE_MAP = {
    "feat": "type: feature",
    "fix": "type: bug",
    "docs": "type: docs",
    "security": "type: security",
    "chore": "type: chore",
    "ci": "type: chore",
    "test": "type: chore",
    "ops": "type: chore",
    "build": "type: chore",
    "refactor": "type: chore",
    "perf": "type: chore",
    "style": "type: chore",
}

LSP_EXACT_PATHS = frozenset(
    {
        "template/.mcp.json",
        "template/scripts/rust-lsp",
        "template/scripts/check-rust-lsp",
    }
)
TEMPLATE_PREFIXES = ("template/", "tools/")
TEMPLATE_EXACT = frozenset({"copier.yml"})
CI_PREFIXES = (".github/", "scripts/", "tests/", ".githooks/", "config/", ".devcontainer/")
CI_EXACT = frozenset({"justfile"})
DOCS_PREFIXES = ("docs/", ".claude/", "examples/")
DOCS_EXACT = frozenset({"README.md", "AGENTS.md", "CLAUDE.md", "CODING_STANDARDS.md", "CONTRIBUTING.md", "CODE_OF_CONDUCT.md", "SECURITY.md"})
FACTORY_PREFIXES = ("factory/", ".factory/")


def infer_title_labels(title):
    """Return inferred type/breaking labels from a Conventional Commit PR title."""
    match = CONVENTIONAL_RE.match((title or "").strip())
    if not match:
        return set()

    prefix = match.group(1).lower()
    scope = (match.group(3) or "").lower()
    is_breaking = bool(match.group(2) or match.group(4))

    inferred = set()
    scope_tokens = {tok for tok in re.split(r"[,/\s_-]+", scope) if tok}
    if prefix == "security" or "security" in scope_tokens:
        inferred.add("type: security")
    elif prefix in TITLE_TYPE_MAP:
        inferred.add(TITLE_TYPE_MAP[prefix])

    if is_breaking:
        inferred.add("breaking")
    return inferred


def normalize_path(raw):
    """Normalize slashes, leading ./, Copier conditional Jinja tags, and .jinja suffix."""
    path = raw.replace("\\", "/")
    while path.startswith("./"):
        path = path[2:]
    path = path.lstrip("/")
    if not path:
        return ""
    path = JINJA_COND_RE.sub("", path)
    if path.endswith(".jinja"):
        path = path[: -len(".jinja")]
    return path


def infer_path_labels(paths):
    """Return inferred area labels from repository-relative changed file paths."""
    inferred = set()
    for raw in paths:
        path = normalize_path(raw)
        if not path:
            continue
        if path.startswith("image/"):
            inferred.add("area: image")
        if path.startswith("image/rust-lsp/") or path == "image/rust-lsp" or path in LSP_EXACT_PATHS:
            inferred.add("area: lsp")
        if (
            path.startswith("template/.devcontainer/firewall/")
            or path == "template/.devcontainer/firewall"
            or path == "template/.devcontainer/compose.firewall.yaml"
        ):
            inferred.add("area: firewall")
        if path.startswith(TEMPLATE_PREFIXES) or path in TEMPLATE_EXACT:
            inferred.add("area: template")
        if path.startswith(CI_PREFIXES) or path in CI_EXACT:
            inferred.add("area: ci")
        if path.startswith(DOCS_PREFIXES) or path in DOCS_EXACT:
            inferred.add("area: docs")
        if path.startswith(FACTORY_PREFIXES):
            inferred.add("area: factory")
    return inferred


def diff_paths(root, base_ref, head_ref):
    spec = f"{base_ref}...{head_ref}" if base_ref else f"{head_ref}~1..{head_ref}"
    try:
        raw = git_stdout(["diff", "--name-only", "-z", spec], cwd=root)
    except RuntimeError:
        if not base_ref:
            raise
        raw = git_stdout(["diff", "--name-only", "-z", f"{base_ref}..{head_ref}"], cwd=root)
    return [item.decode("utf-8", errors="replace") for item in raw.split(b"\0") if item]


def infer_labels(title, paths, catalog_names):
    candidates = infer_title_labels(title) | infer_path_labels(paths)
    return sorted(label for label in candidates if label in catalog_names)


def compute_stale_labels(current_labels, inferred_labels, previous_title=""):
    """Return labels to remove before applying newly inferred PR labels.

    Removes labels previously implied by a Conventional Commit title when edited away,
    and replaces existing 'type: *' labels when the new title infers a 'type: *' label.
    Preserves hand-applied 'type: *' and 'breaking' labels on non-conventional titles.
    """
    inferred = set(inferred_labels)
    prev_title_labels = infer_title_labels(previous_title) if previous_title else set()
    has_type = any(label.startswith("type: ") for label in inferred)
    stale = []
    for label in current_labels:
        if label in inferred:
            continue
        if label in prev_title_labels or (label.startswith("type: ") and has_type):
            stale.append(label)
    return stale


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Infer canonical GitHub PR labels from title and changed paths.",
    )
    parser.add_argument("--title", default="", help="Pull request title.")
    parser.add_argument("--base", default="", help="Base Git ref or SHA for changed-file diff.")
    parser.add_argument("--head", default="HEAD", help="Head Git ref or SHA (default: HEAD).")
    parser.add_argument(
        "--files",
        nargs="*",
        default=None,
        help="Explicit changed file paths (skips git diff when provided).",
    )
    parser.add_argument(
        "--labels-file",
        type=Path,
        default=default_labels_path(),
        help="Path to the canonical labels catalog (default: .github/labels.tsv).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Output labels as a sorted JSON array.",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    catalog_names = {spec.name for spec in load_catalog(args.labels_file)}
    if args.files is not None:
        paths = args.files
    elif args.base:
        paths = diff_paths(repo_root(), args.base, args.head)
    else:
        paths = []

    labels = infer_labels(args.title, paths, catalog_names)
    if args.json:
        print(json.dumps(labels))
    else:
        for label in labels:
            print(label)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"pr-labels: {error}", file=sys.stderr)
        sys.exit(1)

