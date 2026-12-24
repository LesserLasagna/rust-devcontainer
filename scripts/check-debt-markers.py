"""Fail when tracked or staged code/config files contain unlinked debt markers."""

import argparse
import os
import re
import sys

from _git_checks import git_stdout, repo_root, staged_index_modes


# Split tokens so this script can scan itself without self-matching.
MARKERS = ("TO" + "DO", "FIX" + "ME", "HA" + "CK", "XX" + "X")
MARKER_RE = re.compile(r"\b(?:" + "|".join(MARKERS) + r")\b")
ISSUE_NUM_RE = re.compile(r"^\(#\d+\)")
ISSUE_URL_RE = re.compile(
    r"https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/issues/\d+"
)


def is_markdown(rel_path):
    lower = rel_path.lower()
    return lower.endswith(".md") or lower.endswith(".md.jinja")


def scan_bytes(rel_path, data):
    if b"\x00" in data:
        return []
    text = data.decode("utf-8", errors="replace")
    violations = []
    for line_no, line in enumerate(text.splitlines(), 1):
        matches = list(MARKER_RE.finditer(line))
        for idx, match in enumerate(matches):
            end = matches[idx + 1].start() if idx + 1 < len(matches) else len(line)
            segment = line[match.end() : end]
            if ISSUE_NUM_RE.match(segment) or ISSUE_URL_RE.search(segment):
                continue
            marker = match.group(0)
            violations.append(
                f"{rel_path}:{line_no}: unlinked {marker} marker "
                f"(add {marker}(#123) or a GitHub issue URL)"
            )
    return violations


def check_staged(root):
    raw = git_stdout(
        ["diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR"],
        cwd=root,
    )
    paths = [item for item in raw.split(b"\0") if item]
    modes = staged_index_modes(root) if paths else {}

    scanned = 0
    violations = []
    for rel_bytes in paths:
        if modes.get(rel_bytes) not in ("100644", "100755"):
            continue
        rel_path = os.fsdecode(rel_bytes)
        if is_markdown(rel_path):
            continue
        data = git_stdout(["cat-file", "-p", f":0:{rel_path}"], cwd=root)
        scanned += 1
        violations.extend(scan_bytes(rel_path, data))
    return scanned, violations


def check_tracked(root):
    raw = git_stdout(["ls-files", "-z"], cwd=root)
    scanned = 0
    violations = []
    for rel_bytes in raw.split(b"\0"):
        if not rel_bytes:
            continue
        rel_path = os.fsdecode(rel_bytes)
        if is_markdown(rel_path):
            continue
        full_path = root / rel_path
        if full_path.is_symlink() or not full_path.is_file():
            continue
        scanned += 1
        violations.extend(scan_bytes(rel_path, full_path.read_bytes()))
    return scanned, violations


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Verify debt markers in tracked or staged files link to a GitHub issue.",
    )
    parser.add_argument(
        "--staged",
        action="store_true",
        help="Inspect staged blobs in the Git index instead of tracked files.",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    root = repo_root()
    scope = "staged" if args.staged else "tracked"
    scanned, violations = check_staged(root) if args.staged else check_tracked(root)

    if violations:
        for item in violations:
            print(item, file=sys.stderr)
        print(
            f"debt-marker check failed: {len(violations)} unlinked marker(s) "
            f"across {scanned} {scope} file(s)",
            file=sys.stderr,
        )
        return 1

    print(
        f"debt-marker check OK: {scanned} {scope} file(s) scanned, "
        "0 unlinked markers"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-debt-markers: {error}", file=sys.stderr)
        sys.exit(1)
