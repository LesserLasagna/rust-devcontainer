"""Check naming consistency and cyclomatic complexity across image/ sources."""

import argparse
import json
from pathlib import Path
import re
import sys

from _git_checks import positive_int, repo_root


DEFAULT_MAX_COMPLEXITY = 15
GO_IDENT_RE = re.compile(r"^[A-Za-z][A-Za-z0-9]*$")
GO_TEST_NAME_RE = re.compile(r"^Test[A-Z][A-Za-z0-9]*$")
GO_TYPE_RE = re.compile(r"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\b")
GO_FUNC_RE = re.compile(
    r"^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]*)\)"
)
GO_BRANCH_RE = re.compile(r"\b(?:if|for|case)\b|&&|\|\|")

BASH_FUNC_RE = re.compile(
    r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_-]*)\s*\(\)\s*\{|^\s*function\s+([A-Za-z_][A-Za-z0-9_-]*)\s*\{"
)
BASH_SNAKE_RE = re.compile(r"^[a-z][a-z0-9_]*$")
BASH_BRANCH_RE = re.compile(r"\b(?:if|elif|for|while|until)\b|&&|\|\|")


def strip_go_literals_and_comments(text):
    out = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue
        if ch == "`":
            i += 1
            while i < n and text[i] != "`":
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i += 1
            out.append('""')
            continue
        if ch in ('"', "'"):
            quote = ch
            i += 1
            while i < n and text[i] != quote:
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                i += 1
            i += 1
            out.append('""')
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def analyze_go_file(root, path):
    rel = path.relative_to(root).as_posix()
    raw = path.read_text(encoding="utf-8", errors="replace")
    cleaned = strip_go_literals_and_comments(raw)
    lines = cleaned.splitlines()

    functions = []
    naming_violations = []

    for line_no, line in enumerate(lines, 1):
        type_match = GO_TYPE_RE.match(line)
        if type_match:
            type_name = type_match.group(1)
            if not GO_IDENT_RE.match(type_name):
                naming_violations.append(
                    f"{rel}:{line_no}: Go type {type_name!r} must use camelCase or PascalCase"
                )

    i = 0
    while i < len(lines):
        line = lines[i]
        fn_match = GO_FUNC_RE.match(line)
        if not fn_match:
            i += 1
            continue
        fn_name = fn_match.group(1)
        params = fn_match.group(2)
        line_no = i + 1
        if "*testing.T" in params:
            if not GO_TEST_NAME_RE.match(fn_name):
                naming_violations.append(
                    f"{rel}:{line_no}: Go test function {fn_name!r} must match ^Test[A-Z][A-Za-z0-9]*$"
                )
        elif not GO_IDENT_RE.match(fn_name):
            naming_violations.append(
                f"{rel}:{line_no}: Go function {fn_name!r} must use camelCase or PascalCase"
            )

        body_lines = []
        depth = 0
        started = False
        j = i
        while j < len(lines):
            cur = lines[j]
            body_lines.append(cur)
            opens = cur.count("{")
            closes = cur.count("}")
            if opens:
                started = True
            depth += opens - closes
            if started and depth <= 0:
                break
            j += 1

        body = "\n".join(body_lines)
        complexity = 1 + len(GO_BRANCH_RE.findall(body))
        functions.append(
            {
                "file": rel,
                "name": fn_name,
                "line": line_no,
                "kind": "go",
                "complexity": complexity,
            }
        )
        i = j + 1

    return functions, naming_violations


def strip_bash_quotes(line):
    return re.sub(r"'[^']*'|\"(?:\\.|[^\"\\])*\"", '""', line)


def analyze_bash_file(root, path):
    rel = path.relative_to(root).as_posix()
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    functions = []
    naming_violations = []

    i = 0
    while i < len(lines):
        raw_line = lines[i]
        fn_match = BASH_FUNC_RE.match(raw_line)
        if not fn_match:
            i += 1
            continue
        fn_name = fn_match.group(1) or fn_match.group(2)
        line_no = i + 1
        if not BASH_SNAKE_RE.match(fn_name):
            naming_violations.append(
                f"{rel}:{line_no}: Bash function {fn_name!r} must use snake_case"
            )

        body_lines = []
        depth = 0
        j = i
        while j < len(lines):
            cur = lines[j]
            stripped = cur.strip()
            if not stripped.startswith("#"):
                unquoted = strip_bash_quotes(cur)
                body_lines.append(unquoted)
                depth += unquoted.count("{") - unquoted.count("}")
                if depth <= 0 and j >= i:
                    break
            j += 1

        complexity = 1
        in_case = False
        for cur in body_lines[1:]:
            stripped = cur.strip()
            if stripped.startswith("#"):
                continue
            complexity += len(BASH_BRANCH_RE.findall(stripped))
            if re.search(r"\bcase\b", stripped):
                in_case = True
            elif re.search(r"\besac\b", stripped):
                in_case = False
            elif in_case and re.match(r"^[^#()]+\)", stripped):
                complexity += 1

        functions.append(
            {
                "file": rel,
                "name": fn_name,
                "line": line_no,
                "kind": "bash",
                "complexity": complexity,
            }
        )
        i = j + 1

    return functions, naming_violations


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Check naming consistency and cyclomatic complexity across image/ sources.",
    )
    parser.add_argument(
        "--max-complexity",
        type=positive_int,
        default=DEFAULT_MAX_COMPLEXITY,
        help=f"Maximum allowed cyclomatic complexity per function (default: {DEFAULT_MAX_COMPLEXITY}).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Emit structured JSON quality metrics.",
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
    image_dir = root / "image"
    if not image_dir.is_dir():
        raise RuntimeError(f"missing image directory: {image_dir}")

    files = []
    functions = []
    naming_violations = []

    for path in sorted(image_dir.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        if path.suffix == ".go":
            files.append(path.relative_to(root).as_posix())
            fns, bad = analyze_go_file(root, path)
            functions.extend(fns)
            naming_violations.extend(bad)
        elif path.suffix == ".sh":
            files.append(path.relative_to(root).as_posix())
            fns, bad = analyze_bash_file(root, path)
            functions.extend(fns)
            naming_violations.extend(bad)

    complexity_violations = [
        f"{fn['file']}:{fn['line']}: function {fn['name']!r} complexity "
        f"{fn['complexity']} exceeds limit {args.max_complexity}"
        for fn in functions
        if fn["complexity"] > args.max_complexity
    ]

    max_complexity = max((fn["complexity"] for fn in functions), default=0)
    avg_complexity = (
        round(sum(fn["complexity"] for fn in functions) / len(functions), 2)
        if functions
        else 0.0
    )

    report = {
        "files": files,
        "functions": functions,
        "max_complexity": max_complexity,
        "avg_complexity": avg_complexity,
        "max_allowed_complexity": args.max_complexity,
        "naming_violations": naming_violations,
        "complexity_violations": complexity_violations,
    }

    if args.as_json:
        print(json.dumps(report, indent=2))
    elif naming_violations or complexity_violations:
        for item in (*naming_violations, *complexity_violations):
            print(item, file=sys.stderr)
        print(
            f"image-quality check failed: {len(naming_violations)} naming, "
            f"{len(complexity_violations)} complexity violation(s)",
            file=sys.stderr,
        )
    else:
        print(
            f"image-quality check OK: {len(files)} file(s), {len(functions)} function(s), "
            f"max complexity {max_complexity}/{args.max_complexity}, avg {avg_complexity}"
        )

    return 1 if (naming_violations or complexity_violations) else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-image-quality: {error}", file=sys.stderr)
        sys.exit(1)
