#!/usr/bin/env bash
# Negative regression tests for repository validator scripts.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

base="$tmp/base"
work="$tmp/work"
mkdir -p "$base"
git -C "$root" archive HEAD | tar -x -C "$base"

expect_fail() {
  local label=$1
  shift
  if "$@" >/dev/null 2>&1; then
    printf 'FAIL: expected non-zero exit for %s\n' "$label" >&2
    exit 1
  fi
}

reset_work() {
  rm -rf "$work"
  cp -a "$base" "$work"
}

# 1. check-agents.py: missing bare script reference
reset_work
cat <<'EOF' >>"$work/AGENTS.md"

- Missing bare script: `tests/does-not-exist.sh`
EOF
expect_fail "check-agents missing bare script" python3 "$root/scripts/check-agents.py" --root "$work"

# 2. check-agents.py: missing python3 script reference
reset_work
cat <<'EOF' >>"$work/AGENTS.md"

- Missing python checker: `python3 scripts/missing-checker.py`
EOF
expect_fail "check-agents missing python3 script" python3 "$root/scripts/check-agents.py" --root "$work"

# 3. check-image-deps.py: Rust version drift in template/rust-toolchain.toml
reset_work
python3 - "$work/template/rust-toolchain.toml" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(re.sub(r'channel\s*=\s*"[^"]+"', 'channel = "1.0.0"', p.read_text(encoding="utf-8")), encoding="utf-8")
PY
expect_fail "check-image-deps Rust drift" python3 "$root/scripts/check-image-deps.py" --root "$work"

# 4. check-image-deps.py: Copier pin drift in template/scripts/kit-status
reset_work
python3 - "$work/template/scripts/kit-status" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(re.sub(r'copier_version=[0-9.]+', 'copier_version=0.0.1', p.read_text(encoding="utf-8")), encoding="utf-8")
PY
expect_fail "check-image-deps Copier drift" python3 "$root/scripts/check-image-deps.py" --root "$work"

# 5. check-feature-flags.py: dead/unreferenced flag in config/feature-flags.json
reset_work
python3 - "$work/config/feature-flags.json" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
data["flags"]["dead_regression_flag"] = {
    "default": False,
    "status": "active",
    "owner": "maintainers",
    "added_on": "2026-12-28",
    "description": "Unreferenced flag for negative test"
}
p.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY
expect_fail "check-feature-flags dead flag" python3 "$root/scripts/check-feature-flags.py" --root "$work"

# 6. scripts/install-into: every long CLI flag parsed in the option loop appears in --help
help_text=$("$root/scripts/install-into" --help)
python3 - "$root/scripts/install-into" "$help_text" <<'PY'
import re, sys
from pathlib import Path

script_text = Path(sys.argv[1]).read_text(encoding="utf-8")
help_text = sys.argv[2]

m = re.search(r'while \[ "\$#" -gt 0 \]; do.*?^done$', script_text, re.MULTILINE | re.DOTALL)
assert m, "could not locate option loop in scripts/install-into"
loop_text = m.group(0)

flags = set()
for line in loop_text.splitlines():
    if re.match(r"^\s*-[^)]*\)\s*$", line):
        flags.update(re.findall(r"--[a-z][a-z0-9-]*", line))

assert flags, "expected at least one long flag in scripts/install-into option loop"
missing = sorted(f for f in flags if f not in help_text)
assert not missing, f"scripts/install-into --help missing flags: {missing}"
PY

# 7. check-release-health.py: Docker-less OCI HTTP fallback and GitHub 403/404 handling
python3 - "$root/scripts" <<'PY'
import io
import json
import sys
import urllib.error
from unittest import mock

sys.path.insert(0, sys.argv[1])
import importlib.util

spec = importlib.util.spec_from_file_location(
    "check_release_health", f"{sys.argv[1]}/check-release-health.py"
)
crh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(crh)

digest = "sha256:" + "a" * 64
ref = f"ghcr.io/lesserlasagna/rust-devcontainer@{digest}"

# 7a. parse_image_reference
assert crh.parse_image_reference(ref) == ("ghcr.io", "lesserlasagna/rust-devcontainer", digest)
assert crh.parse_image_reference(f"ghcr.io/org/repo:v0.3.0@{digest}") == ("ghcr.io", "org/repo", digest)
assert crh.parse_image_reference(f"registry.local:5000/org/repo@{digest}") == (
    "registry.local:5000",
    "org/repo",
    digest,
)
for bad in ("ghcr.io/org/repo", "ghcr.io/org/repo@sha256:short", f"repo@{digest}"):
    try:
        crh.parse_image_reference(bad)
    except ValueError:
        pass
    else:
        raise AssertionError(f"expected ValueError for {bad!r}")

# 7b. --no-docker CLI flag
parsed = crh.parse_args(["--no-docker"])
assert parsed.no_docker is True

# 7c. Docker-less OCI Registry v2 HTTP fallback (auto-fallback when docker is absent)
class FakeResponse:
    def __init__(self, payload, content_type="application/json"):
        self._body = json.dumps(payload).encode("utf-8")
        self.headers = {"Content-Type": content_type}

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


seen_requests = []


def fake_urlopen(req, timeout=30):
    seen_requests.append((req.full_url, dict(req.header_items())))
    if req.full_url.startswith("https://ghcr.io/token?"):
        assert "service=ghcr.io" in req.full_url, req.full_url
        assert "repository%3Alesserlasagna%2Frust-devcontainer%3Apull" in req.full_url, req.full_url
        return FakeResponse({"token": "anon-test-token"})
    if req.full_url == f"https://ghcr.io/v2/lesserlasagna/rust-devcontainer/manifests/{digest}":
        headers = {k.lower(): v for k, v in req.header_items()}
        assert headers.get("authorization") == "Bearer anon-test-token", headers
        assert "application/vnd.oci.image.index.v1+json" in headers.get("accept", ""), headers
        return FakeResponse(
            {
                "schemaVersion": 2,
                "mediaType": "application/vnd.oci.image.index.v1+json",
                "manifests": [
                    {"platform": {"os": "linux", "architecture": "amd64"}},
                    {"platform": {"os": "linux", "architecture": "arm64"}},
                    {"platform": {"os": "unknown", "architecture": "unknown"}},
                ],
            },
            content_type="application/vnd.oci.image.index.v1+json",
        )
    raise AssertionError(f"unexpected URL: {req.full_url}")


with mock.patch.object(crh.shutil, "which", return_value=None), mock.patch.object(
    crh.urllib.request, "urlopen", side_effect=fake_urlopen
):
    res = crh.inspect_manifest(ref, retries=1)

assert res["ok"] is True, res
assert res["method"] == "oci-http", res
assert res["media_type"] == "application/vnd.oci.image.index.v1+json", res
assert res["platforms"] == ["linux/amd64", "linux/arm64"], res
assert len(seen_requests) == 2, seen_requests

# 7d. OCI HTTP 404 fails cleanly
def fake_urlopen_404(req, timeout=30):
    if req.full_url.startswith("https://ghcr.io/token?"):
        return FakeResponse({"token": "anon-test-token"})
    raise urllib.error.HTTPError(req.full_url, 404, "Not Found", {}, io.BytesIO(b""))


with mock.patch.object(crh.urllib.request, "urlopen", side_effect=fake_urlopen_404):
    res_404 = crh.inspect_manifest(ref, retries=1, use_docker=False)

assert res_404["ok"] is False and res_404["status"] == "failed", res_404
assert res_404["method"] == "oci-http" and "404" in res_404["error"], res_404

# 7e. GitHub HTTP 403 rate-limit degrades gracefully without failing overall check
def fake_gh_403(endpoint):
    raise crh.GitHubAPIError(endpoint, "HTTP 403 API rate limit exceeded", status_code=403)


with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_403):
    gh_degraded = crh.check_github_release("LesserLasagna/rust-devcontainer", "0.3.0", "0.3.0")

assert gh_degraded["ok"] is True, gh_degraded
assert gh_degraded["status"] == "degraded", gh_degraded
assert gh_degraded["errors"] == [], gh_degraded
assert len(gh_degraded.get("warnings") or []) == 3, gh_degraded
assert gh_degraded["tags"]["kit_tag_present"] is None, gh_degraded
assert gh_degraded["tags"]["image_tag_present"] is None, gh_degraded

# 7f. GitHub HTTP 404 missing tag still fails
def fake_gh_404_tag(endpoint):
    if "workflows/publish.yml/runs" in endpoint:
        return {
            "workflow_runs": [
                {"id": 1, "status": "completed", "conclusion": "success", "head_branch": "image-v0.3.0"}
            ]
        }
    if endpoint.endswith("/v0.3.0"):
        raise crh.GitHubAPIError(endpoint, "HTTP 404 Not Found", status_code=404)
    return {"ref": "refs/tags/image-v0.3.0"}


with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_404_tag):
    gh_missing = crh.check_github_release("LesserLasagna/rust-devcontainer", "0.3.0", "0.3.0")

assert gh_missing["ok"] is False, gh_missing
assert gh_missing["status"] == "failed", gh_missing
assert any("not found" in err for err in gh_missing["errors"]), gh_missing
PY

# 7g. check-release-health.py: --require-platforms pass, linux/arm64/v8 normalization, and missing-platform fail
python3 - "$root/scripts" <<'PY'
import json
import sys
from unittest import mock

sys.path.insert(0, sys.argv[1])
import importlib.util

spec = importlib.util.spec_from_file_location(
    "check_release_health", f"{sys.argv[1]}/check-release-health.py"
)
crh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(crh)

parsed = crh.parse_args(["--require-platforms", "linux/amd64,linux/arm64"])
assert parsed.require_platforms == "linux/amd64,linux/arm64", parsed
assert crh.parse_required_platforms(parsed.require_platforms) == ["linux/amd64", "linux/arm64"]
assert crh.parse_required_platforms(None) == []

for bad in ("linux", "linux/amd64,", ",linux/arm64", "linux/amd64/v8/extra", "bad platform"):
    try:
        crh.parse_required_platforms(bad)
    except ValueError:
        pass
    else:
        raise AssertionError(f"expected ValueError for {bad!r}")

digest = "sha256:" + "b" * 64
ref = f"ghcr.io/lesserlasagna/rust-devcontainer@{digest}"


class FakeResponse:
    def __init__(self, payload, content_type="application/vnd.oci.image.index.v1+json"):
        self._body = json.dumps(payload).encode("utf-8")
        self.headers = {"Content-Type": content_type}

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


def make_fake_urlopen(platform_entries):
    def fake_urlopen(req, timeout=30):
        if req.full_url.startswith("https://ghcr.io/token?"):
            return FakeResponse({"token": "anon-test-token"}, content_type="application/json")
        return FakeResponse(
            {
                "schemaVersion": 2,
                "mediaType": "application/vnd.oci.image.index.v1+json",
                "manifests": [{"platform": p} for p in platform_entries],
            }
        )

    return fake_urlopen


# Pass when all required platforms are present (including linux/arm64/v8 matching linux/arm64)
multi_urlopen = make_fake_urlopen(
    [
        {"os": "linux", "architecture": "amd64"},
        {"os": "linux", "architecture": "arm64", "variant": "v8"},
    ]
)
with mock.patch.object(crh.urllib.request, "urlopen", side_effect=multi_urlopen):
    res_pass = crh.inspect_manifest(
        ref, retries=1, use_docker=False, required_platforms=["linux/amd64", "linux/arm64"]
    )
assert res_pass["ok"] is True, res_pass
assert res_pass["status"] == "ok", res_pass
assert res_pass["missing_platforms"] == [], res_pass

# Single-arch manifest passes by default (no --require-platforms), fails when arm64 is required
single_urlopen = make_fake_urlopen([{"os": "linux", "architecture": "amd64"}])
with mock.patch.object(crh.urllib.request, "urlopen", side_effect=single_urlopen):
    res_default = crh.inspect_manifest(ref, retries=1, use_docker=False)
    res_missing = crh.inspect_manifest(
        ref, retries=1, use_docker=False, required_platforms=["linux/amd64", "linux/arm64"]
    )
assert res_default["ok"] is True, res_default
assert res_missing["ok"] is False, res_missing
assert res_missing["status"] == "failed", res_missing
assert res_missing["missing_platforms"] == ["linux/arm64"], res_missing
assert "linux/arm64" in res_missing["error"], res_missing
PY

# 7h. check-image-deps.py: multi-arch tools.lock validation (missing ARM64, duplicate var, unused var)
reset_work
cp "$root/image/tools.lock" "$work/image/tools.lock"
cp "$root/image/install-tools.sh" "$work/image/install-tools.sh"
cp "$root/image/Dockerfile" "$work/image/Dockerfile"
cp "$root/tools/copier/Dockerfile" "$work/tools/copier/Dockerfile"
cp "$root/tools/copier/requirements.txt" "$work/tools/copier/requirements.txt"
python3 "$root/scripts/check-image-deps.py" --root "$work" >/dev/null

# Missing ARM64 checksum
python3 - "$work/image/tools.lock" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = [l for l in p.read_text(encoding="utf-8").splitlines() if not l.startswith("JUST_SHA256_ARM64=")]
p.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
expect_fail "check-image-deps missing ARM64 checksum" python3 "$root/scripts/check-image-deps.py" --root "$work"

# Duplicate variable in tools.lock
cp "$root/image/tools.lock" "$work/image/tools.lock"
printf '\nJUST_VERSION=1.60.0\n' >>"$work/image/tools.lock"
expect_fail "check-image-deps duplicate tools.lock variable" python3 "$root/scripts/check-image-deps.py" --root "$work"

# Unused variable in tools.lock
cp "$root/image/tools.lock" "$work/image/tools.lock"
printf '\nUNUSED_TOOL_VERSION=1.0.0\n' >>"$work/image/tools.lock"
expect_fail "check-image-deps unused tools.lock variable" python3 "$root/scripts/check-image-deps.py" --root "$work"

# CARGO_MUTANTS_VERSION ARG drift between image/Dockerfile and image/tools.lock
cp "$root/image/tools.lock" "$work/image/tools.lock"
python3 - "$work/image/Dockerfile" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(
    re.sub(r"ARG CARGO_MUTANTS_VERSION=[0-9.]+", "ARG CARGO_MUTANTS_VERSION=0.0.1", p.read_text(encoding="utf-8")),
    encoding="utf-8",
)
PY
expect_fail "check-image-deps CARGO_MUTANTS_VERSION drift" python3 "$root/scripts/check-image-deps.py" --root "$work"
cp "$root/image/Dockerfile" "$work/image/Dockerfile"

# Copier requirements: commented --require-hashes must not satisfy pip install check
python3 - "$work/tools/copier/Dockerfile" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8").replace("--require-hashes ", "")
p.write_text("# --require-hashes\n" + text, encoding="utf-8")
PY
expect_fail "check-image-deps commented --require-hashes" python3 "$root/scripts/check-image-deps.py" --root "$work"

# Copier requirements: missing --only-binary=:all:
cp "$root/tools/copier/Dockerfile" "$work/tools/copier/Dockerfile"
python3 - "$work/tools/copier/Dockerfile" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("--only-binary=:all: ", ""), encoding="utf-8")
PY
expect_fail "check-image-deps missing --only-binary=:all:" python3 "$root/scripts/check-image-deps.py" --root "$work"
cp "$root/tools/copier/Dockerfile" "$work/tools/copier/Dockerfile"

# Copier requirements: missing --hash on a package
python3 - "$work/tools/copier/requirements.txt" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8") + "\nfoo==1.0.0\n", encoding="utf-8")
PY
expect_fail "check-image-deps copier requirement missing hash" python3 "$root/scripts/check-image-deps.py" --root "$work"

# Copier requirements: copier== version mismatch
cp "$root/tools/copier/requirements.txt" "$work/tools/copier/requirements.txt"
python3 - "$work/tools/copier/requirements.txt" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(re.sub(r"^copier==[0-9.]+", "copier==0.0.1", p.read_text(encoding="utf-8"), flags=re.M), encoding="utf-8")
PY
expect_fail "check-image-deps copier version mismatch in requirements.txt" python3 "$root/scripts/check-image-deps.py" --root "$work"

# Copier requirements: platform-specific compiled package with only one arch hash
cp "$root/tools/copier/requirements.txt" "$work/tools/copier/requirements.txt"
python3 - "$work/tools/copier/requirements.txt" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
text = re.sub(
    r"(pydantic-core==[^\n]+\\\n\s+--hash=sha256:[0-9a-f]{64}) \\\n\s+--hash=sha256:[0-9a-f]{64}",
    r"\1",
    p.read_text(encoding="utf-8"),
)
p.write_text(text, encoding="utf-8")
PY
expect_fail "check-image-deps single-arch hash on compiled package" python3 "$root/scripts/check-image-deps.py" --root "$work"

# 7i. image/install-tools.sh: TARGETARCH resolution and checksum selection
(
  # shellcheck source=image/install-tools.sh
  . "$root/image/install-tools.sh"
  [ "$(resolve_target_arch amd64)" = "amd64" ]
  [ "$(resolve_target_arch x86_64)" = "amd64" ]
  [ "$(resolve_target_arch arm64)" = "arm64" ]
  [ "$(resolve_target_arch aarch64)" = "arm64" ]
  [ "$(musl_triple_for_arch amd64)" = "x86_64-unknown-linux-musl" ]
  [ "$(musl_triple_for_arch arm64)" = "aarch64-unknown-linux-musl" ]
  [ "$(select_sha256 amd64 sum-amd64 sum-arm64)" = "sum-amd64" ]
  [ "$(select_sha256 arm64 sum-amd64 sum-arm64)" = "sum-arm64" ]
  expect_fail "install-tools unsupported target arch" resolve_target_arch s390x
)

# 8. scripts/bootstrap-maintainer-host: --help and --dry-run exit 0 with expected output
bootstrap_help=$("$root/scripts/bootstrap-maintainer-host" --help)
for expected in "--dry-run" "--apply" "--verify" "--help"; do
  case "$bootstrap_help" in
    *"$expected"*) ;;
    *)
      printf 'FAIL: bootstrap-maintainer-host --help missing %s\n' "$expected" >&2
      exit 1
      ;;
  esac
done

bootstrap_dry=$("$root/scripts/bootstrap-maintainer-host" --dry-run)
for expected in "TOOL" "STATUS" "git" "python3" "shellcheck" "jq" "rg" "just" "gh" "go" "docker:" "gh auth:"; do
  case "$bootstrap_dry" in
    *"$expected"*) ;;
    *)
      printf 'FAIL: bootstrap-maintainer-host --dry-run missing %s\n' "$expected" >&2
      exit 1
      ;;
  esac
done

expect_fail "bootstrap-maintainer-host unknown flag" "$root/scripts/bootstrap-maintainer-host" --unknown-flag

# 9. check-factory-spec.py: multiline scalar in sequence item preserves sibling keys, and non-pipeline automation requires stopAfter
python3 - "$root/scripts" <<'PY'
import importlib.util
import sys

sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location("check_factory_spec", f"{sys.argv[1]}/check-factory-spec.py")
cfs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cfs)

sample = """
items:
  - description: >-
      First folded line
      Second folded line
    score: 1.0
    value: approve
  - description: |-
      Line one
      Line two
    score: 0.4
    value: revise
"""
parsed = cfs.parse_yaml_subset(sample, "<regression>")
assert parsed == {
    "items": [
        {
            "description": "First folded line Second folded line",
            "score": 1.0,
            "value": "approve",
        },
        {
            "description": "Line one\nLine two",
            "score": 0.4,
            "value": "revise",
        },
    ]
}, f"unexpected multiline sequence parse: {parsed!r}"
PY

spec_work="$tmp/spec-work"
rm -rf "$spec_work"
cp -a "$base" "$spec_work"
cp "$root/factory/automations/issue-triage/automation.md" "$spec_work/factory/automations/issue-triage/automation.md"
python3 "$root/scripts/check-factory-spec.py" --root "$spec_work" >/dev/null
python3 - "$spec_work/factory/automations/issue-triage/automation.md" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
lines = [line for line in p.read_text(encoding="utf-8").splitlines() if not line.strip().startswith("stopAfter:")]
p.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
expect_fail "check-factory-spec non-pipeline automation missing stopAfter" \
  python3 "$root/scripts/check-factory-spec.py" --root "$spec_work"

# Unconditional automation (triggers with no label key) must also require stopAfter
cat <<'EOF' > "$spec_work/factory/automations/issue-triage/automation.md"
---
name: Unconditional Triage
description: Triggered on every opened issue without a trigger label.
triggers:
  - type: github_issue
    events:
      - opened
blueprint:
  start: triage
---
Unconditional automation missing stopAfter.
EOF
expect_fail "check-factory-spec unconditional automation missing stopAfter" \
  python3 "$root/scripts/check-factory-spec.py" --root "$spec_work"

# 10. pr-review-summary.py: active config/factory/tools/devcontainer/examples paths map to dedicated review buckets
python3 - "$root/scripts" <<'PY'
import importlib.util
import sys

sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location("pr_review_summary", f"{sys.argv[1]}/pr-review-summary.py")
prs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prs)

sample_files = [
    "config/feature-flags.json",
    ".factory/hooks/protect-critical-files.sh",
    "tools/copier/Dockerfile",
    ".devcontainer/Dockerfile",
    "examples/claude-stop-hook/README.md",
    "factory/automations/issue-triage/automation.md",
]
surfaces = prs.classify_surfaces(sample_files)
assert surfaces["other"] == [], f"expected dedicated buckets, got other={surfaces['other']}"
assert surfaces["config/"] == ["config/feature-flags.json"]
assert surfaces[".factory/"] == [".factory/hooks/protect-critical-files.sh"]
assert surfaces["tools/"] == ["tools/copier/Dockerfile"]
assert surfaces[".devcontainer/"] == [".devcontainer/Dockerfile"]
assert surfaces["examples/"] == ["examples/claude-stop-hook/README.md"]
assert surfaces["factory/"] == ["factory/automations/issue-triage/automation.md"]
PY

expect_fail_match() {
  local desc="$1"
  local pattern="$2"
  shift 2
  local err_file="$tmp/expect-fail.err"
  if "$@" >/dev/null 2>"$err_file"; then
    printf 'FAIL: expected failure for %s\n' "$desc" >&2
    exit 1
  fi
  if ! grep -qE -- "$pattern" "$err_file"; then
    printf 'FAIL: %s failed with unexpected stderr (wanted /%s/):\n' "$desc" "$pattern" >&2
    cat "$err_file" >&2
    exit 1
  fi
}

# 11. check-agents.py: validates all tracked Markdown docs (relative links, heading anchors, script paths)
md_work="$tmp/md-work"
rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/docs/supply-chain.md"

See [missing guide](does-not-exist.md).
EOF
expect_fail_match "check-agents broken relative link in non-AGENTS doc" \
  'docs/supply-chain\.md:.*missing link target: does-not-exist\.md' \
  python3 "$root/scripts/check-agents.py" --root "$md_work"

rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/docs/runbooks/review-workflow.md"

See [bad anchor](../../README.md#definitely-missing-heading-anchor).
EOF
expect_fail_match "check-agents broken heading anchor in nested doc" \
  'docs/runbooks/review-workflow\.md:.*missing heading anchor #definitely-missing-heading-anchor in README\.md' \
  python3 "$root/scripts/check-agents.py" --root "$md_work"

rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/docs/contract.md"

Run `scripts/nonexistent-helper` or `python3 scripts/missing-tool.py`.
EOF
expect_fail_match "check-agents missing script reference in non-AGENTS doc" \
  'docs/contract\.md:.*referenced path does not exist: scripts/nonexistent-helper' \
  python3 "$root/scripts/check-agents.py" --root "$md_work"

rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/AGENTS.md"

- Missing script with placeholder arg: `scripts/missing-helper --pr <number>`
EOF
expect_fail_match "check-agents missing script even when argument contains placeholder" \
  'AGENTS\.md:.*referenced command does not exist: scripts/missing-helper' \
  python3 "$root/scripts/check-agents.py" --root "$md_work"

rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/AGENTS.md"

- Bad shellcheck invocation: `shellcheck scripts/release`
EOF
expect_fail_match "check-agents shellcheck requires -x" \
  'AGENTS\.md:.*expected shellcheck -x' \
  python3 "$root/scripts/check-agents.py" --root "$md_work"

# Strict AGENTS.md mode rejects unknown flags/globs passed to tests/run.sh
rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/AGENTS.md"

- Invalid stage flag: `tests/run.sh -v`
EOF
expect_fail_match "check-agents rejects unknown flag on tests/run.sh in AGENTS.md" \
  'AGENTS\.md:.*unknown tests/run\.sh stage in AGENTS\.md: -v' \
  python3 "$root/scripts/check-agents.py" --root "$md_work"

# Hidden dot-directory paths (e.g. .factory/...) must not be mangled by prefix stripping
rm -rf "$md_work"
cp -a "$base" "$md_work"
cat <<'EOF' >>"$md_work/docs/contract.md"

See [guardrail hook](../.factory/hooks/protect-critical-files.sh).
EOF
python3 "$root/scripts/check-agents.py" --root "$md_work" >/dev/null

# 12. check-shell-patterns.py: catches pipe-to-quiet-grep under pipefail and ignores safe forms
shell_work="$tmp/shell-patterns-work"
rm -rf "$shell_work"
mkdir -p "$shell_work/scripts"

# Positive fixture: safe patterns under pipefail + pipe-to-grep-q without pipefail
cat <<'EOF' >"$shell_work/scripts/safe.sh"
#!/usr/bin/env bash
set -euo pipefail
out="hello world"
# printf '%s\n' "$out" | grep -q hello
grep -q hello <<<"$out"
false || grep -q hello <<<"$out"
printf '%s\n' "$out" | grep -e -q
printf '%s\n' "$out" | grep -- -q
cat <<'DOC'
printf '%s\n' "$out" | grep -q hello
DOC
msg="literal | grep -q string"
printf '%s\n' "$msg" >/dev/null
EOF

cat <<'EOF' >"$shell_work/scripts/no-pipefail.sh"
#!/usr/bin/env sh
set -eu
printf 'ok\n' | grep -q ok
EOF
python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work" >/dev/null

# Negative cases under pipefail
cat <<'EOF' >"$shell_work/scripts/bad-short.sh"
#!/usr/bin/env bash
set -euo pipefail
printf 'hello\n' | grep -qxF hello
EOF
expect_fail_match "check-shell-patterns single-line pipe to grep -qxF" \
  'scripts/bad-short\.sh:3:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-short.sh"

cat <<'EOF' >"$shell_work/scripts/bad-multiline.sh"
#!/usr/bin/env bash
set -o pipefail
printf 'hello\n' |
  grep --silent hello
EOF
expect_fail_match "check-shell-patterns multiline pipe to grep --silent" \
  'scripts/bad-multiline\.sh:4:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-multiline.sh"

cat <<'EOF' >"$shell_work/scripts/bad-pipe-stderr.sh"
#!/usr/bin/env bash
set -eo pipefail
printf 'hello\n' |& grep --quiet hello
EOF
expect_fail_match "check-shell-patterns |& pipe to grep --quiet" \
  'scripts/bad-pipe-stderr\.sh:3:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-pipe-stderr.sh"

cat <<'EOF' >"$shell_work/scripts/bad-cmdsub.sh"
#!/usr/bin/env bash
set -euo pipefail
x="$(printf 'hello\n' | grep -q hello)"
EOF
expect_fail_match "check-shell-patterns command substitution inside double quotes" \
  'scripts/bad-cmdsub\.sh:3:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-cmdsub.sh"

# Tokenizer edge cases: heredoc inside $(...) (as in scripts/install-into) must NOT hide later violations
cat <<'EOF' >"$shell_work/scripts/bad-after-cmdsub-heredoc.sh"
#!/usr/bin/env bash
set -euo pipefail
resolved_ref=$(python3 - <<'PY'
print("v1.0.0 | grep -q ignored")
PY
)
printf '%s\n' "$resolved_ref" | grep -q v1
EOF
expect_fail_match "check-shell-patterns violation after heredoc inside command substitution" \
  'scripts/bad-after-cmdsub-heredoc\.sh:7:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-after-cmdsub-heredoc.sh"

# Tokenizer edge case: arithmetic bit-shift << inside (( ... )) must NOT be treated as a heredoc
cat <<'EOF' >"$shell_work/scripts/bad-after-arith-shift.sh"
#!/usr/bin/env bash
set -euo pipefail
(( mask = 1 << 4 ))
if (( (1 << 2) == 4 )); then
  printf 'ok\n' | grep -q ok
fi
EOF
expect_fail_match "check-shell-patterns violation after (( 1 << 4 )) bit-shift" \
  'scripts/bad-after-arith-shift\.sh:5:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-after-arith-shift.sh"

# Option parsing edge case: --color takes an optional =WHEN argument, never consumes the next token
cat <<'EOF' >"$shell_work/scripts/bad-color-flag.sh"
#!/usr/bin/env bash
set -euo pipefail
printf 'hello\n' | grep --color -q hello
EOF
expect_fail_match "check-shell-patterns grep --color -q" \
  'scripts/bad-color-flag\.sh:3:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-color-flag.sh"

# Tokenizer edge cases: $'...' ANSI-C escaped quotes and case arm ) inside $(...)
cat <<'EOF' >"$shell_work/scripts/bad-ansic-and-case.sh"
#!/usr/bin/env bash
set -euo pipefail
quoted=$'it\'s fine'
val="$(case "$quoted" in
  a) printf 'a\n' ;;
  *) printf 'b\n' | grep -q b ;;
esac)"
EOF
expect_fail_match "check-shell-patterns ANSI-C quote and case arm inside command substitution" \
  'scripts/bad-ansic-and-case\.sh:6:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-ansic-and-case.sh"

# Extensionless script discovered via shebang (#!/usr/bin/bash)
cat <<'EOF' >"$shell_work/scripts/extensionless-bad"
#!/usr/bin/bash
set -euo pipefail
printf 'hi\n' | grep -q hi
EOF
expect_fail_match "check-shell-patterns extensionless shebang script" \
  'scripts/extensionless-bad:3:' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/extensionless-bad"

# Fail closed on non-UTF-8 shell script
python3 - "$shell_work/scripts/bad-utf8.sh" <<'PY'
import sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(b"#!/usr/bin/env bash\n# \xff\xfe\nset -euo pipefail\n")
PY
expect_fail_match "check-shell-patterns fails closed on non-UTF-8 script" \
  'scripts/bad-utf8\.sh:1:.*not valid UTF-8' \
  python3 "$root/scripts/check-shell-patterns.py" --root "$shell_work"
rm -f "$shell_work/scripts/bad-utf8.sh"

# Verify current repository working tree passes both checkers with non-zero scan counts
shell_ok=$(python3 "$root/scripts/check-shell-patterns.py" --root "$root")
grep -qE 'shell-patterns check OK: [1-9][0-9]* shell script' <<<"$shell_ok"
agents_ok=$(python3 "$root/scripts/check-agents.py" --root "$root")
grep -qE 'Markdown link and command references OK \([1-9][0-9]* file' <<<"$agents_ok"

# 13. image/install-tools.sh download_archive retry policy + Copier cache key/stamp invariants
python3 - "$root" <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])

install_tools = (root / "image/install-tools.sh").read_text(encoding="utf-8")
m = re.search(r"download_archive\(\)\s*\{.*?\n\}", install_tools, re.DOTALL)
assert m, "could not locate download_archive() in image/install-tools.sh"
fn_body = m.group(0)
for flag in (
    "--retry 5",
    "--retry-all-errors",
    "--retry-max-time 120",
    "--connect-timeout 10",
    "--max-time 120",
):
    assert flag in fn_body, f"download_archive() missing {flag!r}: {fn_body}"
assert "--retry-delay" not in fn_body, f"download_archive() should use exponential backoff, not --retry-delay: {fn_body}"

pr_checks = (root / ".github/workflows/pr-checks.yml").read_text(encoding="utf-8")
assert "hashFiles('tools/copier/Dockerfile', 'tools/copier/requirements.txt')" in pr_checks, (
    "pr-checks.yml Copier cache key must hash both Dockerfile and requirements.txt"
)

render_sh = (root / "tests/render.sh").read_text(encoding="utf-8")
assert 'cache_stamp="$image|$version|$req_sha"' in render_sh, (
    "tests/render.sh cache_stamp must include requirements.txt SHA-256"
)
assert "--require-hashes" in render_sh, (
    "tests/render.sh must install Copier deps using --require-hashes -r /requirements.txt"
)
PY

# Verify tests/render.sh fails with the explicit requirements.txt guard before invoking Docker
render_work="$tmp/render-work"
rm -rf "$render_work"
cp -a "$base" "$render_work"
cp "$root/tests/render.sh" "$render_work/tests/render.sh"
rm -f "$render_work/tools/copier/requirements.txt"
expect_fail_match "tests/render.sh missing tools/copier/requirements.txt" \
  'missing hash-pinned requirements file' \
  "$render_work/tests/render.sh"

printf 'PASS: negative regression suite verified all validator failure modes, shell-pattern checks, all-doc link/anchor checks, retry/cache invariants, install-into --help parity, docker-less release-health fallback, factory YAML parsing, PR review buckets, and maintainer host bootstrap\n'
