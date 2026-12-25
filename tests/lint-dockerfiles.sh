#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

# Use the same upstream image as the toolchain build without building the toolchain.
image=$(awk '$1 == "FROM" && $3 == "AS" && $4 == "hadolint" {print $2}' "$root/image/Dockerfile")
if ! [[ "$image" =~ ^hadolint/hadolint:v?[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]]; then
  printf 'dockerfile lint: expected the digest-pinned hadolint image in image/Dockerfile\n' >&2
  exit 1
fi

firewall_dockerfile='template/.devcontainer/{% if with_firewall %}firewall{% endif %}/Dockerfile'

exec docker run --rm --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges --user "$(id -u):$(id -g)" --workdir /repo \
  --mount "type=bind,src=$root/template/.hadolint.yaml,dst=/repo/template/.hadolint.yaml,readonly" \
  --mount "type=bind,src=$root/.devcontainer/Dockerfile,dst=/repo/.devcontainer/Dockerfile,readonly" \
  --mount "type=bind,src=$root/image/Dockerfile,dst=/repo/image/Dockerfile,readonly" \
  --mount "type=bind,src=$root/tools/copier/Dockerfile,dst=/repo/tools/copier/Dockerfile,readonly" \
  --mount "type=bind,src=$root/$firewall_dockerfile,dst=/repo/$firewall_dockerfile,readonly" \
  "$image" hadolint --config /repo/template/.hadolint.yaml \
  /repo/.devcontainer/Dockerfile /repo/image/Dockerfile /repo/tools/copier/Dockerfile \
  "/repo/$firewall_dockerfile"
