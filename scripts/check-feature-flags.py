"""Validate config/feature-flags.json schema and detect dead or stale feature flags."""

import argparse
from datetime import date
import json
from pathlib import Path
import sys


REQUIRED_FIELDS = ("default", "status", "owner", "added_on", "description")
VALID_STATUSES = {"active", "deprecated"}
SCAN_ROOTS = ("scripts", "image", "template", ".github", "justfile")


def collect_code_files(root: Path) -> list[Path]:
    files: list[Path] = []
    for rel in SCAN_ROOTS:
        target = root / rel
        if target.is_file():
            files.append(target)
        elif target.is_dir():
            for path in sorted(target.rglob("*")):
                if path.is_file() and "__pycache__" not in path.parts:
                    files.append(path)
    return files


def validate_flags(root: Path, max_deprecated_days: int) -> list[str]:
    errors: list[str] = []
    flags_path = root / "config" / "feature-flags.json"
    if not flags_path.is_file():
        return [f"missing {flags_path}"]

    try:
        raw = json.loads(flags_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"invalid JSON in {flags_path}: {exc}"]

    flags = raw.get("flags") if isinstance(raw, dict) else None
    if not isinstance(flags, dict) or not flags:
        return [f"{flags_path}: expected non-empty object under 'flags'"]

    code_texts = []
    for path in collect_code_files(root):
        try:
            code_texts.append(path.read_text(encoding="utf-8", errors="ignore"))
        except OSError:
            continue

    today = date.today()
    for name, meta in sorted(flags.items()):
        if not isinstance(meta, dict):
            errors.append(f"flag '{name}': metadata must be an object")
            continue
        for key in REQUIRED_FIELDS:
            if key not in meta:
                errors.append(f"flag '{name}': missing required field '{key}'")
        if "default" in meta and not isinstance(meta["default"], bool):
            errors.append(f"flag '{name}': 'default' must be boolean")
        status = meta.get("status")
        if status not in VALID_STATUSES:
            errors.append(f"flag '{name}': invalid status {status!r}")
        for key in ("owner", "description"):
            if key in meta and (not isinstance(meta[key], str) or not meta[key].strip()):
                errors.append(f"flag '{name}': '{key}' must be a non-empty string")
        added_raw = meta.get("added_on")
        added_date = None
        if isinstance(added_raw, str):
            try:
                added_date = date.fromisoformat(added_raw)
            except ValueError:
                errors.append(f"flag '{name}': 'added_on' must be YYYY-MM-DD, got {added_raw!r}")
        else:
            errors.append(f"flag '{name}': 'added_on' must be a YYYY-MM-DD string")

        referenced = any(name in text for text in code_texts)
        if not referenced:
            errors.append(f"dead feature flag '{name}': declared in config/feature-flags.json but not referenced in code")
        if status == "deprecated" and added_date is not None:
            age_days = (today - added_date).days
            if age_days > max_deprecated_days:
                errors.append(
                    f"stale deprecated flag '{name}': age {age_days}d exceeds {max_deprecated_days}d cleanup window"
                )

    return errors


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Validate feature flags and detect dead flags.")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--max-deprecated-days", type=int, default=90)
    args = parser.parse_args(argv)

    errors = validate_flags(args.root, args.max_deprecated_days)
    if errors:
        for err in errors:
            print(f"feature-flags check failed: {err}", file=sys.stderr)
        return 1

    flags_data = json.loads((args.root / "config" / "feature-flags.json").read_text(encoding="utf-8"))
    print(f"feature-flags check OK: {len(flags_data['flags'])} flag(s) valid and referenced, 0 dead flags")
    return 0


if __name__ == "__main__":
    sys.exit(main())
