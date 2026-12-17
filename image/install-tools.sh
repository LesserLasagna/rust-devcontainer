#!/usr/bin/env bash
# Build-time only: download each release binary pinned in tools.lock, check
# its sha256, and install it into /usr/local/bin. Any mismatch fails the
# image build. Runs as root inside `docker build`, never on a host.
#
#   install-tools.sh TOOLS_LOCK
set -euo pipefail

lock=${1:?usage: install-tools.sh TOOLS_LOCK}
# shellcheck source-path=SCRIPTDIR source=tools.lock
. "$lock"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# fetch NAME URL SHA256 BINARY: download URL, verify it, and install the file
# named BINARY found anywhere in the tarball as /usr/local/bin/BINARY.
fetch() {
  local name=$1 url=$2 sum=$3 binary=$4 dir found
  dir=$work/$name
  mkdir -p "$dir/x"
  printf 'install-tools: %s\n' "$url"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$dir/archive.tar.gz" "$url"
  printf '%s  %s\n' "$sum" "$dir/archive.tar.gz" | sha256sum --check --strict -
  tar -xzf "$dir/archive.tar.gz" -C "$dir/x"
  found=$(find "$dir/x" -type f -name "$binary" -print -quit)
  [ -n "$found" ] || { printf 'install-tools: %s not in %s\n' "$binary" "$url" >&2; exit 1; }
  install -m 0755 "$found" "/usr/local/bin/$binary"
}

gh=https://github.com
musl=x86_64-unknown-linux-musl

fetch cargo-deny \
  "$gh/EmbarkStudios/cargo-deny/releases/download/$CARGO_DENY_VERSION/cargo-deny-$CARGO_DENY_VERSION-$musl.tar.gz" \
  "$CARGO_DENY_SHA256" cargo-deny
fetch cargo-machete \
  "$gh/bnjbvr/cargo-machete/releases/download/v$CARGO_MACHETE_VERSION/cargo-machete-v$CARGO_MACHETE_VERSION-$musl.tar.gz" \
  "$CARGO_MACHETE_SHA256" cargo-machete
fetch cargo-llvm-cov \
  "$gh/taiki-e/cargo-llvm-cov/releases/download/v$CARGO_LLVM_COV_VERSION/cargo-llvm-cov-$musl.tar.gz" \
  "$CARGO_LLVM_COV_SHA256" cargo-llvm-cov
fetch cargo-nextest \
  "$gh/nextest-rs/nextest/releases/download/cargo-nextest-$CARGO_NEXTEST_VERSION/cargo-nextest-$CARGO_NEXTEST_VERSION-$musl.tar.gz" \
  "$CARGO_NEXTEST_SHA256" cargo-nextest
fetch typos \
  "$gh/crate-ci/typos/releases/download/v$TYPOS_VERSION/typos-v$TYPOS_VERSION-$musl.tar.gz" \
  "$TYPOS_SHA256" typos
fetch just \
  "$gh/casey/just/releases/download/$JUST_VERSION/just-$JUST_VERSION-$musl.tar.gz" \
  "$JUST_SHA256" just
fetch cargo-hack \
  "$gh/taiki-e/cargo-hack/releases/download/v$CARGO_HACK_VERSION/cargo-hack-$musl.tar.gz" \
  "$CARGO_HACK_SHA256" cargo-hack
fetch cargo-semver-checks \
  "$gh/obi1kenobi/cargo-semver-checks/releases/download/v$CARGO_SEMVER_CHECKS_VERSION/cargo-semver-checks-$musl.tar.gz" \
  "$CARGO_SEMVER_CHECKS_SHA256" cargo-semver-checks
fetch wasm-bindgen \
  "$gh/wasm-bindgen/wasm-bindgen/releases/download/$WASM_BINDGEN_VERSION/wasm-bindgen-$WASM_BINDGEN_VERSION-$musl.tar.gz" \
  "$WASM_BINDGEN_SHA256" wasm-bindgen
