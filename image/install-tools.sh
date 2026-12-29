#!/usr/bin/env bash
# Build-time only: download each release binary pinned in tools.lock, check
# its sha256, and install it into /usr/local/bin. Any mismatch fails the
# image build. Runs as root inside `docker build`, never on a host.
#
#   install-tools.sh TOOLS_LOCK [TARGETARCH]
set -euo pipefail

CONSECUTIVE_FAILURES=0
BREAKER_THRESHOLD=${INSTALL_TOOLS_BREAKER_THRESHOLD:-2}
INSTALL_BREADCRUMBS=()

scrub_text() {
  printf '%s' "$*" | sed -E \
    -e 's/([A-Za-z0-9_]*(TOKEN|SECRET|PASSWORD))=([^[:space:]"'"'"']+|"[^"]*"|'"'"'[^'"'"']*'"'"')/\1=[REDACTED]/gI' \
    -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[^[:space:]"'"'"']+/\1[REDACTED]/gI' \
    -e 's/(x-access-token:)[^[:space:]@"'"'"']+/\1[REDACTED]/g' \
    -e 's/\b(ghp|gho|ghs|ghu|ghr|github_pat)_[A-Za-z0-9_]+/[REDACTED]/g'
}

init_trace_id() {
  if [ -z "${RDC_TRACE_ID:-}" ]; then
    RDC_TRACE_ID=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
  fi
  export RDC_TRACE_ID
}

log_event() {
  local level=$1
  shift
  init_trace_id
  local ts scrubbed
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  scrubbed=$(scrub_text "$*")
  if [ "${RDC_LOG_FORMAT:-text}" = "json" ]; then
    scrubbed=${scrubbed//\\/\\\\}
    scrubbed=${scrubbed//\"/\\\"}
    printf '{"ts":"%s","level":"%s","component":"install-tools","trace_id":"%s","msg":"%s"}\n' \
      "$ts" "${level^^}" "$RDC_TRACE_ID" "$scrubbed" >&2
  else
    printf '%s [%s] install-tools trace_id=%s: %s\n' "$ts" "${level^^}" "$RDC_TRACE_ID" "$scrubbed" >&2
  fi
}

emit_metric() {
  [ -n "${RDC_METRICS_FILE:-}" ] || return 0
  local metric_ref=$1
  [ -z "${5:-}" ] || metric_ref="$1{$5}"
  mkdir -p "$(dirname "$RDC_METRICS_FILE")"
  local need_header=1
  if [ -f "$RDC_METRICS_FILE" ] && grep -qF "# TYPE $1 " "$RDC_METRICS_FILE"; then
    need_header=0
  fi
  {
    [ "$need_header" -eq 0 ] || printf '# HELP %s %s\n# TYPE %s %s\n' "$1" "$4" "$1" "$2"
    printf '%s %s\n' "$metric_ref" "$3"
  } >>"$RDC_METRICS_FILE"
}

track_image_event() {
  [ -n "${RDC_ANALYTICS_FILE:-}" ] || return 0
  init_trace_id
  local ts event detail
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  event=$(scrub_text "$1")
  detail=$(scrub_text "${2:-}")
  mkdir -p "$(dirname "$RDC_ANALYTICS_FILE")"
  printf '{"timestamp":"%s","component":"install-tools","event":"%s","trace_id":"%s","properties":{"detail":"%s"}}\n' \
    "$ts" "${event//\"/\\\"}" "$RDC_TRACE_ID" "${detail//\"/\\\"}" >>"$RDC_ANALYTICS_FILE"
}

add_breadcrumb() {
  local entry
  entry=$(scrub_text "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*")
  INSTALL_BREADCRUMBS+=("$entry")
}

json_string_array() {
  local first=1 item esc
  printf '['
  for item in "$@"; do
    esc=${item//\\/\\\\}
    esc=${esc//\"/\\\"}
    [ "$first" -eq 0 ] && printf ','
    printf '"%s"' "$esc"
    first=0
  done
  printf ']'
}

capture_error_context() {
  local exit_code=${1:-1} message=${2:-command failed}
  init_trace_id
  local ts scrubbed i stack=()
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  scrubbed=$(scrub_text "$message")
  for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
    stack+=("${BASH_SOURCE[$i]:-main}:${BASH_LINENO[$((i - 1))]:-0}:${FUNCNAME[$i]:-main}")
  done
  if [ -n "${RDC_ERROR_REPORT_FILE:-}" ]; then
    mkdir -p "$(dirname "$RDC_ERROR_REPORT_FILE")"
    printf '{"ts":"%s","trace_id":"%s","component":"install-tools","exit_code":%d,"msg":"%s","breadcrumbs":%s,"stack":%s}\n' \
      "$ts" "$RDC_TRACE_ID" "$exit_code" "${scrubbed//\"/\\\"}" \
      "$(json_string_array "${INSTALL_BREADCRUMBS[@]}")" \
      "$(json_string_array "${stack[@]}")" >"$RDC_ERROR_REPORT_FILE"
  fi
  log_event ERROR "exit=${exit_code} ${scrubbed}"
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
  local name=$1 url=$2 sum=$3 binary=$4 dir found start_ts
  start_ts=$(date +%s)
  add_breadcrumb "fetch" "$name"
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
  emit_metric rdc_install_tool_duration_seconds gauge "$(( $(date +%s) - start_ts ))" "Install duration in seconds" "tool=\"$name\""
  track_image_event "tool_installed" "$name"
}

resolve_target_arch() {
  local raw=${1:-${TARGETARCH:-}}
  if [ -z "$raw" ]; then
    raw=$(uname -m)
  fi
  case "$raw" in
    amd64 | x86_64)
      printf 'amd64\n'
      ;;
    arm64 | aarch64)
      printf 'arm64\n'
      ;;
    *)
      log_event ERROR "unsupported target architecture: $raw (expected amd64 or arm64)"
      return 1
      ;;
  esac
}

musl_triple_for_arch() {
  case "$1" in
    amd64) printf 'x86_64-unknown-linux-musl\n' ;;
    arm64) printf 'aarch64-unknown-linux-musl\n' ;;
    *)
      log_event ERROR "unsupported target architecture: $1"
      return 1
      ;;
  esac
}

select_sha256() {
  local arch=$1 amd64_sum=$2 arm64_sum=$3
  case "$arch" in
    amd64) printf '%s\n' "$amd64_sum" ;;
    arm64) printf '%s\n' "$arm64_sum" ;;
    *)
      log_event ERROR "unsupported target architecture: $arch"
      return 1
      ;;
  esac
}

main() {
  local lock=${1:?usage: install-tools.sh TOOLS_LOCK [TARGETARCH]}
  local target_arch=${2:-${TARGETARCH:-}}
  init_trace_id
  set -o errtrace
  trap 'capture_error_context "$?" "command failed: ${BASH_COMMAND}"' ERR
  # shellcheck source-path=SCRIPTDIR source=tools.lock
  . "$lock"

  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT

  local gh=https://github.com
  local arch musl
  arch=$(resolve_target_arch "$target_arch")
  musl=$(musl_triple_for_arch "$arch")
  log_event INFO "installing tools for target architecture $arch ($musl)"

  fetch cargo-deny \
    "$gh/EmbarkStudios/cargo-deny/releases/download/$CARGO_DENY_VERSION/cargo-deny-$CARGO_DENY_VERSION-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$CARGO_DENY_SHA256_AMD64" "$CARGO_DENY_SHA256_ARM64")" cargo-deny
  fetch cargo-machete \
    "$gh/bnjbvr/cargo-machete/releases/download/v$CARGO_MACHETE_VERSION/cargo-machete-v$CARGO_MACHETE_VERSION-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$CARGO_MACHETE_SHA256_AMD64" "$CARGO_MACHETE_SHA256_ARM64")" cargo-machete
  fetch cargo-llvm-cov \
    "$gh/taiki-e/cargo-llvm-cov/releases/download/v$CARGO_LLVM_COV_VERSION/cargo-llvm-cov-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$CARGO_LLVM_COV_SHA256_AMD64" "$CARGO_LLVM_COV_SHA256_ARM64")" cargo-llvm-cov
  fetch cargo-nextest \
    "$gh/nextest-rs/nextest/releases/download/cargo-nextest-$CARGO_NEXTEST_VERSION/cargo-nextest-$CARGO_NEXTEST_VERSION-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$CARGO_NEXTEST_SHA256_AMD64" "$CARGO_NEXTEST_SHA256_ARM64")" cargo-nextest
  fetch typos \
    "$gh/crate-ci/typos/releases/download/v$TYPOS_VERSION/typos-v$TYPOS_VERSION-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$TYPOS_SHA256_AMD64" "$TYPOS_SHA256_ARM64")" typos
  fetch just \
    "$gh/casey/just/releases/download/$JUST_VERSION/just-$JUST_VERSION-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$JUST_SHA256_AMD64" "$JUST_SHA256_ARM64")" just
  fetch cargo-hack \
    "$gh/taiki-e/cargo-hack/releases/download/v$CARGO_HACK_VERSION/cargo-hack-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$CARGO_HACK_SHA256_AMD64" "$CARGO_HACK_SHA256_ARM64")" cargo-hack
  fetch cargo-semver-checks \
    "$gh/obi1kenobi/cargo-semver-checks/releases/download/v$CARGO_SEMVER_CHECKS_VERSION/cargo-semver-checks-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$CARGO_SEMVER_CHECKS_SHA256_AMD64" "$CARGO_SEMVER_CHECKS_SHA256_ARM64")" cargo-semver-checks
  fetch wasm-bindgen \
    "$gh/wasm-bindgen/wasm-bindgen/releases/download/$WASM_BINDGEN_VERSION/wasm-bindgen-$WASM_BINDGEN_VERSION-$musl.tar.gz" \
    "$(select_sha256 "$arch" "$WASM_BINDGEN_SHA256_AMD64" "$WASM_BINDGEN_SHA256_ARM64")" wasm-bindgen
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
