#!/usr/bin/env bash
# Automated contract-drift test for docs/contract.md:
#   1. Every public question key and _skip_if_exists path in copier.yml is documented.
#   2. Every RDC_* env var referenced in template/, image/, scripts/, and .factory/ is documented.
#   3. Every required analytics JSONL field emitted by scripts/lib/analytics.sh,
#      image/install-tools.sh, and image/rust-lsp/observability.go matches and is documented.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

python3 - "$root" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
contract_path = root / "docs" / "contract.md"
readme_path = root / "README.md"
copier_path = root / "copier.yml"

errors = []

if not contract_path.is_file():
    sys.exit("test-contract: docs/contract.md is missing")

contract = contract_path.read_text(encoding="utf-8")
readme = readme_path.read_text(encoding="utf-8")

if "docs/contract.md" not in readme:
    errors.append("README.md does not link to docs/contract.md")


def strip_quotes(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ('"', "'"):
        return value[1:-1]
    return value


# 1. Copier public question keys and _skip_if_exists preservation entries
copier_lines = copier_path.read_text(encoding="utf-8").splitlines()
copier_keys = []
skip_if_exists = []
i = 0
while i < len(copier_lines):
    line = copier_lines[i]
    if line == "_skip_if_exists:":
        i += 1
        while i < len(copier_lines) and (copier_lines[i].startswith("  -") or not copier_lines[i].strip()):
            stripped = copier_lines[i].strip()
            if stripped.startswith("- "):
                skip_if_exists.append(strip_quotes(stripped[2:]))
            i += 1
        continue
    m = re.match(r"^([a-z][a-z0-9_]*):\s*$", line)
    if m:
        copier_keys.append(m.group(1))
    i += 1

if not copier_keys:
    errors.append("copier.yml: failed to parse any public question keys")
if not skip_if_exists:
    errors.append("copier.yml: failed to parse any _skip_if_exists entries")

for key in copier_keys:
    if f"`{key}`" not in contract:
        errors.append(f"docs/contract.md: missing copier.yml question key `{key}`")

for entry in skip_if_exists:
    if f"`{entry}`" not in contract:
        errors.append(f"docs/contract.md: missing copier.yml _skip_if_exists entry `{entry}`")
for ci_var in ("GATE_COVERAGE_IGNORE_REGEX", "GATE_RUNS_ON"):
    if f"`{ci_var}`" not in contract:
        errors.append(f"docs/contract.md: missing CI configuration variable `{ci_var}`")

# 2. Exhaustive RDC_* environment variables across template/, image/, scripts/, and .factory/
rdc_re = re.compile(r"(?<![A-Za-z0-9_])RDC_[A-Z0-9_]*[A-Z0-9](?![A-Za-z0-9_])")
rdc_vars: dict[str, set[str]] = {}
for subdir in ("template", "image", "scripts", ".factory"):
    base = root / subdir
    if not base.is_dir():
        continue
    for path in sorted(base.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        rel = path.relative_to(root).as_posix()
        for match in rdc_re.findall(text):
            rdc_vars.setdefault(match, set()).add(rel)

if not rdc_vars:
    errors.append("failed to discover any RDC_* environment variables")

for var in sorted(rdc_vars):
    if f"`{var}`" not in contract:
        refs = ", ".join(sorted(rdc_vars[var]))
        errors.append(f"docs/contract.md: missing RDC_* variable `{var}` (referenced in {refs})")

# 3. Analytics JSONL schema consistency across all three emitters and docs/contract.md
expected_fields = {"timestamp", "component", "event", "trace_id", "properties"}

analytics_sh = (root / "scripts" / "lib" / "analytics.sh").read_text(encoding="utf-8")
m_sh = re.search(r"printf\s+'(\{[^']+\})\\n'", analytics_sh)
if not m_sh:
    errors.append("scripts/lib/analytics.sh: could not locate analytics JSONL printf template")
else:
    sh_fields = set(re.findall(r'"([a-z_]+)":', m_sh.group(1)))
    if sh_fields != expected_fields:
        errors.append(
            f"scripts/lib/analytics.sh: emitted fields {sorted(sh_fields)} != {sorted(expected_fields)}"
        )

install_tools_sh = (root / "image" / "install-tools.sh").read_text(encoding="utf-8")
m_img = re.search(
    r"track_image_event\(\)\s*\{.*?printf\s+'(\{[^']+\})\\n'",
    install_tools_sh,
    re.S,
)
if not m_img:
    errors.append("image/install-tools.sh: could not locate track_image_event JSONL printf template")
else:
    # Match top-level keys only (exclude nested "detail" inside "properties")
    img_template = re.sub(r'"properties":\{[^}]*\}', '"properties":{}', m_img.group(1))
    img_fields = set(re.findall(r'"([a-z_]+)":', img_template))
    if img_fields != expected_fields:
        errors.append(
            f"image/install-tools.sh: emitted fields {sorted(img_fields)} != {sorted(expected_fields)}"
        )

obs_go = (root / "image" / "rust-lsp" / "observability.go").read_text(encoding="utf-8")
m_go = re.search(r"type\s+lspAnalyticsEvent\s+struct\s*\{(.*?)\}", obs_go, re.S)
if not m_go:
    errors.append("image/rust-lsp/observability.go: could not locate lspAnalyticsEvent struct")
else:
    go_fields = set(re.findall(r'`json:"([a-z_]+)"`', m_go.group(1)))
    if go_fields != expected_fields:
        errors.append(
            f"image/rust-lsp/observability.go: struct fields {sorted(go_fields)} != {sorted(expected_fields)}"
        )

for field in sorted(expected_fields):
    if f"`{field}`" not in contract:
        errors.append(f"docs/contract.md: missing required analytics JSONL field `{field}`")

if errors:
    for err in errors:
        print(f"test-contract: {err}", file=sys.stderr)
    sys.exit(1)

print(
    f"PASS: contract drift check OK ({len(copier_keys)} copier keys, "
    f"{len(skip_if_exists)} _skip_if_exists entries, "
    f"{len(rdc_vars)} RDC_* vars, {len(expected_fields)} analytics JSONL fields)"
)
PY
