"""Generate docs/reference.md from authoritative repository configuration files."""

import argparse
import difflib
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = ROOT / "docs" / "reference.md"


def strip_quotes(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ('"', "'"):
        return value[1:-1]
    return value


def parse_copier_yml(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    skip_if_exists = []
    options = []

    i = 0
    while i < len(lines):
        line = lines[i]
        if line == "_skip_if_exists:":
            i += 1
            while i < len(lines) and (lines[i].startswith("  -") or not lines[i].strip()):
                stripped = lines[i].strip()
                if stripped.startswith("- "):
                    skip_if_exists.append(strip_quotes(stripped[2:]))
                i += 1
            continue

        top_match = re.match(r"^([a-z][a-z0-9_]*):\s*$", line)
        if top_match:
            name = top_match.group(1)
            entry = {"name": name, "type": "", "default": "", "help": "", "when": True}
            i += 1
            while i < len(lines):
                sub = lines[i]
                if sub and not sub.startswith(" ") and not sub.startswith("#"):
                    break
                field = re.match(r"^  ([a-z_]+):\s*(.*)$", sub)
                if field:
                    key, val = field.group(1), field.group(2).strip()
                    if key in ("type", "default", "help"):
                        entry[key] = strip_quotes(val)
                    elif key == "when":
                        entry["when"] = val.lower() != "false"
                i += 1
            if entry["type"]:
                options.append(entry)
            continue
        i += 1

    return options, skip_if_exists


def parse_dockerfiles(paths):
    images = []
    pattern = re.compile(r"^FROM\s+(?:--platform=\S+\s+)?(\S+)(?:\s+AS\s+(\S+))?\s*$")
    for rel_path in paths:
        full = ROOT / rel_path
        for line in full.read_text(encoding="utf-8").splitlines():
            match = pattern.match(line.strip())
            if not match:
                continue
            ref, stage = match.group(1), match.group(2) or "-"
            image_tag, sep, digest = ref.partition("@")
            if ":" in image_tag:
                repo, tag = image_tag.rsplit(":", 1)
            else:
                repo, tag = image_tag, "-"
            images.append(
                {
                    "file": rel_path,
                    "stage": stage,
                    "image": repo,
                    "tag": tag,
                    "digest": digest if sep else "(unpinned)",
                }
            )
    return images


def parse_tools_lock(path):
    order = []
    versions = {}
    checksums = {}
    pattern = re.compile(r"^([A-Z0-9_]+)_(VERSION|SHA256(?:_[A-Z0-9_]+)?)=(.+)$")
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = pattern.match(line)
        if not match:
            continue
        key, kind, value = match.group(1), match.group(2), match.group(3).strip()
        if key not in order:
            order.append(key)
        if kind == "VERSION":
            versions[key] = value
        else:
            checksums.setdefault(key, []).append((kind, value))

    tools = []
    for key in order:
        tool_name = key.lower().replace("_", "-")
        tool_checksums = checksums.get(key, [])
        if tool_checksums:
            summary = ", ".join(f"`{kind}` (`{val[:12]}...`)" for kind, val in tool_checksums)
        else:
            summary = "Built from source (`cargo install --locked`)"
        tools.append(
            {
                "name": tool_name,
                "version": versions.get(key, "-"),
                "checksum": summary,
            }
        )
    return tools


def parse_pr_checks(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    jobs = []
    in_jobs = False
    current = None
    for line in lines:
        if line == "jobs:":
            in_jobs = True
            continue
        if not in_jobs:
            continue
        if line and not line.startswith(" ") and not line.startswith("#"):
            break
        job_match = re.match(r"^  ([a-z0-9-]+):\s*$", line)
        if job_match:
            if current:
                jobs.append(current)
            current = {
                "id": job_match.group(1),
                "name": job_match.group(1),
                "timeout": "-",
                "steps": [],
            }
            continue
        if current is None:
            continue
        name_match = re.match(r"^    name:\s*(.+)$", line)
        if name_match:
            current["name"] = strip_quotes(name_match.group(1))
            continue
        timeout_match = re.match(r"^    timeout-minutes:\s*(\d+)$", line)
        if timeout_match:
            current["timeout"] = f"{timeout_match.group(1)} min"
            continue
        step_match = re.match(r"^      - name:\s*(.+)$", line)
        if step_match:
            current["steps"].append(strip_quotes(step_match.group(1)))
    if current:
        jobs.append(current)
    return jobs


def parse_selftest_stages(path):
    text = path.read_text(encoding="utf-8")
    descriptions = {}
    current_stage = None
    for line in text.splitlines():
        if not line.startswith("#"):
            break
        stage_match = re.match(r"^#   (core|lsp|firewall|distribution|lint)\s{2,}(.+)$", line)
        if stage_match:
            current_stage = stage_match.group(1)
            descriptions[current_stage] = stage_match.group(2).strip()
            continue
        cont_match = re.match(r"^#                 (.+)$", line)
        if cont_match and current_stage:
            descriptions[current_stage] += " " + cont_match.group(1).strip()
            continue
        if line.strip() == "#":
            current_stage = None

    dispatch = re.search(
        r'^\s*case "\$stage" in\n(.*?)^\s*esac\b',
        text,
        re.M | re.S,
    )
    if not dispatch:
        raise RuntimeError("could not locate stage dispatch in tests/run.sh")
    arms = re.findall(r"^\s*([\w|\- ]+)\)", dispatch.group(1), re.M)
    stages = []
    for arm in arms:
        for stage in (item.strip() for item in arm.split("|")):
            if stage == "all":
                desc = "Run core, lsp, firewall, distribution, and lint stages"
            else:
                desc = descriptions.get(stage, "-")
            stages.append({"stage": stage, "description": desc})
    return stages


def escape_cell(value):
    return str(value).replace("|", r"\|")


def render_reference():
    options, skip_if_exists = parse_copier_yml(ROOT / "copier.yml")
    images = parse_dockerfiles(
        [
            "image/Dockerfile",
            "tools/copier/Dockerfile",
            ".devcontainer/Dockerfile",
            "template/.devcontainer/{% if with_firewall %}firewall{% endif %}/Dockerfile",
        ]
    )
    tools = parse_tools_lock(ROOT / "image" / "tools.lock")
    pr_jobs = parse_pr_checks(ROOT / ".github" / "workflows" / "pr-checks.yml")
    stages = parse_selftest_stages(ROOT / "tests" / "run.sh")

    out = [
        "# Repository Reference",
        "",
        "<!-- Generated by scripts/generate-docs.py. Do not edit by hand. -->",
        "",
        "Generated from `copier.yml`, `image/Dockerfile`, `tools/copier/Dockerfile`,",
        "`.devcontainer/Dockerfile`,",
        "`template/.devcontainer/{% if with_firewall %}firewall{% endif %}/Dockerfile`,",
        "`image/tools.lock`, `.github/workflows/pr-checks.yml`, and `tests/run.sh`.",
        "Refresh with `python3 scripts/generate-docs.py` and verify with",
        "`python3 scripts/generate-docs.py --check`.",
        "",
        "## Copier Template Options",
        "",
        "| Option | Type | Default | Prompted | Description |",
        "| --- | --- | --- | --- | --- |",
    ]
    for opt in options:
        prompted = "yes" if opt["when"] else "no (derived)"
        out.append(
            f"| `{escape_cell(opt['name'])}` | `{escape_cell(opt['type'])}` | "
            f"`{escape_cell(opt['default'])}` | {prompted} | {escape_cell(opt['help'])} |"
        )

    out.extend(
        [
            "",
            "### User-Owned Files (`_skip_if_exists`)",
            "",
            "Copied once on initial `copier copy` and never overwritten by `copier update`:",
            "",
        ]
    )
    for item in skip_if_exists:
        out.append(f"- `{item}`")

    out.extend(
        [
            "",
            "## Pinned OCI Base and Linter Images",
            "",
            "| Dockerfile | Stage | Image | Tag | Digest |",
            "| --- | --- | --- | --- | --- |",
        ]
    )
    for img in images:
        stage_cell = f"`{escape_cell(img['stage'])}`" if img["stage"] != "-" else "-"
        out.append(
            f"| `{escape_cell(img['file'])}` | {stage_cell} | "
            f"`{escape_cell(img['image'])}` | `{escape_cell(img['tag'])}` | "
            f"`{escape_cell(img['digest'])}` |"
        )

    out.extend(
        [
            "",
            "## Pinned Binary Tools (`image/tools.lock`)",
            "",
            "| Tool | Version | Checksum / Source |",
            "| --- | --- | --- |",
        ]
    )
    for tool in tools:
        out.append(
            f"| `{escape_cell(tool['name'])}` | `{escape_cell(tool['version'])}` | "
            f"{escape_cell(tool['checksum'])} |"
        )

    out.extend(
        [
            "",
            "## Verification Matrix",
            "",
            "### Pull Request CI Jobs (`.github/workflows/pr-checks.yml`)",
            "",
            "| Job ID | Check Name | Timeout | Steps |",
            "| --- | --- | --- | --- |",
        ]
    )
    for job in pr_jobs:
        steps = ", ".join(escape_cell(step) for step in job["steps"]) or "-"
        out.append(
            f"| `{escape_cell(job['id'])}` | {escape_cell(job['name'])} | "
            f"{escape_cell(job['timeout'])} | {steps} |"
        )

    out.extend(
        [
            "",
            "### Self-Test Harness Stages (`tests/run.sh`)",
            "",
            "| Stage | Coverage |",
            "| --- | --- |",
        ]
    )
    for item in stages:
        out.append(
            f"| `tests/run.sh {escape_cell(item['stage'])}` | "
            f"{escape_cell(item['description'])} |"
        )

    return "\n".join(out) + "\n"


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Generate or verify docs/reference.md from repository sources.",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Exit non-zero if the target file differs from generated output.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help="Output path (default: docs/reference.md).",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    target = args.output if args.output.is_absolute() else (ROOT / args.output)
    rendered = render_reference()
    existing = target.read_text(encoding="utf-8") if target.is_file() else None

    try:
        display = target.relative_to(ROOT).as_posix()
    except ValueError:
        display = str(target)

    if args.check:
        if existing == rendered:
            print(f"{display}: up to date")
            return 0
        if existing is None:
            print(f"{display} is missing; run: python3 scripts/generate-docs.py", file=sys.stderr)
            return 1
        diff = list(
            difflib.unified_diff(
                existing.splitlines(),
                rendered.splitlines(),
                fromfile=f"{display} (current)",
                tofile=f"{display} (expected)",
                lineterm="",
            )
        )
        for line in diff[:40]:
            print(line, file=sys.stderr)
        if len(diff) > 40:
            print(f"... ({len(diff) - 40} more diff lines)", file=sys.stderr)
        print(
            f"{display} is out of date; run: python3 scripts/generate-docs.py",
            file=sys.stderr,
        )
        return 1

    if existing == rendered:
        print(f"{display}: up to date")
        return 0

    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(rendered, encoding="utf-8", newline="\n")
    print(f"{display}: updated")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"generate-docs: {error}", file=sys.stderr)
        sys.exit(1)
