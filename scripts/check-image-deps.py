"""Verify image/Dockerfile, image/tools.lock, image/install-tools.sh, and Copier/Rust pin parity."""

import argparse
from pathlib import Path
import re
import sys

from _git_checks import parse_rust_pins, repo_root


FROM_STAGE_RE = re.compile(
    r"^FROM\s+(?:--platform=\S+\s+)?\S+(?:\s+AS\s+([A-Za-z0-9_.-]+))?\s*$", re.I
)
COPY_FROM_RE = re.compile(r"^COPY\s+.*--from=([A-Za-z0-9_.-]+)\b", re.I)
MUTANTS_ARG_RE = re.compile(r"^ARG\s+CARGO_MUTANTS_VERSION=([0-9]+\.[0-9]+\.[0-9]+[^\s'\"]*)\s*$")
LOCK_VAR_RE = re.compile(r"^([A-Z][A-Z0-9_]*)=(.+)$")
LOCK_SHA_RE = re.compile(r"^([A-Z][A-Z0-9_]*)_SHA256(?:_([A-Z0-9_]+))?$")
HEX_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
REQUIRED_TOOL_ARCHES = ("AMD64", "ARM64")
DIGEST_IMAGE_RE = re.compile(r"^[^\s'\"]+@sha256:[0-9a-f]{64}$")
COPIER_FROM_RE = re.compile(r"^FROM\s+(?:--platform=\S+\s+)?(\S+)(?:\s+AS\s+\S+)?\s*$", re.I)
COPIER_ARG_RE = re.compile(r"^ARG\s+COPIER_VERSION=([0-9]+\.[0-9]+\.[0-9]+[^\s'\"]*)\s*$")
REQ_PIN_RE = re.compile(r"^([A-Za-z0-9_.-]+)==([^\s\\]+)(.*)$")
REQ_HASH_RE = re.compile(r"--hash=sha256:([0-9a-f]{64})\b")
PIP_INSTALL_RE = re.compile(r"\bpip(?:3)?\s+install\b([^&;|]*)")
# Platform-specific packages with compiled/arch-specific wheels must carry
# distinct hashes for both linux/amd64 and linux/arm64.
MULTIARCH_COPIER_PACKAGES = frozenset({"markupsafe", "pydantic-core", "pyyaml", "wcwidth"})
KIT_PYTHON_IMAGE_RE = re.compile(r"^python_image=['\"]?([^\s'\"]+)['\"]?\s*$")
KIT_COPIER_VERSION_RE = re.compile(r"^copier_version=['\"]?([0-9]+\.[0-9]+\.[0-9]+[^\s'\"]*)['\"]?\s*$")
KIT_INLINE_COPIER_RE = re.compile(r"\bcopier==([0-9]+\.[0-9]+\.[0-9]+[^\s'\"]*)")
KIT_VAR_COPIER_RE = re.compile(r"\bcopier==\$(?:\{copier_version\}|copier_version\b)")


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
    seen = {}
    values = {}
    versions = set()
    sha_by_tool = {}
    violations = []

    for line_no, raw in enumerate(lock_path.read_text(encoding="utf-8").splitlines(), 1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        match = LOCK_VAR_RE.match(stripped)
        if not match:
            continue
        var, value = match.group(1), match.group(2).strip()
        if var in seen:
            violations.append(
                f"image/tools.lock:{line_no}: duplicate variable {var!r} "
                f"(already defined at line {seen[var]})"
            )
            continue
        seen[var] = line_no
        values[var] = value
        defined.append((line_no, var))

        if var.endswith("_VERSION"):
            versions.add(var[: -len("_VERSION")])
            continue

        sha_match = LOCK_SHA_RE.match(var)
        if sha_match:
            tool_key, arch = sha_match.group(1), sha_match.group(2)
            if not HEX_SHA256_RE.match(value):
                violations.append(
                    f"image/tools.lock:{line_no}: variable {var!r} must be a 64-character lowercase hex SHA-256"
                )
            if arch is None:
                violations.append(
                    f"image/tools.lock:{line_no}: variable {var!r} must be architecture-qualified "
                    f"({tool_key}_SHA256_AMD64 and {tool_key}_SHA256_ARM64)"
                )
            else:
                sha_by_tool.setdefault(tool_key, {})[arch] = line_no

    for line_no, var in defined:
        ref_re = re.compile(rf"\$(?:\{{{re.escape(var)}\}}|{re.escape(var)}\b)")
        if not ref_re.search(consumers_text):
            violations.append(
                f"image/tools.lock:{line_no}: variable {var!r} is not referenced in "
                "image/install-tools.sh or image/Dockerfile"
            )

    for tool_key, arch_lines in sorted(sha_by_tool.items()):
        first_line = min(arch_lines.values())
        if tool_key not in versions:
            violations.append(
                f"image/tools.lock:{first_line}: missing {tool_key}_VERSION for pinned SHA-256 checksum(s)"
            )
        for req_arch in REQUIRED_TOOL_ARCHES:
            if req_arch not in arch_lines:
                violations.append(
                    f"image/tools.lock:{first_line}: missing {tool_key}_SHA256_{req_arch} "
                    f"(multi-arch tools.lock requires both AMD64 and ARM64 checksums)"
                )

    return len(defined), values, violations


def check_cargo_mutants_parity(logical_lines, lock_values):
    """Verify ARG CARGO_MUTANTS_VERSION in image/Dockerfile matches image/tools.lock."""
    lock_ver = lock_values.get("CARGO_MUTANTS_VERSION")
    if not lock_ver:
        return ["image/tools.lock: missing CARGO_MUTANTS_VERSION"]

    dockerfile_ver = None
    for _, stmt in logical_lines:
        match = MUTANTS_ARG_RE.match(stmt)
        if match:
            dockerfile_ver = match.group(1)
            break

    if not dockerfile_ver:
        return [
            "image/Dockerfile: missing ARG CARGO_MUTANTS_VERSION=<semver> in mutants stage"
        ]
    if dockerfile_ver != lock_ver:
        return [
            f"image/Dockerfile: ARG CARGO_MUTANTS_VERSION ({dockerfile_ver}) does not match "
            f"image/tools.lock CARGO_MUTANTS_VERSION ({lock_ver})"
        ]
    return []


def check_copier_requirements(copier_dockerfile_text, requirements_path, copier_version):
    """Verify tools/copier/requirements.txt hash-pins copier==<COPIER_VERSION> and all deps."""
    violations = []
    pip_cmds = []
    for _, stmt in logical_dockerfile_lines(copier_dockerfile_text):
        if not stmt.upper().startswith("RUN "):
            continue
        for match in PIP_INSTALL_RE.finditer(stmt):
            pip_cmds.append(match.group(1).split())

    if not pip_cmds:
        violations.append("tools/copier/Dockerfile: missing RUN pip install invocation")
    else:
        for tokens in pip_cmds:
            if "--require-hashes" not in tokens:
                violations.append(
                    "tools/copier/Dockerfile: pip install must enforce --require-hashes"
                )
            if "--only-binary=:all:" not in tokens:
                violations.append(
                    "tools/copier/Dockerfile: pip install must enforce --only-binary=:all:"
                )
            if "-r" not in tokens and "--requirement" not in tokens:
                violations.append(
                    "tools/copier/Dockerfile: pip install must install from a requirements file (-r)"
                )

    if not requirements_path.is_file():
        violations.append("tools/copier/requirements.txt: missing hash-pinned lockfile")
        return violations

    req_copier_version = None
    entries = logical_dockerfile_lines(requirements_path.read_text(encoding="utf-8"))
    if not entries:
        violations.append("tools/copier/requirements.txt: lockfile is empty")
        return violations

    for line_no, stmt in entries:
        pin_match = REQ_PIN_RE.match(stmt)
        if not pin_match:
            violations.append(
                f"tools/copier/requirements.txt:{line_no}: expected exact pin <pkg>==<version>"
            )
            continue
        pkg, ver, rest = pin_match.group(1), pin_match.group(2), pin_match.group(3)
        hashes = REQ_HASH_RE.findall(rest)
        unique_hashes = set(hashes)
        if not unique_hashes:
            violations.append(
                f"tools/copier/requirements.txt:{line_no}: package {pkg}=={ver} is missing --hash=sha256:..."
            )
        elif len(unique_hashes) != len(hashes):
            violations.append(
                f"tools/copier/requirements.txt:{line_no}: package {pkg}=={ver} has duplicate --hash entries"
            )
        pkg_norm = pkg.lower().replace("_", "-")
        if pkg_norm in MULTIARCH_COPIER_PACKAGES and len(unique_hashes) < 2:
            violations.append(
                f"tools/copier/requirements.txt:{line_no}: platform-specific package {pkg}=={ver} "
                "must pin distinct wheel hashes for both linux/amd64 and linux/arm64"
            )
        if pkg_norm == "copier":
            req_copier_version = ver

    if not req_copier_version:
        violations.append("tools/copier/requirements.txt: missing copier==<semver> entry")
    elif copier_version and req_copier_version != copier_version:
        violations.append(
            f"tools/copier/requirements.txt: copier=={req_copier_version} does not match "
            f"tools/copier/Dockerfile ARG COPIER_VERSION ({copier_version})"
        )
    return violations


def check_copier_pin_parity(copier_dockerfile_path, kit_status_path, requirements_path=None):
    """Verify template/scripts/kit-status and requirements.txt match tools/copier/Dockerfile pins."""
    violations = []

    copier_dockerfile_text = copier_dockerfile_path.read_text(encoding="utf-8")
    copier_image = None
    copier_version = None
    for _, stmt in logical_dockerfile_lines(copier_dockerfile_text):
        if copier_image is None:
            from_match = COPIER_FROM_RE.match(stmt)
            if from_match:
                copier_image = from_match.group(1)
                continue
        if copier_version is None:
            arg_match = COPIER_ARG_RE.match(stmt)
            if arg_match:
                copier_version = arg_match.group(1)

    if not copier_image or not DIGEST_IMAGE_RE.match(copier_image):
        violations.append(
            "tools/copier/Dockerfile: missing digest-pinned FROM image (@sha256:...)"
        )
    if not copier_version:
        violations.append(
            "tools/copier/Dockerfile: missing ARG COPIER_VERSION=<semver>"
        )

    kit_text = kit_status_path.read_text(encoding="utf-8")
    kit_image = None
    kit_version = None
    for raw in kit_text.splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if kit_image is None:
            img_match = KIT_PYTHON_IMAGE_RE.match(stripped)
            if img_match:
                kit_image = img_match.group(1)
                continue
        if kit_version is None:
            ver_match = KIT_COPIER_VERSION_RE.match(stripped)
            if ver_match and KIT_VAR_COPIER_RE.search(kit_text):
                kit_version = ver_match.group(1)
    if kit_version is None:
        inline_match = KIT_INLINE_COPIER_RE.search(kit_text)
        if inline_match:
            kit_version = inline_match.group(1)

    if not kit_image or not DIGEST_IMAGE_RE.match(kit_image):
        violations.append(
            "template/scripts/kit-status: missing digest-pinned python_image (@sha256:...)"
        )
    if not kit_version:
        violations.append(
            "template/scripts/kit-status: missing copier==<semver> version pin"
        )

    if copier_image and kit_image and copier_image != kit_image:
        violations.append(
            f"template/scripts/kit-status: python_image ({kit_image}) does not match "
            f"tools/copier/Dockerfile FROM ({copier_image})"
        )
    if copier_version and kit_version and copier_version != kit_version:
        violations.append(
            f"template/scripts/kit-status: copier version ({kit_version}) does not match "
            f"tools/copier/Dockerfile ARG COPIER_VERSION ({copier_version})"
        )

    if requirements_path is not None:
        violations.extend(
            check_copier_requirements(copier_dockerfile_text, requirements_path, copier_version)
        )

    return copier_version, violations


def check_rust_pin_parity(root):
    """Verify all four tracked Rust toolchain version pins match."""
    aligned, pins = parse_rust_pins(root)
    if aligned:
        return next(iter(pins.values())), []

    summary = ", ".join(f"{loc}={ver}" for loc, ver in pins.items())
    missing = [loc for loc, ver in pins.items() if ver == "MISSING"]
    if missing:
        detail = f"missing: {', '.join(missing)}"
        return None, [f"Rust pin parity failed ({detail}): {summary}"]
    return None, [f"Rust pin parity mismatch: {summary}"]


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description=(
            "Check image/Dockerfile stages, image/tools.lock variables, apt-get packages, "
            "Copier pin parity, and 4-way Rust toolchain pin parity."
        ),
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
    copier_dockerfile_path = root / "tools" / "copier" / "Dockerfile"
    copier_requirements_path = root / "tools" / "copier" / "requirements.txt"
    kit_status_path = root / "template" / "scripts" / "kit-status"

    dockerfile_text = dockerfile_path.read_text(encoding="utf-8")
    install_tools_text = install_tools_path.read_text(encoding="utf-8")
    logical_lines = logical_dockerfile_lines(dockerfile_text)

    stage_count, stage_violations = check_dockerfile_stages(logical_lines)
    pkg_count, pkg_violations = check_apt_packages(logical_lines)
    var_count, lock_values, var_violations = check_tools_lock(
        tools_lock_path,
        dockerfile_text + "\n" + install_tools_text,
    )
    mutants_violations = check_cargo_mutants_parity(logical_lines, lock_values)
    copier_version, copier_violations = check_copier_pin_parity(
        copier_dockerfile_path,
        kit_status_path,
        copier_requirements_path,
    )
    rust_version, rust_violations = check_rust_pin_parity(root)

    violations = [
        *stage_violations,
        *var_violations,
        *mutants_violations,
        *pkg_violations,
        *copier_violations,
        *rust_violations,
    ]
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
        f"Copier pin parity OK (copier=={copier_version}), "
        f"Rust pin parity OK ({rust_version}), 0 unused or duplicate"
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError) as error:
        print(f"check-image-deps: {error}", file=sys.stderr)
        sys.exit(1)
