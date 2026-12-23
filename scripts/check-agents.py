"""Check the maintainer guide's inline local links and command references."""

import os
from pathlib import Path
import re
import shlex
import sys
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[1]


def markdown_lines(text):
    fence = ""
    for number, line in enumerate(text.splitlines(), 1):
        marker = re.match(r"\s*(`{3,}|~{3,})", line)
        if marker:
            if not fence:
                fence = marker[1]
            elif marker[1].startswith(fence):
                fence = ""
        elif not fence:
            yield number, line


def anchors(path):
    found = set()
    for _, line in markdown_lines(path.read_text(encoding="utf-8")):
        heading = re.match(r" {0,3}#{1,6}\s+(.+)", line)
        if heading:
            base = re.sub(r"[^\w -]", "", heading[1].strip().lower()).replace(" ", "-")
            slug = base
            suffix = 0
            while slug in found:
                suffix += 1
                slug = f"{base}-{suffix}"
            found.add(slug)
    return found


def local_path(name):
    path = (ROOT / name.lstrip("/")).resolve()
    if not path.is_relative_to(ROOT) or not path.exists():
        raise ValueError(f"not an existing repository path: {name!r}")
    return path


def check_link(link):
    url = urlsplit(link)
    if url.scheme or url.netloc:
        return
    path = local_path(unquote(url.path) or "AGENTS.md")
    if url.fragment and path.suffix.lower() == ".md":
        if unquote(url.fragment) not in anchors(path):
            raise ValueError(f"missing heading anchor in {link!r}")


def executable(name):
    path = local_path(name)
    if not path.is_file() or not os.access(path, os.X_OK):
        raise ValueError(f"not an executable script: {name!r}")
    return path


def check_command(command):
    if command.startswith("shellcheck "):
        _, *args = shlex.split(command)
        if len(args) < 2 or args[0] != "-x":
            raise ValueError("expected shellcheck -x SCRIPT [SCRIPT ...]")
        for name in args[1:]:
            executable(name)
    elif command.startswith("docker build "):
        _, _, *args = shlex.split(command)
        if len(args) != 1 and not (len(args) == 3 and args[0] in ("-t", "--tag")):
            raise ValueError("expected docker build [-t TAG] CONTEXT")
        if not local_path(f"{args[-1]}/Dockerfile").is_file():
            raise ValueError(f"no Dockerfile in build context {args[-1]!r}")
    elif re.match(r"(?:\./|scripts/|tests/)\S+\s", command):
        name, *args = shlex.split(command)
        script = executable(name)
        if script == ROOT / "tests/run.sh":
            # The harness dispatch, rather than its usage comment, defines the stages.
            dispatch = re.search(
                r'^\s*case "\$stage" in\n(.*?)^\s*esac\b',
                script.read_text(encoding="utf-8"),
                re.M | re.S,
            )
            if not dispatch:
                raise ValueError("could not read the stage dispatch in tests/run.sh")
            arms = re.findall(r"^\s*([\w|\- ]+)\)", dispatch[1], re.M)
            stages = {stage.strip() for arm in arms for stage in arm.split("|")}
            if not args or any(stage not in stages for stage in args):
                raise ValueError(f"unknown self-test stage in {command!r}")


def main():
    guide = local_path("AGENTS.md").read_text(encoding="utf-8")
    passed = True
    for number, line in markdown_lines(guide):
        references = (
            (check_link, re.findall(r"\[[^]]+\]\(([^)\s]+)\)", line)),
            (check_command, re.findall(r"`([^`]+)`", line)),
        )
        for check, values in references:
            for value in values:
                try:
                    check(value)
                except (OSError, ValueError) as error:
                    print(f"AGENTS.md:{number}: {error}", file=sys.stderr)
                    passed = False
    if passed:
        print("AGENTS.md link and command references OK")
    return 0 if passed else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError) as error:
        sys.exit(f"AGENTS.md: {error}")
