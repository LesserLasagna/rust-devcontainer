"""Shared Git and CLI helpers for repository maintainer checks."""

import argparse
import os
from pathlib import Path
import re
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


def parse_rust_pins(root):
    dockerfile_path = root / "image" / "Dockerfile"
    dockerfile = dockerfile_path.read_text(encoding="utf-8") if dockerfile_path.is_file() else ""
    mutants_match = re.search(
        r"^FROM\s+rust:([0-9]+\.[0-9]+\.[0-9]+)-[^\s]+\s+AS\s+mutants\b",
        dockerfile,
        re.M | re.I,
    )
    dev_match = re.search(
        r"^FROM\s+rust:([0-9]+\.[0-9]+\.[0-9]+)-[^\s]+\s+AS\s+dev\b",
        dockerfile,
        re.M | re.I,
    )
    toolchain_path = root / "template" / "rust-toolchain.toml"
    toolchain = toolchain_path.read_text(encoding="utf-8") if toolchain_path.is_file() else ""
    tc_match = re.search(r'^channel\s*=\s*["\']([0-9]+\.[0-9]+\.[0-9]+)["\']', toolchain, re.M)
    copier_path = root / "copier.yml"
    copier = copier_path.read_text(encoding="utf-8") if copier_path.is_file() else ""
    msrv_match = re.search(
        r'^msrv:\n(?:  [^\n]+\n)*?  default:\s*["\']?([0-9]+\.[0-9]+\.[0-9]+)["\']?\s*$',
        copier,
        re.M,
    )
    pins = {
        "image/Dockerfile (AS mutants)": mutants_match.group(1) if mutants_match else "MISSING",
        "image/Dockerfile (AS dev)": dev_match.group(1) if dev_match else "MISSING",
        "template/rust-toolchain.toml": tc_match.group(1) if tc_match else "MISSING",
        "copier.yml (default msrv)": msrv_match.group(1) if msrv_match else "MISSING",
    }
    values = set(pins.values())
    aligned = len(values) == 1 and "MISSING" not in values
    return aligned, pins
