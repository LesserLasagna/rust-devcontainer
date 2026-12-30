# Recover from a bad image release

Pause rollout and leave all existing tags and digests in place. The
[`publish` workflow](../../.github/workflows/publish.yml) builds native
multi-arch (`linux/amd64`, `linux/arm64`) OCI images for `image-vX.Y.Z` with
BuildKit SLSA provenance v1 and SPDX SBOM attestations, then merges them into
a single multi-arch OCI index via `docker buildx imagetools create`. The
separate `vX.Y.Z` Copier tag pins that index by digest. A failed workflow is
not proof that nothing was published: each platform image pushes by digest
before the merge job and job summary run.

## Live release observability and automated alerts

Run `python3 scripts/check-release-health.py` (add `--no-docker` to inspect
GHCR manifests over HTTPS without Docker, `--require-platforms linux/amd64,linux/arm64`
to enforce multi-arch coverage, `--check-github` when `gh` is authenticated, or
`--offline` without registry access). The check fails (non-zero exit) only on
pinned-release issues: `template/.kit-image-digest` and
`template/.devcontainer/compose.yaml.jinja` agreement, live GHCR OCI manifest
and required platform resolution, a successful `publish.yml` run for the pinned
`image-v<version>` tag, and existence of the pinned release tags
(`v<kit_version>`, `image-v<version>`).

With `--check-github`, when the pinned `publish.yml` query succeeds, the script
also fetches the 20 most recent `publish.yml` runs, filters to strict
`image-vX.Y.Z` tags SemVer-newer than the pinned `image-v<version>` (ignoring
prerelease or build-metadata tags, which `publish.yml` rejects), and inspects
the newest run for the highest such version. If that run completed without
succeeding (`failure`, `timed_out`, `cancelled`, `startup_failure`, and so on),
it records a non-failing warning in JSON, stderr, and `GITHUB_STEP_SUMMARY`
(`Unpinned publish runs`) while keeping exit code `0` when the pinned release
is healthy. When `--output <path>` is passed, the `github` object in the JSON
report exposes:

- `github.pinned_publish_run`: selected `publish.yml` run for the pinned
  `image-v<version>` tag (determines pass/fail `github.errors`).
- `github.latest_unpinned_publish_run`: newest `publish.yml` run for the
  highest SemVer-newer unpinned `image-vX.Y.Z` tag found among the 20 most
  recent runs (populated for failed, successful, and in-progress runs alike, so
  presence alone does not indicate failure); `null` when no such run appears in
  that window, when the pinned-tag runs query failed (skipping the advisory
  check), or when the unpinned runs query itself errored.
- `github.warnings`: non-failing warnings (such as a failed newer unpinned
  `publish.yml` run or GitHub HTTP 403 rate-limiting; sets `github.status` to
  `"degraded"` while keeping `github.ok` as `true` and exit code `0`).
- `github.errors`: pinned-release failures (sets `github.status` to `"failed"`,
  `github.ok` to `false`, and exit code `1`).

To verify attached BuildKit SLSA provenance and SPDX SBOM OCI attestations
without Docker, run `scripts/verify-image-attestation --verify --require-sbom`
(see [docs/supply-chain.md](../supply-chain.md)).

The weekly [scheduled health monitor](../../.github/workflows/health-monitor.yml)
(`workflow_dispatch` also supported) runs both kit checks and image/release
observability with `--require-platforms linux/amd64,linux/arm64 --check-github`,
opening or updating a deduplicated GitHub Issue on pinned-release failure and
automatically closing it once checks recover.

## Determine what shipped

Check the publish run, the registry manifest, and whether a Copier tag points
to the suspect digest. An auth or network error is not evidence that the
manifest is missing.

| Situation | Maintainer action | Consumer action |
| --- | --- | --- |
| Build failed and no image was published | Leave kit pins alone. Diagnose and verify the fix before the next release. Use a fresh version for the replacement. | Stay on the current trusted kit. |
| A bad image exists but no kit tag pins it | Stop the release before distributing a kit tag. Leave the known-good pair in place. If pin changes are already on `main`, correct them through review. Use a fresh version for the replacement. | Existing pinned projects need no change. Remove any manual use of the suspect image and return to the trusted pair. |
| A bad kit tag was distributed | Tell affected projects the bad kit tag and image digest and which known-good pair to use. Roll back any affected rollout ring with `scripts/promote-channel --rollback <channel> --apply`. Correct the source for a fresh image version and matching kit tag. | Stop using containers from the affected revision. Restore the previous complete kit update or use a fresh project rendered from the trusted tag. |

Use the normal [maintainer release workflow](../../README.md#releasing-the-kit-maintainer)
for a reviewed replacement. [`scripts/release`](../../scripts/release) writes
both template pins atomically and runs `tests/run.sh core distribution` against
the exact replacement digest before the kit tag is distributed. For a
template-only release that intentionally retains an earlier verified image
digest, pass `--kit-version <kit-version>` so `template/.kit-image-digest`
keeps `version=<image-version>` alongside `kit_version=<kit-version>`. Do not
move a tag or substitute an old digest under a new image `version`: the image
carries the `version` that built it.

## Find the last known-good pair

Start with a previously working consumer revision or a verified prior
`vX.Y.Z` kit tag. Set `kit_tag` to that tag in a trusted kit checkout and
inspect both pins without switching the working tree:

```sh
git rev-parse "${kit_tag}^{commit}"
git show "${kit_tag}:template/.kit-image-digest"
git show "${kit_tag}:template/.devcontainer/compose.yaml.jinja"
```

In `template/.kit-image-digest`, `version=` records the OCI image build version
(matching `/etc/rust-devcontainer/version` inside the container) while
`kit_version=` records the Copier kit release tag without `v` (defaulting to
`version=` when they are equal). The default Compose image must match the
`image` and `digest` fields. Confirm the digest against the earlier successful
image publish run and the registry. Set `image_ref` to the complete
`ghcr.io/…/rust-devcontainer@sha256:…` reference and inspect it via
`scripts/verify-image-attestation --verify --require-sbom --image "$image_ref"`
(no Docker required; see [docs/supply-chain.md](../supply-chain.md)) or
`docker buildx imagetools inspect "$image_ref"`. Use the digest, not the
mutable registry tag. If that digest is unavailable or its provenance/SBOM
cannot be confirmed, choose another reviewed pair or wait for a corrected
release.

## Roll back template pins and rollout channels on the kit repository

If suspect pins were already committed on `main` and need to be reverted to a
verified prior pair (`version`, `digest`), use [`scripts/rollback-pin`](../../scripts/rollback-pin).
Dry-run first (default) to inspect the planned change and confirm the remote
manifest exists, then apply and run the Copier render smoke test:

```sh
scripts/rollback-pin 1.0.0 sha256:<known-good-digest>
scripts/rollback-pin 1.0.0 sha256:<known-good-digest> --apply
# Preserve a distinct kit_version for a template-only release or replacement tag:
scripts/rollback-pin 1.0.0 sha256:<known-good-digest> --kit-version 1.0.1 --apply
tests/render.sh
```

Pass `--kit-version <kit-version>` when rolling back a template-only release or
cutting a new kit tag (`v<kit_version>`) over an earlier verified image
`version` (it defaults to the image `version` when omitted). Add `--offline`
when validating in an air-gapped environment without registry access, or
`--image ghcr.io/<owner>/rust-devcontainer` if the repository name changed.

If a progressive rollout ring (`canary`, `beta`, or `stable` in
`config/rollout-channels.json`) already points at the bad kit tag, revert it to
its recorded `previous_ref` with [`scripts/promote-channel`](../../scripts/promote-channel)
(dry-run first, then `--apply`):

```sh
scripts/promote-channel --rollback canary
scripts/promote-channel --rollback canary --apply
```

Commit the updated pins and channel state through a pull request rather than
pushing directly to `main`.

## Smoke-test in a temporary project

Use a fresh fixture when validating an older pair, when an affected project
has local customizations, or before recommending recovery to other users.
On the host, from the kit root with the verified `kit_tag` set, render the matching
sample in a separate checkout:

```sh
(
  set -eu
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/rdc-recovery.XXXXXX")
  git clone --no-local --branch "$kit_tag" . "$scratch/kit"
  cp -R "$scratch/kit/tests/sample-crate" "$scratch/sample"
  printf '\n' >> "$scratch/sample/Cargo.toml"
  cat "$scratch/kit/template/Cargo.lints.toml" >> "$scratch/sample/Cargo.toml"
  "$scratch/kit/scripts/install-into" --vcs-ref "$kit_tag" \
    --name "$(basename "$scratch")" "$scratch/sample"
  cd "$scratch/sample"
  unset RDC_IMAGE
  KIT_DRIFT=strict scripts/in-container --no-fetch env PREFLIGHT_NO_FETCH=1 just preflight
)
```

This sample has no external crate dependencies. Expect `preflight: ready`
and no `DRIFT`: the rendered Compose digest, `.kit-image-digest`,
`.copier-answers.yml`, and running image version must agree. If the problem
was feature-specific, also exercise the affected behavior in the fixture
before recommending the pair. When done, remove only this fixture and its
own Compose volumes.

## Restore a consumer project

Use a clean recovery branch and keep unrelated project changes. Revert the
kit-only update if it was isolated; if it was mixed with other changes,
review and restore the affected kit files from the last working project
revision without reverting unrelated edits. Restore the Copier answers and
both pins together, not one field by hand. If a clean restoration is not
possible, use the temporary project until the replacement is available.

Remove `RDC_IMAGE` overrides, including any in local Compose environment
files. Recreate or reopen the project's containers, then run from the
restored project:

```sh
KIT_DRIFT=strict scripts/in-container just preflight &&
  scripts/in-container just gate
```

Recovery is confirmed when strict preflight is ready, the gate reports
`PASSED, every step ran`, and the original symptom is gone. A gate marked
`INCOMPLETE` is not green. To move forward to a corrected release, follow
the [normal Copier update procedure](../../README.md#quick-start-a-project)
on a clean tree and confirm the new pins again.
