#!/usr/bin/env bash
# Test progressive rollout channels, promotion CLI, rollback, and install-into --channel.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

channels="$tmp/rollout-channels.json"
cp "$root/config/rollout-channels.json" "$channels"

get_ref() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["channels"][sys.argv[2]]["kit_ref"])' "$1" "$2"
}

# 1. Dry-run must not modify the file
out=$("$root/scripts/promote-channel" canary v0.2.4 --file "$channels")
case "$out" in
  *DRY-RUN*v0.2.4*) ;;
  *)
    printf 'FAIL: expected DRY-RUN output, got: %s\n' "$out" >&2
    exit 1
    ;;
esac
[ "$(get_ref "$channels" canary)" = "v0.2.3" ] || {
  printf 'FAIL: dry-run modified canary kit_ref\n' >&2
  exit 1
}

# 2. Direct jump to stable without beta must fail
if "$root/scripts/promote-channel" stable v0.2.4 --apply --file "$channels" >/dev/null 2>&1; then
  printf 'FAIL: expected direct jump canary->stable to fail\n' >&2
  exit 1
fi

# 3. Invalid SemVer must fail
if "$root/scripts/promote-channel" canary 0.2.4 --apply --file "$channels" >/dev/null 2>&1; then
  printf 'FAIL: expected invalid SemVer 0.2.4 to fail\n' >&2
  exit 1
fi

# 4. Ordered promotion: canary -> beta -> stable
"$root/scripts/promote-channel" canary v0.2.4 --apply --file "$channels" >/dev/null
[ "$(get_ref "$channels" canary)" = "v0.2.4" ] || { printf 'FAIL: canary not updated\n' >&2; exit 1; }

"$root/scripts/promote-channel" beta v0.2.4 --apply --file "$channels" >/dev/null
[ "$(get_ref "$channels" beta)" = "v0.2.4" ] || { printf 'FAIL: beta not updated\n' >&2; exit 1; }

"$root/scripts/promote-channel" stable v0.2.4 --apply --file "$channels" >/dev/null
[ "$(get_ref "$channels" stable)" = "v0.2.4" ] || { printf 'FAIL: stable not updated\n' >&2; exit 1; }

# 5. Rollback dry-run vs --apply
rb_out=$("$root/scripts/promote-channel" --rollback stable --file "$channels")
case "$rb_out" in
  *DRY-RUN*v0.2.3*) ;;
  *)
    printf 'FAIL: expected rollback DRY-RUN output, got: %s\n' "$rb_out" >&2
    exit 1
    ;;
esac
[ "$(get_ref "$channels" stable)" = "v0.2.4" ] || { printf 'FAIL: rollback dry-run modified stable\n' >&2; exit 1; }

"$root/scripts/promote-channel" --rollback stable --apply --file "$channels" >/dev/null
[ "$(get_ref "$channels" stable)" = "v0.2.3" ] || { printf 'FAIL: rollback --apply did not revert stable\n' >&2; exit 1; }

# 6. install-into --channel resolution and unknown channel rejection
rc=0
RDC_ROLLOUT_CHANNELS_FILE="$channels" "$root/scripts/install-into" --channel bogus "$tmp/out-bad" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || {
  printf 'FAIL: expected exit 2 for unknown --channel, got %s\n' "$rc" >&2
  exit 1
}

fakebin="$tmp/bin"
mkdir -p "$fakebin"
cat > "$fakebin/docker" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "image" ] && [ "${2:-}" = "inspect" ]; then
  exit 0
fi
printf '%s\n' "$*" > "$FAKE_DOCKER_ARGS_FILE"
exit 0
STUB
chmod 0755 "$fakebin/docker"

rc=0
RDC_ROLLOUT_CHANNELS_FILE="$channels" \
  "$root/scripts/install-into" --channel canary "$tmp/out-canary-blocked" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || {
  printf 'FAIL: expected exit 2 for --channel canary without canary_ring_channel flag, got %s\n' "$rc" >&2
  exit 1
}

docker_args="$tmp/docker-args.txt"
PATH="$fakebin:$PATH" \
  FAKE_DOCKER_ARGS_FILE="$docker_args" \
  RDC_FLAG_CANARY_RING_CHANNEL=1 \
  RDC_ROLLOUT_CHANNELS_FILE="$channels" \
  "$root/scripts/install-into" --channel canary "$tmp/out-canary" >/dev/null 2>&1

grep -q -- '--vcs-ref v0.2.4' "$docker_args" || {
  printf 'FAIL: install-into --channel canary did not pass --vcs-ref v0.2.4 (got: %s)\n' "$(cat "$docker_args")" >&2
  exit 1
}

printf 'PASS: progressive rollout channels and promotion CLI verified\n'
