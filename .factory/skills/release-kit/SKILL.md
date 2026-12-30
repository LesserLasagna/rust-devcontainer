---
name: release-kit
description: Cut and verify template-only releases, check release health against GHCR and GitHub tags, or roll back template pins in rust-devcontainer.
---

# Release Kit

Use this skill for maintainer release operations on `rust-devcontainer` without triggering unintended OCI image builds.

## 1. Cut a Template-Only Release

When `template/` or `copier.yml` changed and the existing OCI image (`version` + digest in `template/.kit-image-digest`) remains valid:

1. Start from a clean branch off `origin/main` and confirm the pinned GHCR image digest in `template/.kit-image-digest`.
2. Update `kit_version` without changing the image digest (by default `scripts/release` runs `tests/run.sh core distribution` against the pinned image; pass `--no-test` here only when running the verification commands in step 4 separately):
   ```sh
   ./scripts/release <image-version> <sha256:digest> --kit-version <new-kit-version> --no-test
   ```
3. Verify the diff touches only `template/.kit-image-digest` (`kit_version=`) and run `python3 scripts/generate-docs.py --check`.
4. Run validation against the pinned GHCR image (`core distribution` matches `scripts/release`'s default release gate; run `all` for full coverage across all five self-test stages):
   ```sh
   ./scripts/run-pr-checks.sh
   RDC_IMAGE=ghcr.io/<owner>/rust-devcontainer@<sha256:digest> ./tests/run.sh core distribution
   # Or run every stage (core, lsp, firewall, distribution, lint):
   RDC_IMAGE=ghcr.io/<owner>/rust-devcontainer@<sha256:digest> ./tests/run.sh all
   ```
5. Merge the release PR into `main`, then create and push **only** the annotated kit tag `v<new-kit-version>` on the merge commit (never push an `image-v*` tag for a template-only release).
6. Publish the GitHub Release (`gh release create v<new-kit-version> --generate-notes --notes-start-tag v<prev-kit-version>`).
7. Promote the new kit tag across progressive rollout channels (`canary` -> `beta` -> `stable`) in `config/rollout-channels.json` (dry-run first, then `--apply` via PR; strictly enforces ring order `canary` -> `beta` -> `stable` plus Git tag existence and upstream soak windows, where `--skip-tag-check` overrides only tag lookup and `--force` overrides only the soak window):
   ```sh
   ./scripts/promote-channel canary v<new-kit-version>
   ./scripts/promote-channel canary v<new-kit-version> --apply
   ```
   Use `./scripts/promote-channel --rollback <canary|beta|stable> [--apply]` to revert a ring to its `previous_ref`.

## 2. Verify Live Release Health and OCI Attestations

After tagging and publishing, confirm tag, pin, multi-arch manifest, and BuildKit attestation health (no Docker daemon required with `--no-docker`):

```sh
python3 scripts/check-release-health.py --no-docker --require-platforms linux/amd64,linux/arm64 --check-github
./scripts/verify-image-attestation --verify --require-sbom
```

Pass `--offline` to `check-release-health.py` when validating without registry access.

## 3. Roll Back Template Pins

If a released pin must be reverted, inspect with dry-run first and then apply:

```sh
./scripts/rollback-pin <image-version> <sha256:known-good-digest> --kit-version <kit-version>
./scripts/rollback-pin <image-version> <sha256:known-good-digest> --kit-version <kit-version> --apply
./tests/render.sh
```

Commit the rollback via a pull request and follow `docs/runbooks/image-release-recovery.md` for downstream communication and channel rollback (`./scripts/promote-channel --rollback <channel> --apply`).
