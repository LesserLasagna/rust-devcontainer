"""Fail when tracked or staged Git files exceed a maximum byte size."""

import argparse
import os
from pathlib import Path
import subprocess
import sys


DEFAULT_MAX_BYTES = 1048576  # 1 MiB


def positive_int(raw):
    try:
        value = int(raw)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid integer: {raw!r}") from exc
    if value <= 0:
        raise argparse.ArgumentTypeError("--max-bytes must be a positive integer")
    return value


def git_stdout(args, cwd=None):
    result = subprocess.run(
        ["git", *args],
        cwd=cwd,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", errors="replace").strip()
        cmd = " ".join(["git", *args])
        raise RuntimeError(f"{cmd} failed (exit {result.returncode}): {detail}")
    return result.stdout


def repo_root():
    raw = git_stdout(["rev-parse", "--show-toplevel"]).rstrip(b"\r\n")
    return Path(os.fsdecode(raw))


def staged_index_modes(root):
    modes = {}
    raw = git_stdout(["ls-files", "--stage", "-z"], cwd=root)
    for entry in raw.split(b"\0"):
        if not entry:
            continue
        meta, sep, path = entry.partition(b"\t")
        if not sep:
            continue
        parts = meta.split(b" ")
        if len(parts) == 3 and parts[2] == b"0":
            modes[path] = parts[0].decode("ascii", errors="replace")
    return modes


def check_staged(root, max_bytes):
    raw = git_stdout(
        ["diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR"],
        cwd=root,
    )
    paths = [item for item in raw.split(b"\0") if item]
    modes = staged_index_modes(root) if paths else {}

    checked = 0
    oversized = []
    for rel_bytes in paths:
        mode = modes.get(rel_bytes)
        if mode not in ("100644", "100755"):
            continue
        rel_path = os.fsdecode(rel_bytes)
        size_raw = git_stdout(["cat-file", "-s", f":0:{rel_path}"], cwd=root)
        size = int(size_raw.strip())
        checked += 1
        if size > max_bytes:
            oversized.append((rel_path, size))
    return checked, oversized


def check_tracked(root, max_bytes):
    raw = git_stdout(["ls-files", "-z"], cwd=root)
    checked = 0
    oversized = []
    for rel_bytes in raw.split(b"\0"):
        if not rel_bytes:
            continue
        rel_path = os.fsdecode(rel_bytes)
        full_path = root / rel_path
        if full_path.is_symlink() or not full_path.is_file():
            continue
        size = full_path.stat().st_size
        checked += 1
        if size > max_bytes:
            oversized.append((rel_path, size))
    return checked, oversized


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Check tracked or staged Git files against a byte size limit.",
    )
    parser.add_argument(
        "--max-bytes",
        type=positive_int,
        default=DEFAULT_MAX_BYTES,
        help=f"Maximum allowed file size in bytes (default: {DEFAULT_MAX_BYTES}).",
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
    if args.staged:
        checked, oversized = check_staged(root, args.max_bytes)
    else:
        checked, oversized = check_tracked(root, args.max_bytes)

    if oversized:
        for path, size in oversized:
            print(
                f"{path}: {size} bytes (exceeds limit of {args.max_bytes} bytes)",
                file=sys.stderr,
            )
        print(
            f"large-file check failed: {len(oversized)} of {checked} {scope} "
            f"file(s) exceed {args.max_bytes} bytes",
            file=sys.stderr,
        )
        return 1

    print(
        f"large-file check OK: {checked} {scope} file(s) within "
        f"{args.max_bytes} bytes"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-large-files: {error}", file=sys.stderr)
        sys.exit(1)
