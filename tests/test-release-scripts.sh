#!/usr/bin/env bash
# Regression tests for #116, #127 (check-release-health.py, manage-alert-issue.py),
# #118 (install-into, release, scripts/lib/retry.sh, scripts/lib/log.sh), and P1-1.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rdc-release-tests.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# 1. #116 & #127: check-release-health.py (tag scoping, newer unpinned warnings, in-progress fail,
#    403 rate-limit vs auth, GHCR Basic auth + anonymous fallback, HTTPS realm validation)
python3 - "$root/scripts" "$tmp" <<'PY'
import base64
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import urllib.error
from unittest import mock

scripts_dir = sys.argv[1]
tmp_dir = Path(sys.argv[2])
sys.path.insert(0, scripts_dir)
spec = importlib.util.spec_from_file_location(
    "check_release_health", f"{scripts_dir}/check-release-health.py"
)
crh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(crh)


class FakeResp:
    def __init__(self, payload, content_type="application/json"):
        self._body = json.dumps(payload).encode("utf-8")
        self.headers = {"Content-Type": content_type}

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


# 1a. Newer failed unpinned tag does NOT fail a healthy pinned tag, but surfaces a warning (#116 + #127)
seen_endpoints = []


def fake_gh_scoped(endpoint):
    seen_endpoints.append(endpoint)
    if "workflows/publish.yml/runs" in endpoint:
        return {
            "workflow_runs": [
                {"id": 99, "status": "completed", "conclusion": "failure", "head_branch": "image-v9.9.9"},
                {"id": 42, "status": "completed", "conclusion": "success", "head_branch": "image-v1.0.0"},
            ]
        }
    if endpoint.endswith("/v1.0.0"):
        return {"ref": "refs/tags/v1.0.0"}
    return {"ref": "refs/tags/image-v1.0.0"}


with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_scoped):
    res = crh.check_github_release("owner/repo", "1.0.0", "1.0.0")

assert res["ok"] is True and res["status"] == "degraded", res
assert res["errors"] == [], res
assert "latest_publish_run" not in res, res
assert res["pinned_publish_run"]["id"] == 42, res
assert res["latest_unpinned_publish_run"]["id"] == 99, res
assert len(res.get("warnings") or []) == 1, res
assert "image-v9.9.9" in res["warnings"][0] and "#99" in res["warnings"][0], res
assert any("branch=image-v1.0.0" in ep for ep in seen_endpoints), seen_endpoints
assert any(
    "workflows/publish.yml/runs?" in ep and "branch=" not in ep for ep in seen_endpoints
), seen_endpoints

# 1b. No matching run for pinned tag fails
def fake_gh_wrong_tag(endpoint):
    if "workflows/publish.yml/runs" in endpoint:
        return {
            "workflow_runs": [
                {"id": 100, "status": "completed", "conclusion": "success", "head_branch": "image-v0.9.0"}
            ]
        }
    return {"ref": f"refs/tags/{endpoint.rsplit('/', 1)[-1]}"}


with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_wrong_tag):
    res_wrong = crh.check_github_release("owner/repo", "1.0.0", "1.0.0")

assert res_wrong["ok"] is False and res_wrong["status"] == "failed", res_wrong
assert any("image-v1.0.0" in err for err in res_wrong["errors"]), res_wrong

# 1c. In-progress or queued publish.yml run for pinned tag fails
for pending_status in ("in_progress", "queued"):
    def fake_gh_pending(endpoint, st=pending_status):
        if "workflows/publish.yml/runs" in endpoint:
            return {
                "workflow_runs": [
                    {"id": 77, "status": st, "conclusion": None, "head_branch": "image-v1.0.0"}
                ]
            }
        return {"ref": f"refs/tags/{endpoint.rsplit('/', 1)[-1]}"}

    with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_pending):
        res_pending = crh.check_github_release("owner/repo", "1.0.0", "1.0.0")

    assert res_pending["ok"] is False and res_pending["status"] == "failed", res_pending
    assert any(pending_status in err for err in res_pending["errors"]), res_pending

# 1d. HTTP 403 permission error fails instead of degrading; rate-limit header degrades
def fake_gh_403_perm(endpoint):
    raise crh.GitHubAPIError(
        endpoint,
        "HTTP 403 Forbidden: Resource not accessible by integration",
        status_code=403,
        headers={"X-RateLimit-Remaining": "4999"},
    )


with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_403_perm):
    res_perm = crh.check_github_release("owner/repo", "1.0.0", "1.0.0")

assert res_perm["ok"] is False and res_perm["status"] == "failed", res_perm
assert not res_perm.get("warnings"), res_perm
assert len(res_perm["errors"]) == 3, res_perm


def fake_gh_403_hdr_rl(endpoint):
    raise crh.GitHubAPIError(
        endpoint,
        "HTTP 403 Forbidden",
        status_code=403,
        headers={"X-RateLimit-Remaining": "0"},
    )


with mock.patch.object(crh, "gh_api_json", side_effect=fake_gh_403_hdr_rl):
    res_hdr_rl = crh.check_github_release("owner/repo", "1.0.0", "1.0.0")

assert res_hdr_rl["ok"] is True and res_hdr_rl["status"] == "degraded", res_hdr_rl
assert len(res_hdr_rl.get("warnings") or []) == 3, res_hdr_rl

http_perm = urllib.error.HTTPError(
    "https://api.github.com/x", 403, "Forbidden", {"X-RateLimit-Remaining": "100"}, io.BytesIO(b"")
)
http_rl = urllib.error.HTTPError(
    "https://api.github.com/x", 403, "Forbidden", {"X-RateLimit-Remaining": "0"}, io.BytesIO(b"")
)
assert crh._is_github_rate_limit(http_perm) is False
assert crh._is_github_rate_limit(http_rl) is True

# 1e. GHCR Basic auth uses GH_TOKEN and falls back anonymously on 401/403
digest = "sha256:" + "a" * 64
ref = f"ghcr.io/owner/repo@{digest}"
auth_headers_seen = []


def fake_urlopen_ghcr_fallback(req, timeout=30):
    if req.full_url.startswith("https://ghcr.io/token?"):
        auth = req.get_header("Authorization")
        auth_headers_seen.append(auth)
        if auth:
            raise urllib.error.HTTPError(req.full_url, 403, "Forbidden", {}, io.BytesIO(b""))
        return FakeResp({"token": "anon-tok"})
    assert req.get_header("Authorization") == "Bearer anon-tok"
    return FakeResp(
        {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": []},
        content_type="application/vnd.oci.image.index.v1+json",
    )


expected_basic = "Basic " + base64.b64encode(b"token:gh-secret-test").decode("ascii")
with mock.patch.dict(os.environ, {"GH_TOKEN": "gh-secret-test"}, clear=False), mock.patch.object(
    crh.urllib.request, "urlopen", side_effect=fake_urlopen_ghcr_fallback
):
    data, _ = crh._fetch_oci_manifest_http(ref)

assert isinstance(data, dict)
assert auth_headers_seen == [expected_basic, None], auth_headers_seen

# 1f. Non-HTTPS WWW-Authenticate realm is rejected before urlopen
for bad_realm in ("http://evil.example/token", "file:///etc/passwd"):
    calls = []

    def fake_urlopen_non_https(req, timeout=30, realm=bad_realm, seen=calls):
        seen.append(req.full_url)
        if req.full_url.startswith("https://registry.example/v2/"):
            headers = {"WWW-Authenticate": f'Bearer realm="{realm}",service="registry.example"'}
            raise urllib.error.HTTPError(req.full_url, 401, "Unauthorized", headers, io.BytesIO(b""))
        raise AssertionError(f"non-HTTPS realm was fetched: {req.full_url}")

    with mock.patch.object(crh.urllib.request, "urlopen", side_effect=fake_urlopen_non_https):
        try:
            crh._fetch_oci_manifest_http(f"registry.example/owner/repo@{digest}")
        except ValueError as exc:
            assert "https" in str(exc).lower(), str(exc)
        else:
            raise AssertionError(f"expected ValueError for realm {bad_realm!r}")
    assert len(calls) == 1, calls

# 1g. Non-GHCR registry advertising a ghcr.io realm must NOT receive GH_TOKEN
evil_auth_seen = []


def fake_urlopen_evil_ghcr_realm(req, timeout=30):
    if req.full_url.startswith("https://evil.example.com/v2/"):
        if not req.get_header("Authorization"):
            headers = {
                "WWW-Authenticate": (
                    'Bearer realm="https://ghcr.io/token",'
                    'service="ghcr.io",'
                    'scope="repository:victim/private:pull"'
                )
            }
            raise urllib.error.HTTPError(req.full_url, 401, "Unauthorized", headers, io.BytesIO(b""))
        return FakeResp({"schemaVersion": 2, "manifests": []})
    if req.full_url.startswith("https://ghcr.io/token?"):
        evil_auth_seen.append(req.get_header("Authorization"))
        return FakeResp({"token": "anon-tok"})
    raise AssertionError(f"unexpected URL: {req.full_url}")


with mock.patch.dict(os.environ, {"GH_TOKEN": "gh-secret-test"}, clear=False), mock.patch.object(
    crh.urllib.request, "urlopen", side_effect=fake_urlopen_evil_ghcr_realm
):
    crh._fetch_oci_manifest_http(f"evil.example.com/org/img@{digest}")

assert evil_auth_seen == [None], evil_auth_seen

# 1h. #127: Strict X.Y.Z SemVer comparison + healthy pinned tag with newer failed unpinned tag warns in JSON & step summary (exit 0)
assert crh._is_newer_image_tag("image-v1.0.1", "1.0.0") is True
assert crh._is_newer_image_tag("image-v10.0.0", "2.0.0") is True
assert crh._is_newer_image_tag("image-v1.1.0-rc.1", "1.0.0") is False
assert crh._is_newer_image_tag("image-v1.0.1+b", "1.0.0") is False
assert crh._is_newer_image_tag("image-v1.0.0-rc.1", "1.0.0") is False
assert crh._is_newer_image_tag("image-v1.0.0", "1.0.0") is False
assert crh._is_newer_image_tag("image-v0.9.9", "1.0.0") is False
assert crh._is_newer_image_tag("main", "1.0.0") is False

fixture_repo = tmp_dir / "health-fixture"
(fixture_repo / "template" / ".devcontainer").mkdir(parents=True)
(fixture_repo / "template" / ".kit-image-digest").write_text(
    f"version=1.0.0\nkit_version=1.0.0\nimage=ghcr.io/owner/repo\ndigest={digest}\n",
    encoding="utf-8",
)
(fixture_repo / "template" / ".devcontainer" / "compose.yaml.jinja").write_text(
    f"services:\n  dev:\n    image: ${{RDC_IMAGE:-ghcr.io/owner/repo@{digest}}}\n",
    encoding="utf-8",
)


def run_health_main(gh_side_effect, case_name):
    out_json = tmp_dir / f"{case_name}.json"
    summary_md = tmp_dir / f"{case_name}-summary.md"
    stdout_buf = io.StringIO()
    stderr_buf = io.StringIO()
    with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(summary_md)}, clear=False), mock.patch.object(
        crh, "gh_api_json", side_effect=gh_side_effect
    ), redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
        rc = crh.main(
            [
                "--root",
                str(fixture_repo),
                "--offline",
                "--check-github",
                "--repo",
                "owner/repo",
                "--output",
                str(out_json),
            ]
        )
    report = json.loads(out_json.read_text(encoding="utf-8"))
    summary_text = summary_md.read_text(encoding="utf-8")
    return rc, report, summary_text, stdout_buf.getvalue(), stderr_buf.getvalue()


pinned_ok_run = {
    "id": 42,
    "status": "completed",
    "conclusion": "success",
    "head_branch": "image-v1.0.0",
    "created_at": "2026-12-30T04:10:14Z",
    "html_url": "https://github.com/owner/repo/actions/runs/42",
}


def make_gh_mock(pinned_runs, latest_runs):
    def _mock(endpoint):
        if "workflows/publish.yml/runs" in endpoint:
            if "branch=" in endpoint:
                return {"workflow_runs": pinned_runs}
            return {"workflow_runs": latest_runs}
        return {"ref": f"refs/tags/{endpoint.rsplit('/', 1)[-1]}"}

    return _mock


# Healthy pinned tag + newer failed unpinned tag (after a non-image-v* branch run) warns and exits 0
newer_failed_runs = [
    {"id": 105, "status": "completed", "conclusion": "failure", "head_branch": "main"},
    {
        "id": 99,
        "status": "completed",
        "conclusion": "failure",
        "head_branch": "image-v1.1.0",
        "created_at": "2026-12-30T09:00:00Z",
        "html_url": "https://github.com/owner/repo/actions/runs/99",
    },
    pinned_ok_run,
]
rc, rep, summary, out_text, err_text = run_health_main(
    make_gh_mock([pinned_ok_run], newer_failed_runs), "newer-failed"
)
assert rc == 0, (rc, rep, out_text, err_text)
assert rep["ok"] is True and rep["github"]["ok"] is True, rep
assert rep["github"]["status"] == "degraded", rep
assert rep["github"]["errors"] == [], rep
assert rep["github"]["pinned_publish_run"]["id"] == 42, rep
assert rep["github"]["latest_unpinned_publish_run"]["id"] == 99, rep
assert rep["github"]["latest_unpinned_publish_run"]["head_branch"] == "image-v1.1.0", rep
assert len(rep["github"]["warnings"]) == 1, rep
assert "image-v1.1.0" in rep["github"]["warnings"][0] and "'failure'" in rep["github"]["warnings"][0], rep
assert "| GitHub publish & tags | PASS | pinned run `image-v1.0.0`" in summary, summary
assert "| Unpinned publish runs | WARN |" in summary and "image-v1.1.0" in summary, summary
assert "release-health OK:" in out_text and "HTTP 403 rate-limited" not in out_text, out_text
assert "release-health WARNING:" in err_text and "image-v1.1.0" in err_text, err_text

# Other non-success conclusions on a newer unpinned tag also warn without failing
for bad_conclusion in ("timed_out", "cancelled", "startup_failure"):
    bad_run = {
        "id": 110,
        "status": "completed",
        "conclusion": bad_conclusion,
        "head_branch": "image-v1.2.0",
    }
    with mock.patch.object(crh, "gh_api_json", side_effect=make_gh_mock([pinned_ok_run], [bad_run, pinned_ok_run])):
        res_bad = crh.check_github_release("owner/repo", "1.0.0", "1.0.0")
    assert res_bad["ok"] is True and res_bad["status"] == "degraded", (bad_conclusion, res_bad)
    assert res_bad["errors"] == [], res_bad
    assert len(res_bad.get("warnings") or []) == 1 and bad_conclusion in res_bad["warnings"][0], res_bad

# Later runs for lower tags (patch or backport) must NOT mask a failed higher unpinned tag
for masked_runs, label in (
    (
        [
            {"id": 115, "status": "completed", "conclusion": "success", "head_branch": "image-v1.0.1"},
            {"id": 114, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.1.0"},
            pinned_ok_run,
        ],
        "lower-patch-after-failed-minor",
    ),
    (
        [
            {"id": 116, "status": "completed", "conclusion": "success", "head_branch": "image-v0.9.1"},
            {"id": 114, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.1.0"},
            pinned_ok_run,
        ],
        "backport-after-failed-minor",
    ),
    (
        [
            pinned_ok_run,
            {"id": 114, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.1.0"},
        ],
        "pinned-after-failed-minor",
    ),
):
    rc, rep, summary, out_text, err_text = run_health_main(
        make_gh_mock([pinned_ok_run], masked_runs), label
    )
    assert rc == 0, (label, rc, rep)
    assert rep["ok"] is True and rep["github"]["status"] == "degraded", (label, rep)
    assert rep["github"]["latest_unpinned_publish_run"]["id"] == 114, (label, rep)
    assert rep["github"]["latest_unpinned_publish_run"]["head_branch"] == "image-v1.1.0", (label, rep)
    assert len(rep["github"]["warnings"]) == 1 and "image-v1.1.0" in rep["github"]["warnings"][0], (label, rep)
    assert "| GitHub publish & tags | PASS | pinned run `image-v1.0.0`" in summary, (label, summary)
    assert "| Unpinned publish runs | WARN |" in summary and "image-v1.1.0" in summary, (label, summary)

# 1i. #127: Healthy pinned tag + older or non-publishable (prerelease/build-metadata) failed tag does NOT falsely warn
for older_runs, label in (
    (
        [
            pinned_ok_run,
            {"id": 12, "status": "completed", "conclusion": "failure", "head_branch": "image-v0.9.0"},
        ],
        "older-after-pinned",
    ),
    (
        [
            {"id": 102, "status": "completed", "conclusion": "failure", "head_branch": "image-v0.9.0"},
            pinned_ok_run,
        ],
        "older-before-pinned",
    ),
    (
        [
            {"id": 103, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.0.0-rc.1"},
            pinned_ok_run,
        ],
        "prerelease-of-pinned",
    ),
    (
        [
            {"id": 104, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.1.0-rc.1"},
            pinned_ok_run,
        ],
        "prerelease-above-pinned",
    ),
    (
        [
            {"id": 106, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.0.1+b"},
            pinned_ok_run,
        ],
        "build-metadata-above-pinned",
    ),
):
    rc, rep, summary, out_text, err_text = run_health_main(
        make_gh_mock([pinned_ok_run], older_runs), label
    )
    assert rc == 0, (label, rc, rep)
    assert rep["ok"] is True and rep["github"]["status"] == "ok", (label, rep)
    assert not rep["github"].get("warnings"), (label, rep)
    assert rep["github"]["latest_unpinned_publish_run"] is None, (label, rep)
    assert "| GitHub publish & tags | PASS | pinned run `image-v1.0.0`" in summary, (label, summary)
    assert "Unpinned publish runs" not in summary, (label, summary)
    assert err_text == "", (label, err_text)

# 1j. #127: Healthy pinned tag + newer successful (or in-progress) image-v* tag emits no warning
for newer_ok_runs, expected_unpinned_id, label in (
    (
        [
            {"id": 120, "status": "completed", "conclusion": "success", "head_branch": "image-v1.1.0"},
            pinned_ok_run,
        ],
        120,
        "newer-success",
    ),
    (
        [
            {"id": 123, "status": "completed", "conclusion": "success", "head_branch": "image-v1.1.0"},
            {"id": 119, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.1.0"},
            pinned_ok_run,
        ],
        123,
        "newer-same-tag-rerun-success",
    ),
    (
        [
            {"id": 121, "status": "completed", "conclusion": "success", "head_branch": "image-v1.1.1"},
            {"id": 119, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.1.0"},
            pinned_ok_run,
        ],
        121,
        "newer-replacement-success",
    ),
    (
        [
            {"id": 122, "status": "in_progress", "conclusion": None, "head_branch": "image-v1.1.0"},
            pinned_ok_run,
        ],
        122,
        "newer-in-progress",
    ),
):
    rc, rep, summary, out_text, err_text = run_health_main(
        make_gh_mock([pinned_ok_run], newer_ok_runs), label
    )
    assert rc == 0, (label, rc, rep)
    assert rep["ok"] is True and rep["github"]["status"] == "ok", (label, rep)
    assert not rep["github"].get("warnings"), (label, rep)
    assert rep["github"]["latest_unpinned_publish_run"]["id"] == expected_unpinned_id, (label, rep)
    assert "| GitHub publish & tags | PASS | pinned run `image-v1.0.0`" in summary, (label, summary)
    assert "Unpinned publish runs" not in summary, (label, summary)
    assert err_text == "", (label, err_text)

# 1k. #127: Failed pinned tag still exits non-zero; unpinned API errors & pinned/mixed warnings route cleanly
pinned_failed_run = {
    "id": 55,
    "status": "completed",
    "conclusion": "failure",
    "head_branch": "image-v1.0.0",
    "created_at": "2026-12-30T04:10:14Z",
    "html_url": "https://github.com/owner/repo/actions/runs/55",
}
rc, rep, summary, out_text, err_text = run_health_main(
    make_gh_mock([pinned_failed_run], [pinned_failed_run]), "pinned-failed"
)
assert rc == 1, (rc, rep)
assert rep["ok"] is False and rep["github"]["ok"] is False and rep["github"]["status"] == "failed", rep
assert rep["github"]["pinned_publish_run"]["id"] == 55, rep
assert "| GitHub publish & tags | FAIL |" in summary, summary
assert "release-health FAILED:" in err_text, err_text


def fake_gh_unpinned_500(endpoint):
    if "workflows/publish.yml/runs" in endpoint:
        if "branch=" in endpoint:
            return {"workflow_runs": [pinned_ok_run]}
        raise crh.GitHubAPIError(endpoint, "HTTP 500 Internal Server Error", status_code=500)
    return {"ref": f"refs/tags/{endpoint.rsplit('/', 1)[-1]}"}


rc, rep, summary, out_text, err_text = run_health_main(fake_gh_unpinned_500, "unpinned-api-500")
assert rc == 0, (rc, rep)
assert rep["ok"] is True and rep["github"]["ok"] is True and rep["github"]["status"] == "degraded", rep
assert rep["github"]["errors"] == [], rep
assert rep["github"]["latest_unpinned_publish_run"] is None, rep
assert len(rep["github"].get("warnings") or []) == 1, rep
assert "| GitHub publish & tags | PASS | pinned run `image-v1.0.0`" in summary, summary
assert "| Unpinned publish runs | WARN |" in summary, summary


# Unpinned 403 rate-limit routes to Unpinned publish runs WARN while keeping pinned row PASS
def fake_gh_unpinned_403_rl(endpoint):
    if "workflows/publish.yml/runs" in endpoint:
        if "branch=" in endpoint:
            return {"workflow_runs": [pinned_ok_run]}
        raise crh.GitHubAPIError(
            endpoint,
            "HTTP 403 Forbidden",
            status_code=403,
            headers={"X-RateLimit-Remaining": "0"},
        )
    return {"ref": f"refs/tags/{endpoint.rsplit('/', 1)[-1]}"}


rc, rep, summary, out_text, err_text = run_health_main(fake_gh_unpinned_403_rl, "unpinned-api-403-rl")
assert rc == 0, (rc, rep)
assert rep["ok"] is True and rep["github"]["status"] == "degraded", rep
assert rep["github"]["errors"] == [], rep
assert rep["github"]["latest_unpinned_publish_run"] is None, rep
assert len(rep["github"]["warnings"]) == 1 and "rate-limited (HTTP 403)" in rep["github"]["warnings"][0], rep
assert "| GitHub publish & tags | PASS | pinned run `image-v1.0.0`" in summary, summary
assert "| Unpinned publish runs | WARN |" in summary and "rate-limited (HTTP 403)" in summary, summary


# Rate-limited kit-tag lookup routes to GitHub publish & tags WARN (with no Unpinned row)
def fake_gh_kit_tag_rl(endpoint):
    if "workflows/publish.yml/runs" in endpoint:
        return {"workflow_runs": [pinned_ok_run]}
    if endpoint.endswith("/v1.0.0"):
        raise crh.GitHubAPIError(
            endpoint,
            "HTTP 403 Forbidden",
            status_code=403,
            headers={"X-RateLimit-Remaining": "0"},
        )
    return {"ref": "refs/tags/image-v1.0.0"}


rc, rep, summary, out_text, err_text = run_health_main(fake_gh_kit_tag_rl, "kit-tag-403-rl")
assert rc == 0, (rc, rep)
assert rep["ok"] is True and rep["github"]["status"] == "degraded", rep
assert rep["github"]["tags"]["kit_tag_present"] is None, rep
assert "| GitHub publish & tags | WARN |" in summary and "kit tag 'v1.0.0'" in summary, summary
assert "Unpinned publish runs" not in summary, summary


# Mixed pinned warning (kit-tag rate-limit) + unpinned warning (newer failed tag) populate distinct WARN rows
def fake_gh_mixed_warnings(endpoint):
    if "workflows/publish.yml/runs" in endpoint:
        if "branch=" in endpoint:
            return {"workflow_runs": [pinned_ok_run]}
        return {
            "workflow_runs": [
                {"id": 130, "status": "completed", "conclusion": "failure", "head_branch": "image-v1.2.0"},
                pinned_ok_run,
            ]
        }
    if endpoint.endswith("/v1.0.0"):
        raise crh.GitHubAPIError(
            endpoint,
            "HTTP 403 Forbidden",
            status_code=403,
            headers={"X-RateLimit-Remaining": "0"},
        )
    return {"ref": "refs/tags/image-v1.0.0"}


rc, rep, summary, out_text, err_text = run_health_main(fake_gh_mixed_warnings, "mixed-warnings")
assert rc == 0, (rc, rep)
assert rep["ok"] is True and rep["github"]["status"] == "degraded", rep
assert len(rep["github"]["warnings"]) == 2, rep
summary_lines = summary.splitlines()
pinned_row = next(line for line in summary_lines if line.startswith("| GitHub publish & tags |"))
unpinned_row = next(line for line in summary_lines if line.startswith("| Unpinned publish runs |"))
assert "| WARN |" in pinned_row and "kit tag 'v1.0.0'" in pinned_row and "image-v1.2.0" not in pinned_row, pinned_row
assert "| WARN |" in unpinned_row and "image-v1.2.0" in unpinned_row and "kit tag" not in unpinned_row, unpinned_row
PY

# 2. #116: manage-alert-issue.py (open-issue pagination without label filter, dynamic code fences)
python3 - "$root/scripts" <<'PY'
import importlib.util
import sys
from unittest import mock

scripts_dir = sys.argv[1]
sys.path.insert(0, scripts_dir)
spec = importlib.util.spec_from_file_location(
    "manage_alert_issue", f"{scripts_dir}/manage-alert-issue.py"
)
mai = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mai)

# 2a. Pagination ignores untrusted authors/PRs, finds relabeled bot alert on page 2, never filters by labels=
marker = mai.marker_for("release-health-check")
requested_endpoints = []


def fake_gh_api(method, endpoint, payload=None):
    assert method == "GET", method
    assert "labels=" not in endpoint, f"must not filter by labels: {endpoint}"
    requested_endpoints.append(endpoint)
    if endpoint.endswith("&page=1"):
        # 97 regular issues + untrusted spoofed issue + missing-user issue + bot PR (all must be ignored)
        items = [
            {"number": i, "state": "open", "user": {"login": "someone"}, "body": f"issue {i}"}
            for i in range(1, 98)
        ]
        items.append({"number": 98, "state": "open", "user": {"login": "untrusted-user"}, "body": f"{marker}\nspoofed"})
        items.append({"number": 99, "state": "open", "body": f"{marker}\nmissing user"})
        items.append(
            {
                "number": 100,
                "state": "open",
                "user": {"login": "github-actions[bot]"},
                "body": marker,
                "pull_request": {"url": "x"},
            }
        )
        return items
    if endpoint.endswith("&page=2"):
        return [
            {
                "number": 101,
                "state": "open",
                "user": {"login": "github-actions[bot]"},
                "labels": [],
                "body": f"{marker}\nrelabeled alert",
            },
        ]
    raise AssertionError(f"unexpected endpoint: {endpoint}")


with mock.patch.object(mai, "gh_api", side_effect=fake_gh_api):
    found = mai.find_open_issue_via_api("owner/repo", marker, per_page=100)

assert found is not None and found["number"] == 101, found
assert len(requested_endpoints) == 2, requested_endpoints

# Untrusted author is rejected; repo owner and explicit --allowed-author are honored
owner_issue = {"number": 201, "state": "open", "user": {"login": "owner"}, "body": marker}
spoof_issue = {"number": 200, "state": "open", "user": {"login": "attacker"}, "body": marker}
assert mai.find_existing_issue([spoof_issue], marker, allowed_authors=mai.default_allowed_authors("owner/repo")) is None
assert (
    mai.find_existing_issue([spoof_issue, owner_issue], marker, allowed_authors=mai.default_allowed_authors("owner/repo"))[
        "number"
    ]
    == 201
)
assert mai.find_existing_issue([owner_issue], marker, allowed_authors=("custom-bot[bot]",)) is None

# 2b. Dynamic Markdown code fences escape embedded triple/quadruple backticks
args = mai.parse_args(
    [
        "--status", "failed",
        "--component", "release",
        "--fingerprint", "release-health-check",
        "--summary", "manifest failed",
        "--dry-run",
    ]
)

assert mai.markdown_code_fence("plain text") == "```"
assert mai.markdown_code_fence("inline `code` only") == "```"
assert mai.markdown_code_fence("contains ``` fence") == "````"
assert mai.markdown_code_fence("contains ```` quad fence") == "`````"

tricky_details = "header\n```sh\necho hi\n```\nfooter"
body = mai.build_failure_body(args, "manifest failed", tricky_details, marker, "2026-12-30T00:00:00Z")
repeat = mai.build_repeat_comment(args, "manifest failed", tricky_details, "2026-12-30T00:00:00Z")
assert "\n````text\n" in body and body.endswith("\n````\n"), body
assert "\n````text\n" in repeat and repeat.endswith("\n````\n"), repeat
PY

# 3. #118: scripts/lib/retry.sh validates integer config and rejects RDC_RETRY_MAX=0
bash -s -- "$root" "$tmp" <<'BASH'
set -euo pipefail
root=$1
tmp=$2
# shellcheck source=/dev/null
. "$root/scripts/lib/log.sh"
# shellcheck source=/dev/null
. "$root/scripts/lib/retry.sh"

export RDC_BREAKER_STATE_FILE="$tmp/breaker.state"
printf '0\n' > "$RDC_BREAKER_STATE_FILE"
marker="$tmp/ran"

set +e
RDC_RETRY_MAX=0 rdc_retry_with_breaker test touch "$marker" 2>/dev/null
rc_zero=$?
RDC_RETRY_MAX=-1 rdc_retry_with_breaker test true 2>/dev/null
rc_neg=$?
RDC_RETRY_MAX=abc rdc_retry_with_breaker test true 2>/dev/null
rc_nan=$?
RDC_RETRY_BASE_DELAY=-1 rdc_retry_with_breaker test true 2>/dev/null
rc_delay=$?
RDC_RETRY_BASE_DELAY=08 rdc_retry_with_breaker test true 2>/dev/null
rc_oct_base=$?
RDC_RETRY_MAX_DELAY=09 rdc_retry_with_breaker test true 2>/dev/null
rc_oct_max=$?
RDC_RETRY_BASE_DELAY=010 rdc_retry_with_breaker test true 2>/dev/null
rc_oct_010=$?
RDC_RETRY_MAX=01 rdc_retry_with_breaker test true 2>/dev/null
rc_oct_attempts=$?
RDC_BREAKER_THRESHOLD=0 rdc_retry_with_breaker test true 2>/dev/null
rc_thresh=$?
set -e

test "$rc_zero" -eq 2 || { echo "FAIL: RDC_RETRY_MAX=0 returned $rc_zero (expected 2)" >&2; exit 1; }
test "$rc_neg" -eq 2 || { echo "FAIL: RDC_RETRY_MAX=-1 returned $rc_neg (expected 2)" >&2; exit 1; }
test "$rc_nan" -eq 2 || { echo "FAIL: RDC_RETRY_MAX=abc returned $rc_nan (expected 2)" >&2; exit 1; }
test "$rc_delay" -eq 2 || { echo "FAIL: RDC_RETRY_BASE_DELAY=-1 returned $rc_delay (expected 2)" >&2; exit 1; }
test "$rc_oct_base" -eq 2 || { echo "FAIL: RDC_RETRY_BASE_DELAY=08 returned $rc_oct_base (expected 2)" >&2; exit 1; }
test "$rc_oct_max" -eq 2 || { echo "FAIL: RDC_RETRY_MAX_DELAY=09 returned $rc_oct_max (expected 2)" >&2; exit 1; }
test "$rc_oct_010" -eq 2 || { echo "FAIL: RDC_RETRY_BASE_DELAY=010 returned $rc_oct_010 (expected 2)" >&2; exit 1; }
test "$rc_oct_attempts" -eq 2 || { echo "FAIL: RDC_RETRY_MAX=01 returned $rc_oct_attempts (expected 2)" >&2; exit 1; }
test "$rc_thresh" -eq 2 || { echo "FAIL: RDC_BREAKER_THRESHOLD=0 returned $rc_thresh (expected 2)" >&2; exit 1; }
test ! -e "$marker" || { echo "FAIL: command ran when RDC_RETRY_MAX=0" >&2; exit 1; }
test "$(cat "$RDC_BREAKER_STATE_FILE")" = "0" || { echo "FAIL: breaker state mutated on invalid config" >&2; exit 1; }

# Corrupted octal breaker state file falls back safely to 0 without aborting bash arithmetic
printf '08\n' > "$RDC_BREAKER_STATE_FILE"
RDC_RETRY_MAX=1 RDC_RETRY_BASE_DELAY=0 RDC_RETRY_MAX_DELAY=0 rdc_retry_with_breaker test true 2>/dev/null
test "$(cat "$RDC_BREAKER_STATE_FILE")" = "0" || { echo "FAIL: breaker state did not reset after 08 fallback" >&2; exit 1; }

# Valid retry still retries and succeeds on attempt 2
counter="$tmp/attempts"
printf '0\n' > "$counter"
flaky() {
  local n
  n=$(cat "$counter")
  n=$((n + 1))
  printf '%d\n' "$n" > "$counter"
  [ "$n" -ge 2 ]
}
RDC_RETRY_MAX=2 RDC_RETRY_BASE_DELAY=0 RDC_RETRY_MAX_DELAY=0 rdc_retry_with_breaker test flaky 2>/dev/null
test "$(cat "$counter")" = "2" || { echo "FAIL: expected 2 attempts" >&2; exit 1; }
BASH

# 4. #118: scripts/lib/log.sh escapes control bytes 0x00-0x1f in JSON logs & error reports
json_log="$tmp/log.json"
err_report="$tmp/error-report.json"
bash -s -- "$root" "$json_log" "$err_report" <<'BASH'
set -euo pipefail
root=$1
json_log=$2
err_report=$3
# shellcheck source=/dev/null
. "$root/scripts/lib/log.sh"

export RDC_LOG_FORMAT=json
export RDC_ERROR_REPORT_FILE="$err_report"
msg=$'caf\xc3\xa9 \x1b[31mERROR\x1b[0m \x01\x08\x0c\x1f "quoted" \\slash\tline1\nline2'
rdc_log ERROR test-log "$msg" 2>"$json_log"
rdc_capture_error test-log 42 "$msg" 2>/dev/null
BASH

python3 - "$json_log" "$err_report" <<'PY'
import json, sys
from pathlib import Path

log_raw = Path(sys.argv[1]).read_text(encoding="utf-8")
err_raw = Path(sys.argv[2]).read_text(encoding="utf-8")
log_obj = json.loads(log_raw)
err_obj = json.loads(err_raw)

assert "\x1b[31mERROR\x1b[0m" in log_obj["msg"], log_obj
assert "café" in log_obj["msg"], log_obj
assert "\x01\x08\x0c\x1f" in log_obj["msg"], log_obj
assert "\\u001b" in log_raw, log_raw
assert err_obj["exit_code"] == 42 and "\x1b[31mERROR\x1b[0m" in err_obj["msg"], err_obj
PY

# 5. #118: scripts/install-into rejects unknown flags, supports --, and emits error/conflict telemetry
mkdir -p "$tmp/install-work" "$tmp/fakebin"
set +e
(cd "$tmp/install-work" && "$root/scripts/install-into" --unknown 2>"$tmp/unknown.err")
rc_unknown=$?
(cd "$tmp/install-work" && "$root/scripts/install-into" -z target 2>"$tmp/short.err")
rc_short=$?
set -e
test "$rc_unknown" -eq 2 || { echo "FAIL: --unknown exited $rc_unknown (expected 2)" >&2; exit 1; }
test "$rc_short" -eq 2 || { echo "FAIL: -z exited $rc_short (expected 2)" >&2; exit 1; }
test ! -d "$tmp/install-work/--unknown" || { echo "FAIL: --unknown directory was created" >&2; exit 1; }
grep -q 'unknown option: --unknown' "$tmp/unknown.err"

cat >"$tmp/fakebin/docker" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  image) exit 0 ;;
  run)
    case "${FAKE_DOCKER_MODE:-ok}" in
      fail)
        printf 'simulated copier failure\n' >&2
        exit 7
        ;;
      conflict)
        printf '  \x1b[33mconflict\x1b[0m  justfile\n'
        exit 0
        ;;
      ok)
        exit 0
        ;;
    esac
    ;;
esac
exit 0
STUB
chmod 0755 "$tmp/fakebin/docker"

# 5a. -- allows a relative target directory starting with '-'
(
  cd "$tmp/install-work"
  PATH="$tmp/fakebin:$PATH" FAKE_DOCKER_MODE=ok \
    "$root/scripts/install-into" -- -dash-target >/dev/null 2>&1
)
test -d "$tmp/install-work/-dash-target" || { echo "FAIL: -- relative -dash-target dir not created" >&2; exit 1; }

# 5b. Non-zero docker run writes error report, failure metrics, and failure analytics
fail_err="$tmp/install-fail-err.json"
fail_metrics="$tmp/install-fail.prom"
fail_analytics="$tmp/install-fail.jsonl"
set +e
PATH="$tmp/fakebin:$PATH" FAKE_DOCKER_MODE=fail \
  RDC_ERROR_REPORT_FILE="$fail_err" \
  RDC_METRICS_FILE="$fail_metrics" \
  RDC_ANALYTICS_FILE="$fail_analytics" \
  "$root/scripts/install-into" "$tmp/install-work/fail-proj" >/dev/null 2>&1
rc_fail=$?
set -e
test "$rc_fail" -eq 7 || { echo "FAIL: expected exit 7 from failed copier run, got $rc_fail" >&2; exit 1; }
python3 - "$fail_err" "$fail_metrics" "$fail_analytics" <<'PY'
import json, sys
from pathlib import Path

err = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert err["component"] == "install-into" and err["exit_code"] == 7, err
metrics = Path(sys.argv[2]).read_text(encoding="utf-8")
assert "rdc_install_into_status 7" in metrics, metrics
assert "rdc_install_into_duration_seconds " in metrics, metrics
events = [json.loads(line) for line in Path(sys.argv[3]).read_text(encoding="utf-8").splitlines() if line]
assert any(e["event"] == "kit_install_failed" for e in events), events
PY

# 5c. Conflicts exit 3 and emit analytics event
conf_metrics="$tmp/install-conf.prom"
conf_analytics="$tmp/install-conf.jsonl"
set +e
PATH="$tmp/fakebin:$PATH" FAKE_DOCKER_MODE=conflict \
  RDC_METRICS_FILE="$conf_metrics" \
  RDC_ANALYTICS_FILE="$conf_analytics" \
  "$root/scripts/install-into" "$tmp/install-work/conf-proj" >/dev/null 2>&1
rc_conf=$?
set -e
test "$rc_conf" -eq 3 || { echo "FAIL: expected exit 3 on conflicts, got $rc_conf" >&2; exit 1; }
python3 - "$conf_metrics" "$conf_analytics" <<'PY'
import json, sys
from pathlib import Path

metrics = Path(sys.argv[1]).read_text(encoding="utf-8")
assert "rdc_install_into_status 3" in metrics, metrics
events = [json.loads(line) for line in Path(sys.argv[2]).read_text(encoding="utf-8").splitlines() if line]
assert any(e["event"] == "kit_installed_with_conflicts" for e in events), events
PY

# 6. #118 & P1-1: scripts/release atomic pin updates, special chars (&, |), verification, and core+distribution self-test
rel_kit="$tmp/release-kit"
mkdir -p "$rel_kit/scripts/lib" "$rel_kit/template/.devcontainer" "$rel_kit/config" "$rel_kit/tests"
cp "$root/scripts/release" "$rel_kit/scripts/release"
cp "$root/scripts/lib/"*.sh "$rel_kit/scripts/lib/"
cp "$root/config/feature-flags.json" "$rel_kit/config/feature-flags.json"
cp "$root/template/.kit-image-digest" "$rel_kit/template/.kit-image-digest"
cp "$root/template/.devcontainer/compose.yaml.jinja" "$rel_kit/template/.devcontainer/compose.yaml.jinja"

# 6a. Special characters (& and |) in repo name + template-only kit_version
special_repo='ghcr.io/a&b|c/rust-devcontainer'
new_digest="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
"$rel_kit/scripts/release" 2.0.0 "$new_digest" --kit-version 2.1.0 --image "$special_repo" --no-test >/dev/null 2>&1

python3 - "$rel_kit/template/.kit-image-digest" "$rel_kit/template/.devcontainer/compose.yaml.jinja" "$special_repo" "$new_digest" <<'PY'
import sys
from pathlib import Path

pins = {}
for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    s = line.strip()
    if s and not s.startswith("#") and "=" in s:
        k, v = s.split("=", 1)
        pins[k] = v

repo, digest = sys.argv[3], sys.argv[4]
assert pins["version"] == "2.0.0", pins
assert pins["kit_version"] == "2.1.0", pins
assert pins["image"] == repo, pins
assert pins["digest"] == digest, pins

compose = Path(sys.argv[2]).read_text(encoding="utf-8")
expected_line = f"  image: ${{RDC_IMAGE:-{repo}@{digest}}}"
assert expected_line in compose.splitlines(), compose
PY

# 6b. Missing kit_version= line is inserted cleanly after version=
grep -v '^kit_version=' "$rel_kit/template/.kit-image-digest" > "$tmp/pins-no-kv"
mv "$tmp/pins-no-kv" "$rel_kit/template/.kit-image-digest"
"$rel_kit/scripts/release" 2.2.0 "$new_digest" --kit-version 2.2.1 --image "ghcr.io/owner/repo" --no-test >/dev/null 2>&1
grep -q '^kit_version=2.2.1$' "$rel_kit/template/.kit-image-digest"

# 6c. Default self-test (without --no-test) invokes tests/run.sh core distribution
cat >"$rel_kit/tests/run.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s\n' "${RDC_IMAGE:-}" "$*" > "$(dirname "$0")/recorded-selftest.txt"
STUB
chmod 0755 "$rel_kit/tests/run.sh"
"$rel_kit/scripts/release" 2.3.0 "$new_digest" --image "ghcr.io/owner/repo" >/dev/null 2>&1
expected_call="ghcr.io/owner/repo@${new_digest}|core distribution"
actual_call=$(cat "$rel_kit/tests/recorded-selftest.txt")
test "$actual_call" = "$expected_call" || {
  echo "FAIL: expected release self-test '$expected_call', got '$actual_call'" >&2
  exit 1
}

# 6d. Corrupted .kit-image-digest missing digest= fails loudly
grep -v '^digest=' "$rel_kit/template/.kit-image-digest" > "$tmp/pins-bad"
mv "$tmp/pins-bad" "$rel_kit/template/.kit-image-digest"
if "$rel_kit/scripts/release" 2.4.0 "$new_digest" --image "ghcr.io/owner/repo" --no-test >/dev/null 2>&1; then
  echo "FAIL: release should fail when template/.kit-image-digest is missing digest=" >&2
  exit 1
fi

# 7. CI-4: scripts/run-pr-checks.sh option/env validation
set +e
PR_CHECKS_JOBS=0 "$root/scripts/run-pr-checks.sh" >/dev/null 2>&1
rc_jobs=$?
"$root/scripts/run-pr-checks.sh" --unknown >/dev/null 2>&1
rc_opt=$?
set -e
test "$rc_jobs" -eq 2 || { echo "FAIL: PR_CHECKS_JOBS=0 returned $rc_jobs (expected 2)" >&2; exit 1; }
test "$rc_opt" -eq 2 || { echo "FAIL: --unknown returned $rc_opt (expected 2)" >&2; exit 1; }

# 8. CI-3 safety: tests/render.sh refuses to wipe a non-empty unstamped COPIER_DEPS_CACHE_DIR
unsafe_cache="$tmp/unsafe-cache"
mkdir -p "$unsafe_cache"
printf 'keep-me\n' >"$unsafe_cache/precious.txt"
set +e
COPIER_DEPS_CACHE_DIR="$unsafe_cache" "$root/tests/render.sh" >/dev/null 2>"$tmp/render.err"
rc_render=$?
set -e
test "$rc_render" -ne 0 || { echo "FAIL: render.sh should refuse non-empty unstamped cache dir" >&2; exit 1; }
grep -q 'refusing to wipe' "$tmp/render.err"
test -f "$unsafe_cache/precious.txt" || { echo "FAIL: render.sh deleted files in unstamped cache dir" >&2; exit 1; }

# 9. P1-4: .githooks/pre-commit lints staged blobs (not working tree) and skips cleanly without shellcheck
hook_repo="$tmp/hook-repo"
mkdir -p "$hook_repo/.githooks" "$hook_repo/scripts"
cp "$root/.githooks/pre-commit" "$hook_repo/.githooks/pre-commit"
chmod 0755 "$hook_repo/.githooks/pre-commit"
printf '#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n' >"$hook_repo/scripts/check-large-files.py"
printf '#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n' >"$hook_repo/scripts/check-debt-markers.py"
cat >"$hook_repo/scripts/run-pr-checks.sh" <<'STUB'
#!/usr/bin/env bash
test "${1:-}" = "--validators-only" || { echo "expected --validators-only" >&2; exit 1; }
STUB
chmod 0755 "$hook_repo/scripts/run-pr-checks.sh"

git -C "$hook_repo" init -q
# 9a. Broken staged script must fail even when the working tree copy is fixed
cat >"$hook_repo/demo.sh" <<'SH'
#!/usr/bin/env bash
echo $1
SH
git -C "$hook_repo" add demo.sh
cat >"$hook_repo/demo.sh" <<'SH'
#!/usr/bin/env bash
echo "${1:-}"
SH
if command -v shellcheck >/dev/null 2>&1; then
  if (cd "$hook_repo" && ./.githooks/pre-commit >/dev/null 2>&1); then
    echo "FAIL: pre-commit passed despite broken staged shell script" >&2
    exit 1
  fi
fi

# 9b. Clean staged script must pass even when an unstaged working-tree edit is broken
cat >"$hook_repo/demo.sh" <<'SH'
#!/usr/bin/env bash
echo "${1:-}"
SH
git -C "$hook_repo" add demo.sh
cat >"$hook_repo/demo.sh" <<'SH'
#!/usr/bin/env bash
echo $1
SH
(cd "$hook_repo" && ./.githooks/pre-commit >/dev/null 2>&1)

# 9c. Missing shellcheck skips gracefully with exit 0 and stderr notice
no_sc_bin="$tmp/no-shellcheck-bin"
mkdir -p "$no_sc_bin"
for bin_name in bash git mktemp python3 rm env; do
  bin_path=$(command -v "$bin_name")
  ln -s "$bin_path" "$no_sc_bin/$bin_name"
done
(cd "$hook_repo" && PATH="$no_sc_bin" ./.githooks/pre-commit 2>"$tmp/no-sc.err")
grep -q 'shellcheck not found on host; skipping' "$tmp/no-sc.err"

printf 'PASS: release health, alert issue, install-into, release, retry, JSON log, render guard, and pre-commit tests verified\n'
