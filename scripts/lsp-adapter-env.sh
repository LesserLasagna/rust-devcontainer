# shellcheck shell=bash
# Shared helpers for running tests or profiles against the patched Go LSP
# adapter in the exact digest-pinned golang image declared in image/Dockerfile.

lsp_adapter_resolve_pins() {
  local root=$1
  local dockerfile=$root/image/Dockerfile

  LSP_GO_IMAGE=$(awk '$1 == "FROM" && $(NF-1) == "AS" && $NF == "lsp-adapter" {print $(NF-2)}' "$dockerfile")
  if ! [[ "$LSP_GO_IMAGE" =~ ^golang:[0-9]+\.[0-9]+(\.[0-9]+)?-bookworm@sha256:[0-9a-f]{64}$ ]]; then
    printf 'lsp-adapter: expected digest-pinned golang image in image/Dockerfile\n' >&2
    return 1
  fi

  LSP_MOD_REF=$(awk '/go mod download/ {for (i = 1; i <= NF; i++) if ($i ~ /^github\.com\/isaacphi\/mcp-language-server@/) {print $i; exit}}' "$dockerfile")
  if ! [[ "$LSP_MOD_REF" =~ ^github\.com/isaacphi/mcp-language-server@[0-9a-f]{40}$ ]]; then
    printf 'lsp-adapter: expected commit-pinned mcp-language-server download in image/Dockerfile\n' >&2
    return 1
  fi
}

lsp_adapter_resolve_cache_dirs() {
  local scratch=$1
  if [[ -n "${GOMODCACHE:-}" ]]; then
    LSP_GOMODCACHE=$GOMODCACHE
  else
    LSP_GOMODCACHE=$scratch/gomod/pkg/mod
  fi
  if [[ -n "${GOCACHE:-}" ]]; then
    LSP_GOCACHE=$GOCACHE
  else
    LSP_GOCACHE=$scratch/gocache
  fi
  mkdir -p "$LSP_GOMODCACHE" "$LSP_GOCACHE"
}

lsp_adapter_patch_snippet() {
  cat <<'PATCH_EOF'
git apply --unidiff-zero --check /patch/compatibility.patch
git apply --unidiff-zero /patch/compatibility.patch
cp /patch/observability.go internal/lsp/rdc_observability.go
cp /patch/transport_test.go internal/lsp/rdc_transport_test.go
unformatted=$(gofmt -l internal/lsp/rdc_observability.go internal/lsp/rdc_transport_test.go)
if [[ -n "$unformatted" ]]; then
  printf "lsp-adapter: unformatted Go file(s) in image/rust-lsp/: %s\n" "$unformatted" >&2
  exit 1
fi
gofmt -w tools.go main.go internal/lsp/transport.go internal/lsp/client.go
remaining=$(gofmt -l tools.go main.go internal/lsp/transport.go internal/lsp/client.go internal/lsp/rdc_observability.go internal/lsp/rdc_transport_test.go)
if [[ -n "$remaining" ]]; then
  printf "lsp-adapter: unformatted Go files after gofmt: %s\n" "$remaining" >&2
  exit 1
fi
PATCH_EOF
}

lsp_adapter_fetch_source() {
  local scratch=$1 gomodcache=$2 gocache=$3
  mkdir -p "$scratch/src" "$gomodcache" "$gocache"

  # Single networked container: download commit-pinned module with checksum DB
  # verification, unpack to /work, and prefetch transitive go.mod dependencies.
  docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user "$(id -u):$(id -g)" \
    --tmpfs '/tmp:rw,nosuid,nodev,exec' \
    --env HOME=/tmp --env GOTOOLCHAIN=local --env GOPATH=/tmp/gopath \
    --env GOMODCACHE=/gomodcache --env GOCACHE=/gocache \
    --env LSP_MOD_REF="$LSP_MOD_REF" \
    --mount "type=bind,src=$scratch/src,dst=/work" \
    --mount "type=bind,src=$gomodcache,dst=/gomodcache" \
    --mount "type=bind,src=$gocache,dst=/gocache" \
    "$LSP_GO_IMAGE" bash -euo pipefail -c '
      mod_dir=$(go mod download -json "$LSP_MOD_REF" \
        | sed -n "s/^[[:space:]]*\"Dir\":[[:space:]]*\"\(.*\)\",\?$/\1/p")
      if [[ -z "$mod_dir" || ! -d "$mod_dir" ]]; then
        printf "lsp-adapter: downloaded module directory not found\n" >&2
        exit 1
      fi
      cp -R -- "$mod_dir/." /work/
      chmod -R u+w -- /work
      cd /work
      go mod download
    '
}

lsp_adapter_prepare_workspace() {
  local root=$1 scratch=$2
  mkdir -p "$scratch/gomod/pkg/mod" "$scratch/gocache" "$scratch/src" "$scratch/out"
  lsp_adapter_fetch_source "$scratch" "$scratch/gomod/pkg/mod" "$scratch/gocache"

  local patch_cmd
  patch_cmd=$(lsp_adapter_patch_snippet)
  docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user "$(id -u):$(id -g)" --workdir /work \
    --tmpfs '/tmp:rw,nosuid,nodev' \
    --env HOME=/tmp \
    --mount "type=bind,src=$scratch/src,dst=/work" \
    --mount "type=bind,src=$root/image/rust-lsp/compatibility.patch,dst=/patch/compatibility.patch,readonly" \
    --mount "type=bind,src=$root/image/rust-lsp/observability.go,dst=/patch/observability.go,readonly" \
    --mount "type=bind,src=$root/image/rust-lsp/transport_test.go,dst=/patch/transport_test.go,readonly" \
    "$LSP_GO_IMAGE" bash -euo pipefail -c "$patch_cmd"
}
