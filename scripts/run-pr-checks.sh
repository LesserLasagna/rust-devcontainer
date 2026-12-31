#!/usr/bin/env bash
# Run the fast repository maintainer checks (ShellCheck + Python validators + shell tests)
# in parallel with bounded workers, streaming completed job output and cleaning up on signals.
set -euo pipefail

mode="all"
while (( $# > 0 )); do
  case "$1" in
    --validators-only)
      mode="validators"
      shift
      ;;
    -h | --help)
      printf 'usage: scripts/run-pr-checks.sh [--validators-only]\n'
      exit 0
      ;;
    *)
      printf 'run-pr-checks: unknown option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

jobs=${PR_CHECKS_JOBS:-}
if [[ -z "$jobs" ]]; then
  if command -v nproc >/dev/null 2>&1; then
    jobs=$(nproc)
  elif command -v getconf >/dev/null 2>&1; then
    jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '4')
  else
    jobs=4
  fi
fi
if ! [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then
  printf 'run-pr-checks: invalid PR_CHECKS_JOBS=%s (expected positive integer)\n' "$jobs" >&2
  exit 2
fi

log_dir=$(mktemp -d "${TMPDIR:-/tmp}/pr-checks.XXXXXX")
declare -A pid_to_idx=()
declare -a failed=()
cleaned_up=0
job_count=0
active=0

terminate_children() {
  (( ${#pid_to_idx[@]} > 0 )) || return 0
  local pid
  for pid in "${!pid_to_idx[@]}"; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${!pid_to_idx[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
}

flush_in_flight_logs() {
  (( ${#pid_to_idx[@]} > 0 )) || return 0
  local pid idx label
  for pid in "${!pid_to_idx[@]}"; do
    idx=${pid_to_idx[$pid]}
    label=$(cat "$log_dir/$idx.name" 2>/dev/null || printf 'job %s' "$idx")
    if [[ -s "$log_dir/$idx.log" ]]; then
      printf '\n=== INTERRUPTED: %s ===\n' "$label" >&2
      cat "$log_dir/$idx.log" >&2 || true
    fi
  done
}

cleanup() {
  local sig=${1:-}
  if (( cleaned_up )); then
    return
  fi
  cleaned_up=1
  trap - INT TERM EXIT
  terminate_children
  if [[ -n "$sig" ]]; then
    flush_in_flight_logs
  fi
  rm -rf "$log_dir"
}

trap 'cleanup INT; exit 130' INT
trap 'cleanup TERM; exit 143' TERM
trap 'cleanup' EXIT

reap_completed() {
  (( ${#pid_to_idx[@]} > 0 )) || return 0
  local pid idx label rc
  local -a done_pids=()
  for pid in "${!pid_to_idx[@]}"; do
    idx=${pid_to_idx[$pid]}
    if [[ -f "$log_dir/$idx.rc" ]] || ! kill -0 "$pid" 2>/dev/null; then
      done_pids+=("$pid")
    fi
  done

  for pid in "${done_pids[@]}"; do
    idx=${pid_to_idx[$pid]}
    wait "$pid" 2>/dev/null || true
    unset "pid_to_idx[$pid]"
    active=$((active - 1))
    label=$(cat "$log_dir/$idx.name" 2>/dev/null || printf 'job %s' "$idx")
    rc=$(cat "$log_dir/$idx.rc" 2>/dev/null || printf '1')
    if [[ "$rc" -eq 0 ]]; then
      if [[ -s "$log_dir/$idx.log" ]]; then
        cat "$log_dir/$idx.log"
      fi
    else
      failed+=("$label (exit $rc)")
      printf '\n=== FAILED (exit %s): %s ===\n' "$rc" "$label" >&2
      if [[ -s "$log_dir/$idx.log" ]]; then
        cat "$log_dir/$idx.log" >&2
      fi
    fi
  done
}

has_setsid=0
if command -v setsid >/dev/null 2>&1; then
  has_setsid=1
fi

submit_job() {
  local label=$1
  shift
  local idx=$job_count
  job_count=$((job_count + 1))

  while (( active >= jobs )); do
    wait -n || true
    reap_completed
  done

  printf '%s\n' "$label" >"$log_dir/$idx.name"
  (
    child=""
    child_pgid=""
    trap '
      if [[ -n "$child_pgid" ]]; then
        kill -TERM -- -"$child_pgid" 2>/dev/null || true
      elif [[ -n "$child" ]]; then
        kill -TERM "$child" 2>/dev/null || true
      fi
      if [[ -n "$child" ]]; then
        wait "$child" 2>/dev/null || true
      fi
      exit 143
    ' TERM
    rc=0
    if (( has_setsid )); then
      setsid "$@" >"$log_dir/$idx.log" 2>&1 &
      child=$!
      child_pgid=$child
    else
      "$@" >"$log_dir/$idx.log" 2>&1 &
      child=$!
    fi
    wait "$child" || rc=$?
    if [[ -d "$log_dir" ]]; then
      printf '%d\n' "$rc" >"$log_dir/$idx.rc.tmp"
      mv "$log_dir/$idx.rc.tmp" "$log_dir/$idx.rc"
    fi
  ) &
  pid_to_idx[$!]=$idx
  active=$((active + 1))
}

if [[ "$mode" == "all" ]]; then
  mapfile -d '' -t files < <(git ls-files -z)
  scripts=()
  for file in "${files[@]}"; do
    [[ -f "$file" && ! -L "$file" ]] || continue
    if [[ "$file" == *.sh ]]; then
      scripts+=("$file")
      continue
    fi
    IFS= read -r first < "$file" || continue
    case "$first" in
      '#!/usr/bin/env bash' | '#!/bin/bash' | '#!/usr/bin/env sh' | '#!/bin/sh' | \
      '#!/usr/bin/env bash '* | '#!/bin/bash '* | '#!/usr/bin/env sh '* | '#!/bin/sh '*)
        scripts+=("$file")
        ;;
    esac
  done

  # Distribute ShellCheck files round-robin into small chunks so large scripts
  # under tests/ do not pile into one tail chunk, then submit tests and Python checks.
  total_scripts=${#scripts[@]}
  chunk_size=4
  total_chunks=$(( (total_scripts + chunk_size - 1) / chunk_size ))
  for ((c = 0; c < total_chunks; c++)); do
    chunk=()
    for ((i = c; i < total_scripts; i += total_chunks)); do
      chunk+=("${scripts[$i]}")
    done
    submit_job "shellcheck ($((c + 1))/${total_chunks})" shellcheck -x -- "${chunk[@]}"
  done

  mapfile -t test_scripts < <(
    LC_ALL=C find tests -maxdepth 1 -type f -name 'test-*.sh' ! -name 'test-lsp-adapter.sh' | LC_ALL=C sort
  )
  for test_script in "${test_scripts[@]}"; do
    submit_job "$test_script" "$root/$test_script"
  done

  submit_job "python3 scripts/check-large-files.py" python3 scripts/check-large-files.py
  submit_job "python3 scripts/check-debt-markers.py" python3 scripts/check-debt-markers.py
fi

submit_job "scripts/test-build-wiki" "$root/scripts/test-build-wiki"
submit_job "python3 scripts/check-agents.py" python3 scripts/check-agents.py
submit_job "python3 scripts/check-shell-patterns.py" python3 scripts/check-shell-patterns.py
submit_job "python3 scripts/generate-docs.py --check" python3 scripts/generate-docs.py --check
submit_job "python3 scripts/check-duplicates.py" python3 scripts/check-duplicates.py
submit_job "python3 scripts/check-test-conventions.py" python3 scripts/check-test-conventions.py
submit_job "python3 scripts/check-image-deps.py" python3 scripts/check-image-deps.py
submit_job "python3 scripts/check-image-quality.py" python3 scripts/check-image-quality.py
submit_job "python3 scripts/check-feature-flags.py" python3 scripts/check-feature-flags.py
submit_job "python3 scripts/check-factory-spec.py" python3 scripts/check-factory-spec.py

while (( active > 0 )); do
  wait -n || true
  reap_completed
done

if (( ${#failed[@]} > 0 )); then
  printf '\nrun-pr-checks: %d/%d check(s) failed:\n' "${#failed[@]}" "$job_count" >&2
  printf '  - %s\n' "${failed[@]}" >&2
  exit 1
fi
