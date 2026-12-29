# Supply-Chain Security and OCI Attestations

`rust-devcontainer` hardens its container image and template supply chain across
three layers: deterministic digest pinning, verified binary tool downloads, and
verifiable OCI provenance and SBOM attestations.

## 1. Digest Pinning

Mutable tags are never trusted at build time or runtime:

- **Base and linter images:** Every `FROM` line in `image/Dockerfile`,
  `tools/copier/Dockerfile`, `.devcontainer/Dockerfile`, and the opt-in
  firewall `Dockerfile` pins an explicit `sha256` digest. See
  [docs/reference.md](reference.md#pinned-oci-base-and-linter-images) for the
  generated inventory.
- **Consumer image pin:** `scripts/release` writes the published GHCR digest
  into both `template/.kit-image-digest` and
  `template/.devcontainer/compose.yaml.jinja`. Rendered projects verify
  offline during `just preflight` (and strictly in CI with `KIT_DRIFT=strict`)
  via `scripts/kit-drift` that `.kit-image-digest`,
  `.devcontainer/compose.yaml`, `.copier-answers.yml`, and
  `/etc/rust-devcontainer/version` inside the running container all agree.

## 2. Binary Tool Verification (`image/tools.lock`)

Prebuilt release binaries installed into the toolchain image are controlled
from a single lockfile, `image/tools.lock`, and verified at build time by
`image/install-tools.sh`:

- **Seven-day release-age rule:** Maintainers adopt a new upstream tool release
  only after it has been published for at least seven days, reducing exposure
  to compromised or yanked releases.
- **SHA-256 checksum verification:** Every downloaded tarball or binary in
  `image/tools.lock` carries a pinned SHA-256 digest compared against upstream
  GitHub release asset digests (and upstream checksum files when published).
  `image/install-tools.sh` verifies every artifact with `sha256sum --check`
  before unpacking.
- **Locked source builds:** Tools without static musl binaries (such as
  `cargo-mutants`) are compiled from source with `cargo install --locked` at
  the exact version recorded in `image/tools.lock`.

## 3. BuildKit Provenance and SBOM Attestations

Published OCI images on `ghcr.io/<owner>/rust-devcontainer` use OCI image
indexes (`application/vnd.oci.image.index.v1+json`) that carry BuildKit
attestation manifests alongside platform image manifests:

- **Provenance (`--provenance=mode=max`):** `.github/workflows/publish.yml`
  builds with `--provenance=mode=max`, attaching an in-toto SLSA provenance
  predicate (`https://slsa.dev/provenance/v1`) describing build inputs,
  Dockerfile, build arguments, and resolved base-image digests.
- **SBOM (`--sbom=true`, SPDX / CycloneDX):** BuildKit SBOM attestations attach
  an in-toto SPDX (`https://spdx.dev/Document`) or CycloneDX
  (`https://cyclonedx.org/bom`) software bill of materials inside an OCI
  attestation manifest descriptor annotated with
  `vnd.docker.reference.type=attestation-manifest`. Enabling `--sbom=true` in
  `.github/workflows/publish.yml` is tracked for `v0.5.0` (#92).

## 4. Consumer Verification (`scripts/verify-image-attestation`)

Use `scripts/verify-image-attestation` to inspect the pinned image reference
and verify attached OCI attestations. It requires only Python 3 (no Docker
daemon needed for Registry v2 HTTP inspection).

### Dry-run (default, offline)

Resolves the pinned image from `.kit-image-digest` (or
`template/.kit-image-digest` in the kit repository) and prints the exact
verification commands without making network calls:

```sh
scripts/verify-image-attestation
scripts/verify-image-attestation --json
```

Pass `--image <registry>/<repo>@sha256:<digest>` to target a specific image
reference explicitly.

### Live OCI Registry v2 inspection (`--verify` / `--apply`)

Queries the OCI Registry v2 manifest endpoint over HTTPS, locates
`vnd.docker.reference.type=attestation-manifest` descriptors, fetches each
attestation manifest, and reports whether SLSA provenance and SPDX/CycloneDX
SBOM predicates are present:

```sh
scripts/verify-image-attestation --verify
scripts/verify-image-attestation --verify --json
```

To fail verification if an SPDX or CycloneDX SBOM attestation is absent, add
`--require-sbom`:

```sh
scripts/verify-image-attestation --verify --require-sbom
```

### GitHub Artifact Attestations (`gh attestation verify`)

When `gh` CLI is installed and authenticated, pass `--gh-attestation` with
`--verify` (or run `gh` directly):

```sh
scripts/verify-image-attestation --verify --gh-attestation
```

Or directly with Docker Buildx / GitHub CLI:

```sh
gh attestation verify oci://ghcr.io/<owner>/rust-devcontainer@sha256:<digest> --owner <owner>
docker buildx imagetools inspect ghcr.io/<owner>/rust-devcontainer@sha256:<digest> --format '{{json .Provenance}}'
docker buildx imagetools inspect ghcr.io/<owner>/rust-devcontainer@sha256:<digest> --format '{{json .SBOM}}'
```
