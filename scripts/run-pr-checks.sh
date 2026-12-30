#!/usr/bin/env bash
# Run the fast repository maintainer checks (ShellCheck + Python validators + shell tests)
# in parallel with bounded workers and deterministic failure reporting.
set -euo pipefail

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

log_dir=$(mktemp -d "${TMPDIR:-/tmp}/pr-checks.XXXXXX")
trap 'rm -rf "$log_dir"' EXIT

job_count=0
active=0

submit_job() {
  local label=$1
  shift
  local idx=$job_count
  job_count=$((job_count + 1))

  while (( active >= jobs )); do
    wait -n || true
    active=$((active - 1))
  done

  printf '%s\n' "$label" >"$log_dir/$idx.name"
  (
    rc=0
    "$@" >"$log_dir/$idx.log" 2>&1 || rc=$?
    printf '%d\n' "$rc" >"$log_dir/$idx.rc"
  ) &
  active=$((active + 1))
}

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

submit_job "scripts/test-build-wiki" "$root/scripts/test-build-wiki"

submit_job "python3 scripts/check-agents.py" python3 scripts/check-agents.py
submit_job "python3 scripts/check-large-files.py" python3 scripts/check-large-files.py
submit_job "python3 scripts/generate-docs.py --check" python3 scripts/generate-docs.py --check
submit_job "python3 scripts/check-debt-markers.py" python3 scripts/check-debt-markers.py
submit_job "python3 scripts/check-duplicates.py" python3 scripts/check-duplicates.py
submit_job "python3 scripts/check-test-conventions.py" python3 scripts/check-test-conventions.py
submit_job "python3 scripts/check-image-deps.py" python3 scripts/check-image-deps.py
submit_job "python3 scripts/check-image-quality.py" python3 scripts/check-image-quality.py
submit_job "python3 scripts/check-feature-flags.py" python3 scripts/check-feature-flags.py
submit_job "python3 scripts/check-factory-spec.py" python3 scripts/check-factory-spec.py

wait

failed=()
for ((idx = 0; idx < job_count; idx++)); do
  label=$(cat "$log_dir/$idx.name")
  rc=$(cat "$log_dir/$idx.rc" 2>/dev/null || printf '1')
  if [[ "$rc" -eq 0 ]]; then
    if [[ -s "$log_dir/$idx.log" ]]; then
      cat "$log_dir/$idx.log"
    fi
  else
    failed+=("$label (exit $rc)")
    printf '\n=== FAILED (exit %s): %s ===\n' "$rc" "$label" >&2
    cat "$log_dir/$idx.log" >&2
  fi
done

if (( ${#failed[@]} > 0 )); then
  printf '\nrun-pr-checks: %d/%d check(s) failed:\n' "${#failed[@]}" "$job_count" >&2
  printf '  - %s\n' "${failed[@]}" >&2
  exit 1
fi
