"""Create, deduplicate, or auto-close GitHub alert issues from health-monitor results."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from _git_checks import git_stdout, repo_root


FINGERPRINT_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{1,63}$")
BACKTICK_RUN_RE = re.compile(r"`+")
GH_REMOTE_RE = re.compile(r"github\.com[:/]([^/\s]+/[^/\s.]+?)(?:\.git)?$")
MAX_DETAILS_CHARS = 3500
RUNBOOK_PATH = "docs/runbooks/image-release-recovery.md"
DEFAULT_ALERT_AUTHORS = ("github-actions[bot]",)

REDACTION_PATTERNS = (
    (
        re.compile(
            r"""([A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD))=([^\s"']+|"[^"]*"|'[^']*')""",
            re.I,
        ),
        r"\1=[REDACTED]",
    ),
    (
        re.compile(r"""(Authorization:\s*Bearer\s+)[^\s"']+""", re.I),
        r"\1[REDACTED]",
    ),
    (
        re.compile(r"""(x-access-token:)[^\s@"']+"""),
        r"\1[REDACTED]",
    ),
    (
        re.compile(r"\b(?:ghp|gho|ghs|ghu|ghr|github_pat)_[A-Za-z0-9_]+"),
        "[REDACTED]",
    ),
)


def redact_text(text):
    cleaned = text
    for pattern, repl in REDACTION_PATTERNS:
        cleaned = pattern.sub(repl, cleaned)
    return cleaned


def detect_repo(explicit):
    if explicit:
        return explicit
    env_repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    if env_repo:
        return env_repo
    try:
        root = repo_root()
        remote = git_stdout(["remote", "get-url", "origin"], cwd=root).decode("utf-8", errors="replace").strip()
    except RuntimeError:
        return ""
    match = GH_REMOTE_RE.search(remote)
    return match.group(1) if match else ""


def labels_for_component(component):
    area = "area: ci" if component == "kit" else "area: image"
    return ["type: bug", "P1", area]


def marker_for(fingerprint):
    return f"<!-- rdc-alert-fingerprint:{fingerprint} -->"


def read_details(details_file):
    if not details_file or not details_file.is_file():
        return ""
    raw = details_file.read_text(encoding="utf-8", errors="replace").strip()
    if len(raw) > MAX_DETAILS_CHARS:
        raw = "...(truncated)...\n" + raw[-MAX_DETAILS_CHARS:]
    return redact_text(raw)


def gh_api(method, endpoint, payload=None):
    cmd = ["gh", "api", "-X", method, endpoint]
    input_text = None
    if payload is not None:
        cmd.extend(["--input", "-"])
        input_text = json.dumps(payload)
    proc = subprocess.run(
        cmd,
        input=input_text,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}"
        raise RuntimeError(f"gh api {method} {endpoint} failed: {detail}")
    return json.loads(proc.stdout) if proc.stdout.strip() else {}


def markdown_code_fence(text):
    runs = BACKTICK_RUN_RE.findall(text or "")
    longest = max((len(run) for run in runs), default=0)
    return "`" * max(3, longest + 1)


def default_allowed_authors(repo=""):
    authors = list(DEFAULT_ALERT_AUTHORS)
    owner = (repo.split("/", 1)[0] if "/" in (repo or "") else "").strip()
    if owner and owner.lower() not in {a.lower() for a in authors}:
        authors.append(owner)
    return tuple(authors)


def find_existing_issue(issues, marker, allowed_authors=DEFAULT_ALERT_AUTHORS):
    allowed = {a.strip().lower() for a in (allowed_authors or ()) if a and a.strip()}
    for item in issues:
        if not isinstance(item, dict) or "pull_request" in item:
            continue
        if item.get("state", "open") != "open":
            continue
        if allowed:
            user = item.get("user")
            login = (user.get("login") if isinstance(user, dict) else "") or ""
            if login.strip().lower() not in allowed:
                continue
        if marker in (item.get("body") or ""):
            return item
    return None


def find_open_issue_via_api(repo, marker, per_page=100, max_pages=100, allowed_authors=None):
    authors = default_allowed_authors(repo) if allowed_authors is None else allowed_authors
    for page in range(1, max_pages + 1):
        batch = gh_api("GET", f"repos/{repo}/issues?state=open&per_page={per_page}&page={page}")
        if not isinstance(batch, list):
            raise RuntimeError(
                f"expected JSON array from repos/{repo}/issues page {page}, got {type(batch).__name__}"
            )
        match = find_existing_issue(batch, marker, allowed_authors=authors)
        if match is not None:
            return match
        if len(batch) < per_page:
            return None
    return None


def build_failure_body(args, summary, details, marker, now_utc):
    lines = [
        marker,
        "",
        f"Automated health monitor detected a **{args.component}** failure.",
        "",
        f"- **Timestamp (UTC):** `{now_utc}`",
        f"- **Component:** `{args.component}`",
        f"- **Fingerprint:** `{args.fingerprint}`",
    ]
    if args.commit:
        lines.append(f"- **Commit:** `{args.commit}`")
    if args.run_url:
        lines.append(f"- **Workflow run:** {args.run_url}")
    lines.extend(
        [
            f"- **Summary:** {summary}",
            f"- **Recovery runbook:** `{RUNBOOK_PATH}`",
        ]
    )
    if details:
        fence = markdown_code_fence(details)
        lines.extend(["", "### Failure Excerpt", "", f"{fence}text", details, fence])
    return "\n".join(lines) + "\n"


def build_repeat_comment(args, summary, details, now_utc):
    lines = [
        f"Health monitor failure still active for `{args.component}` (`{args.fingerprint}`).",
        "",
        f"- **Timestamp (UTC):** `{now_utc}`",
    ]
    if args.commit:
        lines.append(f"- **Commit:** `{args.commit}`")
    if args.run_url:
        lines.append(f"- **Workflow run:** {args.run_url}")
    lines.append(f"- **Summary:** {summary}")
    if details:
        fence = markdown_code_fence(details)
        lines.extend(["", f"{fence}text", details, fence])
    return "\n".join(lines) + "\n"


def build_recovery_comment(args, summary, now_utc):
    lines = [
        f"Health monitor recovered for `{args.component}` (`{args.fingerprint}`). Closing alert issue.",
        "",
        f"- **Timestamp (UTC):** `{now_utc}`",
    ]
    if args.commit:
        lines.append(f"- **Commit:** `{args.commit}`")
    if args.run_url:
        lines.append(f"- **Workflow run:** {args.run_url}")
    lines.append(f"- **Summary:** {summary}")
    return "\n".join(lines) + "\n"


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Manage deduplicated GitHub alert issues for health monitor runs.",
    )
    parser.add_argument("--status", choices=("failed", "passed"), required=True)
    parser.add_argument("--component", choices=("kit", "image", "release"), required=True)
    parser.add_argument("--fingerprint", required=True, help="Stable alert fingerprint slug.")
    parser.add_argument("--summary", required=True, help="Short status summary text.")
    parser.add_argument("--run-url", default="", help="GitHub Actions workflow run URL.")
    parser.add_argument("--commit", default="", help="Git commit SHA.")
    parser.add_argument("--details-file", type=Path, default=None, help="Optional log excerpt file.")
    parser.add_argument("--repo", default="", help="GitHub repository slug (owner/name).")
    parser.add_argument(
        "--existing-issues-file",
        type=Path,
        default=None,
        help="Optional JSON list of open issues for offline dry-run testing.",
    )
    parser.add_argument(
        "--allowed-author",
        action="append",
        dest="allowed_authors",
        default=None,
        help="GitHub login allowed to own matching alert issues (repeatable; defaults to github-actions[bot] and repo owner).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print planned action as JSON without calling GitHub APIs.",
    )
    args = parser.parse_args(argv)
    if not FINGERPRINT_RE.match(args.fingerprint):
        parser.error("fingerprint must match ^[a-z0-9][a-z0-9._-]{1,63}$")
    return args


def main(argv=None):
    args = parse_args(argv)
    now_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    summary = redact_text(args.summary.strip())
    details = read_details(args.details_file)
    marker = marker_for(args.fingerprint)
    labels = labels_for_component(args.component)

    if args.existing_issues_file:
        issues = json.loads(args.existing_issues_file.read_text(encoding="utf-8"))
        repo = args.repo or os.environ.get("GITHUB_REPOSITORY", "local/dry-run")
        authors = tuple(args.allowed_authors) if args.allowed_authors else default_allowed_authors(repo)
        existing = find_existing_issue(issues, marker, allowed_authors=authors)
    elif args.dry_run:
        repo = args.repo or os.environ.get("GITHUB_REPOSITORY", "local/dry-run")
        existing = None
    else:
        repo = detect_repo(args.repo)
        if not repo:
            raise RuntimeError("could not determine GitHub repository")
        authors = tuple(args.allowed_authors) if args.allowed_authors else default_allowed_authors(repo)
        existing = find_open_issue_via_api(repo, marker, allowed_authors=authors)

    if args.status == "failed" and existing is None:
        title = f"[health-monitor] {args.component}: {summary[:100]}"
        body = build_failure_body(args, summary, details, marker, now_utc)
        plan = {
            "action": "create",
            "repository": repo,
            "fingerprint": args.fingerprint,
            "title": title,
            "labels": labels,
            "body": body,
        }
        if not args.dry_run:
            created = gh_api(
                "POST",
                f"repos/{repo}/issues",
                {"title": title, "body": body, "labels": labels},
            )
            plan["issue_number"] = created.get("number")
            plan["issue_url"] = created.get("html_url")
    elif args.status == "failed":
        number = existing["number"]
        body = build_repeat_comment(args, summary, details, now_utc)
        plan = {
            "action": "comment_existing",
            "repository": repo,
            "fingerprint": args.fingerprint,
            "issue_number": number,
            "body": body,
        }
        if not args.dry_run:
            gh_api("POST", f"repos/{repo}/issues/{number}/comments", {"body": body})
    elif existing is not None:
        number = existing["number"]
        body = build_recovery_comment(args, summary, now_utc)
        plan = {
            "action": "close_recovered",
            "repository": repo,
            "fingerprint": args.fingerprint,
            "issue_number": number,
            "body": body,
        }
        if not args.dry_run:
            gh_api("POST", f"repos/{repo}/issues/{number}/comments", {"body": body})
            gh_api(
                "PATCH",
                f"repos/{repo}/issues/{number}",
                {"state": "closed", "state_reason": "completed"},
            )
    else:
        plan = {
            "action": "noop",
            "repository": repo,
            "fingerprint": args.fingerprint,
            "reason": "status passed with no open alert issue",
        }

    output_plan = plan if args.dry_run else {k: v for k, v in plan.items() if k != "body"}
    sys.stdout.write(json.dumps(output_plan, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired, json.JSONDecodeError) as error:
        print(f"manage-alert-issue: {error}", file=sys.stderr)
        sys.exit(1)
