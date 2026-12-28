#!/usr/bin/env bash
# Declarative feature-flag evaluation helper for maintainer scripts.
# Intended to be sourced by Bash scripts under scripts/.
#
#   rdc_flag_enabled FLAG_NAME
#
# Checks RDC_FLAG_<UPPER> environment override first (1/true -> enabled,
# 0/false -> disabled), then falls back to `default` in config/feature-flags.json
# (or $RDC_FLAGS_FILE). Unknown flags return 1 (disabled).

rdc_flag_enabled() {
  local name=${1:?rdc_flag_enabled requires FLAG_NAME}
  local upper env_var val flags_file
  upper=${name^^}
  upper=${upper//-/_}
  env_var="RDC_FLAG_${upper}"
  if [ -n "${!env_var+x}" ]; then
    val=${!env_var,,}
    case "$val" in
      1 | true) return 0 ;;
      0 | false) return 1 ;;
    esac
  fi

  if [ -n "${RDC_FLAGS_FILE:-}" ]; then
    flags_file=$RDC_FLAGS_FILE
  else
    flags_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/config/feature-flags.json"
  fi
  [ -f "$flags_file" ] || return 1

  python3 - "$flags_file" "$name" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
    entry = data.get("flags", {}).get(sys.argv[2])
    sys.exit(0 if isinstance(entry, dict) and entry.get("default") is True else 1)
except (OSError, ValueError, TypeError):
    sys.exit(1)
PY
}
