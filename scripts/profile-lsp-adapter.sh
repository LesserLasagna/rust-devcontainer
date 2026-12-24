#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out_dir=${1:-.reports/lsp-pprof}
mkdir -p "$out_dir"
out_abs=$(cd "$out_dir" && pwd)

# shellcheck source-path=SCRIPTDIR source=lsp-adapter-env.sh
. "$root/scripts/lsp-adapter-env.sh"

lsp_adapter_resolve_pins "$root"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/rdc-lsp-prof.XXXXXX")
trap 'chmod -R u+w -- "$scratch" 2>/dev/null || true; rm -rf -- "$scratch"' EXIT

lsp_adapter_prepare_workspace "$root" "$scratch"

docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
  --user "$(id -u):$(id -g)" --workdir /work \
  --tmpfs '/tmp:rw,nosuid,nodev,exec' \
  --env HOME=/tmp --env GOTOOLCHAIN=local --env GOPATH=/gomod --env GOCACHE=/gocache \
  --mount "type=bind,src=$scratch/src,dst=/work" \
  --mount "type=bind,src=$scratch/gomod,dst=/gomod,readonly" \
  --mount "type=bind,src=$scratch/gocache,dst=/gocache" \
  --mount "type=bind,src=$out_abs,dst=/out" \
  "$LSP_GO_IMAGE" bash -euo pipefail -c '
    go test -cpuprofile=/out/cpu.prof -memprofile=/out/mem.prof -count=20 ./internal/lsp \
      -run "TestConcurrentFramesStayAtomic|TestSavedChangesNotifyCheckOnSave"
    printf "\n=== CPU profile (top 15) ===\n"
    go tool pprof -top -nodecount=15 /out/cpu.prof
    printf "\n=== Memory profile (top 15) ===\n"
    go tool pprof -top -nodecount=15 /out/mem.prof
  '

printf 'profile-lsp-adapter: wrote %s/cpu.prof and %s/mem.prof\n' "$out_dir" "$out_dir"
