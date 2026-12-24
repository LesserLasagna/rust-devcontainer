"""Verify image/Dockerfile, image/tools.lock, and image/install-tools.sh have no unused stages, pins, or duplicate apt packages."""

import argparse
from pathlib import Path
import re
import sys

from _git_checks import repo_root


FROM_STAGE_RE = re.compile(r"^FROM\s+\S+(?:\s+AS\s+([A-Za-z0-9_.-]+))?\s*$", re.I)
COPY_FROM_RE = re.compile(r"^COPY\s+.*--from=([A-Za-z0-9_.-]+)\b", re.I)
LOCK_VAR_RE = re.compile(r"^([A-Z][A-Z0-9_]*)=(.+)$")


def logical_dockerfile_lines(text):
    logical = []
    buf = ""
    start_line = 1
    for line_no, raw in enumerate(text.splitlines(), 1):
        stripped = raw.strip()
        if not buf:
            if not stripped or stripped.startswith("#"):
                continue
            start_line = line_no
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
        else:
            buf += stripped
            logical.append((start_line, buf))
            buf = ""
    if buf:
        logical.append((start_line, buf))
    return logical


def check_dockerfile_stages(logical_lines):
    stages = []
    consumed = set()
    for line_no, stmt in logical_lines:
        from_match = FROM_STAGE_RE.match(stmt)
        if from_match:
            stages.append((line_no, from_match.group(1)))
            continue
        copy_match = COPY_FROM_RE.match(stmt)
        if copy_match:
            consumed.add(copy_match.group(1))

    violations = []
    if not stages:
        return 0, ["image/Dockerfile: no FROM stages found"]

    for line_no, stage in stages[:-1]:
        if stage and stage not in consumed:
            violations.append(
                f"image/Dockerfile:{line_no}: build stage {stage!r} is never referenced by COPY --from={stage}"
            )
    return len(stages), violations


def check_apt_packages(logical_lines):
    seen = {}
    violations = []
    install_re = re.compile(r"apt-get\s+install\b([^&;|]*)")
    for line_no, stmt in logical_lines:
        if not stmt.upper().startswith("RUN "):
            continue
        for match in install_re.finditer(stmt):
            tokens = match.group(1).split()
            for token in tokens:
                if token.startswith("-"):
                    continue
                if token in seen:
                    violations.append(
                        f"image/Dockerfile:{line_no}: duplicate apt-get package {token!r} "
                        f"(already installed at line {seen[token]})"
                    )
                else:
                    seen[token] = line_no
    return len(seen), violations


def check_tools_lock(lock_path, consumers_text):
    defined = []
    for line_no, raw in enumerate(lock_path.read_text(encoding="utf-8").splitlines(), 1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        match = LOCK_VAR_RE.match(stripped)
        if match:
            defined.append((line_no, match.group(1)))

    violations = []
    for line_no, var in defined:
        ref_re = re.compile(rf"\$(?:\{{{re.escape(var)}\}}|{re.escape(var)}\b)")
        if not ref_re.search(consumers_text):
            violations.append(
                f"image/tools.lock:{line_no}: variable {var!r} is not referenced in "
                "image/install-tools.sh or image/Dockerfile"
            )
    return len(defined), violations


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Check image/Dockerfile stages, image/tools.lock variables, and apt-get packages.",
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
    dockerfile_path = root / "image" / "Dockerfile"
    tools_lock_path = root / "image" / "tools.lock"
    install_tools_path = root / "image" / "install-tools.sh"

    dockerfile_text = dockerfile_path.read_text(encoding="utf-8")
    install_tools_text = install_tools_path.read_text(encoding="utf-8")
    logical_lines = logical_dockerfile_lines(dockerfile_text)

    stage_count, stage_violations = check_dockerfile_stages(logical_lines)
    pkg_count, pkg_violations = check_apt_packages(logical_lines)
    var_count, var_violations = check_tools_lock(
        tools_lock_path,
        dockerfile_text + "\n" + install_tools_text,
    )

    violations = [*stage_violations, *var_violations, *pkg_violations]
    if violations:
        for item in violations:
            print(item, file=sys.stderr)
        print(
            f"image-deps check failed: {len(violations)} violation(s)",
            file=sys.stderr,
        )
        return 1

    print(
        f"image-deps check OK: {stage_count} build stage(s), "
        f"{var_count} tools.lock variable(s), {pkg_count} apt package(s), "
        "0 unused or duplicate"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-image-deps: {error}", file=sys.stderr)
        sys.exit(1)
