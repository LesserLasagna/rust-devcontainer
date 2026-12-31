#!/usr/bin/env bash
# Preflight: prove the environment can run the gate before anyone trusts it.
#
#   scripts/preflight.sh [-p PKG]...  (or `just preflight` / `just preflight-pkg PKG`)
#
# - rustc is exactly the channel rust-toolchain.toml pins, and every component
#   it lists is installed (rustup does not check them with auto-install off);
# - every tool the gate needs is on PATH, with its version printed;
# - Cargo.lock exists, `cargo fetch --locked` succeeds, and the workspace then
#   resolves fully offline (`cargo metadata --locked --offline`);
# - the kit pins agree with each other and the running image
#   (scripts/kit-drift; a warning unless KIT_DRIFT=strict).
#
# A missing tool is reported, never installed. Exit status 1 on any mismatch.
# PREFLIGHT_NO_FETCH=1 skips the fetch here (an offline container with a warm
# cache) and also suppresses host-side fetches in scripts/in-container
# (including git hooks) unless --force-fetch is passed; the offline check
# still runs.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

packages=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -p | --package)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        printf 'usage: scripts/preflight.sh [-p PKG]...\n' >&2
        exit 2
      fi
      packages+=("$2")
      shift 2
      ;;
    --package=*)
      pkg=${1#--package=}
      if [ -z "$pkg" ]; then
        printf 'usage: scripts/preflight.sh [-p PKG]...\n' >&2
        exit 2
      fi
      packages+=("$pkg")
      shift
      ;;
    *)
      printf 'usage: scripts/preflight.sh [-p PKG]...\n' >&2
      exit 2
      ;;
  esac
done

problems=0
ok() { printf '  ok       %s\n' "$*"; }
bad() {
  printf '  MISSING  %s\n' "$*" >&2
  problems=$((problems + 1))
}
note() { printf '  note     %s\n' "$*"; }

parse_toolchain_components() {
  awk -v sq="'" '
    function strip_comment(s,    i, c, in_dq, in_sq, out) {
      in_dq = 0; in_sq = 0; out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\"" && !in_sq) {
          in_dq = !in_dq
        } else if (c == sq && !in_dq) {
          in_sq = !in_sq
        } else if (c == "#" && !in_dq && !in_sq) {
          break
        }
        out = out c
      }
      return out
    }
    BEGIN { in_arr = 0; closed = 0; found_key = 0; buf = "" }
    {
      line = strip_comment($0)
      if (!in_arr && !closed) {
        if (line ~ /^[[:space:]]*components[[:space:]]*=/) {
          found_key = 1
          sub(/^[[:space:]]*components[[:space:]]*=[[:space:]]*/, "", line)
          if (line ~ /^\[/) {
            in_arr = 1
            sub(/^\[/, "", line)
          } else {
            next
          }
        } else {
          next
        }
      }
      if (in_arr) {
        if (index(line, "]") > 0) {
          sub(/\].*$/, "", line)
          buf = buf " " line
          in_arr = 0
          closed = 1
        } else {
          buf = buf " " line
        }
      }
    }
    END {
      if (!found_key) exit 0
      if (!closed) exit 2
      if (buf ~ /^[[:space:]]*$/) exit 3
      n = split(buf, items, ",")
      count = 0
      for (i = 1; i <= n; i++) {
        item = items[i]
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", item)
        if (item == "") continue
        if ((substr(item, 1, 1) == "\"" && substr(item, length(item), 1) == "\"") ||
            (substr(item, 1, 1) == sq && substr(item, length(item), 1) == sq)) {
          item = substr(item, 2, length(item) - 2)
        } else {
          exit 2
        }
        if (item == "") exit 2
        print item
        count++
      }
      if (count == 0) exit 2
    }
  ' "$1"
}

printf 'preflight: toolchain\n'
channel=$(sed -n "s/^[[:space:]]*channel[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" rust-toolchain.toml 2>/dev/null)
if [ -z "$channel" ]; then
  bad 'rust-toolchain.toml with a pinned channel'
elif ! command -v rustc >/dev/null 2>&1; then
  bad 'rustc'
else
  version=$(rustc --version 2>&1)
  case "$version" in
    "rustc $channel "*) ok "$version (rust-toolchain.toml: $channel)" ;;
    *) bad "rustc $channel (rust-toolchain.toml), found: $version" ;;
  esac
  components=()
  parse_rc=0
  parsed_components=$(parse_toolchain_components rust-toolchain.toml) || parse_rc=$?
  case "$parse_rc" in
    0)
      while IFS= read -r component; do
        [ -n "$component" ] && components+=("$component")
      done <<<"$parsed_components"
      ;;
    3)
      bad 'components in rust-toolchain.toml is empty (components = []); list the required components or omit the key'
      ;;
    *)
      bad 'components in rust-toolchain.toml (declared but could not parse component list)'
      ;;
  esac
  installed=$(rustup component list --installed 2>/dev/null)
  host=$(rustc -vV | sed -n 's/^host: //p')
  if [ "${#components[@]}" -gt 0 ]; then
    for component in "${components[@]}"; do
      case "$component" in
        llvm-tools-preview) component=llvm-tools ;;
      esac
      if grep -qxF -e "$component" -e "$component-$host" <<<"$installed"; then
        ok "component $component"
      else
        bad "component $component (listed in rust-toolchain.toml, not installed)"
      fi
    done
  fi
  sysroot=$(rustc --print sysroot)
  if [ -d "$sysroot/lib/rustlib/src/rust/library/core" ]; then
    ok "rust-src at $sysroot/lib/rustlib/src"
  else
    bad 'rust-src sources (rust-analyzer needs them for std)'
  fi
fi
if [ "${RUSTUP_AUTO_INSTALL:-}" = 0 ]; then
  ok 'RUSTUP_AUTO_INSTALL=0 (a missing toolchain is an error, not a download)'
else
  note 'RUSTUP_AUTO_INSTALL is not 0: rustup may download a missing toolchain'
fi

printf 'preflight: tools the gate needs\n'
# name and the arguments that print its version
required=(
  'cargo --version'
  'rustfmt --version'
  'cargo-clippy --version'
  'rust-analyzer --version'
  'just --version'
  'cargo-nextest nextest --version'
  'cargo-llvm-cov llvm-cov --version'
  'cargo-deny --version'
  'cargo-machete --version'
  'taplo --version'
  'typos --version'
  'gitleaks version'
  'editorconfig-checker --version'
  'shellcheck --version'
  'actionlint --version'
  'hadolint --version'
  'git --version'
  'jq --version'
  'flock --version'
)
optional=(
  'cargo-hack hack --version'
  'cargo-mutants mutants --version'
  'cargo-semver-checks --version'
  'mcp-language-server'
)
version_of() {
  local tool=$1 line
  shift
  [ "$#" -gt 0 ] || { command -v "$tool"; return; }
  line=$("$tool" "$@" 2>&1 | grep -m1 -E '[0-9]+\.[0-9]+' || true)
  printf '%s' "${line:-$(command -v "$tool")}"
}
for entry in "${required[@]}"; do
  read -r -a words <<<"$entry"
  if command -v "${words[0]}" >/dev/null 2>&1; then
    ok "$(printf '%-22s %s' "${words[0]}" "$(version_of "${words[@]}")")"
  else
    bad "${words[0]} (required by the gate; use the dev container image)"
  fi
done
printf 'preflight: optional tools (just semver, mutants, hack, the LSP adapter)\n'
for entry in "${optional[@]}"; do
  read -r -a words <<<"$entry"
  if command -v "${words[0]}" >/dev/null 2>&1; then
    ok "$(printf '%-22s %s' "${words[0]}" "$(version_of "${words[@]}")")"
  else
    note "${words[0]} not found (optional)"
  fi
done

printf 'preflight: dependencies\n'
if [ ! -f Cargo.toml ]; then
  bad 'Cargo.toml at the repository root'
elif [ ! -f Cargo.lock ]; then
  bad "Cargo.lock (generate it with cargo generate-lockfile and commit it; the gate runs --locked)"
elif command -v cargo >/dev/null 2>&1; then
  if [ "${PREFLIGHT_NO_FETCH:-0}" = 1 ]; then
    note 'cargo fetch skipped (PREFLIGHT_NO_FETCH=1)'
  elif cargo fetch --locked --quiet; then
    ok 'cargo fetch --locked'
  else
    bad 'cargo fetch --locked failed (network, or Cargo.lock out of date)'
  fi
  if cargo metadata --locked --offline --format-version 1 >/dev/null; then
    ok 'cargo metadata --locked --offline: the workspace resolves with no network'
    if command -v jq >/dev/null 2>&1; then
      if ws_meta=$(cargo metadata --locked --offline --no-deps --format-version 1 2>/dev/null); then
        ws_members=()
        while IFS= read -r member; do
          [ -n "$member" ] && ws_members+=("$member")
        done < <(printf '%s\n' "$ws_meta" | jq -r '.packages[].name')
        if [ "${#ws_members[@]}" -gt 1 ]; then
          ok "multi-crate workspace (${#ws_members[@]} members): ${ws_members[*]}"
        elif [ "${#ws_members[@]}" -eq 1 ]; then
          ok "workspace member: ${ws_members[0]}"
        fi
        if [ "${#packages[@]}" -gt 0 ]; then
          avail='none'
          if [ "${#ws_members[@]}" -gt 0 ]; then
            avail=${ws_members[*]}
          fi
          for pkg in "${packages[@]}"; do
            found=0
            if [ "${#ws_members[@]}" -gt 0 ]; then
              for member in "${ws_members[@]}"; do
                if [ "$member" = "$pkg" ]; then
                  found=1
                  break
                fi
              done
            fi
            if [ "$found" -eq 1 ]; then
              ok "workspace package: $pkg"
            else
              bad "workspace package '$pkg' not found (available: $avail)"
            fi
          done
        fi
      fi
    fi
  else
    bad 'offline resolution (cargo metadata --locked --offline): fetch first'
  fi
fi

printf 'preflight: kit pins (KIT_DRIFT=%s)\n' "${KIT_DRIFT:-warn}"
if [ -x scripts/kit-drift ]; then
  scripts/kit-drift || bad 'kit pins drifted (above) and KIT_DRIFT=strict'
fi

if [ "$problems" -gt 0 ]; then
  printf 'preflight: FAILED, %d problem(s) above. Nothing was installed.\n' "$problems" >&2
  exit 1
fi
printf 'preflight: ready\n'
