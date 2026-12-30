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
- **Consumer image pin:** `scripts/release` writes the published GHCR multi-arch
  index digest into both `template/.kit-image-digest` and
  `template/.devcontainer/compose.yaml.jinja`. Rendered projects verify
  offline during `just preflight` (and strictly in CI with `KIT_DRIFT=strict`)
  via `scripts/kit-drift` that `.kit-image-digest`,
  `.devcontainer/compose.yaml`, `.copier-answers.yml`, and
  `/etc/rust-devcontainer/version` inside the running container all agree.

## 2. Binary Tool and Copier Verification (`image/tools.lock`)

Prebuilt release binaries installed into the toolchain image are controlled
from a single multi-arch lockfile, `image/tools.lock`, and verified at build
time by `image/install-tools.sh`:

- **Seven-day release-age rule:** Maintainers adopt a new upstream tool release
  only after it has been published for at least seven days, reducing exposure
  to compromised or yanked releases.
- **Dual-arch SHA-256 checksum verification:** Every downloaded tarball or
  binary in `image/tools.lock` (including static `mold` for `linux/arm64`
  linking) carries pinned `_SHA256_AMD64` and `_SHA256_ARM64` digests compared
  against upstream GitHub release asset digests (and upstream checksum files
  when published). `image/install-tools.sh` selects the target architecture's
  checksum and verifies every artifact with `sha256sum --check` before
  unpacking (`tar --no-same-owner`).
- **Locked source builds:** Tools without Bookworm-compatible static binaries
  (such as `cargo-mutants`) are compiled from source with
  `cargo install --locked` at the exact version recorded in `image/tools.lock`
  and `ARG CARGO_MUTANTS_VERSION` in `image/Dockerfile` (checked for parity by
  `scripts/check-image-deps.py`).
- **Hash-pinned Copier build:** `tools/copier/Dockerfile` installs Copier and
  its full transitive Python wheel closure with
  `pip install --require-hashes --only-binary=:all: -r requirements.txt` using
  `tools/copier/requirements.txt` (including distinct `linux/amd64` and
  `linux/arm64` wheel hashes for platform-specific packages, enforced by
  `scripts/check-image-deps.py`).

## 3. BuildKit Provenance and SBOM Attestations

Published multi-arch OCI images on `ghcr.io/<owner>/rust-devcontainer` use OCI
image indexes (`application/vnd.oci.image.index.v1+json`) that carry BuildKit
attestation manifests alongside platform manifests for `linux/amd64` and
`linux/arm64`. Starting in `v1.0.0`, `.github/workflows/publish.yml` builds
each architecture natively in a matrix (`ubuntu-latest` for `linux/amd64`,
`ubuntu-24.04-arm` for `linux/arm64`) with both `--provenance=mode=max` and
`--sbom=true`, pushes each platform image by digest, and merges them into a
single multi-arch OCI index via `docker buildx imagetools create` (preserving
every per-platform attestation manifest):

- **Provenance (`--provenance=mode=max`):** Attaches an in-toto SLSA
  provenance predicate (`https://slsa.dev/provenance/v1`) describing build
  inputs, Dockerfile, build arguments, and resolved base-image digests.
- **SBOM (`--sbom=true`, SPDX):** Enabled in `.github/workflows/publish.yml`
  for `v1.0.0+`; attaches an in-toto SPDX (`https://spdx.dev/Document`)
  software bill of materials inside each OCI attestation manifest descriptor
  annotated with `vnd.docker.reference.type=attestation-manifest`
  (`scripts/verify-image-attestation` recognizes both SPDX and CycloneDX
  `https://cyclonedx.org/bom` predicates).

## 4. Verification CLI (`scripts/verify-image-attestation`)

`scripts/verify-image-attestation` is a maintainer and auditor CLI stored in
the `rust-devcontainer` kit repository (`scripts/`). It is **not** vendored
into rendered consumer projects under `template/scripts/`. Run it from a
checkout of `rust-devcontainer` (where it defaults to
`template/.kit-image-digest`), or verify a rendered consumer project by
passing `--pins-file /path/to/project/.kit-image-digest`, passing
`--image <registry>/<repo>@sha256:<digest>`, or invoking
`/path/to/rust-devcontainer/scripts/verify-image-attestation` from the consumer
project root (where it auto-detects `./.kit-image-digest`).

It requires only Python 3 (no Docker daemon needed for Registry v2 HTTP
inspection). Run `scripts/verify-image-attestation --help` for the full flag
list (`--dry-run`, `--verify`/`--apply`, `--require-sbom`, `--image`,
`--pins-file`, `--timeout`, `--gh-attestation`, `--json`).

### Dry-run (default, offline)

Resolves the pinned image from `./.kit-image-digest` (or
`template/.kit-image-digest` in the kit checkout) and prints the planned
verification commands without making network calls:

```sh
scripts/verify-image-attestation
scripts/verify-image-attestation --json
scripts/verify-image-attestation --pins-file /path/to/project/.kit-image-digest
```

Pass `--image <registry>/<repo>@sha256:<digest>` to target a specific
digest-pinned image reference explicitly.

### Live OCI Registry v2 inspection (`--verify` / `--apply`)

Queries the OCI Registry v2 manifest endpoint over HTTPS (requiring `https://`
for any `WWW-Authenticate` bearer token `realm`), locates
`vnd.docker.reference.type=attestation-manifest` descriptors, fetches each
attestation manifest, and checks for the presence of SLSA provenance and
SPDX/CycloneDX SBOM predicate annotations (`in-toto.io/predicate-type`) on
the attestation-manifest layers. This Registry v2 check inspects manifest
metadata and predicate-type annotations only (it does not fetch/parse predicate
payloads, verify subject digests, or verify cryptographic signatures; inspect
payloads with `docker buildx imagetools inspect` below, or use
`gh attestation verify` / `--gh-attestation` where GitHub Artifact Attestations
are published). The command fails closed (`exit 1`) if attestation manifests
are missing, if any attestation manifest fetch fails (`layer_fetch_errors`), if
neither a provenance nor an SBOM predicate annotation is detected, or (with
`--require-sbom`) if no SBOM predicate annotation is attached.

For `v1.0.0+` releases, pass `--require-sbom` to additionally require an
attached SBOM predicate annotation (without `--require-sbom`, the check passes
when either provenance or SBOM is detected; `--require-sbom` enforces SBOM
presence without independently requiring provenance, so inspect `has_provenance`
in `--json` output or check `.Provenance` directly when auditing both):

```sh
scripts/verify-image-attestation --verify --require-sbom
scripts/verify-image-attestation --verify --require-sbom --json
scripts/verify-image-attestation --verify --require-sbom --pins-file /path/to/project/.kit-image-digest
```

To inspect the same BuildKit OCI attestations directly with Docker Buildx:

```sh
docker buildx imagetools inspect ghcr.io/<owner>/rust-devcontainer@sha256:<digest> --format '{{json .Provenance}}'
docker buildx imagetools inspect ghcr.io/<owner>/rust-devcontainer@sha256:<digest> --format '{{json .SBOM}}'
```

### GitHub Artifact Attestations (`--gh-attestation`)

BuildKit publishes **OCI attestation manifests** attached directly to the GHCR
image index (verified above with `--verify --require-sbom` and
`docker buildx imagetools inspect`). Those are distinct from **GitHub Artifact
Attestations** stored in GitHub's attestations API.

Because `.github/workflows/publish.yml` publishes BuildKit OCI attestations
without a separate `actions/attest-build-provenance` step, `--gh-attestation`
(which runs `gh attestation verify oci://<ref> --owner <owner>`) returns
`HTTP 404` / "no attestations found" against standard `rust-devcontainer`
images (and `scripts/verify-image-attestation` attaches an explanatory note on
404/not-found responses). Use `--gh-attestation` only for forks or pipelines
that separately generate GitHub Artifact Attestations:

```sh
scripts/verify-image-attestation --verify --gh-attestation
gh attestation verify oci://ghcr.io/<owner>/rust-devcontainer@sha256:<digest> --owner <owner>
```
