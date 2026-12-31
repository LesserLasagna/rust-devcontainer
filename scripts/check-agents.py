#!/usr/bin/env python3
"""Verify local links, heading anchors, and script/test paths across tracked Markdown docs.

Enforces strict command/executable validation on AGENTS.md and validates relative
links, `#heading` anchors, and backtick `scripts/` / `tests/` path references
across all tracked `.md` files in the repository.
"""

from __future__ import annotations

import argparse
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parent.parent

FENCE_OPEN_RE = re.compile(r"^\s*(`{3,}|~{3,})(.*)$")
HEADING_RE = re.compile(r"^\s{0,3}#{1,6}\s+(.*?)\s*$")
INLINE_CODE_RE = re.compile(r"`([^`]+)`")
LINK_TEXT_RE = re.compile(r"!?\[([^\]]*)\]\([^)]*\)")
HTML_TAG_RE = re.compile(r"<[^>]+>")
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
JINJA_COND_RE = re.compile(r"\{%-?\s*if\b[^%]*%\}(.*?)\{%-?\s*endif\s*-?%\}")

PLACEHOLDER_PATTERNS = (
    re.compile(r"<[^>]+>"),
    re.compile(r"\{\{[^}]+\}\}"),
    re.compile(r"\{%[^%]+%\}"),
    re.compile(r"\$\{[^}]+\}"),
    re.compile(r"\.\.\.|…"),
)


def _strip_dot_slash(token: str) -> str:
    while token.startswith("./"):
        token = token.removeprefix("./")
    return token


def markdown_lines(path: Path) -> list[tuple[int, str]]:
    """Return (1-based line number, text) entries outside fenced code blocks."""
    lines: list[tuple[int, str]] = []
    fence_char: str | None = None
    fence_len = 0
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        if fence_char is None:
            match = FENCE_OPEN_RE.match(line)
            if match:
                marker, info = match.group(1), match.group(2)
                # CommonMark: backtick fence info strings cannot contain backticks.
                if marker[0] == "`" and "`" in info:
                    lines.append((lineno, line))
                    continue
                fence_char = marker[0]
                fence_len = len(marker)
                continue
            lines.append((lineno, line))
        else:
            close_re = re.compile(rf"^\s*{re.escape(fence_char)}{{{fence_len},}}\s*$")
            if close_re.match(line):
                fence_char = None
                fence_len = 0
    return lines


def _slugify_heading(raw_heading: str) -> str:
    text = re.sub(r"\s+#+\s*$", "", raw_heading.strip())
    text = LINK_TEXT_RE.sub(r"\1", text)
    text = text.replace("`", "")
    text = HTML_TAG_RE.sub("", text)
    text = text.lower().strip()
    text = re.sub(r"[^\w\s-]", "", text)
    text = text.replace(" ", "-")
    return text


def anchors(path: Path) -> set[str]:
    found: set[str] = set()
    for _, line in markdown_lines(path):
        match = HEADING_RE.match(line)
        if not match:
            continue
        base = _slugify_heading(match.group(1))
        if not base:
            continue
        slug = base
        suffix = 0
        while slug in found:
            suffix += 1
            slug = f"{base}-{suffix}"
        found.add(slug)
    return found


def is_placeholder(value: str, *, allow_globs: bool = True) -> bool:
    if any(pattern.search(value) for pattern in PLACEHOLDER_PATTERNS):
        return True
    if allow_globs and any(ch in value for ch in "*?[]"):
        return True
    return False


def local_path(token: str, root: Path = ROOT) -> Path | None:
    cleaned = _strip_dot_slash(token).lstrip("/")
    if not cleaned:
        return None
    resolved_root = root.resolve()
    candidate = (resolved_root / cleaned).resolve()
    try:
        candidate.relative_to(resolved_root)
    except ValueError:
        return None
    return candidate


def _extract_markdown_links(line: str) -> list[str]:
    """Extract Markdown link destinations outside inline code spans."""
    targets: list[str] = []
    n = len(line)
    i = 0
    while i < n:
        ch = line[i]
        # Skip inline code spans (supporting multi-backtick spans)
        if ch == "`":
            ticks = 1
            while i + ticks < n and line[i + ticks] == "`":
                ticks += 1
            end = line.find("`" * ticks, i + ticks)
            i = (i + ticks) if end == -1 else (end + ticks)
            continue
        if ch == "\\" and i + 1 < n:
            i += 2
            continue
        if ch == "[":
            j = i + 1
            bracket_depth = 1
            while j < n and bracket_depth > 0:
                if line[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if line[j] == "`":
                    ticks = 1
                    while j + ticks < n and line[j + ticks] == "`":
                        ticks += 1
                    end = line.find("`" * ticks, j + ticks)
                    j = (j + ticks) if end == -1 else (end + ticks)
                    continue
                if line[j] == "[":
                    bracket_depth += 1
                elif line[j] == "]":
                    bracket_depth -= 1
                j += 1
            if bracket_depth == 0 and j < n and line[j] == "(":
                k = j + 1
                while k < n and line[k] in " \t":
                    k += 1
                if k < n and line[k] == "<":
                    end_angle = line.find(">", k + 1)
                    if end_angle != -1:
                        close_paren = line.find(")", end_angle + 1)
                        if close_paren != -1:
                            targets.append(line[k + 1 : end_angle].strip())
                            i = close_paren + 1
                            continue
                paren_depth = 1
                dest_start = k
                while k < n and paren_depth > 0:
                    if line[k] == "\\" and k + 1 < n:
                        k += 2
                        continue
                    if line[k] == "(":
                        paren_depth += 1
                    elif line[k] == ")":
                        paren_depth -= 1
                    k += 1
                if paren_depth == 0:
                    raw_dest = line[dest_start : k - 1].strip()
                    if raw_dest:
                        dest = raw_dest.split()[0]
                        targets.append(dest)
                    i = k
                    continue
            i += 1
            continue
        i += 1
    return targets


def check_link(
    link: str,
    root: Path = ROOT,
    source: Path | None = None,
    anchor_cache: dict[Path, set[str]] | None = None,
) -> str | None:
    if not link or is_placeholder(link, allow_globs=False):
        return None
    url = urlsplit(link)
    if url.scheme or url.netloc:
        return None

    resolved_root = root.resolve()
    source_file = (resolved_root / "AGENTS.md") if source is None else source.resolve()

    raw_path = unquote(url.path)
    if not raw_path:
        target = source_file
    elif raw_path.startswith("/"):
        target = (resolved_root / raw_path.lstrip("/")).resolve()
    else:
        target = (source_file.parent / raw_path).resolve()

    try:
        target.relative_to(resolved_root)
    except ValueError:
        return f"link target escapes repository root: {link}"
    if not target.exists():
        return f"missing link target: {link}"
    if url.fragment and target.suffix.lower() == ".md":
        if anchor_cache is None:
            known = anchors(target)
        else:
            if target not in anchor_cache:
                anchor_cache[target] = anchors(target)
            known = anchor_cache[target]
        frag = unquote(url.fragment)
        if frag not in known:
            rel_target = target.relative_to(resolved_root).as_posix()
            return f"missing heading anchor #{frag} in {rel_target}"
    return None


def executable(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK)


def rendered_template_paths(root: Path) -> set[str]:
    """Return rendered consumer-project relative paths under scripts/ and tests/."""
    found: set[str] = set()
    template_root = root / "template"
    if not template_root.is_dir():
        return found
    for subdir in ("scripts", "tests"):
        base = template_root / subdir
        if not base.is_dir():
            continue
        for entry in base.rglob("*"):
            if not entry.is_file():
                continue
            rel = entry.relative_to(template_root).as_posix()
            if rel.endswith(".jinja"):
                rel = rel[: -len(".jinja")]
            rel = JINJA_COND_RE.sub(r"\1", rel)
            found.add(rel)
    return found


def run_sh_stages(root: Path, stage_cache: dict[Path, set[str] | None] | None = None) -> set[str] | None:
    """Parse valid self-test stages from tests/run.sh's `case \"$stage\" in` dispatch."""
    resolved = root.resolve()
    if stage_cache is not None and resolved in stage_cache:
        return stage_cache[resolved]

    script = resolved / "tests/run.sh"
    stages: set[str] | None = None
    if script.is_file():
        dispatch = re.search(
            r'^\s*case "\$stage" in\n(.*?)^\s*esac\b',
            script.read_text(encoding="utf-8"),
            re.M | re.S,
        )
        if dispatch:
            arms = re.findall(r"^\s*([\w|\- ]+)\)", dispatch[1], re.M)
            stages = {stage.strip() for arm in arms for stage in arm.split("|") if stage.strip()}

    if stage_cache is not None:
        stage_cache[resolved] = stages
    return stages


def _strip_env_prefix(tokens: list[str]) -> list[str]:
    idx = 0
    while idx < len(tokens) and ENV_ASSIGN_RE.match(tokens[idx]):
        idx += 1
    return tokens[idx:]


def _looks_like_checked_command(command: str, *, strict_root: bool) -> bool:
    stripped = command.strip()
    if not stripped:
        return False
    # Strip simple leading VAR=val prefixes before checking command shape.
    parts = stripped.split()
    idx = 0
    while idx < len(parts) and ENV_ASSIGN_RE.match(parts[idx]):
        idx += 1
    if idx >= len(parts):
        return False
    head = parts[idx]
    cleaned_head = _strip_dot_slash(head)
    if head in {"python3", "python", "bash", "sh"}:
        return True
    if cleaned_head.startswith(("scripts/", "tests/")):
        return True
    if strict_root and (
        head == "shellcheck"
        or (head == "docker" and idx + 1 < len(parts) and parts[idx + 1] == "build")
        or head.startswith("./")
    ):
        return True
    return False


def _validate_run_sh_args(
    args: list[str],
    root: Path,
    *,
    strict_root: bool,
    stage_cache: dict[Path, set[str] | None] | None,
) -> list[str]:
    stages = run_sh_stages(root, stage_cache)
    if stages is None:
        return ["could not read the stage dispatch in tests/run.sh"]
    errors: list[str] = []
    for arg in args:
        if strict_root:
            if is_placeholder(arg, allow_globs=False):
                continue
            if arg not in stages:
                errors.append(f"unknown tests/run.sh stage in AGENTS.md: {arg}")
        else:
            if arg.startswith("-") or is_placeholder(arg):
                continue
            for stage in arg.split("|"):
                if is_placeholder(stage):
                    continue
                if stage not in stages:
                    errors.append(f"unknown tests/run.sh stage: {arg}")
                    break
    return errors


def check_command(
    command: str,
    root: Path = ROOT,
    *,
    strict_root: bool = True,
    template_paths: set[str] | None = None,
    stage_cache: dict[Path, set[str] | None] | None = None,
) -> list[str]:
    errors: list[str] = []
    try:
        raw_tokens = shlex.split(command)
    except ValueError as exc:
        if strict_root and _looks_like_checked_command(command, strict_root=True):
            return [f"malformed command syntax in {command!r}: {exc}"]
        return errors
    tokens = _strip_env_prefix(raw_tokens)
    if not tokens:
        return errors

    cmd = tokens[0]
    tmpl = set() if template_paths is None else template_paths

    if strict_root and cmd == "shellcheck":
        args = tokens[1:]
        if len(args) < 2 or args[0] != "-x":
            errors.append("expected shellcheck -x SCRIPT [SCRIPT ...]")
            return errors
        for tok in args[1:]:
            if is_placeholder(tok):
                continue
            target = local_path(tok, root)
            if target is None or not target.exists():
                errors.append(f"shellcheck target does not exist: {tok}")
            elif not executable(target):
                errors.append(f"shellcheck target is not executable: {tok}")
        return errors

    if strict_root and cmd == "docker" and len(tokens) >= 2 and tokens[1] == "build":
        args = tokens[2:]
        if len(args) != 1 and not (len(args) == 3 and args[0] in ("-t", "--tag")):
            errors.append("expected docker build [-t TAG] CONTEXT")
            return errors
        context = args[-1]
        if not is_placeholder(context):
            target = local_path(context, root)
            if target is None or not (target / "Dockerfile").is_file():
                errors.append(f"docker build context has no Dockerfile: {context}")
        return errors

    if cmd in {"python3", "python"}:
        for tok in tokens[1:]:
            if tok in ("-c", "-m"):
                break
            if tok.startswith("-"):
                continue
            if tok.endswith(".py") and not is_placeholder(tok):
                cleaned = _strip_dot_slash(tok)
                if not strict_root and not cleaned.startswith(("scripts/", "tests/")):
                    break
                target = local_path(tok, root)
                if (target is None or not target.is_file()) and cleaned not in tmpl:
                    errors.append(f"python script does not exist: {tok}")
            break
        return errors

    if cmd in {"bash", "sh"} and len(tokens) >= 2:
        script_tok = next((t for t in tokens[1:] if not t.startswith("-")), "")
        if script_tok and not is_placeholder(script_tok):
            cleaned = _strip_dot_slash(script_tok)
            if cleaned.startswith(("scripts/", "tests/")):
                target = local_path(script_tok, root)
                if (target is None or not target.is_file()) and cleaned not in tmpl:
                    errors.append(f"referenced script does not exist: {script_tok}")
        return errors

    cleaned_cmd = _strip_dot_slash(cmd)
    if cmd.startswith("./") or cleaned_cmd.startswith(("scripts/", "tests/")):
        if cleaned_cmd.endswith("/") or is_placeholder(cmd):
            return errors
        if not strict_root and not cleaned_cmd.startswith(("scripts/", "tests/")):
            return errors
        target = local_path(cmd, root)
        if strict_root:
            if target is None or not target.exists():
                errors.append(f"referenced command does not exist: {cmd}")
            elif not executable(target):
                errors.append(f"referenced command is not executable: {cmd}")
            elif target == (root.resolve() / "tests/run.sh"):
                errors.extend(
                    _validate_run_sh_args(
                        tokens[1:],
                        root,
                        strict_root=True,
                        stage_cache=stage_cache,
                    )
                )
        else:
            if (target is None or not target.exists()) and cleaned_cmd not in tmpl:
                errors.append(f"referenced path does not exist: {cmd}")
            elif target == (root.resolve() / "tests/run.sh"):
                errors.extend(
                    _validate_run_sh_args(
                        tokens[1:],
                        root,
                        strict_root=False,
                        stage_cache=stage_cache,
                    )
                )

    return errors


def discover_markdown_files(root: Path) -> list[Path]:
    paths: list[Path] = []
    if (root / ".git").exists():
        proc = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z", "*.md"],
            capture_output=True,
            check=True,
        )
        for raw in proc.stdout.split(b"\x00"):
            if not raw:
                continue
            rel = raw.decode("utf-8", errors="surrogateescape")
            candidate = root / rel
            if candidate.is_file() and not candidate.is_symlink():
                paths.append(candidate)
    else:
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d not in {".git", "__pycache__"})
            for fname in sorted(filenames):
                if fname.endswith(".md"):
                    candidate = Path(dirpath) / fname
                    if candidate.is_file() and not candidate.is_symlink():
                        paths.append(candidate)
    return sorted(paths)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Verify local links, heading anchors, and script/test references in Markdown docs."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=ROOT,
        help="Repository root to inspect (default: script parent directory).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    root = args.root.resolve()
    agents = root / "AGENTS.md"
    if not agents.is_file():
        print(f"missing AGENTS.md under {root}", file=sys.stderr)
        return 1

    md_files = discover_markdown_files(root)
    if agents not in md_files:
        md_files.insert(0, agents)

    tmpl_paths = rendered_template_paths(root)
    anchor_cache: dict[Path, set[str]] = {}
    stage_cache: dict[Path, set[str] | None] = {}
    errors: list[str] = []

    for md_path in md_files:
        rel = md_path.relative_to(root).as_posix()
        strict = md_path == agents
        try:
            doc_lines = markdown_lines(md_path)
        except UnicodeDecodeError as exc:
            errors.append(f"{rel}:1: file is not valid UTF-8 ({exc})")
            continue
        for lineno, line in doc_lines:
            for link in _extract_markdown_links(line):
                err = check_link(link, root, source=md_path, anchor_cache=anchor_cache)
                if err:
                    errors.append(f"{rel}:{lineno}: {err}")
            for code in INLINE_CODE_RE.findall(line):
                for err in check_command(
                    code,
                    root,
                    strict_root=strict,
                    template_paths=tmpl_paths,
                    stage_cache=stage_cache,
                ):
                    errors.append(f"{rel}:{lineno}: {err}")

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1

    print(f"Markdown link and command references OK ({len(md_files)} file(s) scanned)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
