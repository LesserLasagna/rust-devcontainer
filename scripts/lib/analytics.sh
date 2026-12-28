#!/usr/bin/env bash
# Opt-in local JSONL product analytics helper for maintainer scripts.
# Intended to be sourced after scripts/lib/log.sh.
#
#   RDC_ANALYTICS_FILE=<path>  (unset/empty => strict no-op, zero network calls)
#   rdc_track_event COMPONENT EVENT [key=val ...]

rdc_track_event() {
  [ -n "${RDC_ANALYTICS_FILE:-}" ] || return 0
  local component=${1:?rdc_track_event requires COMPONENT}
  local event=${2:?rdc_track_event requires EVENT}
  shift 2

  rdc_init_trace
  local ts props_json first=1 kv key val
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

  props_json="{"
  for kv in "$@"; do
    key=${kv%%=*}
    val=${kv#*=}
    if [ "$key" = "$kv" ]; then
      val="true"
    fi
    key=$(rdc_scrub "$key")
    val=$(rdc_scrub "$val")
    if [ "$first" -eq 0 ]; then
      props_json+=","
    fi
    props_json+="\"$(rdc_json_escape "$key")\":\"$(rdc_json_escape "$val")\""
    first=0
  done
  props_json+="}"

  mkdir -p "$(dirname "$RDC_ANALYTICS_FILE")"
  printf '{"timestamp":"%s","component":"%s","event":"%s","trace_id":"%s","properties":%s}\n' \
    "$ts" \
    "$(rdc_json_escape "$(rdc_scrub "$component")")" \
    "$(rdc_json_escape "$(rdc_scrub "$event")")" \
    "$(rdc_json_escape "$RDC_TRACE_ID")" \
    "$props_json" >>"$RDC_ANALYTICS_FILE"
}
