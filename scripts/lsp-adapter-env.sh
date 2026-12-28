# shellcheck shell=bash
# Shared helpers for running tests or profiles against the patched Go LSP
# adapter in the exact digest-pinned golang image declared in image/Dockerfile.

lsp_adapter_resolve_pins() {
  local root=$1
  local dockerfile=$root/image/Dockerfile

  LSP_GO_IMAGE=$(awk '$1 == "FROM" && $3 == "AS" && $4 == "lsp-adapter" {print $2}' "$dockerfile")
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

lsp_adapter_prepare_workspace() {
  local root=$1 scratch=$2
  mkdir -p "$scratch/gomod" "$scratch/gocache" "$scratch/src" "$scratch/out"

  # Step 1: download pinned Go module with checksum DB verification into scratch cache.
  docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user "$(id -u):$(id -g)" \
    --tmpfs '/tmp:rw,nosuid,nodev,exec' \
    --env HOME=/tmp --env GOTOOLCHAIN=local --env GOPATH=/gomod --env GOCACHE=/gocache \
    --mount "type=bind,src=$scratch/gomod,dst=/gomod" \
    --mount "type=bind,src=$scratch/gocache,dst=/gocache" \
    "$LSP_GO_IMAGE" \
    go mod download "$LSP_MOD_REF"

  # Copy the downloaded module into a writable workspace directory for patching.
  local mod_dir=""
  for candidate in "$scratch/gomod/pkg/mod/github.com/isaacphi/mcp-language-server@"*; do
    if [[ -d "$candidate" ]]; then
      mod_dir=$candidate
      break
    fi
  done
  if [[ -z "$mod_dir" ]]; then
    printf 'lsp-adapter: downloaded module directory not found\n' >&2
    return 1
  fi
  cp -R -- "$mod_dir/." "$scratch/src/"
  chmod -R u+w -- "$scratch/src"

  # Download transitive go.mod dependencies into scratch GOMODCACHE before going offline.
  docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user "$(id -u):$(id -g)" --workdir /work \
    --tmpfs '/tmp:rw,nosuid,nodev,exec' \
    --env HOME=/tmp --env GOTOOLCHAIN=local --env GOPATH=/gomod --env GOCACHE=/gocache \
    --mount "type=bind,src=$scratch/src,dst=/work,readonly" \
    --mount "type=bind,src=$scratch/gomod,dst=/gomod" \
    --mount "type=bind,src=$scratch/gocache,dst=/gocache" \
    "$LSP_GO_IMAGE" \
    go mod download

  # Step 2: apply compatibility.patch fail-closed and copy transport_test.go offline.
  docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --user "$(id -u):$(id -g)" --workdir /work \
    --tmpfs '/tmp:rw,nosuid,nodev' \
    --env HOME=/tmp \
    --mount "type=bind,src=$scratch/src,dst=/work" \
    --mount "type=bind,src=$root/image/rust-lsp/compatibility.patch,dst=/patch/compatibility.patch,readonly" \
    --mount "type=bind,src=$root/image/rust-lsp/observability.go,dst=/patch/observability.go,readonly" \
    --mount "type=bind,src=$root/image/rust-lsp/transport_test.go,dst=/patch/transport_test.go,readonly" \
    "$LSP_GO_IMAGE" bash -euo pipefail -c '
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
    '
}
