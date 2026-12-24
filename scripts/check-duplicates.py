"""Detect normalized duplicate code blocks across root (.) and image/ units."""

import argparse
import os
from pathlib import Path
import re
import sys

from _git_checks import git_stdout, positive_int, repo_root


DEFAULT_MIN_LINES = 12
TARGET_PREFIXES = (
    "scripts/",
    "tests/",
    "image/",
    "template/scripts/",
    ".githooks/",
    "template/.githooks/",
)
EXPLICIT_FILES = {
    "image/Dockerfile",
    "tools/copier/Dockerfile",
    ".devcontainer/Dockerfile",
}
CODE_SUFFIXES = (".sh", ".py", ".go", ".rs")
SLASH_COMMENT_SUFFIXES = (".go", ".rs")
SHEBANG_PREFIXES = (
    "#!/usr/bin/env bash",
    "#!/bin/bash",
    "#!/usr/bin/env sh",
    "#!/bin/sh",
    "#!/usr/bin/env python3",
)


def is_in_scope(rel_path, full_path):
    if full_path.is_symlink() or not full_path.is_file():
        return False
    if rel_path in EXPLICIT_FILES:
        return True
    if not any(rel_path.startswith(prefix) for prefix in TARGET_PREFIXES):
        return False
    name = full_path.name
    if name == "Dockerfile" or rel_path.endswith(CODE_SUFFIXES):
        return True
    if "." in name and not name.startswith("{%"):
        return False
    try:
        with full_path.open("rb") as handle:
            head = handle.readline(128)
    except OSError:
        return False
    if b"\x00" in head:
        return False
    first = head.decode("utf-8", errors="replace").strip()
    return any(first.startswith(prefix) for prefix in SHEBANG_PREFIXES)


def normalize_lines(rel_path, text):
    slash_comments = rel_path.endswith(SLASH_COMMENT_SUFFIXES)
    normalized = []
    for line_no, raw_line in enumerate(text.splitlines(), 1):
        stripped = raw_line.strip()
        if not stripped:
            continue
        if slash_comments:
            if stripped.startswith("//"):
                continue
        else:
            if stripped.startswith("#"):
                continue
        collapsed = re.sub(r"\s+", " ", stripped)
        normalized.append((line_no, collapsed))
    return normalized


def collect_files(root):
    raw = git_stdout(["ls-files", "-z"], cwd=root)
    files = []
    for item in raw.split(b"\0"):
        if not item:
            continue
        rel_path = os.fsdecode(item)
        full_path = root / rel_path
        if is_in_scope(rel_path, full_path):
            files.append(rel_path)
    return sorted(files)


def find_duplicates(root, files, min_lines):
    seen = {}
    matches = []
    for rel_path in files:
        text = (root / rel_path).read_text(encoding="utf-8", errors="replace")
        entries = normalize_lines(rel_path, text)
        norm_only = [line for _, line in entries]
        limit = len(norm_only) - min_lines + 1
        idx = 0
        while idx < limit:
            window = tuple(norm_only[idx : idx + min_lines])
            origin = seen.get(window)
            if origin is None:
                seen[window] = (rel_path, idx, entries[idx][0])
                idx += 1
                continue
            orig_file, orig_idx, orig_line = origin
            if orig_file == rel_path and idx < orig_idx + min_lines:
                idx += 1
                continue
            matches.append((orig_file, orig_line, rel_path, entries[idx][0]))
            idx += min_lines
    return matches


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Detect normalized duplicate code windows across . and image/.",
    )
    parser.add_argument(
        "--min-lines",
        type=positive_int,
        default=DEFAULT_MIN_LINES,
        help=f"Minimum consecutive normalized lines to flag (default: {DEFAULT_MIN_LINES}).",
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=None,
        help="Repository root directory (defaults to current Git top-level).",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    root = args.root.resolve() if args.root else repo_root()
    files = collect_files(root)
    image_count = sum(1 for item in files if item.startswith("image/"))
    root_count = len(files) - image_count
    matches = find_duplicates(root, files, args.min_lines)

    if matches:
        for file_a, line_a, file_b, line_b in matches:
            print(
                f"{file_a}:{line_a} <-> {file_b}:{line_b} "
                f"(duplicate block >= {args.min_lines} normalized lines)",
                file=sys.stderr,
            )
        print(
            f"duplicate check failed: {len(matches)} duplicate block(s) across "
            f"{len(files)} file(s) (.={root_count}, image/={image_count}, "
            f"min-lines={args.min_lines})",
            file=sys.stderr,
        )
        return 1

    print(
        f"duplicate check OK: {len(files)} file(s) scanned "
        f"(.={root_count}, image/={image_count}, min-lines={args.min_lines}), "
        "0 duplicates"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-duplicates: {error}", file=sys.stderr)
        sys.exit(1)
