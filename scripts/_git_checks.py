"""Shared Git and CLI helpers for repository maintainer checks."""

import argparse
import os
from pathlib import Path
import subprocess


def positive_int(raw):
    try:
        value = int(raw)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid integer: {raw!r}") from exc
    if value <= 0:
        raise argparse.ArgumentTypeError("value must be a positive integer")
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
