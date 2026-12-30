#!/usr/bin/env bash
# Bounded exponential retry and consecutive-failure circuit breaker for
# maintainer network operations. Intended to be sourced after scripts/lib/log.sh.
#
# Environment defaults:
#   RDC_RETRY_MAX=3            total attempts per command invocation
#   RDC_RETRY_BASE_DELAY=1     initial backoff delay in seconds
#   RDC_RETRY_MAX_DELAY=8      maximum backoff delay in seconds
#   RDC_BREAKER_THRESHOLD=3    consecutive failed invocations before opening
#   RDC_BREAKER_STATE_FILE     optional file to persist failure count across subshells

_RDC_BREAKER_FAILURES=${_RDC_BREAKER_FAILURES:-0}

_rdc_breaker_read() {
  local val
  if [ -n "${RDC_BREAKER_STATE_FILE:-}" ] && [ -f "$RDC_BREAKER_STATE_FILE" ]; then
    val=$(cat "$RDC_BREAKER_STATE_FILE" 2>/dev/null || printf '0')
  else
    val=${_RDC_BREAKER_FAILURES:-0}
  fi
  [[ "$val" =~ ^(0|[1-9][0-9]*)$ ]] && printf '%s' "$val" || printf '0'
}

_rdc_breaker_write() {
  local val=$1
  _RDC_BREAKER_FAILURES=$val
  if [ -n "${RDC_BREAKER_STATE_FILE:-}" ]; then
    printf '%s\n' "$val" > "$RDC_BREAKER_STATE_FILE"
  fi
}

rdc_breaker_reset() {
  _rdc_breaker_write 0
}

_rdc_retry_log() {
  local level=$1 component=$2
  shift 2
  if declare -F rdc_log >/dev/null 2>&1; then
    rdc_log "$level" "$component" "$*"
  else
    printf '[%s] %s: %s\n' "$level" "$component" "$*" >&2
  fi
}

# rdc_retry_with_breaker COMPONENT CMD [ARGS...]
# Fails fast with exit 75 (EX_TEMPFAIL) once the consecutive-failure breaker trips.
rdc_retry_with_breaker() {
  local component=${1:?rdc_retry_with_breaker requires COMPONENT}
  shift
  [ "$#" -gt 0 ] || { _rdc_retry_log ERROR "$component" "missing command"; return 2; }

  local max_attempts=${RDC_RETRY_MAX:-3}
  local base_delay=${RDC_RETRY_BASE_DELAY:-1}
  local max_delay=${RDC_RETRY_MAX_DELAY:-8}
  local threshold=${RDC_BREAKER_THRESHOLD:-3}
  local failures attempt=1 rc=1 delay

  if ! [[ "$max_attempts" =~ ^[1-9][0-9]*$ ]]; then
    _rdc_retry_log ERROR "$component" "invalid RDC_RETRY_MAX=${max_attempts} (must be an integer >= 1)"
    return 2
  fi
  if ! [[ "$base_delay" =~ ^(0|[1-9][0-9]*)$ ]]; then
    _rdc_retry_log ERROR "$component" "invalid RDC_RETRY_BASE_DELAY=${base_delay} (must be a base-10 integer >= 0)"
    return 2
  fi
  if ! [[ "$max_delay" =~ ^(0|[1-9][0-9]*)$ ]]; then
    _rdc_retry_log ERROR "$component" "invalid RDC_RETRY_MAX_DELAY=${max_delay} (must be a base-10 integer >= 0)"
    return 2
  fi
  if ! [[ "$threshold" =~ ^[1-9][0-9]*$ ]]; then
    _rdc_retry_log ERROR "$component" "invalid RDC_BREAKER_THRESHOLD=${threshold} (must be an integer >= 1)"
    return 2
  fi

  failures=$(_rdc_breaker_read)
  if [ "$failures" -ge "$threshold" ]; then
    _rdc_retry_log ERROR "$component" \
      "circuit breaker open (${failures}/${threshold} consecutive failures); failing fast"
    return 75
  fi

  while [ "$attempt" -le "$max_attempts" ]; do
    rc=0
    "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
      _rdc_breaker_write 0
      return 0
    fi
    if [ "$attempt" -lt "$max_attempts" ]; then
      delay=$(((10#$base_delay) << (attempt - 1)))
      if [ "$delay" -gt "$((10#$max_delay))" ]; then
        delay=$((10#$max_delay))
      fi
      _rdc_retry_log WARN "$component" \
        "attempt ${attempt}/${max_attempts} failed (exit ${rc}); retrying in ${delay}s"
      if [ "$delay" -gt 0 ]; then
        sleep "$delay"
      fi
    fi
    attempt=$((attempt + 1))
  done

  failures=$((failures + 1))
  _rdc_breaker_write "$failures"
  if [ "$failures" -ge "$threshold" ]; then
    _rdc_retry_log ERROR "$component" \
      "circuit breaker tripped after ${failures}/${threshold} consecutive failure(s)"
    return 75
  fi
  return "$rc"
}
