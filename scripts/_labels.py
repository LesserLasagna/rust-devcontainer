"""Shared label catalog parsing and GitHub CLI helpers for label tooling."""

from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess


COLOR_RE = re.compile(r"^[0-9a-fA-F]{6}$")
MAX_DESCRIPTION_LEN = 100
PRIORITY_LABELS = frozenset({"P0", "P1", "P2", "P3"})
TRIAGE_LABEL = "needs-triage"
TYPE_PREFIX = "type: "
AREA_PREFIX = "area: "
STAGE_PREFIX = "stage:"


@dataclass(frozen=True)
class LabelSpec:
    name: str
    color: str
    description: str


def default_labels_path():
    return Path(__file__).resolve().parents[1] / ".github" / "labels.tsv"


def add_common_args(parser):
    """Register shared repository and catalog path flags."""
    parser.add_argument(
        "--repo",
        default="",
        help="Target GitHub repository slug (OWNER/REPO).",
    )
    parser.add_argument(
        "--labels-file",
        type=Path,
        default=default_labels_path(),
        help="Path to the tab-separated labels catalog (default: .github/labels.tsv).",
    )


def load_catalog(path):
    """Parse and validate a tab-separated label catalog."""
    catalog_path = Path(path)
    if not catalog_path.is_file():
        raise ValueError(f"label catalog not found: {catalog_path}")

    specs = []
    seen_lower = {}
    errors = []

    for line_no, raw in enumerate(
        catalog_path.read_text(encoding="utf-8").splitlines(), 1
    ):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        fields = raw.split("\t")
        if len(fields) != 3:
            errors.append(
                f"{catalog_path}:{line_no}: expected 3 tab-separated columns "
                f"(name, color, description), got {len(fields)}"
            )
            continue
        name, color, description = fields[0].strip(), fields[1].strip(), fields[2].strip()
        if not name:
            errors.append(f"{catalog_path}:{line_no}: label name must not be empty")
            continue
        key = name.lower()
        if key in seen_lower:
            errors.append(
                f"{catalog_path}:{line_no}: duplicate label {name!r} "
                f"(first seen on line {seen_lower[key]})"
            )
        else:
            seen_lower[key] = line_no

        if not COLOR_RE.match(color):
            errors.append(
                f"{catalog_path}:{line_no}: label {name!r} color {color!r} "
                "must be a 6-digit hex code without '#'"
            )
        if not description:
            errors.append(
                f"{catalog_path}:{line_no}: label {name!r} description must not be empty"
            )
        elif len(description) > MAX_DESCRIPTION_LEN:
            errors.append(
                f"{catalog_path}:{line_no}: label {name!r} description exceeds "
                f"{MAX_DESCRIPTION_LEN} characters ({len(description)})"
            )

        specs.append(LabelSpec(name=name, color=color.lower(), description=description))

    if not specs and not errors:
        errors.append(f"{catalog_path}: catalog defines no labels")

    names = {spec.name for spec in specs}
    if not any(name.startswith(TYPE_PREFIX) for name in names):
        errors.append(f"{catalog_path}: catalog must define at least one '{TYPE_PREFIX}*' label")
    if not any(name.startswith(AREA_PREFIX) for name in names):
        errors.append(f"{catalog_path}: catalog must define at least one '{AREA_PREFIX}*' label")
    missing_priorities = sorted(PRIORITY_LABELS - names)
    if missing_priorities:
        errors.append(
            f"{catalog_path}: catalog missing priority label(s): {', '.join(missing_priorities)}"
        )
    if TRIAGE_LABEL not in names:
        errors.append(f"{catalog_path}: catalog missing required '{TRIAGE_LABEL}' label")

    if errors:
        raise ValueError("\n".join(errors))

    return specs


def run_gh(args, repo=None):
    """Run the GitHub CLI (overrideable with GH_BIN for offline testing)."""
    gh_bin = os.environ.get("GH_BIN", "gh")
    cmd = [gh_bin, *args]
    if repo:
        cmd.extend(["--repo", repo])
    proc = subprocess.run(
        cmd,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}"
        raise RuntimeError(f"{' '.join(cmd)} failed: {detail}")
    return proc.stdout


def run_gh_json(args, repo=None):
    raw = run_gh(args, repo=repo).strip()
    return json.loads(raw) if raw else []
