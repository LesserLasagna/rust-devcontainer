# Stage: Handoff

Deliver the approved branch cleanly onto `main` and close out board state.

## Procedure
1. Push the feature branch and open a ready pull request (`board.prDefaultState: ready`)
   targeting `main` with a clear summary, verification evidence, and `Closes #<issue>`.
2. Wait for all GitHub checks to pass on the final PR head:
   - `PR checks` (`ShellCheck and maintainer guide`, `Copier render smoke`,
     `GitHub workflow lint`, `Dockerfile lint`, `Image LSP unit tests`)
   - `Automated PR review`
   - `CodeQL` (`Analyze (actions)`, `Analyze (python)`, `CodeQL`)
3. Address any valid review findings, re-verify affected checks, and squash-merge
   only once `gates.verification_and_review` returns `approved`.
4. Confirm the linked issue closed, delete the merged feature branch, verify
   `scripts/audit-labels --all-open` passes, and move board state to `stage:done`.
