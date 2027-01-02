#!/usr/bin/env bash
# Regression test for the Docker self-test harness's concurrency isolation
# (#155): every tests/run.sh invocation must derive a per-run slug, so two
# runs against one Docker daemon tear down only their own volumes, and the
# shared self-test image build must hold its host-wide lock file. Fully
# offline: a docker stub records what the harness would have executed.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rdc-concurrency-tests.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

fail() {
  printf 'selftest-concurrency: FAIL %s\n' "$*" >&2
  exit 1
}

# The stub answers every docker invocation with success and appends to the
# log named by RDC_CONCURRENCY_LOG:
#   inv: <argv>            every invocation (debug aid)
#   build-lock: held|free  whether the image-build lock was held during a build
#   compose-f: <files>     the -f files of a docker compose invocation
#   volumes: <names>       the names an explicit 'docker volume rm' removes
stub_bin=$tmp/bin
mkdir -p "$stub_bin"
cat >"$stub_bin/docker" <<'STUB'
#!/usr/bin/env bash
set -u
log=${RDC_CONCURRENCY_LOG:?docker stub needs RDC_CONCURRENCY_LOG}
printf 'inv: %s\n' "$*" >>"$log"
case "${1:-}" in
  build)
    if command -v flock >/dev/null 2>&1; then
      lock="${TMPDIR:-/tmp}/rdc-selftest-image.lock"
      if flock -n "$lock" true 2>/dev/null; then
        printf 'build-lock: free\n' >>"$log"
      else
        printf 'build-lock: held\n' >>"$log"
      fi
    fi
    ;;
  compose)
    files=()
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "-f" ]; then
        files+=("$2")
        shift 2
      else
        shift
      fi
    done
    printf 'compose-f: %s\n' "${files[*]}" >>"$log"
    ;;
  volume)
    if [ "${2:-}" = rm ]; then
      shift 2
      printf 'volumes: %s\n' "$*" >>"$log"
    fi
    ;;
esac
exit 0
STUB
chmod 0755 "$stub_bin/docker"

# An unknown stage makes the harness run its full setup and then its
# exit-time cleanup, without executing any real stage; KEEP_WORK=0 keeps
# cleanup from keeping the work dir. Each scenario runs the real script.
run_harness() {
  # run_harness LOG [ENV=VALUE]...
  local log=$1
  shift
  env "$@" \
    KEEP_WORK=0 TMPDIR="$tmp" RDC_CONCURRENCY_LOG="$log" \
    PATH="$stub_bin:$PATH" \
    "$root/tests/run.sh" bogus-stage >"$log.out" 2>&1
}

removed_volumes() {
  sed -n 's/^volumes: //p' "$1" | tr ' ' '\n' | sort -u
}

# Scenario 1: two explicit run ids, launched together.
a_log=$tmp/explicit-a.log
b_log=$tmp/explicit-b.log
rc_a=0
rc_b=0
run_harness "$a_log" RDC_SELFTEST_RUN_ID=explicit-a &
a_pid=$!
run_harness "$b_log" RDC_SELFTEST_RUN_ID=explicit-b &
b_pid=$!
wait "$a_pid" || rc_a=$?
wait "$b_pid" || rc_b=$?
[ "$rc_a" -eq 2 ] || fail "explicit-a exited $rc_a, expected 2 (unknown stage)"
[ "$rc_b" -eq 2 ] || fail "explicit-b exited $rc_b, expected 2 (unknown stage)"

a_vols=$(removed_volumes "$a_log")
b_vols=$(removed_volumes "$b_log")
[ -n "$a_vols" ] || fail "explicit-a removed no volumes"
[ -n "$b_vols" ] || fail "explicit-b removed no volumes"
stray_a=$(printf '%s\n' "$a_vols" | grep -v '^rdc-selftest-explicit-a-' || true)
[ -z "$stray_a" ] || fail "explicit-a removed volumes outside its slug: $stray_a"
stray_b=$(printf '%s\n' "$b_vols" | grep -v '^rdc-selftest-explicit-b-' || true)
[ -z "$stray_b" ] || fail "explicit-b removed volumes outside its slug: $stray_b"
overlap=$(comm -12 <(printf '%s\n' "$a_vols") <(printf '%s\n' "$b_vols"))
[ -z "$overlap" ] || fail "concurrent runs removed the same volumes: $overlap"

a_files=$(sed -n 's/^compose-f: //p' "$a_log")
[ -n "$a_files" ] || fail "explicit-a never ran docker compose"
stray_files=$(printf '%s\n' "$a_files" | grep -v '/rdc-selftest-explicit-a\.' || true)
[ -z "$stray_files" ] || fail "explicit-a targeted compose files outside its work dir: $stray_files"

if command -v flock >/dev/null 2>&1; then
  grep -q '^build-lock: held$' "$a_log" \
    || fail "explicit-a built the self-test image without holding the host lock"
  grep -q '^build-lock: held$' "$b_log" \
    || fail "explicit-b built the self-test image without holding the host lock"
  if grep -q '^build-lock: free$' "$a_log" || grep -q '^build-lock: free$' "$b_log"; then
    fail "a self-test image build ran while the host lock was free"
  fi
else
  printf 'selftest-concurrency: flock not available; skipping image-build lock assertions\n'
fi

# Scenario 2: derived run ids must also be unique per invocation.
c_log=$tmp/derived-c.log
d_log=$tmp/derived-d.log
rc_c=0
rc_d=0
run_harness "$c_log" &
c_pid=$!
run_harness "$d_log" &
d_pid=$!
wait "$c_pid" || rc_c=$?
wait "$d_pid" || rc_d=$?
[ "$rc_c" -eq 2 ] || fail "derived-c exited $rc_c, expected 2 (unknown stage)"
[ "$rc_d" -eq 2 ] || fail "derived-d exited $rc_d, expected 2 (unknown stage)"
c_vols=$(removed_volumes "$c_log")
d_vols=$(removed_volumes "$d_log")
[ -n "$c_vols" ] || fail "derived-c removed no volumes"
[ -n "$d_vols" ] || fail "derived-d removed no volumes"
derived_overlap=$(comm -12 <(printf '%s\n' "$c_vols") <(printf '%s\n' "$d_vols"))
[ -z "$derived_overlap" ] || fail "derived run ids collided on volumes: $derived_overlap"

# Scenario 3: an invalid explicit run id is rejected before any docker call.
e_log=$tmp/invalid.log
rc_e=0
env RDC_SELFTEST_RUN_ID='BAD RUN_ID!' \
  KEEP_WORK=0 TMPDIR="$tmp" RDC_CONCURRENCY_LOG="$e_log" \
  PATH="$stub_bin:$PATH" \
  "$root/tests/run.sh" core >"$e_log.out" 2>&1 || rc_e=$?
[ "$rc_e" -eq 2 ] || fail "invalid RDC_SELFTEST_RUN_ID exited $rc_e, expected 2"
grep -q 'RDC_SELFTEST_RUN_ID' "$e_log.out" \
  || fail "invalid RDC_SELFTEST_RUN_ID produced no diagnostic"
if [ -s "$e_log" ]; then
  fail "docker ran before the run id was validated: $(head -n 1 "$e_log")"
fi

printf 'selftest-concurrency test OK: per-run slug isolation, scoped cleanup, and locked image build verified\n'
