#!/usr/bin/env bash
# Build-time only: download each release binary pinned in tools.lock, check
# its sha256, and install it into /usr/local/bin. Any mismatch fails the
# image build. Runs as root inside `docker build`, never on a host.
#
#   install-tools.sh TOOLS_LOCK
set -euo pipefail

CONSECUTIVE_FAILURES=0
BREAKER_THRESHOLD=${INSTALL_TOOLS_BREAKER_THRESHOLD:-2}

scrub_text() {
  printf '%s' "$*" | sed -E \
    -e 's/([A-Za-z0-9_]*(TOKEN|SECRET|PASSWORD))=([^[:space:]"'"'"']+|"[^"]*"|'"'"'[^'"'"']*'"'"')/\1=[REDACTED]/gI' \
    -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[^[:space:]"'"'"']+/\1[REDACTED]/gI' \
    -e 's/(x-access-token:)[^[:space:]@"'"'"']+/\1[REDACTED]/g' \
    -e 's/\b(ghp|gho|ghs|ghu|ghr|github_pat)_[A-Za-z0-9_]+/[REDACTED]/g'
}

log_event() {
  local level=$1
  shift
  local ts scrubbed
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  scrubbed=$(scrub_text "$*")
  if [ "${RDC_LOG_FORMAT:-text}" = "json" ]; then
    scrubbed=${scrubbed//\\/\\\\}
    scrubbed=${scrubbed//\"/\\\"}
    printf '{"ts":"%s","level":"%s","component":"install-tools","msg":"%s"}\n' \
      "$ts" "${level^^}" "$scrubbed" >&2
  else
    printf '%s [%s] install-tools: %s\n' "$ts" "${level^^}" "$scrubbed" >&2
  fi
}

download_archive() {
  local url=$1 dest=$2
  curl -fsSL --proto '=https' --tlsv1.2 \
    --retry 3 --retry-delay 2 --retry-max-time 60 \
    --connect-timeout 10 --max-time 120 \
    -o "$dest" "$url"
}

download_with_breaker() {
  local url=$1 dest=$2 rc=0
  if [ "$CONSECUTIVE_FAILURES" -ge "$BREAKER_THRESHOLD" ]; then
    log_event ERROR "circuit breaker open (${CONSECUTIVE_FAILURES}/${BREAKER_THRESHOLD}); skipping $url"
    return 75
  fi
  download_archive "$url" "$dest" || rc=$?
  if [ "$rc" -eq 0 ]; then
    CONSECUTIVE_FAILURES=0
    return 0
  fi
  CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES + 1))
  log_event ERROR "download failed (exit $rc, consecutive ${CONSECUTIVE_FAILURES}/${BREAKER_THRESHOLD}) for $url"
  if [ "$CONSECUTIVE_FAILURES" -ge "$BREAKER_THRESHOLD" ]; then
    log_event ERROR "circuit breaker tripped after ${CONSECUTIVE_FAILURES} consecutive download failures"
    return 75
  fi
  return "$rc"
}

# fetch NAME URL SHA256 BINARY: download URL, verify it, and install the file
# named BINARY found anywhere in the tarball as /usr/local/bin/BINARY.
fetch() {
  local name=$1 url=$2 sum=$3 binary=$4 dir found
  dir=$work/$name
  mkdir -p "$dir/x"
  log_event INFO "downloading $name from $url"
  download_with_breaker "$url" "$dir/archive.tar.gz"
  printf '%s  %s\n' "$sum" "$dir/archive.tar.gz" | sha256sum --check --strict -
  tar -xzf "$dir/archive.tar.gz" -C "$dir/x"
  found=$(find "$dir/x" -type f -name "$binary" -print -quit)
  if [ -z "$found" ]; then
    log_event ERROR "$binary not found in archive from $url"
    return 1
  fi
  install -m 0755 "$found" "/usr/local/bin/$binary"
}

main() {
  local lock=${1:?usage: install-tools.sh TOOLS_LOCK}
  # shellcheck source-path=SCRIPTDIR source=tools.lock
  . "$lock"

  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT

  local gh=https://github.com
  local musl=x86_64-unknown-linux-musl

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
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
