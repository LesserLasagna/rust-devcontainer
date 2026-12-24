#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
pin_file=$root/tools/copier/Dockerfile
image=$(awk '$1 == "FROM" {print $2}' "$pin_file")
version=$(sed -n 's/^ARG COPIER_VERSION=//p' "$pin_file")
if ! [[ "$image" =~ @sha256:[0-9a-f]{64}$ && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'render smoke: expected a pinned Python image and Copier version in tools/copier/Dockerfile\n' >&2
  exit 1
fi

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/kit" "$scratch/deps"
# A filesystem snapshot tests this checkout instead of falling back to a kit tag.
cp -R -- "$root/copier.yml" "$root/template" "$scratch/kit/"
cp -R -- "$root/tests/sample-crate" "$scratch/project"
container=(--rm --read-only --cap-drop ALL --security-opt no-new-privileges
  --tmpfs '/tmp:rw,nosuid,nodev,noexec' --user "$(id -u):$(id -g)" --env HOME=/tmp)

# Install only binary wheels, in a container that cannot see the kit or project.
docker run "${container[@]}" --mount "type=bind,src=$scratch/deps,dst=/deps" \
  "$image" python -m pip --isolated install --disable-pip-version-check --no-cache-dir \
  --only-binary=:all: --target /deps "copier==$version"

docker run -i "${container[@]}" --pull=never --network none \
  --env PYTHONPATH=/deps --env PYTHONDONTWRITEBYTECODE=1 \
  --mount "type=bind,src=$scratch/deps,dst=/deps,readonly" \
  --mount "type=bind,src=$scratch/kit,dst=/kit,readonly" \
  --mount "type=bind,src=$scratch/project,dst=/project" \
  "$image" python - <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import yaml

subprocess.run(
    [sys.executable, "-m", "copier", "copy", "--defaults", "--skip-tasks",
     "--data", "project_name=Render Smoke", "/kit", "/project"],
    check=True,
)

project = Path("/project")


def require(condition, message):
    if not condition:
        sys.exit(f"render smoke: {message}")


def read(name):
    file = project / name
    require(file.is_file(), f"missing {name}")
    return file.read_text(encoding="utf-8")


gate = project / "scripts/gate"
require(gate.is_file() and os.access(gate, os.X_OK), "missing or non-executable scripts/gate")
answers = yaml.safe_load(read(".copier-answers.yml"))
require(answers["project_name"] == "Render Smoke", "project name was not saved in Copier answers")
devcontainer = json.loads("\n".join(
    line for line in read(".devcontainer/devcontainer.json").splitlines()
    if not line.lstrip().startswith("//")
))
require(devcontainer["dockerComposeFile"] == ["compose.yaml"] and devcontainer["service"] == "dev",
        "devcontainer does not reference the generated Compose dev service")
compose = yaml.safe_load(read(".devcontainer/compose.yaml"))
require(compose["name"] == "render-smoke", "Compose name did not render as render-smoke")
image = re.fullmatch(r"\$\{RDC_IMAGE:-([^@]+@sha256:[0-9a-f]{64})\}", compose["services"]["dev"]["image"])
require(image is not None, "Compose dev service does not default to a digest-pinned image")
pins = dict(line.split("=", 1) for line in read(".kit-image-digest").splitlines()
            if line and not line.startswith("#"))
require(image[1] == f"{pins['image']}@{pins['digest']}", "Compose image and .kit-image-digest disagree")
print("render smoke: Copier answers, devcontainer, pinned Compose image, and executable gate OK")
PY
