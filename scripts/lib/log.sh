#!/usr/bin/env bash
# Structured logging and secret-redaction helpers for maintainer scripts.
# Intended to be sourced by Bash scripts under scripts/.
#
#   RDC_LOG_FORMAT=text|json  (default: text)
#   rdc_scrub TEXT...         prints redacted text to stdout
#   rdc_log LEVEL COMPONENT MESSAGE...  emits scrubbed log line to stderr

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
  printf '%s' "$s"
}

rdc_log() {
  local level=${1:?rdc_log requires LEVEL}
  local component=${2:?rdc_log requires COMPONENT}
  shift 2
  local ts scrubbed format
  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  level=${level^^}
  scrubbed=$(rdc_scrub "$*")
  format=${RDC_LOG_FORMAT:-text}
  if [ "$format" = "json" ]; then
    printf '{"ts":"%s","level":"%s","component":"%s","msg":"%s"}\n' \
      "$ts" \
      "$(rdc_json_escape "$level")" \
      "$(rdc_json_escape "$component")" \
      "$(rdc_json_escape "$scrubbed")" >&2
  else
    printf '%s [%s] %s: %s\n' "$ts" "$level" "$component" "$scrubbed" >&2
  fi
}
