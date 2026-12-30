#!/usr/bin/env bash
# Run the fast repository maintainer checks (ShellCheck + Python validators).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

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
    '#!/usr/bin/env bash' | '#!/bin/bash' | '#!/usr/bin/env sh' | '#!/bin/sh')
      scripts+=("$file")
      ;;
  esac
done

shellcheck -x -- "${scripts[@]}"
python3 scripts/check-agents.py
python3 scripts/check-large-files.py
python3 scripts/generate-docs.py --check
python3 scripts/check-debt-markers.py
python3 scripts/check-duplicates.py
python3 scripts/check-test-conventions.py
python3 scripts/check-image-deps.py
python3 scripts/check-image-quality.py
tests/test-labels.sh
tests/test-observability.sh
python3 scripts/check-feature-flags.py
tests/test-feature-flags.sh
tests/test-progressive-rollout.sh
tests/test-project-sync.sh
tests/test-factory-hooks.sh
tests/test-analytics.sh
tests/test-supply-chain.sh
tests/test-workspace-dx.sh
tests/test-contract.sh
tests/test-checkers.sh
tests/test-pr-comments.sh
python3 scripts/check-factory-spec.py
scripts/test-build-wiki
