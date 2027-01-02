#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
pin_file=$root/tools/copier/Dockerfile
req_file=$root/tools/copier/requirements.txt
image=$(awk '$1 == "FROM" {print $2}' "$pin_file")
version=$(sed -n 's/^ARG COPIER_VERSION=//p' "$pin_file")
if ! [[ "$image" =~ @sha256:[0-9a-f]{64}$ && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'render smoke: expected a pinned Python image and Copier version in tools/copier/Dockerfile\n' >&2
  exit 1
fi
if [[ ! -f "$req_file" ]]; then
  printf 'render smoke: missing hash-pinned requirements file: %s\n' "$req_file" >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  req_sha=$(sha256sum "$req_file" | awk '{print $1}')
elif command -v shasum >/dev/null 2>&1; then
  req_sha=$(shasum -a 256 "$req_file" | awk '{print $1}')
else
  printf 'render smoke: neither sha256sum nor shasum is installed\n' >&2
  exit 1
fi
if ! [[ "$req_sha" =~ ^[0-9a-f]{64}$ ]]; then
  printf 'render smoke: failed to compute SHA-256 for %s\n' "$req_file" >&2
  exit 1
fi

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir -p "$scratch/kit" "$scratch/deps" "$scratch/projects"
# A filesystem snapshot tests this checkout instead of falling back to a kit tag.
cp -R -- "$root/copier.yml" "$root/template" "$scratch/kit/"
for variant in default nolsp firewall; do
  cp -R -- "$root/tests/sample-crate" "$scratch/projects/$variant"
done
container=(--rm --read-only --cap-drop ALL --security-opt no-new-privileges
  --tmpfs '/tmp:rw,nosuid,nodev,noexec' --user "$(id -u):$(id -g)" --env HOME=/tmp)

deps_dir=$scratch/deps
cache_stamp="$image|$version|$req_sha"
if [[ -n "${COPIER_DEPS_CACHE_DIR:-}" ]]; then
  mkdir -p -- "$COPIER_DEPS_CACHE_DIR"
  deps_dir=$(cd -- "$COPIER_DEPS_CACHE_DIR" && pwd)
fi

if [[ ! -f "$deps_dir/.copier-cache-stamp" ]] \
  || [[ "$(cat "$deps_dir/.copier-cache-stamp" 2>/dev/null || true)" != "$cache_stamp" ]]; then
  if [[ ! -f "$deps_dir/.copier-cache-stamp" ]] \
    && [[ -n "$(find "$deps_dir" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    printf 'render smoke: refusing to wipe non-empty COPIER_DEPS_CACHE_DIR without .copier-cache-stamp: %s\n' \
      "$deps_dir" >&2
    exit 1
  fi
  find "$deps_dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  # Install only hash-verified binary wheels, in a container that cannot see the kit or project.
  docker run "${container[@]}" \
    --mount "type=bind,src=$deps_dir,dst=/deps" \
    --mount "type=bind,src=$req_file,dst=/requirements.txt,readonly" \
    "$image" python -m pip --isolated install --disable-pip-version-check --no-cache-dir \
    --require-hashes --only-binary=:all: --target /deps -r /requirements.txt
  printf '%s\n' "$cache_stamp" > "$deps_dir/.copier-cache-stamp"
elif ! docker image inspect "$image" >/dev/null 2>&1; then
  # Warm wheel cache skipped the install container; pull the digest-pinned base image before --pull=never.
  docker pull -q "$image" >/dev/null
fi

docker run -i "${container[@]}" --pull=never --network none \
  --env PYTHONPATH=/deps --env PYTHONDONTWRITEBYTECODE=1 \
  --mount "type=bind,src=$deps_dir,dst=/deps,readonly" \
  --mount "type=bind,src=$scratch/kit,dst=/kit,readonly" \
  --mount "type=bind,src=$scratch/projects,dst=/projects" \
  "$image" python - <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import yaml

VARIANTS = (
    ("default", "Render Default", "render-default", [], True, False),
    ("nolsp", "Render NoLSP", "render-nolsp", ["--data", "with_lsp=false"], False, False),
    ("firewall", "Render Firewall", "render-firewall", ["--data", "with_firewall=true"], True, True),
)
JINJA_RE = re.compile(r"\{\{|\{%")
JINJA_SKIP = {"justfile", ".github/workflows/gate.yml"}


def require(condition, variant, message):
    if not condition:
        sys.exit(f"render smoke ({variant}): {message}")


def read(project, variant, name):
    file = project / name
    require(file.is_file(), variant, f"missing {name}")
    return file.read_text(encoding="utf-8")


for variant, project_name, slug, extra_args, with_lsp, with_firewall in VARIANTS:
    project = Path("/projects") / variant
    subprocess.run(
        [
            sys.executable, "-m", "copier", "copy", "--defaults", "--skip-tasks",
            "--data", f"project_name={project_name}", *extra_args, "/kit", str(project),
        ],
        check=True,
    )

    gate = project / "scripts/gate"
    require(gate.is_file() and os.access(gate, os.X_OK), variant, "missing or non-executable scripts/gate")

    answers = yaml.safe_load(read(project, variant, ".copier-answers.yml"))
    require(answers["project_name"] == project_name, variant, "project name was not saved in Copier answers")

    devcontainer = json.loads("\n".join(
        line for line in read(project, variant, ".devcontainer/devcontainer.json").splitlines()
        if not line.lstrip().startswith("//")
    ))
    require(
        devcontainer["name"] == slug
        and devcontainer["dockerComposeFile"] == ["compose.yaml"]
        and devcontainer["service"] == "dev",
        variant,
        "devcontainer does not reference the generated Compose dev service",
    )

    compose_text = read(project, variant, ".devcontainer/compose.yaml")
    compose = yaml.safe_load(compose_text)
    require(compose["name"] == slug, variant, f"Compose name did not render as {slug}")
    image_match = re.fullmatch(
        r"\$\{RDC_IMAGE:-([^@]+@sha256:[0-9a-f]{64})\}",
        compose["services"]["dev"]["image"],
    )
    require(image_match is not None, variant, "Compose dev service does not default to a digest-pinned image")
    pins = dict(
        line.split("=", 1) for line in read(project, variant, ".kit-image-digest").splitlines()
        if line and not line.startswith("#")
    )
    require(
        image_match[1] == f"{pins['image']}@{pins['digest']}",
        variant,
        "Compose image and .kit-image-digest disagree",
    )

    leftover = []
    for path in sorted(project.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        rel = path.relative_to(project).as_posix()
        if rel in JINJA_SKIP:
            continue
        if JINJA_RE.search(path.read_text(encoding="utf-8", errors="replace")):
            leftover.append(rel)
    require(not leftover, variant, f"leftover Jinja markers in: {', '.join(leftover[:5])}")

    agents_text = read(project, variant, "AGENTS.md")
    agents_line_count = len(agents_text.splitlines())
    require(agents_line_count <= 100, variant,
            f"rendered AGENTS.md is {agents_line_count} lines; budget is 100")
    require((project / "CODING_STANDARDS.md").is_file(), variant, "missing CODING_STANDARDS.md")
    require("CODING_STANDARDS.md" in agents_text, variant,
            "AGENTS.md should point PR review at CODING_STANDARDS.md")
    if with_lsp:
        require((project / ".mcp.json").is_file(), variant, "missing .mcp.json")
        require((project / "scripts/rust-lsp").is_file(), variant, "missing scripts/rust-lsp")
    else:
        require(not (project / ".mcp.json").exists(), variant, ".mcp.json present with with_lsp=false")
        require(not (project / "scripts/rust-lsp").exists(), variant, "scripts/rust-lsp present with with_lsp=false")
        require("rust-lsp" not in compose_text, variant, "rust-lsp present in compose.yaml with with_lsp=false")
        require("Code intelligence" not in agents_text, variant, "Code intelligence present in AGENTS.md with with_lsp=false")

    fw_compose = project / ".devcontainer/compose.firewall.yaml"
    fw_dir = project / ".devcontainer/firewall"
    if with_firewall:
        require(fw_compose.is_file(), variant, "missing .devcontainer/compose.firewall.yaml")
        require((fw_dir / "Dockerfile").is_file(), variant, "missing .devcontainer/firewall/Dockerfile")
        init_fw = fw_dir / "init-firewall.sh"
        require(init_fw.is_file() and os.access(init_fw, os.X_OK), variant, "missing or non-executable init-firewall.sh")
    else:
        require(not fw_compose.exists(), variant, "compose.firewall.yaml present with with_firewall=false")
        require(not fw_dir.exists(), variant, "firewall directory present with with_firewall=false")

print("render smoke: all 3 Copier variants (default, nolsp, firewall) rendered and verified OK")
PY

for variant in default nolsp firewall; do
  docker compose -f "$scratch/projects/$variant/.devcontainer/compose.yaml" config -q
done
docker compose \
  -f "$scratch/projects/firewall/.devcontainer/compose.yaml" \
  -f "$scratch/projects/firewall/.devcontainer/compose.firewall.yaml" \
  config -q
docker compose \
  -f "$scratch/projects/default/.devcontainer/compose.yaml" \
  -f "$scratch/projects/default/.devcontainer/compose.debug.yaml" \
  config -q
printf 'render smoke: Compose configs (default, nolsp, firewall, debug) valid OK\n'
