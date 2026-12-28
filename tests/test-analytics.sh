#!/usr/bin/env bash
# Test opt-in local JSONL product analytics (no-op, valid JSONL + trace_id, secret scrubbing).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# shellcheck source=scripts/lib/log.sh
. "$root/scripts/lib/log.sh"
# shellcheck source=scripts/lib/analytics.sh
. "$root/scripts/lib/analytics.sh"

# 1. No-op when RDC_ANALYTICS_FILE is unset
unset RDC_ANALYTICS_FILE
rdc_track_event test-cli noop_event status=ok

# 2. Valid JSONL emission with trace_id, properties, and secret scrubbing
analytics_file="$tmp/events.jsonl"
export RDC_ANALYTICS_FILE="$analytics_file"
export RDC_TRACE_ID="abcdef0123456789abcdef0123456789"

rdc_track_event install-into kit_installed channel=canary token=ghp_SuperSecretToken1234567890
rdc_track_event promote-channel channel_promoted ring=beta mode=apply
# shellcheck source=image/install-tools.sh
. "$root/image/install-tools.sh"
track_image_event tool_installed cargo-deny

python3 - "$analytics_file" <<'PY'
import json, sys

lines = [l for l in open(sys.argv[1], encoding="utf-8").read().splitlines() if l.strip()]
assert len(lines) == 3, f"expected 3 JSONL events, got {len(lines)}"
for line in lines:
    rec = json.loads(line)
    assert set(rec.keys()) == {"timestamp", "component", "event", "trace_id", "properties"}, rec
    assert isinstance(rec["properties"], dict), rec

first = json.loads(lines[0])
assert first["component"] == "install-into", first
assert first["event"] == "kit_installed", first
assert first["trace_id"] == "abcdef0123456789abcdef0123456789", first
assert first["timestamp"].endswith("Z"), first
assert first["properties"]["channel"] == "canary", first
assert "ghp_SuperSecretToken1234567890" not in lines[0], "secret leaked in analytics!"
assert "[REDACTED]" in first["properties"]["token"], first

second = json.loads(lines[1])
assert second["component"] == "promote-channel", second
assert second["event"] == "channel_promoted", second
assert second["properties"]["ring"] == "beta", second
PY

printf 'PASS: opt-in local JSONL product analytics verified\n'
