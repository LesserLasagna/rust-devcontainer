"""Check kit image pin consistency, live GHCR OCI manifest availability, and GitHub publish health."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import urllib.error
from urllib.parse import quote

from _git_checks import git_stdout, positive_int, repo_root


SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
COMPOSE_IMAGE_RE = re.compile(r"^\s*image:\s*\$\{RDC_IMAGE:-([^}]+)\}\s*$", re.M)
GH_REMOTE_RE = re.compile(r"github\.com[:/]([^/\s]+/[^/\s.]+?)(?:\.git)?$")
HTTP_STATUS_RE = re.compile(r"\bHTTP\s+(\d{3})\b")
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


def inspect_manifest(reference, retries):
    if not reference:
        return {"ok": False, "status": "failed", "available": False, "error": "missing image reference"}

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
                    "error": f"invalid JSON from docker manifest inspect: {exc}",
                }
            return {
                "ok": True,
                "status": "ok",
                "available": True,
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
        "attempts": retries,
        "error": last_err,
    }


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


class GitHubAPIError(RuntimeError):
    """Error raised when a GitHub API lookup fails."""

    def __init__(self, endpoint, detail, status_code=None):
        super().__init__(f"gh api {endpoint} failed: {detail}")
        self.endpoint = endpoint
        self.detail = detail
        self.status_code = status_code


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
    proc = subprocess.run(
        ["gh", "api", endpoint],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}"
        status_code = _extract_http_status(proc.stdout, proc.stderr)
        raise GitHubAPIError(endpoint, detail, status_code=status_code)
    return json.loads(proc.stdout)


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


def check_github_release(repo, image_version, kit_version=None):
    if not repo:
        return {"ok": False, "status": "failed", "errors": ["could not determine GitHub repository"]}

    effective_kit = kit_version or image_version
    errors = []
    publish_info = {}
    try:
        runs_data = gh_api_json(f"repos/{repo}/actions/workflows/publish.yml/runs?per_page=1")
        runs = runs_data.get("workflow_runs") or []
        if not runs:
            errors.append("no publish.yml workflow runs found")
        else:
            latest = runs[0]
            publish_info = {
                "id": latest.get("id"),
                "status": latest.get("status"),
                "conclusion": latest.get("conclusion"),
                "head_branch": latest.get("head_branch"),
                "created_at": latest.get("created_at"),
                "html_url": latest.get("html_url"),
            }
            if latest.get("status") == "completed" and latest.get("conclusion") != "success":
                errors.append(
                    f"latest publish.yml run #{latest.get('id')} concluded with {latest.get('conclusion')!r}"
                )
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
        errors.append(str(exc))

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
            errors.append(str(exc))
            continue
        tags_info[present_key] = present
        if not present:
            errors.append(f"expected {kind} tag {tag_name!r} not found")

    return {
        "ok": len(errors) == 0,
        "status": "ok" if not errors else "failed",
        "repository": repo,
        "latest_publish_run": publish_info,
        "tags": tags_info,
        "errors": errors,
    }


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
        lines.append(f"| GHCR OCI manifest | FAIL | `{manifest.get('error', 'unavailable')}` |")

    if gh["status"] == "skipped":
        lines.append("| GitHub publish & tags | SKIP | `--check-github` not set |")
    elif gh["ok"]:
        run = gh.get("latest_publish_run") or {}
        lines.append(
            f"| GitHub publish & tags | PASS | run `{run.get('head_branch', '-')}` "
            f"(`{run.get('conclusion', '-')}`, `{run.get('created_at', '-')}`) |"
        )
    else:
        lines.append(f"| GitHub publish & tags | FAIL | `{'; '.join(gh.get('errors') or [])}` |")

    with target.open("a", encoding="utf-8", newline="\n") as handle:
        handle.write("\n".join(lines) + "\n")


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Verify release pin consistency, live GHCR manifest, and GitHub publish state.",
    )
    parser.add_argument("--root", type=Path, default=None, help="Repository root directory.")
    parser.add_argument("--offline", action="store_true", help="Skip live GHCR manifest inspection.")
    parser.add_argument(
        "--check-github",
        action="store_true",
        help="Query latest publish.yml run and release tags via gh api (read-only).",
    )
    parser.add_argument("--repo", default=None, help="GitHub repository slug (owner/name).")
    parser.add_argument("--output", type=Path, default=None, help="Write JSON report to this path.")
    parser.add_argument(
        "--retries",
        type=positive_int,
        default=3,
        help="Max attempts for docker manifest inspect (default: 3).",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    root = args.root.resolve() if args.root else repo_root()

    pins = read_pins(root)
    if args.offline:
        manifest = {"ok": True, "status": "skipped", "available": None, "reason": "offline"}
    elif pins["ok"]:
        manifest = inspect_manifest(pins["reference"], args.retries)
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
        gh_desc = (
            "github=skipped"
            if github["status"] == "skipped"
            else f"publish={github['latest_publish_run'].get('conclusion')} ({github['latest_publish_run'].get('head_branch')})"
        )
        kit_ver = pins.get("kit_version") or pins["version"]
        ver_label = f"v{kit_ver}" if kit_ver == pins["version"] else f"v{kit_ver} (image v{pins['version']})"
        print(
            f"release-health OK: kit {ver_label} pinned to {pins['reference']} "
            f"[manifest={manifest_desc}; {gh_desc}]"
        )
        return 0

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
