"""Generate a structured Markdown PR review summary from Git diff and repo checks."""

import argparse
import json
from pathlib import Path
import subprocess
import sys

from _git_checks import git_stdout, parse_rust_pins, repo_root


SURFACES = (
    ("image/", "image/"),
    ("template/", "template/"),
    ("factory/", "factory/"),
    (".factory/", ".factory/"),
    ("config/", "config/"),
    ("tools/", "tools/"),
    (".devcontainer/", ".devcontainer/"),
    ("examples/", "examples/"),
    (".github/", ".github/"),
    ("scripts/", "scripts/"),
    ("docs/", "docs/"),
    ("tests/", "tests/"),
)


# Root Markdown files that pr-labels.py classifies as docs (DOCS_EXACT); keep both in sync.
ROOT_DOC_FILES = frozenset(
    {
        "README.md",
        "AGENTS.md",
        "CLAUDE.md",
        "CODING_STANDARDS.md",
        "CONTRIBUTING.md",
        "CODE_OF_CONDUCT.md",
        "SECURITY.md",
    }
)

# Deliberate divergence from pr-labels.py: only the root docs set is mirrored
# into the docs/ surface here. copier.yml, justfile, and .claude/ still fall
# through to "other" (pinned by tests/test-pr-summary.sh).

# Files requiring explicit maintainer sign-off (see AGENTS.md "Protected files and releases").
PROTECTED_FILES = (
    ".github/workflows/publish.yml",
    ".factory/readiness-report.json",
    ".factory/hooks/protect-critical-files.sh",
    ".factory/settings.json",
)


def changed_files(root, base_ref, head_ref):
    refs = [f"{base_ref}...{head_ref}", f"{base_ref}..{head_ref}"] if base_ref else [f"{head_ref}~1..{head_ref}"]
    last_error = None
    for spec in refs:
        try:
            raw = git_stdout(["diff", "--name-only", "-z", spec], cwd=root)
            return sorted(item.decode("utf-8", errors="replace") for item in raw.split(b"\0") if item)
        except RuntimeError as error:
            last_error = error
    raise RuntimeError(f"could not determine changed files: {last_error}")


def classify_surfaces(files):
    counts = {label: [] for _, label in SURFACES}
    counts["other"] = []
    for path in files:
        if path in ROOT_DOC_FILES:
            counts["docs/"].append(path)
            continue
        matched = False
        for prefix, label in SURFACES:
            if path.startswith(prefix):
                counts[label].append(path)
                matched = True
                break
        if not matched:
            counts["other"].append(path)
    return counts


def run_image_quality(root):
    proc = subprocess.run(
        [sys.executable, str(root / "scripts" / "check-image-quality.py"), "--json", "--root", str(root)],
        cwd=root,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if not proc.stdout.strip():
        return {"ok": False, "error": proc.stderr.strip() or f"exit {proc.returncode}"}
    data = json.loads(proc.stdout)
    data["ok"] = proc.returncode == 0
    return data


def run_simple_check(root, script_name):
    proc = subprocess.run(
        [sys.executable, str(root / "scripts" / script_name)],
        cwd=root,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    summary = (proc.stdout.strip() or proc.stderr.strip() or f"exit {proc.returncode}").splitlines()[-1]
    return proc.returncode == 0, summary


def render_markdown(files, surfaces, pins_ok, pins, quality, large_ok, large_msg, debt_ok, debt_msg):
    protected_touched = [path for path in PROTECTED_FILES if path in files]
    if protected_touched:
        listing = ", ".join(f"`{path}`" for path in protected_touched)
        protected_line = f"- **Protected files touched:** {listing} (maintainer sign-off required)"
    else:
        protected_line = "- **Protected files touched:** none"
    lines = [
        "## Automated PR Review Summary",
        "",
        f"- **Changed files:** {len(files)}",
        protected_line,
        f"- **Rust pin alignment:** {'PASS' if pins_ok else 'MISMATCH'} ({', '.join(f'`{k}`=`{v}`' for k, v in pins.items())})",
        "",
        "### Changed Surfaces",
        "",
        "| Surface | Count | Files |",
        "| --- | ---: | --- |",
    ]
    for label in (*(name for _, name in SURFACES), "other"):
        items = surfaces[label]
        if not items:
            continue
        preview = ", ".join(f"`{p}`" for p in items[:6])
        if len(items) > 6:
            preview += f", +{len(items) - 6} more"
        lines.append(f"| `{label}` | {len(items)} | {preview} |")
    if not files:
        lines.append("| (none) | 0 | - |")

    lines.extend(["", "### Quality & Hygiene Snapshot", ""])
    if "error" in quality:
        lines.append(f"- **Image code quality:** ERROR (`{quality['error']}`)")
    else:
        violations = len(quality.get("naming_violations", [])) + len(quality.get("complexity_violations", []))
        status = "PASS" if quality["ok"] else "FAIL"
        lines.append(
            f"- **Image code quality:** {status} "
            f"({len(quality.get('files', []))} file(s), {len(quality.get('functions', []))} function(s), "
            f"max complexity {quality.get('max_complexity', 0)}/{quality.get('max_allowed_complexity', 15)}, "
            f"avg {quality.get('avg_complexity', 0.0)}, {violations} violation(s))"
        )
    lines.append(f"- **Tracked file sizes:** {'PASS' if large_ok else 'FAIL'} (`{large_msg}`)")
    lines.append(f"- **Debt markers:** {'PASS' if debt_ok else 'FAIL'} (`{debt_msg}`)")
    return "\n".join(lines) + "\n"


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Generate a structured Markdown PR review summary.",
    )
    parser.add_argument("--base", default=None, help="Base Git ref or commit SHA for diff.")
    parser.add_argument("--head", default="HEAD", help="Head Git ref or commit SHA (default: HEAD).")
    parser.add_argument("--output", type=Path, default=None, help="Write Markdown output to this path.")
    parser.add_argument("--root", type=Path, default=None, help="Repository root directory.")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    root = args.root.resolve() if args.root else repo_root()
    files = changed_files(root, args.base, args.head)
    surfaces = classify_surfaces(files)
    pins_ok, pins = parse_rust_pins(root)
    quality = run_image_quality(root)
    large_ok, large_msg = run_simple_check(root, "check-large-files.py")
    debt_ok, debt_msg = run_simple_check(root, "check-debt-markers.py")
    body = render_markdown(files, surfaces, pins_ok, pins, quality, large_ok, large_msg, debt_ok, debt_msg)

    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(body, encoding="utf-8", newline="\n")
    else:
        sys.stdout.write(body)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as error:
        print(f"pr-review-summary: {error}", file=sys.stderr)
        sys.exit(1)
