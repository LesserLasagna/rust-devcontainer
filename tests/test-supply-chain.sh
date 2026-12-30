#!/usr/bin/env bash
# Test scripts/verify-image-attestation CLI modes, JSON output, and OCI attestation/SBOM parsing.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tool="$root/scripts/verify-image-attestation"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

test -x "$tool" || { echo "FAIL: $tool is not executable" >&2; exit 1; }
test -f "$root/docs/supply-chain.md" || { echo "FAIL: docs/supply-chain.md missing" >&2; exit 1; }
grep -q 'docs/supply-chain.md' "$root/README.md" || {
  echo "FAIL: README.md does not link docs/supply-chain.md" >&2
  exit 1
}

# 1. --help
help_out=$("$tool" --help)
printf '%s\n' "$help_out" | grep -q -- '--dry-run'
printf '%s\n' "$help_out" | grep -q -- '--verify'
printf '%s\n' "$help_out" | grep -q -- '--apply'
printf '%s\n' "$help_out" | grep -q -- '--gh-attestation'
printf '%s\n' "$help_out" | grep -q -- '--json'

# 2. Default --dry-run (offline)
dry_out=$("$tool")
printf '%s\n' "$dry_out" | grep -q '^Mode:[[:space:]]*dry-run$'
printf '%s\n' "$dry_out" | grep -q 'gh attestation verify oci://'
printf '%s\n' "$dry_out" | grep -q 'docker buildx imagetools inspect'

# 3. --dry-run --json and --image override
dry_json=$("$tool" --dry-run --json)
python3 - "$dry_json" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
assert data["mode"] == "dry-run", data
assert data["ok"] is True, data
assert data["target"]["digest"].startswith("sha256:"), data
assert "@" in data["target"]["reference"], data
names = {c["name"] for c in data["planned_commands"]}
assert "gh-attestation-verify" in names, names
assert "oci-attestation-http" in names, names
assert "buildx-sbom" in names, names
PY

fake_digest="sha256:1111111111111111111111111111111111111111111111111111111111111111"
override_json=$("$tool" --image "ghcr.io/example/demo@$fake_digest" --json)
python3 - "$override_json" "$fake_digest" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
expected_digest = sys.argv[2]
assert data["target"]["reference"] == f"ghcr.io/example/demo@{expected_digest}", data
assert data["target"]["owner"] == "example", data
assert data["target"]["source"] == "--image", data
PY

# Invalid (unpinned) --image must exit non-zero
if "$tool" --image "ghcr.io/example/demo:latest" >/dev/null 2>&1; then
  echo "FAIL: unpinned --image should have failed" >&2
  exit 1
fi

# 4. Unit-test OCI attestation/SBOM descriptor parser (present, provenance-only, CycloneDX, missing)
att_digest="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
img_digest="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

cat >"$tmp/index-with-att.json" <<JSON
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.index.v1+json",
  "manifests": [
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "$img_digest",
      "size": 1234,
      "platform": { "os": "linux", "architecture": "amd64" }
    },
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "$att_digest",
      "size": 567,
      "platform": { "os": "unknown", "architecture": "unknown" },
      "annotations": {
        "vnd.docker.reference.type": "attestation-manifest",
        "vnd.docker.reference.digest": "$img_digest"
      }
    }
  ]
}
JSON

cat >"$tmp/att-prov-spdx.json" <<'JSON'
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.manifest.v1+json",
  "layers": [
    {
      "mediaType": "application/vnd.in-toto+json",
      "digest": "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "size": 400,
      "annotations": { "in-toto.io/predicate-type": "https://slsa.dev/provenance/v1" }
    },
    {
      "mediaType": "application/vnd.in-toto+json",
      "digest": "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
      "size": 800,
      "annotations": { "in-toto.io/predicate-type": "https://spdx.dev/Document" }
    }
  ]
}
JSON

cat >"$tmp/att-prov-only.json" <<'JSON'
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.manifest.v1+json",
  "layers": [
    {
      "mediaType": "application/vnd.in-toto+json",
      "digest": "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "size": 400,
      "annotations": { "in-toto.io/predicate-type": "https://slsa.dev/provenance/v0.2" }
    }
  ]
}
JSON

cat >"$tmp/att-cyclonedx.json" <<'JSON'
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.manifest.v1+json",
  "layers": [
    {
      "mediaType": "application/vnd.in-toto+json",
      "digest": "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      "size": 900,
      "annotations": { "in-toto.io/predicate-type": "https://cyclonedx.org/bom" }
    }
  ]
}
JSON

cat >"$tmp/index-no-att.json" <<JSON
{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.index.v1+json",
  "manifests": [
    {
      "mediaType": "application/vnd.oci.image.manifest.v1+json",
      "digest": "$img_digest",
      "size": 1234,
      "platform": { "os": "linux", "architecture": "amd64" }
    }
  ]
}
JSON

# 4a. Present case: provenance + SPDX SBOM passes even with --require-sbom
present_json=$("$tool" --inspect-index "$tmp/index-with-att.json" \
  --inspect-attestation "$att_digest=$tmp/att-prov-spdx.json" \
  --require-sbom --json)
python3 - "$present_json" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
assert data["ok"] is True, data
oci = data["oci"]
assert oci["platforms"] == ["linux/amd64"], oci
assert oci["has_attestation_manifest"] is True, oci
assert oci["attestation_count"] == 1, oci
assert oci["has_provenance"] is True, oci
assert oci["has_sbom"] is True, oci
assert oci["sbom"][0]["format"] == "spdx", oci
PY

# 4b. Provenance-only case: succeeds without --require-sbom, fails with --require-sbom
prov_only_json=$("$tool" --inspect-index "$tmp/index-with-att.json" \
  --inspect-attestation "$att_digest=$tmp/att-prov-only.json" --json)
python3 - "$prov_only_json" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
assert data["ok"] is True, data
assert data["oci"]["has_provenance"] is True, data
assert data["oci"]["has_sbom"] is False, data
PY

if "$tool" --inspect-index "$tmp/index-with-att.json" \
  --inspect-attestation "$att_digest=$tmp/att-prov-only.json" \
  --require-sbom --json >/dev/null; then
  echo "FAIL: --require-sbom should fail when SBOM is missing" >&2
  exit 1
fi

# 4c. CycloneDX SBOM recognition
cdx_json=$("$tool" --inspect-index "$tmp/index-with-att.json" \
  --inspect-attestation "$att_digest=$tmp/att-cyclonedx.json" \
  --require-sbom --json)
python3 - "$cdx_json" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
assert data["ok"] is True, data
assert data["oci"]["has_sbom"] is True, data
assert data["oci"]["sbom"][0]["format"] == "cyclonedx", data
PY

# 4d. Missing case: index without any attestation-manifest descriptor fails
set +e
missing_json=$("$tool" --inspect-index "$tmp/index-no-att.json" --json)
missing_rc=$?
set -e
test "$missing_rc" -eq 1 || { echo "FAIL: expected exit 1 for missing attestations, got $missing_rc" >&2; exit 1; }
python3 - "$missing_json" <<'PY'
import json, sys

data = json.loads(sys.argv[1])
assert data["ok"] is False, data
oci = data["oci"]
assert oci["has_attestation_manifest"] is False, oci
assert oci["attestation_count"] == 0, oci
assert oci["has_provenance"] is False, oci
assert oci["has_sbom"] is False, oci
PY

# 5. Regression tests: layer_fetch_errors fails --verify without --require-sbom,
#    unverified attestation manifests fail, non-HTTPS bearer realms are rejected,
#    and gh attestation 404 attaches explanatory BuildKit note.
python3 - "$tool" "$tmp/index-with-att.json" "$att_digest" "$img_digest" <<'PY'
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import subprocess
import sys
import urllib.error
from pathlib import Path
from unittest import mock

tool_path, index_path, att_digest, img_digest = sys.argv[1:5]
loader = importlib.machinery.SourceFileLoader("verify_image_attestation", tool_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
via = importlib.util.module_from_spec(spec)
loader.exec_module(via)

index_doc = json.loads(Path(index_path).read_text(encoding="utf-8"))
ref = f"ghcr.io/example/demo@{img_digest}"


class FakeResp:
    def __init__(self, payload, content_type="application/vnd.oci.image.index.v1+json"):
        self._data = json.dumps(payload).encode("utf-8")
        self.headers = {"Content-Type": content_type}

    def read(self):
        return self._data

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


# 5a. layer_fetch_errors causes --verify to fail even without --require-sbom
def fake_urlopen_layer_err(req, timeout=30):
    if req.full_url.startswith("https://ghcr.io/token?"):
        return FakeResp({"token": "tok-1"}, content_type="application/json")
    if req.full_url.endswith(f"/manifests/{img_digest}"):
        return FakeResp(index_doc)
    if req.full_url.endswith(f"/manifests/{att_digest}"):
        raise urllib.error.HTTPError(req.full_url, 500, "Internal Server Error", {}, io.BytesIO(b""))
    raise AssertionError(f"unexpected URL: {req.full_url}")


buf = io.StringIO()
with mock.patch.object(via.urllib.request, "urlopen", side_effect=fake_urlopen_layer_err), contextlib.redirect_stdout(buf):
    rc = via.main(["--verify", "--image", ref, "--json"])

assert rc == 1, f"expected exit 1 on layer_fetch_errors, got {rc}"
report = json.loads(buf.getvalue())
assert report["ok"] is False, report
assert report["oci"]["has_attestation_manifest"] is True, report
assert report["oci"].get("layer_fetch_errors"), report

# 5b. Attestation manifest with no verified provenance/SBOM layers fails --verify
def fake_urlopen_empty_att(req, timeout=30):
    if req.full_url.startswith("https://ghcr.io/token?"):
        return FakeResp({"token": "tok-2"}, content_type="application/json")
    if req.full_url.endswith(f"/manifests/{img_digest}"):
        return FakeResp(index_doc)
    if req.full_url.endswith(f"/manifests/{att_digest}"):
        return FakeResp({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json", "layers": []})
    raise AssertionError(f"unexpected URL: {req.full_url}")


buf_empty = io.StringIO()
with mock.patch.object(via.urllib.request, "urlopen", side_effect=fake_urlopen_empty_att), contextlib.redirect_stdout(buf_empty):
    rc_empty = via.main(["--verify", "--image", ref, "--json"])

assert rc_empty == 1, f"expected exit 1 when no provenance/SBOM predicate verified, got {rc_empty}"
report_empty = json.loads(buf_empty.getvalue())
assert report_empty["ok"] is False, report_empty

# 5c. Non-HTTPS WWW-Authenticate realm URLs are rejected before calling urlopen
for bad_realm in ("http://evil.example/token", "file:///etc/passwd", "ftp://evil.example/token"):
    called_urls = []

    def fake_urlopen_bad_realm(req, timeout=30, realm=bad_realm, seen=called_urls):
        seen.append(req.full_url)
        if req.full_url.startswith("https://registry.example/v2/"):
            headers = {"WWW-Authenticate": f'Bearer realm="{realm}",service="registry.example"'}
            raise urllib.error.HTTPError(req.full_url, 401, "Unauthorized", headers, io.BytesIO(b""))
        raise AssertionError(f"token realm should have been rejected before urlopen: {req.full_url}")

    with mock.patch.object(via.urllib.request, "urlopen", side_effect=fake_urlopen_bad_realm):
        try:
            via.fetch_oci_manifest("registry.example", "example/demo", img_digest)
        except ValueError as exc:
            assert "https" in str(exc).lower(), str(exc)
        else:
            raise AssertionError(f"expected ValueError for non-HTTPS realm {bad_realm!r}")
    assert len(called_urls) == 1, called_urls

# 5d. gh attestation verify 404 attaches BuildKit vs GitHub Artifact Attestations note
fake_proc = subprocess.CompletedProcess(
    args=["gh"], returncode=1, stdout="", stderr="HTTP 404: no attestations found for subject"
)
with mock.patch.object(via.shutil, "which", return_value="/usr/bin/gh"), mock.patch.object(
    via.subprocess, "run", return_value=fake_proc
):
    gh_res = via.run_gh_attestation_verify(via.split_image_ref(ref))

assert gh_res["ok"] is False, gh_res
assert "BuildKit" in gh_res.get("note", ""), gh_res

# 5e. Non-GHCR registry advertising a ghcr.io token realm must NOT receive GH_TOKEN
import base64
import os

evil_token_auth = []
evil_manifest_auth = []


def fake_urlopen_evil_registry(req, timeout=30):
    if req.full_url.startswith("https://evil.example.com/v2/"):
        auth = req.get_header("Authorization")
        evil_manifest_auth.append(auth)
        if not auth:
            headers = {
                "WWW-Authenticate": (
                    'Bearer realm="https://ghcr.io/token",'
                    'service="ghcr.io",'
                    'scope="repository:victim/private:pull"'
                )
            }
            raise urllib.error.HTTPError(req.full_url, 401, "Unauthorized", headers, io.BytesIO(b""))
        return FakeResp(index_doc)
    if req.full_url.startswith("https://ghcr.io/token?"):
        evil_token_auth.append(req.get_header("Authorization"))
        return FakeResp({"token": "anon-tok"}, content_type="application/json")
    raise AssertionError(f"unexpected URL: {req.full_url}")


with mock.patch.dict(os.environ, {"GH_TOKEN": "gh-secret-do-not-leak"}, clear=False), mock.patch.object(
    via.urllib.request, "urlopen", side_effect=fake_urlopen_evil_registry
):
    via.fetch_oci_manifest("evil.example.com", "org/img", img_digest)

assert evil_token_auth == [None], f"GH_TOKEN leaked to ghcr.io realm for non-GHCR registry: {evil_token_auth}"
assert evil_manifest_auth == [None, "Bearer anon-tok"], evil_manifest_auth

# Direct ghcr.io registry still sends GH_TOKEN Basic auth when present
ghcr_token_auth = []
expected_basic = "Basic " + base64.b64encode(b"token:gh-secret-direct").decode("ascii")


def fake_urlopen_direct_ghcr(req, timeout=30):
    if req.full_url.startswith("https://ghcr.io/token?"):
        ghcr_token_auth.append(req.get_header("Authorization"))
        return FakeResp({"token": "ghcr-tok"}, content_type="application/json")
    if req.full_url.startswith("https://ghcr.io/v2/"):
        assert req.get_header("Authorization") == "Bearer ghcr-tok"
        return FakeResp(index_doc)
    raise AssertionError(f"unexpected URL: {req.full_url}")


with mock.patch.dict(os.environ, {"GH_TOKEN": "gh-secret-direct"}, clear=False), mock.patch.object(
    via.urllib.request, "urlopen", side_effect=fake_urlopen_direct_ghcr
):
    via.fetch_oci_manifest("ghcr.io", "example/demo", img_digest)

assert ghcr_token_auth == [expected_basic], ghcr_token_auth
PY

printf 'PASS: supply-chain attestation verification CLI and OCI parser verified\n'
