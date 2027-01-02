# Review the project board

How a maintainer reviews the pull requests behind the **In Review** column of
user project #5 of `LesserLasagna`, and turns verified findings into issues.
It extends step 3 of the
[pull request flow](../../CONTRIBUTING.md#pull-requests-and-review-flow) and
does not replace it: CI, `./scripts/check-pr-comments --pr <number>`, and the
squash-merge policy there still apply. The reviewer fleet is an operator
practice, not tooling shipped here. Agents produce leads; you verify; every
outward action (comment, push, issue, advisory) needs the maintainer's go.

## Collect the pull requests

Preconditions: `git remote -v` shows `origin` is this repository and
`gh auth status` shows the `project` and `read:org` scopes.

1. List items:
   `gh project item-list 5 --owner LesserLasagna --limit 500 --format json`.
   The default limit is 30 and a truncated list drops items silently; compare
   `.totalCount` with `.items | length`. Filter null-safe, for example
   `select((.status // "") == "In Review")`, because some items lack `status`
   or `content`.
2. Items are usually issues, though a board card can also be a pull request
   or a draft item. If `.content.type == "PullRequest"`, use
   `.content.number` directly; report or skip draft items (which have no
   `.content.number`). For issues, map each to its pull request by the item's
   `linked pull requests` field, then
   `gh pr list --state open --limit 500 --json number,title,body,closingIssuesReferences`,
   then `Closes #N` in PR bodies (formatted forms such as `**(Closes #N)**`
   are not parsed by GitHub, so grep the body). Report items with no pull
   request instead of guessing.
3. Refresh `origin/main`, fetch each head without checking it out (the leading
   `+` allows refetching after a force-push), and record the exact fetched
   SHA:

   ```sh
   git fetch origin main
   git fetch origin +pull/<N>/head:refs/remotes/pr/<N>
   git rev-parse refs/remotes/pr/<N>
   git diff "$(git merge-base origin/main refs/remotes/pr/<N>)"..refs/remotes/pr/<N> > <scratch>/pr-<N>.diff
   ```

   Save diffs outside the repository. Use the fetched ref, not `gh pr diff`.
4. Measure with `gh pr view <N> --json changedFiles,additions,deletions`. Above
   about 800 diff lines or 10 files, split by file subset:
   - `template/` (scripts, `.devcontainer` firewall, rendered workflows)
   - `image/` (`Dockerfile`, `install-tools.sh`, `tools.lock`, `image/rust-lsp/` Go)
   - `scripts/`, `.github/`, `tests/` (maintainer tooling and CI)

## Review

1. Run read-only lenses, at most about six per PR: breadth (one per subset),
   depth, adversarial, tests, and security when the PR touches a trust
   boundary (firewall, sandbox services, `tools.lock`, attestation, analytics).
   Give each the diff path, the ref, the head SHA, [AGENTS.md](../../AGENTS.md),
   and [CODING_STANDARDS.md](../../CODING_STANDARDS.md). If `/lean-review` is available, it covers
   this step; if not, say so, as CONTRIBUTING allows.
2. Verify top findings yourself with `git show refs/remotes/pr/<N>:<path>`.
   Mark CONFIRMED only after re-reading the code and the failure scenario,
   otherwise PLAUSIBLE; drop findings with no concrete failure scenario. Dedupe
   findings several lenses found, and read the code when lenses contradict.
3. PRs here can merge while you review. Before reporting, re-check
   `gh pr view <N> --json state,headRefOid`. If the head moved, list the
   unreviewed commits or refetch. If the PR merged, re-verify each finding
   against `origin/main` (`git fetch origin`, then `git show origin/main:<path>`)
   and say which findings still apply.
4. Report: Recommendation, Summary (reviewed SHA and closed issues per PR),
   Findings, Review fleet, Not covered.

## Security-class findings

Everything in scope of
[SECURITY.md](../../SECURITY.md#reporting-a-vulnerability) (sandbox or
isolation escapes in `gate`, `fetch`, `rust-lsp`, or `dev`, firewall
bypasses, digest, `scripts/kit-drift`, checksum, or attestation verification
flaws, secret or PII leakage, and high-severity vulnerabilities in pinned
images or bundled tools) goes through a
[private advisory](https://github.com/LesserLasagna/rust-devcontainer/security/advisories/new)
and never as public issues, PR comments, or patches pushed to a public branch.
Describe the weakness and the fix; give no working payloads.

## Protected files

`.github/workflows/publish.yml`, `.factory/readiness-report.json`,
`.factory/hooks/protect-critical-files.sh`, `.factory/settings.json`, and
`image-v*` release tags need explicit maintainer sign-off (see
[CONTRIBUTING.md](../../CONTRIBUTING.md#pin-parity-and-protected-files)).
Flag any PR that touches them and do not draft or push fixes there unasked.

## Fixes and comments (only on request)

Draft fixes as unified diffs, text only, after re-verifying each finding. Post
one comment per PR with findings by severity, patches marked unverified, and a
"Checked and dropped" list, passed with `--body-file`. English, no AI
attribution. Do not push to the PR branch unasked.

## File issues from verified findings

File one issue per root cause (not per lens), only for verified,
non-security findings, and link the PR. State when an issue depends on an
unmerged PR. Use the
[issue templates](../../.github/ISSUE_TEMPLATE/) or:

```sh
gh issue create --repo LesserLasagna/rust-devcontainer \
  --title "<conventional-commit style title>" \
  --label "P2" --label "type: bug" --label "area: ci" \
  --body-file <scratch>/issue.md
python3 scripts/audit-labels --issue <number>
```

- Labels come from [`.github/labels.tsv`](../../.github/labels.tsv): one
  priority (`P0` to `P3`, or `needs-triage`), one `type: ...`, and an
  `area: image|template|firewall|lsp|ci|docs|factory` label. Never create
  labels in the web UI.
- `label-audit.yml` auto-drops a stale `needs-triage` once an issue carries
  exactly one `P0` to `P3` label. For immediate cleanup on an issue whose
  label audit has not re-run yet, use
  `python3 scripts/audit-labels --issue <number> --fix-triage-conflicts`.
- Do not add `feature-pipeline`; that dispatches the factory.
- If the issue is missing from the board, preview with
  `scripts/sync-project-board --issue <number>` (dry run; `--apply` writes).
