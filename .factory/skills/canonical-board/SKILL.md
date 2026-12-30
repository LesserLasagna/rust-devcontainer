---
name: canonical-board
description: Provision and synchronize the canonical GitHub Project v2 engineering board (All Issues, Kanban, Roadmap views; Status/Priority/Issue Type/Area/Start Date/Target Date fields; sync-project-board workflow with PROJECT_TOKEN).
---

# Canonical GitHub Project v2 Board

Use this skill to replicate the canonical `rust-devcontainer` GitHub Project v2 setup
([Project #5](https://github.com/users/LesserLasagna/projects/5/views/3)) on any repository.

## 1. Canonical Schema

### Views

Create or verify these three views in the GitHub Project v2 UI:

| View | Layout | Configuration |
| --- | --- | --- |
| `All Issues` | Table | Columns: `Title`, `Status`, `Priority`, `Issue Type`, `Area`, `Milestone`, `Assignees`, `Labels`, `Start Date`, `Target Date`. |
| `Kanban` | Board | Grouped by `Status` (`Triage`, `Todo`, `In Progress`, `In Review`, `Done`). |
| `Roadmap` | Roadmap | Date fields: `Start Date` and `Target Date`. |

### Fields

| Field | Type | Options / Notes |
| --- | --- | --- |
| `Status` | Single select | `Triage`, `Todo`, `In Progress`, `In Review`, `Done` |
| `Priority` | Single select | `P0`, `P1`, `P2`, `P3` |
| `Issue Type` | Single select | `bug`, `feature`, `chore`, `docs`, `security` |
| `Area` | Single select | Repo-specific areas (default: `image`, `template`, `firewall`, `lsp`, `ci`, `docs`, `factory`; override with `--areas`) |
| `Start Date` | Date | Roadmap start date |
| `Target Date` | Date | Roadmap target/due date |

## 2. Bootstrap a New or Existing Board

Preview the deterministic bootstrap plan first (dry-run is the default and requires no GitHub credentials):

```sh
scripts/bootstrap-project-board \
  --owner <owner> \
  --repo <owner>/<repo> \
  --title "<Repo> Engineering Board" \
  --areas "api,web,infra,docs,ci"
```

Apply the plan to create the project (or pass `--project <number>` to configure an existing board), link it to `--repo`, and create any missing canonical fields:

```sh
scripts/bootstrap-project-board \
  --owner <owner> \
  --repo <owner>/<repo> \
  --title "<Repo> Engineering Board" \
  --areas "api,web,infra,docs,ci" \
  --apply
```

After `--apply`, open the project in GitHub and configure the `All Issues` (Table), `Kanban` (Board), and `Roadmap` (Roadmap using `Start Date` and `Target Date`) views, since GitHub CLI does not yet expose full view-layout creation.

## 3. Configure Automated Sync

1. Create a Personal Access Token with **`project`** and **`read:org`** scopes and store it as repository secret **`PROJECT_TOKEN`**.
   - Both scopes are required: `gh project view --owner` fails with `unknown owner type` if `read:org` is omitted.
2. Copy `scripts/sync-project-board` and `.github/workflows/project-board.yml` into the target repository and update `--owner`, `--project`, and `--repo` in the workflow.
3. Run a dry-run sync, then apply the initial backfill:
   ```sh
   scripts/sync-project-board --owner <owner> --project <number> --repo <owner>/<repo>
   scripts/sync-project-board --owner <owner> --project <number> --repo <owner>/<repo> --apply
   ```

## 4. Label-to-Field Mapping Rules

`scripts/sync-project-board` derives board fields deterministically from repository state:

- **Status**: `CLOSED` -> `Done` (open/reopened issues do not stay `Done` even if `stage:done` remains); linked ready open PR closing the issue or `stage:handoff` -> `In Review`; `stage:spec`, `stage:implement`, `stage:score`, `stage:blocked`, linked draft open PR, or assigned -> `In Progress`; `stage:triage`, `needs-triage`, or missing priority -> `Triage`; otherwise -> `Todo`.
- **Priority**: canonical labels `P0`–`P3`.
- **Issue Type**: label `type: <value>` (matched case-insensitively to `Issue Type` options).
- **Area**: label `area: <value>` (matched case-insensitively to `Area` options).
