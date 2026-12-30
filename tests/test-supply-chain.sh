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

# 6. Unit tests for scripts/verify-merged-index.py (per-arch extraction and merged index assertions)
merged_tool="$root/scripts/verify-merged-index.py"
test -f "$merged_tool" || { echo "FAIL: $merged_tool missing" >&2; exit 1; }

python3 - "$merged_tool" "$tmp" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

tool_path = sys.argv[1]
tmp_dir = Path(sys.argv[2])

AMD64_IMG = "sha256:" + "1" * 64
ARM64_IMG = "sha256:" + "2" * 64
EXTRA_IMG = "sha256:" + "3" * 64
WRONG_IMG = "sha256:" + "4" * 64
AMD64_ATT = "sha256:" + "a" * 64
ARM64_ATT = "sha256:" + "b" * 64
EXTRA_ATT = "sha256:" + "c" * 64
BOGUS_REF = "sha256:" + "d" * 64


def img_desc(digest, os_name, arch, variant=None, media_type="application/vnd.oci.image.manifest.v1+json"):
    plat = {"os": os_name, "architecture": arch}
    if variant is not None:
        plat["variant"] = variant
    return {
        "mediaType": media_type,
        "digest": digest,
        "size": 4320,
        "platform": plat,
    }


def att_desc(
    digest,
    subject_digest,
    os_name="unknown",
    arch="unknown",
    ref_type="attestation-manifest",
):
    annotations = {}
    if ref_type is not None:
        annotations["vnd.docker.reference.type"] = ref_type
    if subject_digest is not None:
        annotations["vnd.docker.reference.digest"] = subject_digest
    return {
        "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "digest": digest,
        "size": 1113,
        "platform": {"os": os_name, "architecture": arch},
        "annotations": annotations,
    }


def make_index(manifests):
    return {
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": manifests,
    }


def run_cli(args, payload=None):
    return subprocess.run(
        [sys.executable, tool_path, *args],
        input=json.dumps(payload) if payload is not None else None,
        text=True,
        capture_output=True,
        check=False,
    )


expect_two = [
    "--expect",
    f"linux/amd64={AMD64_IMG}",
    "--expect",
    f"linux/arm64={ARM64_IMG}",
]

# 6a. Valid 2-arch + 2-attestation merged index passes (stdin, --index-file, and --json)
valid_index = make_index(
    [
        img_desc(AMD64_IMG, "linux", "amd64"),
        img_desc(ARM64_IMG, "linux", "arm64"),
        att_desc(AMD64_ATT, AMD64_IMG),
        att_desc(ARM64_ATT, ARM64_IMG),
    ]
)
res = run_cli(expect_two, payload=valid_index)
assert res.returncode == 0, f"expected valid index to pass: {res.stdout}\n{res.stderr}"
assert "merged-index check OK" in res.stdout, res.stdout

valid_path = tmp_dir / "valid-merged-index.json"
valid_path.write_text(json.dumps(valid_index), encoding="utf-8")
res_json = run_cli(["--index-file", str(valid_path), *expect_two, "--json"])
assert res_json.returncode == 0, res_json.stderr
parsed = json.loads(res_json.stdout)
assert parsed["ok"] is True, parsed
assert parsed["platforms"] == {"linux/amd64": AMD64_IMG, "linux/arm64": ARM64_IMG}, parsed
assert parsed["attestations"] == {"linux/amd64": AMD64_ATT, "linux/arm64": ARM64_ATT}, parsed
assert parsed["errors"] == [], parsed

# 6b. linux/arm64/v8 normalizes to linux/arm64
arm64_v8_index = make_index(
    [
        img_desc(AMD64_IMG, "linux", "amd64"),
        img_desc(ARM64_IMG, "linux", "arm64", variant="v8"),
        att_desc(AMD64_ATT, AMD64_IMG),
        att_desc(ARM64_ATT, ARM64_IMG),
    ]
)
res_v8 = run_cli(expect_two, payload=arm64_v8_index)
assert res_v8.returncode == 0, res_v8.stderr

# 6c. --extract-image-digest succeeds on valid per-arch indexes and rejects invalid ones
per_arch_amd64 = make_index([img_desc(AMD64_IMG, "linux", "amd64"), att_desc(AMD64_ATT, AMD64_IMG)])
ext_amd64 = run_cli(["--extract-image-digest", "--platform", "linux/amd64"], payload=per_arch_amd64)
assert ext_amd64.returncode == 0, ext_amd64.stderr
assert ext_amd64.stdout.strip() == AMD64_IMG, ext_amd64.stdout

per_arch_arm64 = make_index(
    [img_desc(ARM64_IMG, "linux", "arm64", variant="v8"), att_desc(ARM64_ATT, ARM64_IMG)]
)
ext_arm64 = run_cli(["--extract-image-digest", "--platform", "linux/arm64"], payload=per_arch_arm64)
assert ext_arm64.returncode == 0, ext_arm64.stderr
assert ext_arm64.stdout.strip() == ARM64_IMG, ext_arm64.stdout

ext_missing_att = run_cli(
    ["--extract-image-digest", "--platform", "linux/amd64"],
    payload=make_index([img_desc(AMD64_IMG, "linux", "amd64")]),
)
assert ext_missing_att.returncode == 1, ext_missing_att.stdout
assert "missing attestation manifest" in ext_missing_att.stderr, ext_missing_att.stderr

ext_wrong_plat = run_cli(["--extract-image-digest", "--platform", "linux/amd64"], payload=per_arch_arm64)
assert ext_wrong_plat.returncode == 1, ext_wrong_plat.stdout
assert "missing image manifest for platform linux/amd64" in ext_wrong_plat.stderr, ext_wrong_plat.stderr

# 6d. Negative merged-index cases (asserting every required error substring)
missing_mt_desc = img_desc(AMD64_IMG, "linux", "amd64")
del missing_mt_desc["mediaType"]

missing_att_mt_desc = att_desc(AMD64_ATT, AMD64_IMG)
del missing_att_mt_desc["mediaType"]

missing_index_mt = make_index(valid_index["manifests"])
del missing_index_mt["mediaType"]

wrong_index_mt = make_index(valid_index["manifests"])
wrong_index_mt["mediaType"] = "application/vnd.oci.image.manifest.v1+json"

missing_schema = make_index(valid_index["manifests"])
del missing_schema["schemaVersion"]

wrong_schema = make_index(valid_index["manifests"])
wrong_schema["schemaVersion"] = 1

bool_schema = make_index(valid_index["manifests"])
bool_schema["schemaVersion"] = True

negative_cases = [
    (
        "missing linux/arm64 manifest",
        make_index([img_desc(AMD64_IMG, "linux", "amd64"), att_desc(AMD64_ATT, AMD64_IMG)]),
        ("missing image manifest for platform linux/arm64", "missing attestation manifest for platform linux/arm64"),
    ),
    (
        "extra unexpected platform manifest",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                img_desc(EXTRA_IMG, "linux", "arm", variant="v7"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("unexpected image manifest for platform linux/arm/v7",),
    ),
    (
        "per-arch image digest mismatch",
        make_index(
            [
                img_desc(WRONG_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, WRONG_IMG),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("image manifest digest mismatch for platform linux/amd64",),
    ),
    (
        "missing attestation manifest for one platform",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG),
            ]
        ),
        ("missing attestation manifest for platform linux/arm64",),
    ),
    (
        "attestation manifest with unknown vnd.docker.reference.digest",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, BOGUS_REF),
            ]
        ),
        ("references unexpected subject digest", "missing attestation manifest for platform linux/arm64"),
    ),
    (
        "attestation manifest pointing at the wrong platform digest",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, AMD64_IMG),
            ]
        ),
        (
            "duplicate attestation manifests for platform linux/amd64",
            "missing attestation manifest for platform linux/arm64",
        ),
    ),
    (
        "duplicate attestation manifests for one platform",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(EXTRA_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("duplicate attestation manifests for platform linux/amd64",),
    ),
    (
        "duplicate image manifests for same platform",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                img_desc(EXTRA_IMG, "linux", "arm64", variant="v8"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("duplicate image manifest for platform linux/arm64",),
    ),
    (
        "attestation manifest with non-unknown platform",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG, os_name="linux", arch="amd64"),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("must declare platform unknown/unknown",),
    ),
    (
        "unknown/unknown entry without attestation-manifest reference type",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG, ref_type=None),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("unexpected vnd.docker.reference.type",),
    ),
    (
        "unflattened nested OCI index inside manifests",
        make_index(
            [
                img_desc(
                    AMD64_IMG,
                    "linux",
                    "amd64",
                    media_type="application/vnd.oci.image.index.v1+json",
                ),
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("unsupported mediaType",),
    ),
    (
        "missing image descriptor mediaType",
        make_index(
            [
                missing_mt_desc,
                img_desc(ARM64_IMG, "linux", "arm64"),
                att_desc(AMD64_ATT, AMD64_IMG),
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("unsupported mediaType", "missing image manifest for platform linux/amd64"),
    ),
    (
        "missing attestation descriptor mediaType",
        make_index(
            [
                img_desc(AMD64_IMG, "linux", "amd64"),
                img_desc(ARM64_IMG, "linux", "arm64"),
                missing_att_mt_desc,
                att_desc(ARM64_ATT, ARM64_IMG),
            ]
        ),
        ("unsupported mediaType", "missing attestation manifest for platform linux/amd64"),
    ),
    (
        "missing index mediaType",
        missing_index_mt,
        ("expected OCI image index mediaType",),
    ),
    (
        "invalid index mediaType with valid manifests list",
        wrong_index_mt,
        ("expected OCI image index mediaType",),
    ),
    (
        "missing index schemaVersion",
        missing_schema,
        ("expected OCI index schemaVersion 2",),
    ),
    (
        "invalid index schemaVersion 1",
        wrong_schema,
        ("expected OCI index schemaVersion 2",),
    ),
    (
        "boolean index schemaVersion",
        bool_schema,
        ("expected OCI index schemaVersion 2",),
    ),
    (
        "single image manifest instead of OCI index",
        {
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "layers": [],
        },
        ("expected OCI image index mediaType", "missing manifests list"),
    ),
]

for label, bad_doc, expected_errs in negative_cases:
    bad_res = run_cli([*expect_two, "--json"], payload=bad_doc)
    assert bad_res.returncode == 1, f"{label}: expected exit 1, got {bad_res.returncode} ({bad_res.stderr})"
    bad_report = json.loads(bad_res.stdout)
    assert bad_report["ok"] is False, f"{label}: {bad_report}"
    joined = "\n".join(bad_report["errors"])
    for expected_err in expected_errs:
        assert expected_err in joined, f"{label}: expected {expected_err!r} in {bad_report['errors']}"

# 6e. Text-mode (non---json) failure path used by publish.yml
text_fail_doc = make_index([img_desc(AMD64_IMG, "linux", "amd64"), att_desc(AMD64_ATT, AMD64_IMG)])
text_fail_res = run_cli(expect_two, payload=text_fail_doc)
assert text_fail_res.returncode == 1, f"expected text-mode exit 1, got {text_fail_res.returncode}"
assert text_fail_res.stdout == "", f"expected empty stdout on text-mode failure, got {text_fail_res.stdout!r}"
assert "verify-merged-index: missing image manifest for platform linux/arm64" in text_fail_res.stderr, text_fail_res.stderr
assert "merged-index check FAILED:" in text_fail_res.stderr, text_fail_res.stderr

# 6f. Per-platform attestation manifest predicate checks (--attestation + --require-provenance/--require-sbom)
def write_att_file(name, subject_digest, predicate_types, schema_version=2, media_type="application/vnd.oci.image.manifest.v1+json"):
    doc = {
        "layers": [
            {
                "mediaType": "application/vnd.in-toto+json",
                "digest": f"sha256:{str(idx) * 64}",
                "size": 512,
                "annotations": {"in-toto.io/predicate-type": pred},
            }
            for idx, pred in enumerate(predicate_types, 1)
        ],
    }
    if schema_version is not None:
        doc["schemaVersion"] = schema_version
    if media_type is not None:
        doc["mediaType"] = media_type
    if subject_digest is not None:
        doc["subject"] = {
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "digest": subject_digest,
            "size": 4320,
        }
    p = tmp_dir / name
    p.write_text(json.dumps(doc), encoding="utf-8")
    return str(p)


SLSA_V1 = "https://slsa.dev/provenance/v1"
SPDX_DOC = "https://spdx.dev/Document"

att_amd64_both = write_att_file("att-amd64-both.json", AMD64_IMG, [SLSA_V1, SPDX_DOC])
att_arm64_both = write_att_file("att-arm64-both.json", ARM64_IMG, [SLSA_V1, SPDX_DOC])
att_arm64_prov_only = write_att_file("att-arm64-prov-only.json", ARM64_IMG, [SLSA_V1])
att_arm64_empty = write_att_file("att-arm64-empty.json", ARM64_IMG, [])
att_amd64_sbom_only = write_att_file("att-amd64-sbom-only.json", AMD64_IMG, [SPDX_DOC])
att_arm64_sbom_only = write_att_file("att-arm64-sbom-only.json", ARM64_IMG, [SPDX_DOC])
att_arm64_wrong_subj = write_att_file("att-arm64-wrong-subj.json", AMD64_IMG, [SLSA_V1, SPDX_DOC])
att_arm64_no_mt = write_att_file("att-arm64-no-mt.json", ARM64_IMG, [SLSA_V1, SPDX_DOC], media_type=None)

# Both platforms carry SLSA + SPDX: passes in text mode and --json mode
both_ok = run_cli(
    [
        *expect_two,
        "--attestation",
        f"{AMD64_ATT}={att_amd64_both}",
        "--attestation",
        f"{ARM64_ATT}={att_arm64_both}",
        "--require-provenance",
        "--require-sbom",
    ],
    payload=valid_index,
)
assert both_ok.returncode == 0, both_ok.stderr
assert "merged-index check OK" in both_ok.stdout, both_ok.stdout
assert SLSA_V1 in both_ok.stdout and SPDX_DOC in both_ok.stdout, both_ok.stdout

both_ok_json = run_cli(
    [
        *expect_two,
        "--attestation",
        f"{AMD64_ATT}={att_amd64_both}",
        "--attestation",
        f"{ARM64_ATT}={att_arm64_both}",
        "--require-provenance",
        "--require-sbom",
        "--json",
    ],
    payload=valid_index,
)
assert both_ok_json.returncode == 0, both_ok_json.stderr
both_parsed = json.loads(both_ok_json.stdout)
assert both_parsed["ok"] is True, both_parsed
assert both_parsed["predicates"] == {
    "linux/amd64": [SLSA_V1, SPDX_DOC],
    "linux/arm64": [SLSA_V1, SPDX_DOC],
}, both_parsed

# Per-platform negative cases (must fail even when the other platform has both)
att_negative_cases = [
    (
        "arm64 missing SBOM while amd64 has both",
        [
            "--attestation",
            f"{AMD64_ATT}={att_amd64_both}",
            "--attestation",
            f"{ARM64_ATT}={att_arm64_prov_only}",
            "--require-provenance",
            "--require-sbom",
        ],
        ("platform linux/arm64 attestation manifest", "missing SBOM predicate"),
    ),
    (
        "arm64 has empty layers while amd64 has both",
        [
            "--attestation",
            f"{AMD64_ATT}={att_amd64_both}",
            "--attestation",
            f"{ARM64_ATT}={att_arm64_empty}",
            "--require-provenance",
            "--require-sbom",
        ],
        ("missing SLSA provenance predicate", "missing SBOM predicate"),
    ),
    (
        "SLSA provenance missing on every platform while SBOMs are present",
        [
            "--attestation",
            f"{AMD64_ATT}={att_amd64_sbom_only}",
            "--attestation",
            f"{ARM64_ATT}={att_arm64_sbom_only}",
            "--require-provenance",
            "--require-sbom",
        ],
        (
            f"platform linux/amd64 attestation manifest {AMD64_ATT} is missing SLSA provenance predicate",
            f"platform linux/arm64 attestation manifest {ARM64_ATT} is missing SLSA provenance predicate",
        ),
    ),
    (
        "missing attestation payload file for arm64",
        [
            "--attestation",
            f"{AMD64_ATT}={att_amd64_both}",
            "--require-provenance",
            "--require-sbom",
        ],
        ("missing attestation manifest payload for platform linux/arm64",),
    ),
    (
        "attestation manifest subject.digest mismatch",
        [
            "--attestation",
            f"{AMD64_ATT}={att_amd64_both}",
            "--attestation",
            f"{ARM64_ATT}={att_arm64_wrong_subj}",
            "--require-provenance",
            "--require-sbom",
        ],
        ("subject.digest mismatch",),
    ),
    (
        "attestation manifest missing mediaType",
        [
            "--attestation",
            f"{AMD64_ATT}={att_amd64_both}",
            "--attestation",
            f"{ARM64_ATT}={att_arm64_no_mt}",
            "--require-provenance",
            "--require-sbom",
        ],
        ("unsupported mediaType",),
    ),
]

for label, extra_args, expected_errs in att_negative_cases:
    # Exercise text-mode failure output directly (exact path used in publish.yml)
    att_res = run_cli([*expect_two, *extra_args], payload=valid_index)
    assert att_res.returncode == 1, f"{label}: expected exit 1, got {att_res.returncode} ({att_res.stdout})"
    assert att_res.stdout == "", f"{label}: expected empty stdout, got {att_res.stdout!r}"
    assert "merged-index check FAILED:" in att_res.stderr, f"{label}: {att_res.stderr}"
    for expected_err in expected_errs:
        assert expected_err in att_res.stderr, f"{label}: expected {expected_err!r} in {att_res.stderr}"

# 6g. Invalid CLI usage exits 2
assert run_cli([], payload=valid_index).returncode == 2
assert run_cli(["--expect", "linux/amd64=not-a-digest"], payload=valid_index).returncode == 2
assert run_cli(["--extract-image-digest", "--platform", "linux/amd64", *expect_two], payload=valid_index).returncode == 2
assert run_cli([*expect_two, "--require-provenance"], payload=valid_index).returncode == 2
assert run_cli([*expect_two, "--require-sbom"], payload=valid_index).returncode == 2
assert run_cli([*expect_two, "--attestation", "not-a-pair"], payload=valid_index).returncode == 2
assert run_cli(
    ["--extract-image-digest", "--platform", "linux/amd64", "--require-provenance"],
    payload=per_arch_amd64,
).returncode == 2
PY

printf 'PASS: supply-chain attestation verification CLI, OCI parser, and merged-index verifier verified\n'
