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

printf 'PASS: supply-chain attestation verification CLI and OCI parser verified\n'
