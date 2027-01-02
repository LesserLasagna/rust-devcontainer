"""Validate the repository's Open Factory Spec (schemaVersion 0.1) under factory/."""

import argparse
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit

from _git_checks import repo_root
from _labels import load_catalog


REQUIRED_TOP_KEYS = (
    "schemaVersion",
    "name",
    "description",
    "codeForges",
    "repositories",
    "workerDefaults",
    "scorerDefaults",
    "blueprint",
    "board",
)
VALID_WORKER_ROLES = frozenset(
    {"foreman", "triage", "spec", "implement", "review", "verify", "custom"}
)
REQUIRED_CONCURRENCY_KEYS = (
    "workspaceIsolation",
    "prChecksJobsPerAgent",
    "exclusiveDockerHarness",
    "hotspotFiles",
)
DIGEST_IMAGE_RE = re.compile(r"^\S+@sha256:[0-9a-f]{64}$")
LINK_RE = re.compile(r"\[[^]]+\]\(([^)\s]+)\)")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")


def parse_scalar(raw):
    text = raw.strip()
    if not text:
        return ""
    if len(text) >= 2 and text[0] == text[-1] and text[0] in ('"', "'"):
        return text[1:-1]
    lower = text.lower()
    if lower == "true":
        return True
    if lower == "false":
        return False
    if lower == "null":
        return None
    if re.fullmatch(r"-?\d+", text):
        return int(text)
    if re.fullmatch(r"-?\d+\.\d+", text):
        return float(text)
    return text


def split_key_value(text):
    idx = text.find(":")
    if idx <= 0:
        return None, None
    key = text[:idx].strip()
    rest = text[idx + 1 :]
    if rest and not rest[0].isspace():
        return None, None
    return key, rest.strip()


def _tokenize_yaml(text):
    tokens = []
    for line_no, raw in enumerate(text.splitlines(), 1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if "\t" in raw[:indent]:
            raise ValueError(f"line {line_no}: tabs are not allowed in YAML indentation")
        tokens.append((line_no, indent, stripped))
    return tokens


def _parse_block(tokens, idx, min_indent):
    if idx >= len(tokens):
        return None, idx
    _, indent, content = tokens[idx]
    if indent < min_indent:
        return None, idx
    if content.startswith("- ") or content == "-":
        return _parse_seq(tokens, idx, indent)
    return _parse_map(tokens, idx, indent)


def _consume_multiline(tokens, idx, parent_indent, folded):
    parts = []
    while idx < len(tokens) and tokens[idx][1] > parent_indent:
        parts.append(tokens[idx][2])
        idx += 1
    joiner = " " if folded else "\n"
    return joiner.join(parts), idx


def _parse_seq(tokens, idx, seq_indent):
    items = []
    while idx < len(tokens):
        line_no, indent, content = tokens[idx]
        if indent < seq_indent:
            break
        if indent > seq_indent or not (content.startswith("- ") or content == "-"):
            raise ValueError(f"line {line_no}: unexpected indentation inside YAML sequence")
        rest = content[2:].strip() if content.startswith("- ") else ""
        idx += 1
        if not rest:
            val, idx = _parse_block(tokens, idx, seq_indent + 1)
            items.append(val)
            continue
        key, val_text = split_key_value(rest)
        if key is not None:
            entry = {}
            item_indent = seq_indent + 2
            if val_text in (">", ">-", "|", "|-"):
                entry[key], idx = _consume_multiline(tokens, idx, item_indent, val_text.startswith(">"))
            elif val_text == "":
                entry[key], idx = _parse_block(tokens, idx, item_indent + 1)
            else:
                entry[key] = parse_scalar(val_text)
            if idx < len(tokens) and tokens[idx][1] >= item_indent:
                extra, idx = _parse_map(tokens, idx, tokens[idx][1])
                if not isinstance(extra, dict):
                    raise ValueError(f"line {line_no}: expected mapping continuation in sequence item")
                entry.update(extra)
            items.append(entry)
        else:
            items.append(parse_scalar(rest))
    return items, idx


def _parse_map(tokens, idx, map_indent):
    mapping = {}
    while idx < len(tokens):
        line_no, indent, content = tokens[idx]
        if indent < map_indent:
            break
        if indent > map_indent:
            raise ValueError(f"line {line_no}: unexpected indentation inside YAML mapping")
        key, val_text = split_key_value(content)
        if key is None:
            raise ValueError(f"line {line_no}: expected 'key: value' mapping entry, got {content!r}")
        idx += 1
        if val_text in (">", ">-", "|", "|-"):
            mapping[key], idx = _consume_multiline(tokens, idx, map_indent, val_text.startswith(">"))
        elif val_text == "":
            if idx < len(tokens) and tokens[idx][1] > map_indent:
                mapping[key], idx = _parse_block(tokens, idx, tokens[idx][1])
            else:
                mapping[key] = None
        else:
            mapping[key] = parse_scalar(val_text)
    return mapping, idx


def parse_yaml_subset(text, source):
    try:
        tokens = _tokenize_yaml(text)
        if not tokens:
            return {}
        data, next_idx = _parse_block(tokens, 0, tokens[0][1])
        if next_idx != len(tokens):
            raise ValueError(f"line {tokens[next_idx][0]}: trailing unparsed YAML content")
        return data
    except ValueError as exc:
        raise ValueError(f"{source}: {exc}") from exc


def parse_frontmatter_md(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0].strip() != "---":
        raise ValueError(f"{path}: missing opening YAML frontmatter fence '---'")
    end_idx = None
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
    if end_idx is None:
        raise ValueError(f"{path}: missing closing YAML frontmatter fence '---'")
    frontmatter = parse_yaml_subset("\n".join(lines[1:end_idx]), path)
    if not isinstance(frontmatter, dict):
        raise ValueError(f"{path}: frontmatter must be a YAML mapping")
    body = "\n".join(lines[end_idx + 1 :]).strip()
    if not body:
        raise ValueError(f"{path}: Markdown body must not be empty")
    return frontmatter, body


def resolve_under(base_dir, rel_path, errors, context):
    target = (base_dir / rel_path).resolve()
    base_resolved = base_dir.resolve()
    if not target.is_relative_to(base_resolved) or not target.is_file():
        errors.append(f"{context}: referenced file does not exist under {base_dir.name}/: {rel_path!r}")
        return None
    return target


def check_markdown_links(root, factory_dir, errors):
    root_resolved = root.resolve()
    for md_path in sorted(factory_dir.rglob("*.md")):
        fence = ""
        rel_md = md_path.relative_to(root).as_posix()
        for line_no, line in enumerate(md_path.read_text(encoding="utf-8").splitlines(), 1):
            marker = FENCE_RE.match(line)
            if marker:
                if not fence:
                    fence = marker.group(1)
                elif marker.group(1).startswith(fence):
                    fence = ""
                continue
            if fence:
                continue
            for link in LINK_RE.findall(line):
                parsed = urlsplit(link)
                if parsed.scheme or parsed.netloc or not parsed.path:
                    continue
                target = (md_path.parent / unquote(parsed.path)).resolve()
                if not target.is_relative_to(root_resolved) or not target.exists():
                    errors.append(f"{rel_md}:{line_no}: broken local link {link!r}")


def validate_factory(root):
    errors = []
    factory_dir = root / "factory"
    manifest_path = factory_dir / "factory.yaml"
    readme_path = factory_dir / "README.md"

    if not manifest_path.is_file():
        return [f"missing manifest: {manifest_path.relative_to(root).as_posix()}"]
    readme_text = readme_path.read_text(encoding="utf-8") if readme_path.is_file() else ""
    if not readme_text.strip():
        errors.append("factory/README.md is missing or empty")

    catalog_names = {spec.name for spec in load_catalog(root / ".github" / "labels.tsv")}
    manifest = parse_yaml_subset(manifest_path.read_text(encoding="utf-8"), "factory/factory.yaml")
    if not isinstance(manifest, dict):
        return ["factory/factory.yaml: top-level document must be a YAML mapping"]

    for key in REQUIRED_TOP_KEYS:
        if key not in manifest or manifest[key] in (None, "", [], {}):
            errors.append(f"factory/factory.yaml: missing required top-level key {key!r}")

    if str(manifest.get("schemaVersion", "")) != "0.1":
        errors.append(
            f"factory/factory.yaml: schemaVersion must be '0.1', got {manifest.get('schemaVersion')!r}"
        )

    repos = manifest.get("repositories")
    if not isinstance(repos, list) or not any(
        isinstance(item, dict) and item.get("owner") and item.get("name") for item in repos
    ):
        errors.append("factory/factory.yaml: repositories must declare at least one {owner, name} entry")

    runners = {}
    runners_dir = factory_dir / "runners"
    for runner_path in sorted(runners_dir.glob("*.yaml")) if runners_dir.is_dir() else []:
        rel = runner_path.relative_to(root).as_posix()
        data = parse_yaml_subset(runner_path.read_text(encoding="utf-8"), rel)
        if not isinstance(data, dict):
            errors.append(f"{rel}: runner definition must be a YAML mapping")
            continue
        for req in ("platform", "compute", "environment", "setup"):
            if req not in data:
                errors.append(f"{rel}: missing required key {req!r}")
        env = data.get("environment") if isinstance(data.get("environment"), dict) else {}
        image = str(env.get("containerImage", ""))
        if not DIGEST_IMAGE_RE.match(image):
            errors.append(f"{rel}: environment.containerImage must be digest-pinned (@sha256:...), got {image!r}")
        if not isinstance(data.get("setup"), list) or not data["setup"]:
            errors.append(f"{rel}: setup must be a non-empty command list")
        runners[runner_path.stem] = data
    if not runners:
        errors.append("factory/runners/: at least one runner YAML file is required")

    for defaults_key in ("workerDefaults", "scorerDefaults"):
        section = manifest.get(defaults_key)
        runner_name = section.get("runner") if isinstance(section, dict) else None
        if runner_name not in runners:
            errors.append(
                f"factory/factory.yaml: {defaults_key}.runner {runner_name!r} "
                f"does not match any file under factory/runners/"
            )

    workers = {}
    foreman_workers = []
    foreman_body = ""
    workers_dir = factory_dir / "workers"
    for worker_md in sorted(workers_dir.glob("*/worker.md")) if workers_dir.is_dir() else []:
        rel = worker_md.relative_to(root).as_posix()
        worker_name = worker_md.parent.name
        fm, body = parse_frontmatter_md(worker_md)
        if not fm.get("description"):
            errors.append(f"{rel}: missing non-empty description")
        role = fm.get("workerRole")
        if role not in VALID_WORKER_ROLES:
            errors.append(f"{rel}: invalid workerRole {role!r}")
        elif role == "foreman":
            foreman_workers.append(worker_name)
            foreman_body = body
        if fm.get("runner") not in runners:
            errors.append(f"{rel}: unknown runner {fm.get('runner')!r}")
        workers[worker_name] = fm
    if len(foreman_workers) != 1:
        errors.append(
            f"factory/workers/: expected exactly 1 worker with workerRole 'foreman', "
            f"found {len(foreman_workers)} ({', '.join(foreman_workers) or 'none'})"
        )

    blueprint = manifest.get("blueprint") if isinstance(manifest.get("blueprint"), dict) else {}
    bp_worker = blueprint.get("worker")
    if bp_worker not in workers:
        errors.append(f"factory/factory.yaml: blueprint.worker {bp_worker!r} not found under factory/workers/")
    stages = blueprint.get("stages") if isinstance(blueprint.get("stages"), dict) else {}
    if not stages:
        errors.append("factory/factory.yaml: blueprint.stages must declare at least one stage")

    start = blueprint.get("start") if isinstance(blueprint.get("start"), dict) else {}
    if start.get("to") not in stages:
        errors.append(f"factory/factory.yaml: blueprint.start.to {start.get('to')!r} is not a declared stage")

    for stage_name, stage_cfg in stages.items():
        if not isinstance(stage_cfg, dict):
            errors.append(f"factory/factory.yaml: stage {stage_name!r} must be a mapping")
            continue
        if stage_cfg.get("worker") not in workers:
            errors.append(
                f"factory/factory.yaml: stage {stage_name!r} references unknown worker {stage_cfg.get('worker')!r}"
            )
        prompt = str(stage_cfg.get("prompt", ""))
        if not prompt.startswith("file:"):
            errors.append(f"factory/factory.yaml: stage {stage_name!r} prompt must use 'file: <path>'")
        else:
            prompt_rel = prompt.split(":", 1)[1].strip()
            target = resolve_under(factory_dir, prompt_rel, errors, f"stage {stage_name!r}")
            if target and not target.read_text(encoding="utf-8").strip():
                errors.append(f"stage {stage_name!r}: prompt file {prompt_rel!r} is empty")
        if "to" in stage_cfg:
            transitions = stage_cfg["to"]
            if isinstance(transitions, str):
                if transitions not in stages:
                    errors.append(
                        f"factory/factory.yaml: stage {stage_name!r} transitions to unknown stage {transitions!r}"
                    )
            elif isinstance(transitions, list):
                for edge in transitions:
                    dest = edge.get("stage") if isinstance(edge, dict) else None
                    if dest not in stages:
                        errors.append(
                            f"factory/factory.yaml: stage {stage_name!r} transition target {dest!r} is unknown"
                        )
            else:
                errors.append(f"factory/factory.yaml: stage {stage_name!r} has invalid 'to' field")

    scorers_dir = factory_dir / "scorers"
    scorer_files = sorted(scorers_dir.glob("*/scorer.md")) if scorers_dir.is_dir() else []
    if not scorer_files:
        errors.append("factory/scorers/: at least one scorer definition is required")
    for scorer_md in scorer_files:
        rel = scorer_md.relative_to(root).as_posix()
        fm, _ = parse_frontmatter_md(scorer_md)
        for req in ("name", "description", "stages", "labels", "passingScore"):
            if req not in fm:
                errors.append(f"{rel}: missing required frontmatter key {req!r}")
        for st in fm.get("stages") or []:
            if st not in stages:
                errors.append(f"{rel}: references unknown stage {st!r}")
        passing = fm.get("passingScore")
        if not isinstance(passing, (int, float)) or not (0.0 <= float(passing) <= 1.0):
            errors.append(f"{rel}: passingScore must be in [0.0, 1.0], got {passing!r}")
            passing = 0.8
        labels = fm.get("labels")
        if not isinstance(labels, list) or len(labels) < 2:
            errors.append(f"{rel}: labels must declare at least 2 classification entries")
        else:
            scores = [
                float(item["score"])
                for item in labels
                if isinstance(item, dict) and isinstance(item.get("score"), (int, float))
            ]
            if not any(s >= float(passing) for s in scores) or not any(s < float(passing) for s in scores):
                errors.append(
                    f"{rel}: labels must include at least one score >= {passing} and one < {passing}"
                )

    board = manifest.get("board") if isinstance(manifest.get("board"), dict) else {}
    trigger_label = board.get("triggerLabel")
    max_in_flight = board.get("maxInFlight")
    if isinstance(max_in_flight, bool) or not isinstance(max_in_flight, int) or max_in_flight < 1:
        errors.append(
            f"factory/factory.yaml: board.maxInFlight must be a positive integer, got {max_in_flight!r}"
        )
    elif max_in_flight > 1 and "concurrency" not in board:
        errors.append(
            "factory/factory.yaml: board.maxInFlight > 1 requires a board.concurrency contract"
        )
    if "concurrency" in board:
        concurrency = board.get("concurrency")
        if not isinstance(concurrency, dict):
            errors.append("factory/factory.yaml: board.concurrency must be a mapping")
        else:
            for req_key in REQUIRED_CONCURRENCY_KEYS:
                if req_key not in concurrency:
                    errors.append(
                        f"factory/factory.yaml: board.concurrency missing required key {req_key!r}"
                    )
            if "workspaceIsolation" in concurrency:
                iso = concurrency.get("workspaceIsolation")
                if not isinstance(iso, str) or not iso.strip():
                    errors.append(
                        "factory/factory.yaml: board.concurrency.workspaceIsolation must be a non-empty string"
                    )
            if "prChecksJobsPerAgent" in concurrency:
                jobs_limit = concurrency.get("prChecksJobsPerAgent")
                if isinstance(jobs_limit, bool) or not isinstance(jobs_limit, int) or jobs_limit < 1:
                    errors.append(
                        "factory/factory.yaml: board.concurrency.prChecksJobsPerAgent "
                        f"must be a positive integer, got {jobs_limit!r}"
                    )
            if "exclusiveDockerHarness" in concurrency:
                exclusive = concurrency.get("exclusiveDockerHarness")
                if not isinstance(exclusive, bool):
                    errors.append(
                        "factory/factory.yaml: board.concurrency.exclusiveDockerHarness "
                        f"must be a boolean, got {exclusive!r}"
                    )
            if "hotspotFiles" in concurrency:
                hotspots = concurrency.get("hotspotFiles")
                if not isinstance(hotspots, list) or not hotspots:
                    errors.append(
                        "factory/factory.yaml: board.concurrency.hotspotFiles must be a non-empty list"
                    )
                else:
                    root_resolved = root.resolve()
                    hotspot_docs = (
                        ("factory/workers/foreman/worker.md", foreman_body),
                        ("factory/README.md", readme_text),
                    )
                    seen_hotspots = set()
                    for entry in hotspots:
                        if not isinstance(entry, str) or not entry.strip():
                            errors.append(
                                f"factory/factory.yaml: invalid hotspotFiles entry {entry!r}"
                            )
                            continue
                        rel_path = Path(entry)
                        if rel_path.is_absolute() or ".." in rel_path.parts:
                            errors.append(
                                f"factory/factory.yaml: hotspotFiles entry {entry!r} "
                                "must be a repo-relative file path"
                            )
                            continue
                        if entry in seen_hotspots:
                            errors.append(
                                f"factory/factory.yaml: duplicate hotspotFiles entry {entry!r}"
                            )
                            continue
                        seen_hotspots.add(entry)
                        target = (root_resolved / rel_path).resolve()
                        if not target.is_relative_to(root_resolved) or not target.is_file():
                            errors.append(
                                f"factory/factory.yaml: hotspotFiles entry does not exist: {entry!r}"
                            )
                            continue
                        for doc_rel, doc_body in hotspot_docs:
                            if entry not in doc_body:
                                errors.append(
                                    f"factory/factory.yaml: hotspotFiles entry {entry!r} "
                                    f"is not documented in {doc_rel}"
                                )

    automations_dir = factory_dir / "automations"
    auto_files = sorted(automations_dir.glob("*/automation.md")) if automations_dir.is_dir() else []
    if not auto_files:
        errors.append("factory/automations/: at least one automation definition is required")
    for auto_md in auto_files:
        rel = auto_md.relative_to(root).as_posix()
        fm, _ = parse_frontmatter_md(auto_md)
        for req in ("name", "description", "triggers", "blueprint"):
            if req not in fm:
                errors.append(f"{rel}: missing required frontmatter key {req!r}")
        triggers = fm.get("triggers")
        trigger_labels = set()
        if not isinstance(triggers, list) or not triggers:
            errors.append(f"{rel}: triggers must be a non-empty list")
        else:
            for trig in triggers:
                label = trig.get("label") if isinstance(trig, dict) else None
                if label:
                    trigger_labels.add(label)
                    if label not in catalog_names:
                        errors.append(f"{rel}: trigger label {label!r} not found in .github/labels.tsv")
        auto_bp = fm.get("blueprint") if isinstance(fm.get("blueprint"), dict) else {}
        if auto_bp.get("start") not in stages:
            errors.append(f"{rel}: blueprint.start {auto_bp.get('start')!r} is not a declared stage")
        stop_after = auto_bp.get("stopAfter")
        if stop_after is not None and stop_after not in stages:
            errors.append(f"{rel}: blueprint.stopAfter {stop_after!r} is not a declared stage")
        advance_label = auto_bp.get("advanceRequiresLabel")
        if advance_label is not None:
            if advance_label not in catalog_names:
                errors.append(
                    f"{rel}: blueprint.advanceRequiresLabel {advance_label!r} not found in .github/labels.tsv"
                )
            elif trigger_label and advance_label != trigger_label:
                errors.append(
                    f"{rel}: blueprint.advanceRequiresLabel {advance_label!r} "
                    f"does not match board.triggerLabel {trigger_label!r}"
                )
        if trigger_label and trigger_label not in trigger_labels and not stop_after:
            errors.append(
                f"{rel}: automation triggered without board.triggerLabel {trigger_label!r} "
                "must declare blueprint.stopAfter to avoid advancing unconditionally into the pipeline"
            )
    if trigger_label not in catalog_names:
        errors.append(
            f"factory/factory.yaml: board.triggerLabel {trigger_label!r} not found in .github/labels.tsv"
        )
    board_stages = board.get("stages") if isinstance(board.get("stages"), dict) else {}
    for stage_name in (*stages.keys(), "done", "blocked"):
        label = board_stages.get(stage_name)
        if not label:
            errors.append(f"factory/factory.yaml: board.stages missing mapping for {stage_name!r}")
        elif label not in catalog_names:
            errors.append(
                f"factory/factory.yaml: board.stages.{stage_name} label {label!r} "
                "not found in .github/labels.tsv"
            )

    check_markdown_links(root, factory_dir, errors)
    return errors


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Validate factory/ Open Factory Spec (schemaVersion 0.1) definitions.",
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
    errors = validate_factory(root)
    if errors:
        for item in errors:
            print(item, file=sys.stderr)
        print(f"factory-spec check failed: {len(errors)} error(s)", file=sys.stderr)
        return 1

    factory_dir = root / "factory"
    counts = {
        "runners": len(list((factory_dir / "runners").glob("*.yaml"))),
        "workers": len(list((factory_dir / "workers").glob("*/worker.md"))),
        "stages": len(list((factory_dir / "stages").glob("*.md"))),
        "scorers": len(list((factory_dir / "scorers").glob("*/scorer.md"))),
        "automations": len(list((factory_dir / "automations").glob("*/automation.md"))),
    }
    print(
        "factory-spec check OK: schemaVersion 0.1 "
        f"({counts['runners']} runner(s), {counts['workers']} worker(s), "
        f"{counts['stages']} stage(s), {counts['scorers']} scorer(s), "
        f"{counts['automations']} automation(s))"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-factory-spec: {error}", file=sys.stderr)
        sys.exit(1)
