"""Check kit image pin consistency, live GHCR OCI manifest availability, and GitHub publish health."""

import argparse
import base64
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import urllib.error
from urllib.parse import quote, urlencode, urlparse
import urllib.request

from _git_checks import git_stdout, positive_int, repo_root


SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
SEMVER_EXTENDED_RE = re.compile(
    r"^([0-9]+)\.([0-9]+)\.([0-9]+)"
    r"(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
COMPOSE_IMAGE_RE = re.compile(r"^\s*image:\s*\$\{RDC_IMAGE:-([^}]+)\}\s*$", re.M)
GH_REMOTE_RE = re.compile(r"github\.com[:/]([^/\s]+/[^/\s.]+?)(?:\.git)?$")
HTTP_STATUS_RE = re.compile(r"\bHTTP\s+(\d{3})\b")
AUTH_PARAM_RE = re.compile(r'([a-zA-Z0-9_-]+)="([^"]*)"')
OCI_ACCEPT_HEADER = (
    "application/vnd.oci.image.index.v1+json, "
    "application/vnd.docker.distribution.manifest.list.v2+json, "
    "application/vnd.oci.image.manifest.v1+json, "
    "application/vnd.docker.distribution.manifest.v2+json"
)
PLATFORM_RE = re.compile(r"^[a-z0-9._-]+/[a-z0-9._-]+(?:/[a-z0-9._-]+)?$")
SUMMARY_HEADER = "## Release Health Observability"


def read_pins(root):
    candidates = [
        root / "template" / ".kit-image-digest",
        root / "template" / ".kit-image-digest.jinja",
    ]
    pins_path = next((p for p in candidates if p.is_file()), None)
    if pins_path is None:
        return {"ok": False, "errors": ["missing template/.kit-image-digest"]}

    compose_path = root / "template" / ".devcontainer" / "compose.yaml.jinja"
    if not compose_path.is_file():
        return {"ok": False, "errors": ["missing template/.devcontainer/compose.yaml.jinja"]}

    fields = {}
    for raw in pins_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        fields[key.strip()] = value.strip()

    version = fields.get("version", "")
    raw_kit_version = fields.get("kit_version")
    kit_version = version if raw_kit_version is None else raw_kit_version
    image = fields.get("image", "")
    digest = fields.get("digest", "")
    errors = []

    if not SEMVER_RE.match(version):
        errors.append(f"invalid image version in {pins_path.name}: {version!r}")
    if not SEMVER_RE.match(kit_version):
        errors.append(f"invalid kit_version in {pins_path.name}: {kit_version!r}")
    if not image or "OWNER" in image:
        errors.append(f"invalid or placeholder image repository in {pins_path.name}: {image!r}")
    if not DIGEST_RE.match(digest):
        errors.append(f"invalid sha256 digest in {pins_path.name}: {digest!r}")

    expected_ref = f"{image}@{digest}" if (image and digest) else ""
    compose_text = compose_path.read_text(encoding="utf-8")
    compose_match = COMPOSE_IMAGE_RE.search(compose_text)
    compose_ref = compose_match.group(1).strip() if compose_match else ""
    if not compose_ref:
        errors.append("missing default RDC_IMAGE pin in template/.devcontainer/compose.yaml.jinja")
    elif expected_ref and compose_ref != expected_ref:
        errors.append(
            f"pin mismatch: {pins_path.name} has {expected_ref!r}, "
            f"compose.yaml.jinja has {compose_ref!r}"
        )

    return {
        "ok": len(errors) == 0,
        "version": version,
        "kit_version": kit_version,
        "image": image,
        "digest": digest,
        "reference": expected_ref,
        "compose_reference": compose_ref,
        "errors": errors,
    }


def extract_platforms(manifest):
    if not isinstance(manifest, dict):
        return []
    manifests = manifest.get("manifests")
    if not isinstance(manifests, list):
        return ["single-manifest"]
    platforms = []
    for entry in manifests:
        if not isinstance(entry, dict):
            continue
        plat = entry.get("platform")
        if not isinstance(plat, dict):
            continue
        os_name = plat.get("os", "")
        arch = plat.get("architecture", "")
        if not os_name or not arch or (os_name == "unknown" and arch == "unknown"):
            continue
        variant = plat.get("variant", "")
        label = f"{os_name}/{arch}/{variant}" if variant else f"{os_name}/{arch}"
        if label not in platforms:
            platforms.append(label)
    return platforms


def normalize_platform(label):
    cleaned = label.strip().lower()
    if cleaned == "linux/arm64/v8":
        return "linux/arm64"
    return cleaned


def parse_required_platforms(raw):
    if raw is None or not raw.strip():
        return []
    platforms = []
    seen = set()
    for part in raw.split(","):
        item = part.strip().lower()
        if not item or not PLATFORM_RE.match(item):
            raise ValueError(
                f"invalid platform in --require-platforms: {part!r} "
                "(expected os/arch or os/arch/variant, e.g. linux/amd64,linux/arm64)"
            )
        if item not in seen:
            seen.add(item)
            platforms.append(item)
    return platforms


def verify_required_platforms(manifest_result, required_platforms):
    if not required_platforms:
        return manifest_result
    if not manifest_result.get("ok") or manifest_result.get("status") == "skipped":
        return manifest_result

    found = manifest_result.get("platforms") or []
    found_norm = {normalize_platform(p) for p in found}
    missing = [req for req in required_platforms if normalize_platform(req) not in found_norm]
    updated = dict(manifest_result)
    updated["required_platforms"] = list(required_platforms)
    updated["missing_platforms"] = missing
    if missing:
        found_desc = ", ".join(found) if found else "none"
        updated["ok"] = False
        updated["status"] = "failed"
        updated["error"] = (
            f"missing required platform(s): {', '.join(missing)} (found: {found_desc})"
        )
    return updated


def parse_image_reference(reference):
    if not reference or "@" not in reference:
        raise ValueError(f"image reference missing digest: {reference!r}")
    name, digest = reference.rsplit("@", 1)
    if not DIGEST_RE.match(digest):
        raise ValueError(f"invalid sha256 digest in image reference: {digest!r}")
    if "/" not in name:
        raise ValueError(f"image reference missing registry/repository: {reference!r}")
    registry, repo_part = name.split("/", 1)
    # Strip optional :tag from the repository portion without touching registry:port.
    if ":" in repo_part.rsplit("/", 1)[-1]:
        repo_part = repo_part.rsplit(":", 1)[0]
    if not registry or not repo_part:
        raise ValueError(f"invalid image reference: {reference!r}")
    return registry, repo_part, digest


def _http_get_json(url, headers=None, timeout=30):
    req_headers = {"User-Agent": "rust-devcontainer-release-health"}
    if headers:
        req_headers.update(headers)
    req = urllib.request.Request(url, headers=req_headers, method="GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8")
        content_type = resp.headers.get("Content-Type", "")
    return json.loads(raw), content_type


def _validate_https_url(url, label="OCI token realm"):
    parsed = urlparse(url)
    if parsed.scheme.lower() != "https" or not parsed.netloc:
        raise ValueError(f"{label} must use https: {url!r}")


def _fetch_oci_bearer_token(realm, service=None, scope=None, timeout=30, headers=None):
    _validate_https_url(realm)
    params = {}
    if service:
        params["service"] = service
    if scope:
        params["scope"] = scope
    token_url = f"{realm}?{urlencode(params)}" if params else realm
    payload, _ = _http_get_json(token_url, headers=headers, timeout=timeout)
    if not isinstance(payload, dict):
        raise ValueError("OCI token endpoint returned non-object JSON")
    token = payload.get("token") or payload.get("access_token") or ""
    if not token:
        raise ValueError("OCI token endpoint response missing token")
    return token


def _fetch_ghcr_bearer_token(repo, timeout=30):
    scope = f"repository:{repo}:pull"
    gh_token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if gh_token:
        basic = base64.b64encode(f"token:{gh_token}".encode("utf-8")).decode("ascii")
        try:
            return _fetch_oci_bearer_token(
                "https://ghcr.io/token",
                service="ghcr.io",
                scope=scope,
                timeout=timeout,
                headers={"Authorization": f"Basic {basic}"},
            )
        except urllib.error.HTTPError as exc:
            if exc.code not in (401, 403):
                raise
    return _fetch_oci_bearer_token(
        "https://ghcr.io/token",
        service="ghcr.io",
        scope=scope,
        timeout=timeout,
    )


def _fetch_oci_manifest_http(reference, timeout=30):
    registry, repo, digest = parse_image_reference(reference)
    manifest_url = f"https://{registry}/v2/{quote(repo, safe='/')}/manifests/{digest}"
    headers = {"Accept": OCI_ACCEPT_HEADER}

    if registry.lower() == "ghcr.io":
        token = _fetch_ghcr_bearer_token(repo, timeout=timeout)
        headers["Authorization"] = f"Bearer {token}"
        return _http_get_json(manifest_url, headers=headers, timeout=timeout)

    try:
        return _http_get_json(manifest_url, headers=headers, timeout=timeout)
    except urllib.error.HTTPError as exc:
        if exc.code != 401:
            raise
        challenge = exc.headers.get("WWW-Authenticate", "") if exc.headers else ""
        if not challenge.lower().startswith("bearer "):
            raise
        params = dict(AUTH_PARAM_RE.findall(challenge))
        realm = params.get("realm")
        if not realm:
            raise
        token = _fetch_oci_bearer_token(
            realm,
            service=params.get("service"),
            scope=params.get("scope") or f"repository:{repo}:pull",
            timeout=timeout,
        )
        headers["Authorization"] = f"Bearer {token}"
        return _http_get_json(manifest_url, headers=headers, timeout=timeout)


def _inspect_manifest_http(reference, retries):
    last_err = ""
    for attempt in range(1, retries + 1):
        try:
            data, content_type = _fetch_oci_manifest_http(reference, timeout=30)
        except urllib.error.HTTPError as exc:
            last_err = f"HTTP {exc.code} {exc.reason}"
            if exc.code in (400, 404):
                return {
                    "ok": False,
                    "status": "failed",
                    "available": False,
                    "method": "oci-http",
                    "attempts": attempt,
                    "error": last_err,
                }
        except (urllib.error.URLError, OSError, TimeoutError, ValueError, json.JSONDecodeError) as exc:
            last_err = str(exc)
        else:
            if not isinstance(data, dict):
                return {
                    "ok": False,
                    "status": "failed",
                    "available": False,
                    "method": "oci-http",
                    "attempts": attempt,
                    "error": "invalid JSON object from OCI registry",
                }
            media_type = data.get("mediaType") or content_type.split(";", 1)[0].strip() or "unknown"
            return {
                "ok": True,
                "status": "ok",
                "available": True,
                "method": "oci-http",
                "media_type": media_type,
                "schema_version": data.get("schemaVersion"),
                "platforms": extract_platforms(data),
                "attempts": attempt,
            }

        if attempt < retries:
            time.sleep(min(2 ** (attempt - 1), 8))

    return {
        "ok": False,
        "status": "failed",
        "available": False,
        "method": "oci-http",
        "attempts": retries,
        "error": last_err,
    }


def _inspect_manifest_docker(reference, retries):
    last_err = ""
    for attempt in range(1, retries + 1):
        try:
            proc = subprocess.run(
                ["docker", "manifest", "inspect", reference],
                check=False,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            last_err = str(exc)
            proc = None

        if proc is not None and proc.returncode == 0:
            try:
                data = json.loads(proc.stdout)
            except json.JSONDecodeError as exc:
                return {
                    "ok": False,
                    "status": "failed",
                    "available": False,
                    "method": "docker",
                    "error": f"invalid JSON from docker manifest inspect: {exc}",
                }
            return {
                "ok": True,
                "status": "ok",
                "available": True,
                "method": "docker",
                "media_type": data.get("mediaType", "unknown"),
                "schema_version": data.get("schemaVersion"),
                "platforms": extract_platforms(data),
                "attempts": attempt,
            }

        if proc is not None:
            last_err = proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}"
        if attempt < retries:
            time.sleep(min(2 ** (attempt - 1), 8))

    return {
        "ok": False,
        "status": "failed",
        "available": False,
        "method": "docker",
        "attempts": retries,
        "error": last_err,
    }


def inspect_manifest(reference, retries, use_docker=None, required_platforms=None):
    if not reference:
        return {"ok": False, "status": "failed", "available": False, "error": "missing image reference"}
    if use_docker is None:
        use_docker = shutil.which("docker") is not None
    if use_docker:
        result = _inspect_manifest_docker(reference, retries)
    else:
        result = _inspect_manifest_http(reference, retries)
    return verify_required_platforms(result, required_platforms)


def detect_repo(root, explicit):
    if explicit:
        return explicit
    env_repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    if env_repo:
        return env_repo
    try:
        remote = git_stdout(["remote", "get-url", "origin"], cwd=root).decode("utf-8", errors="replace").strip()
    except RuntimeError:
        return ""
    match = GH_REMOTE_RE.search(remote)
    return match.group(1) if match else ""


RATE_LIMIT_MARKERS = (
    "rate limit",
    "secondary rate limit",
    "abuse detection",
)


class GitHubAPIError(RuntimeError):
    """Error raised when a GitHub API lookup fails."""

    def __init__(self, endpoint, detail, status_code=None, headers=None):
        super().__init__(f"gh api {endpoint} failed: {detail}")
        self.endpoint = endpoint
        self.detail = detail
        self.status_code = status_code
        self.headers = {str(k).lower(): str(v) for k, v in (headers or {}).items()}


def _extract_http_status(stdout, stderr):
    try:
        payload = json.loads(stdout)
    except (TypeError, ValueError):
        payload = None
    if isinstance(payload, dict):
        raw_status = payload.get("status")
        if isinstance(raw_status, int):
            return raw_status
        if isinstance(raw_status, str) and raw_status.isdigit():
            return int(raw_status)
    match = HTTP_STATUS_RE.search(stderr or "")
    if match:
        return int(match.group(1))
    return None


def gh_api_json(endpoint):
    if shutil.which("gh") is not None:
        proc = subprocess.run(
            ["gh", "api", endpoint],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
        )
        if proc.returncode != 0:
            parts = [part for part in (proc.stderr.strip(), proc.stdout.strip()) if part]
            detail = " | ".join(parts) if parts else f"exit {proc.returncode}"
            status_code = _extract_http_status(proc.stdout, proc.stderr)
            raise GitHubAPIError(endpoint, detail, status_code=status_code)
        return json.loads(proc.stdout)

    url = f"https://api.github.com/{endpoint.lstrip('/')}"
    headers = {"Accept": "application/vnd.github+json"}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    try:
        data, _ = _http_get_json(url, headers=headers, timeout=30)
        return data
    except urllib.error.HTTPError as exc:
        body = ""
        try:
            body = exc.read().decode("utf-8", errors="replace").strip()
        except OSError:
            body = ""
        detail = f"HTTP {exc.code} {exc.reason}" + (f": {body}" if body else "")
        resp_headers = dict(exc.headers.items()) if exc.headers else None
        raise GitHubAPIError(endpoint, detail, status_code=exc.code, headers=resp_headers) from exc


def _headers_indicate_rate_limit(headers):
    if not headers:
        return False
    lowered = {str(k).lower(): str(v).strip() for k, v in headers.items()}
    return lowered.get("x-ratelimit-remaining") == "0" or "retry-after" in lowered


def _text_indicates_rate_limit(text):
    lower = (text or "").lower()
    return any(marker in lower for marker in RATE_LIMIT_MARKERS)


def _is_github_rate_limit(exc):
    if isinstance(exc, GitHubAPIError):
        if exc.status_code == 429:
            return True
        if exc.status_code != 403:
            return False
        return _headers_indicate_rate_limit(exc.headers) or _text_indicates_rate_limit(exc.detail)
    if isinstance(exc, urllib.error.HTTPError):
        if exc.code == 429:
            return True
        if exc.code != 403:
            return False
        if _headers_indicate_rate_limit(exc.headers):
            return True
        return _text_indicates_rate_limit(str(exc.reason))
    return False


def github_tag_exists(repo, tag):
    endpoint = f"repos/{repo}/git/ref/tags/{quote(tag, safe='')}"
    try:
        data = gh_api_json(endpoint)
    except GitHubAPIError as exc:
        if exc.status_code == 404:
            return False
        raise
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return False
        raise GitHubAPIError(endpoint, f"HTTP {exc.code} {exc.reason}", status_code=exc.code) from exc

    expected_ref = f"refs/tags/{tag}"
    if isinstance(data, dict):
        return data.get("ref") == expected_ref
    if isinstance(data, list):
        return any(isinstance(item, dict) and item.get("ref") == expected_ref for item in data)
    return False


def _parse_semver(version):
    if not isinstance(version, str):
        return None
    match = SEMVER_EXTENDED_RE.match(version.strip())
    if not match:
        return None
    core = (int(match.group(1)), int(match.group(2)), int(match.group(3)))
    pre = tuple(match.group(4).split(".")) if match.group(4) else None
    return core, pre


def _compare_semver(left, right):
    if left[0] != right[0]:
        return -1 if left[0] < right[0] else 1
    l_pre, r_pre = left[1], right[1]
    if l_pre is None and r_pre is None:
        return 0
    if l_pre is None:
        return 1
    if r_pre is None:
        return -1
    for l_part, r_part in zip(l_pre, r_pre):
        if l_part == r_part:
            continue
        l_num, r_num = l_part.isdigit(), r_part.isdigit()
        if l_num and r_num:
            return -1 if int(l_part) < int(r_part) else 1
        if l_num != r_num:
            return -1 if l_num else 1
        return -1 if l_part < r_part else 1
    if len(l_pre) == len(r_pre):
        return 0
    return -1 if len(l_pre) < len(r_pre) else 1


def _parse_image_tag_version(tag):
    if not isinstance(tag, str) or not tag.startswith("image-v"):
        return None
    return _parse_semver(tag[len("image-v") :])


def _is_newer_image_tag(tag, pinned_version):
    candidate = _parse_image_tag_version(tag)
    pinned = _parse_semver(pinned_version)
    if candidate is None or pinned is None:
        return False
    return _compare_semver(candidate, pinned) > 0


def _summarize_publish_run(run):
    return {
        "id": run.get("id"),
        "status": run.get("status"),
        "conclusion": run.get("conclusion"),
        "head_branch": run.get("head_branch"),
        "created_at": run.get("created_at"),
        "html_url": run.get("html_url"),
    }


def _md_code_cell(value):
    cleaned = str(value).replace("\r", " ").replace("\n", " ").replace("|", r"\|")
    if "`" not in cleaned:
        return f"`{cleaned}`"
    longest = max(len(run) for run in re.findall(r"`+", cleaned))
    fence = "`" * (longest + 1)
    if cleaned.startswith("`") or cleaned.endswith("`"):
        cleaned = f" {cleaned} "
    return f"{fence}{cleaned}{fence}"


def check_github_release(repo, image_version, kit_version=None):
    if not repo:
        return {"ok": False, "status": "failed", "errors": ["could not determine GitHub repository"]}

    effective_kit = kit_version or image_version
    expected_image_tag = f"image-v{image_version}" if image_version else ""
    errors = []
    warnings = []
    pinned_publish_info = {}
    latest_unpinned_info = None
    pinned_runs_query_ok = False
    try:
        if expected_image_tag:
            runs_endpoint = (
                f"repos/{repo}/actions/workflows/publish.yml/runs"
                f"?branch={quote(expected_image_tag, safe='')}&per_page=10"
            )
        else:
            runs_endpoint = f"repos/{repo}/actions/workflows/publish.yml/runs?per_page=10"
        runs_data = gh_api_json(runs_endpoint)
        pinned_runs_query_ok = True
        runs = runs_data.get("workflow_runs") or []
        if expected_image_tag:
            matching_runs = [
                run for run in runs if isinstance(run, dict) and run.get("head_branch") == expected_image_tag
            ]
        else:
            matching_runs = [run for run in runs if isinstance(run, dict)]

        if not matching_runs:
            if expected_image_tag:
                errors.append(f"no publish.yml workflow runs found for tag {expected_image_tag!r}")
            else:
                errors.append("no publish.yml workflow runs found")
        else:
            successful_run = next(
                (
                    run
                    for run in matching_runs
                    if run.get("status") == "completed" and run.get("conclusion") == "success"
                ),
                None,
            )
            selected = successful_run or matching_runs[0]
            pinned_publish_info = _summarize_publish_run(selected)
            if successful_run is None:
                target = expected_image_tag or "release"
                if selected.get("status") != "completed":
                    errors.append(
                        f"publish.yml run #{selected.get('id')} for {target!r} "
                        f"is {selected.get('status')!r}, not completed successfully"
                    )
                else:
                    errors.append(
                        f"publish.yml run #{selected.get('id')} for {target!r} "
                        f"concluded with {selected.get('conclusion')!r}"
                    )
    except (
        OSError,
        RuntimeError,
        ValueError,
        subprocess.TimeoutExpired,
        json.JSONDecodeError,
        urllib.error.URLError,
    ) as exc:
        if _is_github_rate_limit(exc):
            warnings.append(f"rate-limited (HTTP 403) checking publish.yml runs: {exc}")
        else:
            errors.append(str(exc))

    # Advisory check: surface a failed publish.yml run for a newer unpinned image-v* tag as a warning
    # without failing a healthy pinned release. Skip when the pinned query already failed (e.g. 403).
    if expected_image_tag and _parse_semver(image_version) is not None and pinned_runs_query_ok:
        try:
            latest_runs_data = gh_api_json(f"repos/{repo}/actions/workflows/publish.yml/runs?per_page=20")
            latest_runs = latest_runs_data.get("workflow_runs") or []
            newest_image_run = next(
                (
                    run
                    for run in latest_runs
                    if isinstance(run, dict) and _parse_image_tag_version(run.get("head_branch")) is not None
                ),
                None,
            )
            if newest_image_run is not None and _is_newer_image_tag(
                newest_image_run.get("head_branch"), image_version
            ):
                latest_unpinned_info = _summarize_publish_run(newest_image_run)
                if (
                    newest_image_run.get("status") == "completed"
                    and newest_image_run.get("conclusion") != "success"
                ):
                    newest_tag = newest_image_run.get("head_branch")
                    warnings.append(
                        f"newer unpinned publish.yml run #{newest_image_run.get('id')} for "
                        f"{newest_tag!r} concluded with {newest_image_run.get('conclusion')!r} "
                        f"(pinned: {expected_image_tag!r})"
                    )
        except (
            OSError,
            RuntimeError,
            ValueError,
            subprocess.TimeoutExpired,
            json.JSONDecodeError,
            urllib.error.URLError,
        ) as exc:
            if _is_github_rate_limit(exc):
                warnings.append(f"rate-limited (HTTP 403) checking latest unpinned publish.yml runs: {exc}")
            else:
                warnings.append(f"could not inspect latest unpinned publish.yml runs: {exc}")

    tags_info = {
        "kit_tag": f"v{effective_kit}" if effective_kit else "",
        "image_tag": f"image-v{image_version}" if image_version else "",
    }
    for kind, version_val, tag_key, present_key in (
        ("kit", effective_kit, "kit_tag", "kit_tag_present"),
        ("image", image_version, "image_tag", "image_tag_present"),
    ):
        if not version_val:
            tags_info[present_key] = False
            continue
        tag_name = tags_info[tag_key]
        try:
            present = github_tag_exists(repo, tag_name)
        except (
            OSError,
            RuntimeError,
            ValueError,
            subprocess.TimeoutExpired,
            json.JSONDecodeError,
            urllib.error.URLError,
        ) as exc:
            if _is_github_rate_limit(exc):
                tags_info[present_key] = None
                warnings.append(f"rate-limited (HTTP 403) checking {kind} tag {tag_name!r}: {exc}")
            else:
                errors.append(str(exc))
            continue
        tags_info[present_key] = present
        if not present:
            errors.append(f"expected {kind} tag {tag_name!r} not found")

    if errors:
        status = "failed"
    elif warnings:
        status = "degraded"
    else:
        status = "ok"

    result = {
        "ok": len(errors) == 0,
        "status": status,
        "repository": repo,
        "pinned_publish_run": pinned_publish_info,
        "latest_unpinned_publish_run": latest_unpinned_info,
        "tags": tags_info,
        "errors": errors,
    }
    if warnings:
        result["warnings"] = warnings
    return result


def append_step_summary(report):
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    target = Path(summary_path)
    existing = target.read_text(encoding="utf-8") if target.is_file() else ""
    lines = []
    if existing and not existing.endswith("\n"):
        lines.append("")
    if SUMMARY_HEADER not in existing:
        lines.extend([SUMMARY_HEADER, ""])

    pins = report["pins"]
    manifest = report["manifest"]
    gh = report["github"]

    kit_ver = pins.get("kit_version") or pins.get("version", "-")
    img_ver = pins.get("version", "-")
    ver_label = f"v{kit_ver}" if kit_ver == img_ver else f"v{kit_ver} (image v{img_ver})"
    lines.extend(
        [
            "| Check | Status | Details |",
            "| --- | --- | --- |",
            f"| Kit & Compose pins | {'PASS' if pins['ok'] else 'FAIL'} | "
            f"`{ver_label}` -> `{pins.get('reference', '-')}` |",
        ]
    )
    if manifest["status"] == "skipped":
        lines.append("| GHCR OCI manifest | SKIP | offline mode |")
    elif manifest["ok"]:
        plats = ", ".join(manifest.get("platforms") or []) or "-"
        lines.append(
            f"| GHCR OCI manifest | PASS | `{manifest.get('media_type', '-')}` ({plats}) |"
        )
    else:
        lines.append(f"| GHCR OCI manifest | FAIL | {_md_code_cell(manifest.get('error', 'unavailable'))} |")

    gh_warnings = gh.get("warnings") or []
    unpinned_warnings = [w for w in gh_warnings if "unpinned publish.yml" in w]
    pinned_warnings = [w for w in gh_warnings if "unpinned publish.yml" not in w]

    if gh["status"] == "skipped":
        lines.append("| GitHub publish & tags | SKIP | `--check-github` not set |")
    elif not gh["ok"]:
        lines.append(
            f"| GitHub publish & tags | FAIL | {_md_code_cell('; '.join(gh.get('errors') or []))} |"
        )
    elif pinned_warnings or (gh["status"] == "degraded" and not unpinned_warnings):
        lines.append(
            f"| GitHub publish & tags | WARN | "
            f"{_md_code_cell('; '.join(pinned_warnings or ['rate-limited (HTTP 403)']))} |"
        )
    else:
        run = gh.get("pinned_publish_run") or {}
        lines.append(
            f"| GitHub publish & tags | PASS | pinned run `{run.get('head_branch', '-')}` "
            f"(`{run.get('conclusion', '-')}`, `{run.get('created_at', '-')}`) |"
        )

    if unpinned_warnings:
        lines.append(
            f"| Unpinned publish runs | WARN | {_md_code_cell('; '.join(unpinned_warnings))} |"
        )

    with target.open("a", encoding="utf-8", newline="\n") as handle:
        handle.write("\n".join(lines) + "\n")


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Verify release pin consistency, live GHCR manifest, and GitHub publish state.",
    )
    parser.add_argument("--root", type=Path, default=None, help="Repository root directory.")
    parser.add_argument("--offline", action="store_true", help="Skip live GHCR manifest inspection.")
    parser.add_argument(
        "--no-docker",
        action="store_true",
        help="Inspect GHCR OCI manifests via HTTPS instead of docker.",
    )
    parser.add_argument(
        "--check-github",
        action="store_true",
        help="Query pinned and newer unpinned publish.yml runs and release tags via gh api (read-only).",
    )
    parser.add_argument("--repo", default=None, help="GitHub repository slug (owner/name).")
    parser.add_argument("--output", type=Path, default=None, help="Write JSON report to this path.")
    parser.add_argument(
        "--retries",
        type=positive_int,
        default=3,
        help="Max attempts for manifest inspection (default: 3).",
    )
    parser.add_argument(
        "--require-platforms",
        default=None,
        help="Comma-separated OCI platforms required in the manifest (e.g. linux/amd64,linux/arm64).",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    required_platforms = parse_required_platforms(args.require_platforms)
    root = args.root.resolve() if args.root else repo_root()

    pins = read_pins(root)
    if args.offline:
        manifest = {"ok": True, "status": "skipped", "available": None, "reason": "offline"}
    elif pins["ok"]:
        use_docker = False if args.no_docker else None
        manifest = inspect_manifest(
            pins["reference"],
            args.retries,
            use_docker=use_docker,
            required_platforms=required_platforms,
        )
    else:
        manifest = {"ok": False, "status": "skipped", "available": False, "reason": "pins invalid"}

    if args.check_github:
        repo = detect_repo(root, args.repo)
        github = check_github_release(repo, pins.get("version", ""), pins.get("kit_version", ""))
    else:
        github = {"ok": True, "status": "skipped", "reason": "--check-github not enabled"}

    overall_ok = bool(pins["ok"] and manifest["ok"] and github["ok"])
    report = {
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "ok": overall_ok,
        "pins": pins,
        "manifest": manifest,
        "github": github,
    }

    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8", newline="\n")

    append_step_summary(report)

    if overall_ok:
        manifest_desc = (
            "offline"
            if manifest["status"] == "skipped"
            else f"{manifest.get('media_type')} ({','.join(manifest.get('platforms') or [])})"
        )
        run = github.get("pinned_publish_run") or {}
        gh_warnings = github.get("warnings") or []
        if github["status"] == "skipped":
            gh_desc = "github=skipped"
        elif github["status"] == "degraded":
            for warn in gh_warnings:
                print(f"release-health WARNING: {warn}", file=sys.stderr)
            if run:
                gh_desc = (
                    f"publish={run.get('conclusion')} ({run.get('head_branch')}); "
                    f"warnings={len(gh_warnings)}"
                )
            elif any("rate-limited" in warn for warn in gh_warnings):
                gh_desc = "github=degraded (HTTP 403 rate-limited)"
            else:
                gh_desc = f"github=degraded (warnings={len(gh_warnings)})"
        else:
            gh_desc = f"publish={run.get('conclusion')} ({run.get('head_branch')})"
        kit_ver = pins.get("kit_version") or pins["version"]
        ver_label = f"v{kit_ver}" if kit_ver == pins["version"] else f"v{kit_ver} (image v{pins['version']})"
        print(
            f"release-health OK: kit {ver_label} pinned to {pins['reference']} "
            f"[manifest={manifest_desc}; {gh_desc}]"
        )
        return 0

    for warn in github.get("warnings") or []:
        print(f"release-health WARNING: {warn}", file=sys.stderr)
    failures = []
    failures.extend(pins.get("errors") or [])
    if manifest["status"] == "failed":
        failures.append(f"manifest: {manifest.get('error')}")
    if github["status"] == "failed":
        failures.extend(f"github: {err}" for err in (github.get("errors") or []))
    for err in failures:
        print(f"release-health FAILED: {err}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as error:
        print(f"check-release-health: {error}", file=sys.stderr)
        sys.exit(1)
