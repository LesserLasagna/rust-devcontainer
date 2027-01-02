#!/usr/bin/env bash
# The kit's self-test, on the host, with Docker. Installs the template into a
# throwaway copy of tests/sample-crate and proves, in the hardened containers:
#
#   core          preflight passes; `just gate` passes; the bad variant (an
#                 unwrap) fails the gate at clippy with unwrap_used; a missing
#                 tool makes the gate INCOMPLETE (exit 3), never green; the
#                 hooks (commit-msg, pre-commit on the staged tree, pre-push)
#                 accept good input and refuse bad
#   lsp           scripts/check-rust-lsp end to end over MCP
#   firewall      the egress allowlist: crates.io reachable, anything else not
#   distribution  copier: copy renders the pins, _skip_if_exists holds on a
#                 second copy, `copier update` takes a new kit release and keeps
#                 local edits, kit-drift flags stale pins, kit-status sees a
#                 newer release (networked)
#   lint          shellcheck, hadolint, actionlint, JSON and compose validity
#                 over the kit and a rendered project
#
#   tests/run.sh [core|lsp|firewall|distribution|lint|all]...   (default: all)
#
# The project is made the way a consumer makes one: a throwaway git copy of
# the kit is released as v0.1.0 (scripts/release --no-test, with a fake
# digest), then scripts/install-into copies it with copier. The image is a
# local build of image/ (KIT_VERSION=0.1.0) passed as RDC_IMAGE, unless
# RDC_IMAGE is already set (scripts/release sets it to the published image).
#
# Leaves no volume behind; keeps the images, which are the build cache.
#
# Concurrency: safe to run several invocations at once against one Docker
# daemon. Each run derives a unique slug (override with RDC_SELFTEST_RUN_ID,
# matching ^[a-z0-9][a-z0-9-]{0,39}$), so compose projects, volumes, fetch
# stamps and work dirs never collide and cleanup() tears down only this
# run's resources. The local image tags stay shared (they are the build
# cache and nothing removes them); the one expensive shared build, the
# self-test image, serializes on a host-wide lock file under TMPDIR.
set -uo pipefail
kit=$(cd "$(dirname "$0")/.." && pwd)
export HOST_UID=${HOST_UID:-$(id -u)} HOST_GID=${HOST_GID:-$(id -g)}
run_id=${RDC_SELFTEST_RUN_ID:-$(date +%s)-$$}
run_id_re='^[a-z0-9][a-z0-9-]{0,39}$'
[[ "$run_id" =~ $run_id_re ]] || {
  printf 'self-test: RDC_SELFTEST_RUN_ID must match %s, not %s\n' "$run_id_re" "$run_id" >&2
  exit 2
}
slug=rdc-selftest-$run_id
image_lock="${TMPDIR:-/tmp}/rdc-selftest-image.lock"
digest_a=sha256:$(printf 'a%.0s' {1..64})
digest_b=sha256:$(printf 'b%.0s' {1..64})
fake_repo=ghcr.io/selftest/rust-devcontainer
git_id=(-c user.name=selftest -c user.email=selftest@example.invalid)

results=()
failures=0
pass() { results+=("PASS  $1"); printf '\n### PASS %s\n' "$1"; }
fail() {
  results+=("FAIL  $1${2:+: $2}")
  failures=$((failures + 1))
  printf '\n### FAIL %s %s\n' "$1" "${2:-}"
}

work=$(mktemp -d "${TMPDIR:-/tmp}/rdc-selftest-${run_id}.XXXXXX")
cleanup() {
  local rc=$?
  docker compose --ansi never -f "$work/good/.devcontainer/compose.yaml" \
    -f "$work/good/.devcontainer/compose.firewall.yaml" down --volumes --remove-orphans \
    >/dev/null 2>&1 || true
  docker volume rm "$slug-cargo-home" "$slug-target" "$slug-gate-target" "$slug-lsp-target" \
    "$slug-render-default-cargo-home" "$slug-render-default-gate-target" \
    >/dev/null 2>&1 || true
  local keep=0
  case "${KEEP_WORK:-}" in
    1) keep=1 ;;
    0) keep=0 ;;
    *)
      if [ "$failures" -gt 0 ] || [ "$rc" -ne 0 ]; then
        keep=1
      fi
      ;;
  esac
  if [ "$keep" = 1 ]; then
    printf 'self-test: kept %s\n' "$work"
  else
    rm -rf "$work"
  fi
}
trap cleanup EXIT

dump_log_tail() {
  local name=$1 log=$2
  printf '\n--- log tail: %s (%s) ---\n' "$name" "$log"
  if [ -s "$log" ]; then
    tail -n 40 "$log"
  elif [ -f "$log" ]; then
    printf '(empty log)\n'
  else
    printf '(log file missing)\n'
  fi
  printf -- '--- end log tail: %s ---\n' "$name"
}

# expect NAME STATUS GREP LOG COMMAND...: COMMAND exits STATUS and its output
# (kept in LOG) matches GREP.
expect() {
  local name=$1 want=$2 pattern=$3 log=$work/$4.log status=0
  shift 4
  "$@" >"$log" 2>&1 || status=$?
  if [ "$status" -ne "$want" ]; then
    dump_log_tail "$name" "$log"
    fail "$name" "exit $status, expected $want (log: $log)"
  elif [ -n "$pattern" ] && ! grep -Eq -- "$pattern" "$log"; then
    dump_log_tail "$name" "$log"
    fail "$name" "output lacks /$pattern/ (log: $log)"
  else
    pass "$name"
  fi
}

# The self-test image tag is shared across runs (it is the local build
# cache); serialize its build on a host-wide lock so parallel cold runs
# never duplicate the work. An already-set RDC_IMAGE skips this entirely.
build_selftest_image() {
  if command -v flock >/dev/null 2>&1; then
    (
      flock 9
      docker build -q --build-arg KIT_VERSION=0.1.0 -t "$RDC_IMAGE" "$kit/image" >/dev/null
    ) 9>>"$image_lock"
  else
    docker build -q --build-arg KIT_VERSION=0.1.0 -t "$RDC_IMAGE" "$kit/image" >/dev/null
  fi
}

setup() {
  local good=$work/good fixture=$work/kit
  # The kit as a release would publish it: a git copy, pinned and tagged.
  mkdir -p "$fixture"
  (cd "$kit" && tar --exclude=./.git -cf - .) | tar -xf - -C "$fixture"
  "$fixture/scripts/release" 0.1.0 "$digest_a" --image "$fake_repo" --no-test >/dev/null
  git -C "$fixture" init -q -b main
  git -C "$fixture" add -A
  git "${git_id[@]}" -C "$fixture" commit -q -m 'chore(release): pin image 0.1.0'
  git "${git_id[@]}" -C "$fixture" tag -a v0.1.0 -m v0.1.0

  if [ -z "${RDC_IMAGE:-}" ]; then
    export RDC_IMAGE=rust-devcontainer:selftest
    build_selftest_image
  fi

  mkdir -p "$good"
  (cd "$kit/tests/sample-crate" && tar --exclude=./bad.sed -cf - .) | tar -xf - -C "$good"
  { printf '\n'; cat "$kit/template/Cargo.lints.toml"; } >>"$good/Cargo.toml"
  "$fixture/scripts/install-into" --name "$slug" -d with_firewall=true "$good" >"$work/install.log" 2>&1 \
    || { dump_log_tail setup-install "$work/install.log"; exit 1; }
  git -C "$good" init -q -b main
  git -C "$good" add -A
  git "${git_id[@]}" -C "$good" commit -q --no-verify -m 'chore: initial import'
}

core() {
  local good=$work/good bad=$work/bad
  expect preflight 0 'preflight: ready' preflight "$good/scripts/in-container" just preflight

  # Verify resolve_cargo_mount parsed real `docker compose --profile tools config`
  # output and fetch-skip genuinely fires on both named-volume and bind-mount paths.
  local expected_image expected_image_id expected_image_key lock_sha vol_stamp
  local stamp_kind stamp_vol stamp_created stamp_img stamp_img_id stamp_sha stamp_extra
  expected_image=$(docker compose --ansi never -f "$good/.devcontainer/compose.yaml" config --images dev | head -n1)
  expected_image_id=$(docker image inspect --format '{{.Id}}' "$expected_image")
  expected_image_key="$expected_image $expected_image_id"
  if command -v sha256sum >/dev/null 2>&1; then
    lock_sha=$(sha256sum "$good/Cargo.lock" | awk '{print $1}')
  else
    lock_sha=$(shasum -a 256 "$good/Cargo.lock" | awk '{print $1}')
  fi
  vol_stamp="$good/.git/rdc-fetch-$slug-cargo-home.stamp"
  if [ -f "$vol_stamp" ] \
    && IFS=' ' read -r stamp_kind stamp_vol stamp_created stamp_img stamp_img_id stamp_sha stamp_extra <"$vol_stamp" \
    && [ "$stamp_kind" = volume ] && [ "$stamp_vol" = "${slug}-cargo-home" ] \
    && [ -n "$stamp_created" ] && [ "$stamp_img" = "$expected_image" ] \
    && [ -n "$expected_image_id" ] && [ "$stamp_img_id" = "$expected_image_id" ] \
    && [ "$stamp_sha" = "$lock_sha" ] && [ -z "$stamp_extra" ]; then
    pass in-container-writes-real-compose-volume-stamp
  else
    fail in-container-writes-real-compose-volume-stamp \
      "missing or mismatched $vol_stamp ($(cat "$vol_stamp" 2>/dev/null || printf 'absent'))"
  fi
  # shellcheck disable=SC2016
  expect in-container-skips-warm-fetch 0 'in-container: skipping cargo fetch --locked.*--force-fetch' fetch-skip \
    env GATE_LOCK_WAIT=42 "$good/scripts/in-container" bash -c 'test "${GATE_LOCK_WAIT:-}" = "42"'

  local ci_cache="$work/ci-cache" ci_override="$work/compose.ci-cache.yaml"
  mkdir -p "$ci_cache/cargo-home" "$ci_cache/gate-target"
  cat >"$ci_override" <<EOF
services:
  fetch:
    volumes:
      - type: bind
        source: "$ci_cache/cargo-home"
        target: /cache/cargo
  gate:
    volumes:
      - type: bind
        source: "$ci_cache/cargo-home"
        target: /cache/cargo
        read_only: true
      - type: bind
        source: "$ci_cache/gate-target"
        target: /cache/target
EOF
  expect in-container-bind-override-fetch 0 '' fetch-bind-cold \
    "$good/scripts/in-container" --compose-override "$ci_override" true
  if [ -f "$ci_cache/cargo-home/.rdc-fetch.sha256" ] \
    && [ "$(cat "$ci_cache/cargo-home/.rdc-fetch.sha256")" = "bind $expected_image_key $lock_sha" ]; then
    pass in-container-writes-real-compose-bind-stamp
  else
    fail in-container-writes-real-compose-bind-stamp \
      "missing or mismatched bind stamp ($(cat "$ci_cache/cargo-home/.rdc-fetch.sha256" 2>/dev/null || printf 'absent'))"
  fi
  expect in-container-skips-warm-bind-fetch 0 'in-container: skipping cargo fetch --locked.*--force-fetch' fetch-bind-warm \
    "$good/scripts/in-container" --compose-override "$ci_override" true

  expect gate-passes 0 'gate: PASSED, every step ran' gate "$good/scripts/in-container" --no-fetch just gate
  # GATE_SNAPSHOT=1 must work when gate is invoked via a relative path from a subdir.
  expect gate-snapshot-relative-subdir 0 'check: passed' gate-snapshot-rel \
    "$good/scripts/in-container" --no-fetch bash -c 'cd scripts && GATE_SNAPSHOT=1 ./gate check'

  mkdir -p "$bad"
  (cd "$good" && tar --exclude=./.git -cf - .) | tar -xf - -C "$bad"

  # Extensionless bash and POSIX sh scripts (with or without flags) must reach
  # ShellCheck via shebang detection, while non-shell tools like shfmt must not.
  cat <<'EOF' >"$bad/scripts/bad-helper"
#!/usr/bin/env bash
set -euo pipefail
echo $1
EOF
  cat <<'EOF' >"$bad/scripts/bad-posix-sh"
#!/bin/sh -eu
echo $1
EOF
  cat <<'EOF' >"$bad/scripts/bad-env-sh"
#!/usr/bin/env sh -e
echo $1
EOF
  cat <<'EOF' >"$bad/scripts/not-a-shell"
#!/usr/bin/env shfmt
echo $1
EOF
  chmod +x "$bad/scripts/bad-helper" "$bad/scripts/bad-posix-sh" "$bad/scripts/bad-env-sh" "$bad/scripts/not-a-shell"
  expect bad-extensionless-shell-fails-shellcheck 1 'shellcheck +FAIL' bad-shell \
    "$bad/scripts/in-container" --no-fetch just gate
  if grep -q 'bad-helper' "$work/bad-shell.log" && grep -q 'SC2086' "$work/bad-shell.log"; then
    pass 'bad-extensionless-shell-names-sc2086'
  else
    fail 'bad-extensionless-shell-names-sc2086'
  fi
  if grep -q 'bad-posix-sh' "$work/bad-shell.log" && grep -q 'bad-env-sh' "$work/bad-shell.log"; then
    pass 'bad-posix-sh-flags-flagged'
  else
    fail 'bad-posix-sh-flags-flagged'
  fi
  if grep -q 'not-a-shell' "$work/bad-shell.log"; then
    fail 'shfmt-shebang-ignored' 'shellcheck unexpectedly linted #!/usr/bin/env shfmt'
  else
    pass 'shfmt-shebang-ignored'
  fi
  rm -f "$bad/scripts/bad-helper" "$bad/scripts/bad-posix-sh" "$bad/scripts/bad-env-sh" "$bad/scripts/not-a-shell"

  sed -i -f "$kit/tests/sample-crate/bad.sed" "$bad/src/lib.rs"
  if [ "$(diff "$good/src/lib.rs" "$bad/src/lib.rs" | grep -c '^>')" = 1 ]; then
    pass 'bad-variant-is-one-line'
  else
    fail 'bad-variant-is-one-line' 'bad.sed did not change exactly one line'
  fi
  expect bad-variant-fails-at-clippy 1 'clippy +FAIL' bad "$bad/scripts/in-container" --no-fetch just gate
  if grep -q 'unwrap_used' "$work/bad.log"; then pass 'bad-variant-names-unwrap_used'; else fail 'bad-variant-names-unwrap_used'; fi

  # A tool missing from PATH: the gate must say INCOMPLETE and exit 3.
  # shellcheck disable=SC2016 # expanded inside the container
  expect missing-tool-is-incomplete 3 'INCOMPLETE, not run: machete' incomplete \
    "$good/scripts/in-container" --no-fetch bash -c '
      mkdir /tmp/bin
      for f in /usr/local/bin/*; do [ "${f##*/}" = cargo-machete ] || ln -s "$f" /tmp/bin/; done
      PATH=/usr/local/cargo/bin:/tmp/bin:/usr/bin:/bin scripts/gate full'

  # commit-msg
  local msg=$work/msg
  printf 'feat(gate): add a check\n' >"$msg"
  expect commit-msg-accepts-conventional 0 '' msg-ok bash -c "cd '$good' && .githooks/commit-msg '$msg'"
  printf 'added a check\n' >"$work/msg-bad"
  expect commit-msg-refuses-free-form 1 'not a Conventional Commit' msg-bad \
    bash -c "cd '$good' && .githooks/commit-msg '$work/msg-bad'"
  printf 'fix: x\n\nCo-Authored-By: Someone <noreply@anthropic.com>\n' >"$work/msg-ai"
  expect commit-msg-refuses-attribution 1 'AI attribution' msg-ai \
    bash -c "cd '$good' && .githooks/commit-msg '$work/msg-ai'"

  # install-hooks: refuses a foreign hooksPath, then installs.
  git -C "$good" config core.hooksPath .husky
  expect install-hooks-refuses-foreign-path 1 'already .husky' hooks-refuse "$good/scripts/install-hooks"
  git -C "$good" config --unset core.hooksPath
  expect install-hooks-installs 0 'core.hooksPath = .githooks' hooks-install "$good/scripts/install-hooks"

  # pre-commit gates the index, not the working tree: a staged unwrap fails
  # even when the working tree is clean again.
  expect pre-commit-passes-clean-index 0 'check: passed' pre-commit-ok bash -c "cd '$good' && .githooks/pre-commit"
  cp "$bad/src/lib.rs" "$good/src/lib.rs"
  git -C "$good" add src/lib.rs
  git -C "$good" show HEAD:src/lib.rs >"$good/src/lib.rs"
  expect pre-commit-refuses-staged-unwrap 1 'unwrap_used' pre-commit-bad bash -c "cd '$good' && .githooks/pre-commit"
  git -C "$good" reset -q -- src/lib.rs

  # Where agents actually work: the dev service, writable mount, dev user.
  local dev=(docker compose --ansi never -f "$good/.devcontainer/compose.yaml")
  "${dev[@]}" up -d dev >/dev/null 2>&1
  expect gate-in-dev-service 0 'gate: PASSED, every step ran' gate-dev "${dev[@]}" exec -T dev just gate
  "${dev[@]}" down >/dev/null 2>&1 || true

  # Advisories, against the real RustSec database (networked).
  if [ "${RDC_SKIP_NETWORK:-0}" != 1 ]; then
    expect audit-advisories 0 'advisories ok' audit "$good/scripts/in-container" --network just audit
  fi

  # A second install: copier skips what differs, and install-into names it.
  printf '\n# local edit\n' >>"$good/justfile"
  expect install-into-reports-conflicts 3 'justfile' reinstall \
    "$work/kit/scripts/install-into" --name "$slug" -d with_firewall=true "$good"
  if grep -q '# local edit' "$good/justfile"; then pass install-into-keeps-local-file; else fail install-into-keeps-local-file; fi
  git -C "$good" checkout -q -- justfile .copier-answers.yml 2>/dev/null || true

  local head zero
  head=$(git -C "$good" rev-parse HEAD)
  zero=0000000000000000000000000000000000000000
  expect pre-push-gates-tip 0 'gate: PASSED' pre-push bash -c \
    "cd '$good' && printf 'refs/heads/main %s refs/heads/main %s\n' $head $zero | .githooks/pre-push origin file:///dev/null"
}

lsp() {
  local good=$work/good
  expect rust-lsp-pull-not-needed 0 '' lsp-image docker image inspect "$RDC_IMAGE"
  expect rust-lsp-smoke 0 'check-rust-lsp: PASSED' lsp-smoke "$good/scripts/check-rust-lsp" parse_port src/lib.rs
}

firewall() {
  local good=$work/good
  local compose=(docker compose --ansi never -f "$good/.devcontainer/compose.yaml"
    -f "$good/.devcontainer/compose.firewall.yaml")
  expect firewall-up 0 '' fw-up "${compose[@]}" up -d --build --wait dev
  expect firewall-allows-crates-io 0 '' fw-allow "${compose[@]}" exec -T dev \
    curl -sS --max-time 15 -o /dev/null https://index.crates.io/config.json
  # Resolves (DNS is allowed), then the connection is refused: not a DNS failure.
  expect firewall-blocks-others 1 'Could not connect|Failed to connect|Connection refused|timed out|No route' fw-block bash -c \
    "$(printf '%q ' "${compose[@]}") exec -T dev curl -sS --max-time 10 -o /dev/null https://example.com || exit 1"
  # dev holds no capability at all (bounding set empty): it cannot touch the rules.
  expect firewall-dev-has-no-caps 0 'CapBnd:\s+0+$' fw-caps "${compose[@]}" exec -T dev grep CapBnd /proc/self/status
  "${compose[@]}" down --remove-orphans >/dev/null 2>&1 || true

  # Edge cases against the built firewall sidecar image:
  local fw_run=(docker run --rm --read-only --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW
    --tmpfs '/run:rw,noexec,nosuid,nodev,size=1m')
  expect firewall-reports-dns-failure 1 'firewall: cannot resolve nonexistent\.invalid' fw-dns \
    "${fw_run[@]}" --network none -e RDC_FIREWALL_ALLOW=nonexistent.invalid \
    rust-devcontainer-firewall:local
  # shellcheck disable=SC2016
  expect firewall-rejects-blank-allowlist 1 'firewall: RDC_FIREWALL_ALLOW has no hosts' fw-blank \
    "${fw_run[@]}" --network none -e 'RDC_FIREWALL_ALLOW=   ' \
    rust-devcontainer-firewall:local \
    bash -c '/usr/local/bin/init-firewall; rc=$?; [ ! -e /run/firewall-ready ] || exit 99; exit "$rc"'
  # shellcheck disable=SC2016
  expect firewall-parses-padded-allowlist 0 'firewall: ready:' fw-padded \
    "${fw_run[@]}" -e $'RDC_FIREWALL_ALLOW=  index.crates.io\tcrates.io\ngithub.com' \
    rust-devcontainer-firewall:local \
    bash -c '
      /usr/local/bin/init-firewall &
      pid=$!
      trap "kill $pid 2>/dev/null || true" EXIT
      for _ in $(seq 1 100); do
        if [ -f /run/firewall-ready ]; then exit 0; fi
        kill -0 "$pid" 2>/dev/null || { wait "$pid"; exit $?; }
        sleep 0.2
      done
      exit 1
    '
  if grep -q 'allowed index\.crates\.io:' "$work/fw-padded.log" \
    && grep -q 'allowed crates\.io:' "$work/fw-padded.log" \
    && grep -q 'allowed github\.com:' "$work/fw-padded.log" \
    && ! grep -q 'self-test: warning' "$work/fw-padded.log"; then
    pass firewall-padded-allowlist-smoke-ok
  else
    dump_log_tail firewall-padded-allowlist-smoke-ok "$work/fw-padded.log"
    fail firewall-padded-allowlist-smoke-ok 'padded RDC_FIREWALL_ALLOW did not parse cleanly'
  fi
}

lint() {
  local good=$work/good
  mapfile -t shells < <(cd "$kit" && grep -rlE '^#!/usr/bin/env bash|^# shellcheck shell=bash' \
    --exclude-dir=.git --exclude='*.md' . | sort)
  local run=(docker run --rm --network none -v "$kit:/k:ro" -v "$good:/p:ro" -w /k "$RDC_IMAGE")
  expect shellcheck 0 '' shellcheck "${run[@]}" shellcheck -x "${shells[@]}"
  expect hadolint 0 '' hadolint "${run[@]}" hadolint --config template/.hadolint.yaml \
    .devcontainer/Dockerfile image/Dockerfile tools/copier/Dockerfile /p/.devcontainer/firewall/Dockerfile
  local workflows=() workflow_missing=() dir file before
  local had_nullglob=0 had_dotglob=0
  if shopt -q nullglob; then had_nullglob=1; fi
  if shopt -q dotglob; then had_dotglob=1; fi
  shopt -s nullglob dotglob
  for dir in .github/workflows template/.github/workflows; do
    before=${#workflows[@]}
    for file in "$kit/$dir/"*.{yml,yaml}; do
      [[ -f "$file" && ! -L "$file" ]] || continue
      workflows+=("${file#"$kit/"}")
    done
    if (( ${#workflows[@]} == before )); then
      workflow_missing+=("$dir")
    fi
  done
  if (( ! had_nullglob )); then shopt -u nullglob; fi
  if (( ! had_dotglob )); then shopt -u dotglob; fi
  if (( ${#workflow_missing[@]} > 0 )); then
    fail actionlint "no .yml or .yaml workflows in ${workflow_missing[*]}"
  else
    expect actionlint 0 '' actionlint "${run[@]}" actionlint "${workflows[@]}"
  fi
  expect json-valid 0 '' json "${run[@]}" jq empty /p/.mcp.json /p/.claude/settings.json \
    examples/claude-stop-hook/settings.json template/.editorconfig-checker.json
  # devcontainer.json is JSONC: strip whole-line // comments, then parse.
  expect devcontainer-jsonc-valid 0 '' jsonc "${run[@]}" bash -c \
    "sed -E '/^[[:space:]]*\\/\\//d' /p/.devcontainer/devcontainer.json | jq empty"
  expect compose-config 0 '' compose-base docker compose -f "$good/.devcontainer/compose.yaml" config -q
  expect compose-config-firewall 0 '' compose-fw docker compose -f "$good/.devcontainer/compose.yaml" \
    -f "$good/.devcontainer/compose.firewall.yaml" config -q
  expect compose-config-debug 0 '' compose-debug docker compose -f "$good/.devcontainer/compose.yaml" \
    -f "$good/.devcontainer/compose.debug.yaml" config -q
}

# copier, in the kit's tooling container, as the current user, in DIR.
copier_in() {
  local dir=$1
  shift
  docker run --rm -u "$(id -u):$(id -g)" --network none \
    -e GIT_AUTHOR_NAME=selftest -e GIT_AUTHOR_EMAIL=selftest@example.invalid \
    -e GIT_COMMITTER_NAME=selftest -e GIT_COMMITTER_EMAIL=selftest@example.invalid \
    -v "$work:$work" -w "$dir" rust-devcontainer-copier:local "$@"
}

# drift DIR VERSION_FILE_CONTENT MODE: scripts/kit-drift in the kit image,
# with the image's version file replaced to simulate another image build.
drift() {
  printf '%s\n' "$2" >"$work/image-version"
  docker run --rm --network none -e KIT_DRIFT="$3" -v "$1:/w:ro" \
    -v "$work/image-version:/etc/rust-devcontainer/version:ro" -w /w "$RDC_IMAGE" scripts/kit-drift
}

distribution() {
  local good=$work/good fixture=$work/kit
  # copy: the answers and both pins rendered, conditional files honoured.
  if grep -q '^_commit: v0.1.0$' "$good/.copier-answers.yml" \
    && grep -qx "digest=$digest_a" "$good/.kit-image-digest" \
    && grep -qF "image: \${RDC_IMAGE:-$fake_repo@$digest_a}" "$good/.devcontainer/compose.yaml" \
    && [ -f "$good/.devcontainer/compose.firewall.yaml" ] && [ -f "$good/.mcp.json" ] \
    && grep -q 'msrv = "1.100.1"' "$good/clippy.toml"; then
    pass copier-copy-renders-pins
  else
    fail copier-copy-renders-pins 'answers, pins or conditional files missing'
  fi
  expect kit-drift-consistent 0 'running image built for kit 0.1.0' drift-ok drift "$good" 0.1.0 strict

  # A second copy: _skip_if_exists keeps a customized AGENTS.md even with
  # --overwrite, while a kit-owned file (justfile) is restored.
  local second=$work/second
  mkdir -p "$second"
  (cd "$good" && tar --exclude=./.git -cf - .) | tar -xf - -C "$second"
  printf '\nlocal rule\n' >>"$second/AGENTS.md"
  printf '\n# local edit\n' >>"$second/justfile"
  expect copier-recopy-runs 0 '' recopy copier_in "$second" copy --defaults --overwrite \
    --data "project_name=$slug" --data with_firewall=true "$fixture" "$second"
  if grep -q 'local rule' "$second/AGENTS.md" && ! grep -q 'local edit' "$second/justfile"; then
    pass copier-skip-if-exists-holds
  else
    fail copier-skip-if-exists-holds 'AGENTS.md lost its edit, or justfile kept a local edit'
  fi

  # A new kit release v0.2.0: a template change and a new digest.
  printf '# kit 0.2.0 marker\n' >>"$fixture/template/scripts/check"
  "$fixture/scripts/release" 0.2.0 "$digest_b" --no-test >/dev/null
  git -C "$fixture" add -A
  git "${git_id[@]}" -C "$fixture" commit -q -m 'chore(release): pin image 0.2.0'
  git "${git_id[@]}" -C "$fixture" tag -a v0.2.0 -m v0.2.0

  if [ "${RDC_SKIP_NETWORK:-0}" != 1 ]; then
    expect kit-status-sees-new-release 0 '0\.2\.0|[Nn]ew' kit-status "$good/scripts/kit-status"
  fi

  # update, on a clean tree, with a committed local edit to keep.
  printf '\nlocal rule\n' >>"$good/AGENTS.md"
  git -C "$good" add AGENTS.md
  git "${git_id[@]}" -C "$good" commit -q --no-verify -m 'docs: local agent rule'
  expect copier-update-runs 0 '' update copier_in "$good" update --defaults
  if grep -q '^_commit: v0.2.0$' "$good/.copier-answers.yml" \
    && grep -q 'kit 0.2.0 marker' "$good/scripts/check" \
    && grep -qx "digest=$digest_b" "$good/.kit-image-digest" \
    && grep -qF "$fake_repo@$digest_b" "$good/.devcontainer/compose.yaml" \
    && grep -q 'local rule' "$good/AGENTS.md"; then
    pass copier-update-takes-release-keeps-edits
  else
    fail copier-update-takes-release-keeps-edits 'update did not move the pins or lost a local edit'
  fi
  git -C "$good" add -A
  git "${git_id[@]}" -C "$good" commit -q --no-verify -m 'chore: update the kit to v0.2.0'

  # Drift: the running image is still 0.1.0 while the project is pinned to 0.2.0.
  expect kit-drift-flags-old-image 1 'built for kit 0.1.0, project pinned to 0.2.0' drift-image \
    drift "$good" 0.1.0 strict
  expect kit-drift-warn-mode-passes 0 'DRIFT' drift-warn drift "$good" 0.1.0 warn
  # A stale digest left in compose.yaml after a partial update.
  sed -i "s|$digest_b|$digest_a|" "$good/.devcontainer/compose.yaml"
  expect kit-drift-flags-stale-digest 1 'compose.yaml runs .*pins' drift-digest drift "$good" 0.2.0 strict
  # The same through preflight, as wired (no fetch: the container is offline).
  printf '0.2.0\n' >"$work/image-version"
  expect preflight-strict-fails-on-stale-digest 1 'kit pins drifted' preflight-drift \
    docker run --rm --network none -e KIT_DRIFT=strict -e PREFLIGHT_NO_FETCH=1 -e HOME=/tmp \
    -e CARGO_NET_OFFLINE=true -v "$good:/w:ro" -v "$work/image-version:/etc/rust-devcontainer/version:ro" \
    -w /w "$RDC_IMAGE" scripts/preflight.sh
  git -C "$good" checkout -q -- .devcontainer/compose.yaml
  expect kit-drift-consistent-after-update 0 'running image built for kit 0.2.0' drift-ok2 \
    drift "$good" 0.2.0 strict
  # Backward compatibility: a legacy .kit-image-digest without kit_version falls back to version.
  sed -i '/^kit_version=/d' "$good/.kit-image-digest"
  expect kit-drift-legacy-without-kit-version 0 'kit pin at 0\.2\.0' drift-legacy \
    drift "$good" 0.2.0 strict
  git -C "$good" checkout -q -- .kit-image-digest

  # A template-only release v0.2.1 that retains the 0.2.0 image and digest.
  printf '# kit 0.2.1 template-only marker\n' >>"$fixture/template/scripts/check"
  "$fixture/scripts/release" 0.2.0 "$digest_b" --kit-version 0.2.1 --no-test >/dev/null
  git -C "$fixture" add -A
  git "${git_id[@]}" -C "$fixture" commit -q -m 'chore(release): prepare template release 0.2.1 (image 0.2.0)'
  git "${git_id[@]}" -C "$fixture" tag -a v0.2.1 -m v0.2.1

  expect copier-update-template-only-runs 0 '' update-template-only copier_in "$good" update --defaults
  if grep -q '^_commit: v0.2.1$' "$good/.copier-answers.yml" \
    && grep -q 'kit 0.2.1 template-only marker' "$good/scripts/check" \
    && grep -qx 'version=0.2.0' "$good/.kit-image-digest" \
    && grep -qx 'kit_version=0.2.1' "$good/.kit-image-digest" \
    && grep -qx "digest=$digest_b" "$good/.kit-image-digest"; then
    pass copier-update-template-only-pins
  else
    fail copier-update-template-only-pins 'template-only update did not set kit_version=0.2.1 with image version=0.2.0'
  fi
  git -C "$good" add -A
  git "${git_id[@]}" -C "$good" commit -q --no-verify -m 'chore: update the kit to v0.2.1'

  expect kit-drift-template-only-passes 0 'kit pin at 0\.2\.1' drift-template-only-ok \
    drift "$good" 0.2.0 strict
  expect kit-drift-template-only-flags-old-image 1 'built for kit 0.1.0, project pinned to 0.2.0' \
    drift-template-only-old-image drift "$good" 0.1.0 strict
  sed -i 's/^_commit: v0\.2\.1$/_commit: v0.2.0/' "$good/.copier-answers.yml"
  expect kit-drift-template-only-flags-wrong-commit 1 'copier answers at v0\.2\.0, \.kit-image-digest kit_version at 0\.2\.1' \
    drift-template-only-commit drift "$good" 0.2.0 strict
  git -C "$good" checkout -q -- . 2>/dev/null || true

  # The default answers (no firewall) and with_lsp=false: rendered cleanly,
  # valid, and the default one passes the full gate.
  local variant dir
  for variant in default nolsp; do
    dir=$work/render-$variant
    mkdir -p "$dir"
    (cd "$kit/tests/sample-crate" && tar --exclude=./bad.sed -cf - .) | tar -xf - -C "$dir"
    { printf '\n'; cat "$kit/template/Cargo.lints.toml"; } >>"$dir/Cargo.toml"
    local extra=()
    [ "$variant" = default ] || extra=(-d with_lsp=false)
    expect "render-$variant" 0 '' "render-$variant" \
      "$fixture/scripts/install-into" --name "${slug}-render-$variant" "${extra[@]}" "$dir"
    if grep -rlE '\{\{|\{%' "$dir" --exclude-dir=.git --exclude=justfile --exclude=gate.yml >/dev/null; then
      fail "render-$variant-no-leftover-jinja" "$(grep -rlE '\{\{|\{%' "$dir" --exclude=justfile --exclude=gate.yml | head -3)"
    else
      pass "render-$variant-no-leftover-jinja"
    fi
    expect "render-$variant-compose-valid" 0 '' "render-$variant-compose" \
      docker compose -f "$dir/.devcontainer/compose.yaml" config -q
    expect "render-$variant-lint" 0 '' "render-$variant-lint" docker run --rm --network none \
      -e HOME=/tmp -v "$dir:/w:ro" -w /w "$RDC_IMAGE" bash -c \
      "sed -E '/^[[:space:]]*\\/\\//d' .devcontainer/devcontainer.json | jq empty && editorconfig-checker && RUST_LOG=warn taplo fmt --check && typos"
  done
  if [ ! -e "$work/render-default/.devcontainer/compose.firewall.yaml" ] \
    && [ -f "$work/render-default/.mcp.json" ] \
    && [ ! -e "$work/render-nolsp/.mcp.json" ] && [ ! -e "$work/render-nolsp/scripts/rust-lsp" ] \
    && ! grep -q 'rust-lsp' "$work/render-nolsp/.devcontainer/compose.yaml" \
    && ! grep -q 'Code intelligence' "$work/render-nolsp/AGENTS.md"; then
    pass render-conditionals
  else
    fail render-conditionals 'firewall or LSP files present when turned off'
  fi
  expect render-default-gate 0 'gate: PASSED, every step ran' render-default-gate \
    "$work/render-default/scripts/in-container" just gate
  docker volume rm "$slug-render-default-cargo-home" "$slug-render-default-gate-target" \
    >/dev/null 2>&1 || true
}

stages=("$@")
[ "${#stages[@]}" -gt 0 ] || stages=(all)
setup
for stage in "${stages[@]}"; do
  case "$stage" in
    all) core; lsp; firewall; distribution; lint ;;
    core | lsp | firewall | distribution | lint) "$stage" ;;
    *) printf 'unknown stage %s\n' "$stage" >&2; exit 2 ;;
  esac
done

printf '\n=== self-test summary\n'
printf '  %s\n' "${results[@]}"
[ "$failures" -eq 0 ] || { printf 'self-test: %d failure(s)\n' "$failures"; exit 1; }
printf 'self-test: all passed\n'
