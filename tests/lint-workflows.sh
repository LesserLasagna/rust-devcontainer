#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

shopt -s nullglob dotglob
workflows=()
for directory in .github/workflows template/.github/workflows; do
  before=${#workflows[@]}
  for file in "$root/$directory/"*.{yml,yaml}; do
    [[ -f "$file" && ! -L "$file" ]] || continue
    workflows+=("${file#"$root/"}")
  done
  if (( ${#workflows[@]} == before )); then
    printf 'workflow lint: no .yml or .yaml workflows in %s\n' "$directory" >&2
    exit 1
  fi
done

# Use the same upstream image as the toolchain build without building the toolchain.
image=$(awk '$1 == "FROM" && $3 == "AS" && $4 == "actionlint" {print $2}' "$root/image/Dockerfile")
if ! [[ "$image" =~ ^rhysd/actionlint:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]]; then
  printf 'workflow lint: expected the digest-pinned actionlint image in image/Dockerfile\n' >&2
  exit 1
fi

exec docker run --rm --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges --user "$(id -u):$(id -g)" --workdir /repo \
  --mount "type=bind,src=$root/.github/workflows,dst=/repo/.github/workflows,readonly" \
  --mount "type=bind,src=$root/template/.github/workflows,dst=/repo/template/.github/workflows,readonly" \
  "$image" -color=false "${workflows[@]}"
