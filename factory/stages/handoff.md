# Stage: Handoff

Deliver the approved branch cleanly onto `main` and close out board state.

## Procedure
1. Push the feature branch and open a ready pull request (`board.prDefaultState: ready`)
   targeting `main` with a clear summary, verification evidence, and `Closes #<issue>`,
   moving the linked work item to **In Review** on GitHub Project #5.
2. When the item enters **In Review** (PR open), if available in the current
   environment, launch **Claude Opus** to run `/lean-review` on the pull
   request with the explicit instruction to post its review comments directly
   on the GitHub pull request (for example, inline or summary review comments
   via `gh pr review` or GitHub PR comments). If Claude Opus or `/lean-review`
   is unavailable, note the unavailability in the handoff record and continue
   with the required automated checks without blocking.
3. Wait for all GitHub checks to pass on the final PR head:
   - `PR checks` (`ShellCheck and maintainer guide`, `Copier render smoke`,
     `GitHub workflow lint`, `Dockerfile lint`, `Image LSP unit tests`)
   - `Automated PR review`
   - `CodeQL` (`Analyze (actions)`, `Analyze (python)`, `CodeQL`)
4. Address any valid review findings (including findings posted on the PR by the
   Claude Opus `/lean-review` pass or human reviewers; Factory PR Auto-fix also
   routes new review comments back to the PR-owning agent), resolve addressed
   review threads, and run `scripts/check-pr-comments --pr <number>` to verify
   0 unresolved active review threads and 0 `CHANGES_REQUESTED` reviews remain.
   Re-verify affected checks and squash-merge only once
   `gates.verification_and_review` returns `approved`.
5. Confirm the linked issue closed, delete the merged feature branch, verify
   `scripts/audit-labels --all-open` passes, and move board state to `stage:done`.
