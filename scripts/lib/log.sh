#!/usr/bin/env bash
# Structured logging, trace propagation, Prometheus metrics, and contextual
# error-reporting helpers for maintainer scripts.
# Intended to be sourced by Bash scripts under scripts/.
#
#   RDC_LOG_FORMAT=text|json     (default: text)
#   RDC_TRACE_ID=<32-hex>        (auto-generated and exported by rdc_init_trace)
#   RDC_METRICS_FILE=<path>      (optional Prometheus/OpenMetrics output file)
#   RDC_ERROR_REPORT_FILE=<path> (optional JSON error-context output file)

if ! declare -p RDC_BREADCRUMBS >/dev/null 2>&1; then
  RDC_BREADCRUMBS=()
fi
RDC_ERROR_COMPONENT=${RDC_ERROR_COMPONENT:-}

rdc_scrub() {
  local text="$*"
  printf '%s' "$text" | sed -E \
    -e 's/([A-Za-z0-9_]*(TOKEN|SECRET|PASSWORD))=([^[:space:]"'"'"']+|"[^"]*"|'"'"'[^'"'"']*'"'"')/\1=[REDACTED]/gI' \
    -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[^[:space:]"'"'"']+/\1[REDACTED]/gI' \
    -e 's/(x-access-token:)[^[:space:]@"'"'"']+/\1[REDACTED]/g' \
    -e 's/\b(ghp|gho|ghs|ghu|ghr|github_pat)_[A-Za-z0-9_]+/[REDACTED]/g'
}

rdc_json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  s=${s//$'\n'/\\n}
  if [[ "$s" == *[[:cntrl:]]* ]]; then
    local LC_ALL=C
    local out="" i len=${#s} ch code
    for ((i = 0; i < len; i++)); do
      ch=${s:i:1}
      if [[ "$ch" == [[:cntrl:]] ]]; then
        printf -v code '%d' "'$ch"
        if [ "$code" -lt 32 ]; then
          printf -v ch '\\u%04x' "$code"
        fi
      fi
      out+=$ch
    done
    s=$out
  fi
  printf '%s' "$s"
}

rdc_init_trace() {
  if [ -z "${RDC_TRACE_ID:-}" ]; then
    if [ -r /dev/urandom ] && command -v od >/dev/null 2>&1; then
      RDC_TRACE_ID=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
    else
      RDC_TRACE_ID=$(printf '%016x%016x' "$(date +%s)" "$$")
    fi
  fi
  export RDC_TRACE_ID
}

rdc_log() {
  local level=${1:?rdc_log requires LEVEL}
  local component=${2:?rdc_log requires COMPONENT}
  shift 2
  rdc_init_trace
  local ts scrubbed format
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  level=${level^^}
  scrubbed=$(rdc_scrub "$*")
  format=${RDC_LOG_FORMAT:-text}
  if [ "$format" = "json" ]; then
    printf '{"ts":"%s","level":"%s","component":"%s","trace_id":"%s","msg":"%s"}\n' \
      "$ts" \
      "$(rdc_json_escape "$level")" \
      "$(rdc_json_escape "$component")" \
      "$(rdc_json_escape "$RDC_TRACE_ID")" \
      "$(rdc_json_escape "$scrubbed")" >&2
  else
    printf '%s [%s] %s trace_id=%s: %s\n' "$ts" "$level" "$component" "$RDC_TRACE_ID" "$scrubbed" >&2
  fi
}

rdc_metric_emit() {
  local name=${1:?rdc_metric_emit requires NAME}
  local mtype=${2:?rdc_metric_emit requires TYPE}
  local value=${3:?rdc_metric_emit requires VALUE}
  local help=${4:?rdc_metric_emit requires HELP}
  local labels=${5:-}
  [ -n "${RDC_METRICS_FILE:-}" ] || return 0
  mkdir -p "$(dirname "$RDC_METRICS_FILE")"
  local need_header=1
  if [ -f "$RDC_METRICS_FILE" ] && grep -qF "# TYPE $name " "$RDC_METRICS_FILE"; then
    need_header=0
  fi
  {
    if [ "$need_header" -eq 1 ]; then
      printf '# HELP %s %s\n' "$name" "$help"
      printf '# TYPE %s %s\n' "$name" "$mtype"
    fi
    if [ -n "$labels" ]; then
      printf '%s{%s} %s\n' "$name" "$labels" "$value"
    else
      printf '%s %s\n' "$name" "$value"
    fi
  } >>"$RDC_METRICS_FILE"
}

rdc_breadcrumb() {
  local step=${1:?rdc_breadcrumb requires STEP}
  shift
  local ts entry
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  if [ "$#" -gt 0 ]; then
    entry=$(rdc_scrub "${ts} ${step}: $*")
  else
    entry=$(rdc_scrub "${ts} ${step}")
  fi
  RDC_BREADCRUMBS+=("$entry")
}

rdc_json_array() {
  local first=1 item
  printf '['
  for item in "$@"; do
    if [ "$first" -eq 0 ]; then
      printf ','
    fi
    printf '"%s"' "$(rdc_json_escape "$item")"
    first=0
  done
  printf ']'
}

rdc_capture_error() {
  local component=${1:-script}
  local exit_code=${2:-1}
  local message=${3:-command failed}
  rdc_init_trace
  local ts scrubbed i frame
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  scrubbed=$(rdc_scrub "$message")

  local stack=()
  for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
    frame="${BASH_SOURCE[$i]:-main}:${BASH_LINENO[$((i - 1))]:-0}:${FUNCNAME[$i]:-main}"
    stack+=("$(rdc_scrub "$frame")")
  done

  local bc_json stack_json report_json
  bc_json=$(rdc_json_array "${RDC_BREADCRUMBS[@]}")
  stack_json=$(rdc_json_array "${stack[@]}")
  report_json=$(printf '{"ts":"%s","trace_id":"%s","component":"%s","exit_code":%d,"msg":"%s","breadcrumbs":%s,"stack":%s}\n' \
    "$ts" \
    "$(rdc_json_escape "$RDC_TRACE_ID")" \
    "$(rdc_json_escape "$component")" \
    "$exit_code" \
    "$(rdc_json_escape "$scrubbed")" \
    "$bc_json" \
    "$stack_json")

  if [ -n "${RDC_ERROR_REPORT_FILE:-}" ]; then
    mkdir -p "$(dirname "$RDC_ERROR_REPORT_FILE")"
    printf '%s\n' "$report_json" >"$RDC_ERROR_REPORT_FILE"
  fi
  rdc_log ERROR "$component" "exit=${exit_code} ${scrubbed}"
}

rdc_enable_error_context() {
  RDC_ERROR_COMPONENT=${1:-script}
  set -o errtrace
  trap 'rdc_capture_error "${RDC_ERROR_COMPONENT:-script}" "$?" "command failed: ${BASH_COMMAND}"' ERR
}
