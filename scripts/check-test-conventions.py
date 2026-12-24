"""Verify test file and test function naming conventions across . and image/."""

import argparse
import os
from pathlib import Path
import re
import sys

from _git_checks import repo_root


SHELL_TEST_RE = re.compile(r"^[a-z][a-z0-9-]*\.sh$")
RUST_SNAKE_RE = re.compile(r"^[a-z][a-z0-9_]*$")
RUST_TEST_ATTR_RE = re.compile(r"^\s*#\[\s*(?:[\w:]+::)?test\b")
RUST_ATTR_RE = re.compile(r"^\s*#\[")
RUST_FN_RE = re.compile(
    r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)\b"
)
GO_TEST_FILE_RE = re.compile(r"^[a-z][a-z0-9_]*_test\.go$")
GO_TEST_FN_RE = re.compile(
    r"^\s*func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\([^)]*\*testing\.T\b"
)
GO_TEST_NAME_RE = re.compile(r"^Test[A-Z][A-Za-z0-9_]*$")


def check_shell_tests(root):
    tests_dir = root / "tests"
    violations = []
    count = 0
    if not tests_dir.is_dir():
        return count, violations
    for entry in sorted(tests_dir.iterdir()):
        if entry.is_symlink() or not entry.is_file():
            continue
        count += 1
        rel = entry.relative_to(root).as_posix()
        if not SHELL_TEST_RE.match(entry.name):
            violations.append(
                f"{rel}: test script under tests/ must match ^[a-z][a-z0-9-]*\\.sh$"
            )
        if not os.access(entry, os.X_OK):
            violations.append(f"{rel}: test script under tests/ must be executable (0755)")
    return count, violations


def check_rust_tests(root):
    crate_dir = root / "tests" / "sample-crate"
    violations = []
    count = 0
    if not crate_dir.is_dir():
        return count, violations
    for path in sorted(crate_dir.rglob("*.rs")):
        if path.is_symlink() or not path.is_file():
            continue
        rel = path.relative_to(root).as_posix()
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        expecting_fn = False
        for line_no, line in enumerate(lines, 1):
            if RUST_TEST_ATTR_RE.match(line):
                expecting_fn = True
                continue
            if not expecting_fn:
                continue
            stripped = line.strip()
            if not stripped or stripped.startswith("//") or RUST_ATTR_RE.match(line):
                continue
            fn_match = RUST_FN_RE.match(line)
            if fn_match:
                count += 1
                fn_name = fn_match.group(1)
                if not RUST_SNAKE_RE.match(fn_name):
                    violations.append(
                        f"{rel}:{line_no}: Rust #[test] function {fn_name!r} "
                        "must use snake_case"
                    )
            expecting_fn = False
    return count, violations


def check_go_tests(root):
    image_dir = root / "image"
    violations = []
    file_count = 0
    fn_count = 0
    if not image_dir.is_dir():
        return file_count, fn_count, violations
    for path in sorted(image_dir.rglob("*.go")):
        if path.is_symlink() or not path.is_file():
            continue
        rel = path.relative_to(root).as_posix()
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        test_fns = []
        for line_no, line in enumerate(lines, 1):
            fn_match = GO_TEST_FN_RE.match(line)
            if fn_match:
                test_fns.append((line_no, fn_match.group(1)))

        looks_like_test_file = (
            path.name.endswith("_test.go")
            or "test" in path.stem.lower()
            or bool(test_fns)
        )
        if not looks_like_test_file:
            continue
        file_count += 1
        if not GO_TEST_FILE_RE.match(path.name):
            violations.append(
                f"{rel}: Go test file under image/ must match ^[a-z][a-z0-9_]*_test\\.go$"
            )
        for line_no, fn_name in test_fns:
            fn_count += 1
            if not GO_TEST_NAME_RE.match(fn_name):
                violations.append(
                    f"{rel}:{line_no}: Go test function {fn_name!r} "
                    "must match ^Test[A-Z][A-Za-z0-9_]*$"
                )
    return file_count, fn_count, violations


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Enforce test naming conventions across . and image/.",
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

    sh_count, sh_violations = check_shell_tests(root)
    rs_count, rs_violations = check_rust_tests(root)
    go_file_count, go_fn_count, go_violations = check_go_tests(root)

    violations = [*sh_violations, *rs_violations, *go_violations]
    if violations:
        for item in violations:
            print(item, file=sys.stderr)
        print(
            f"test-conventions check failed: {len(violations)} violation(s)",
            file=sys.stderr,
        )
        return 1

    print(
        f"test-conventions check OK: . ({sh_count} shell test(s), "
        f"{rs_count} Rust test(s)), image/ ({go_file_count} Go test file(s), "
        f"{go_fn_count} Go test(s))"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-test-conventions: {error}", file=sys.stderr)
        sys.exit(1)
