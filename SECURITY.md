# Security Policy

## Supported Versions

Starting at `v1.0.0`, `rust-devcontainer` follows Semantic Versioning 2.0.0 as
defined in [docs/contract.md](docs/contract.md). Security updates are delivered
only for the active `1.1.x` release line.

| Version | Supported | Notes |
| --- | --- | --- |
| `1.1.x` | Yes | Active security patches for template (`v1.1.x`) and OCI image (`image-v1.1.x`) releases |
| `1.0.x` | No | Unsupported (superseded by `1.1.x`) |
| `< 1.0.0` | No | Pre-1.0 releases; upgrade to `v1.0.0` or later via `copier update` |

Kit template tags (`vX.Y.Z`) and OCI image tags (`image-vX.Y.Z`) are decoupled.
Depending on the affected layer, a security fix may ship as a template-only
patch (`v1.1.x`), a rebuilt digest-pinned OCI image (`image-v1.1.x` with a
matching `v1.1.x` kit tag), or both.

## Reporting a Vulnerability

Please report suspected security vulnerabilities privately through GitHub
**Private Vulnerability Reporting**:

- [Open a private security advisory](https://github.com/LesserLasagna/rust-devcontainer/security/advisories/new)

**Do not open a public GitHub issue, pull request, or discussion** for a
suspected security vulnerability.

Examples of in-scope issues include:

- Sandbox or isolation escapes in the `gate`, `fetch`, `rust-lsp`, or `dev`
  Compose services (for example, network or filesystem write leaks in the
  offline read-only `gate` or `rust-lsp` services).
- Bypasses of the opt-in egress firewall (`with_firewall=true`) beyond its
  documented trust boundaries.
- Flaws in digest pinning, `scripts/kit-drift` enforcement, `image/tools.lock`
  checksum verification, or OCI attestation verification.
- Secret or PII leakage in structured logs, error reports, or opt-in local
  analytics (`RDC_ANALYTICS_FILE` / `RDC_LSP_ANALYTICS_FILE`).
- High-severity vulnerabilities in pinned base images, toolchain components, or
  bundled linters in `image/`.

## What to Include and Response Expectations

To help maintainers triage and reproduce a report quickly, please include:

- **Summary and impact:** What the issue is and what boundary or asset it
  affects.
- **Reproduction steps:** Minimal commands, fixture, or configuration needed to
  reproduce the issue.
- **Affected kit and image pins:** The kit version (`_commit` in
  `.copier-answers.yml` or `kit_version` in `.kit-image-digest`) and exact
  pinned OCI image digest (`ghcr.io/lesserlasagna/rust-devcontainer@sha256:...`
  and `/etc/rust-devcontainer/version` inside the container, if applicable).
- **Environment context:** Relevant Copier answers (`with_firewall`,
  `with_lsp`), host OS/Docker version, and any overridden `RDC_*` environment
  variables.
- **Suggested fix or mitigation** (optional), if you have one.

### Response Timeline and Coordinated Disclosure

- **Acknowledgement:** Maintainers target an initial acknowledgement within
  **72 hours** of submission in the private advisory thread.
- **Triage and remediation:** Once confirmed, maintainers determine severity,
  prepare and validate a fix privately (or coordinate upstream for third-party
  base images and tools), and share status updates on the advisory thread.
- **Coordinated disclosure:** We follow coordinated disclosure. Please keep
  details confidential until a patched release is published and affected pins
  are verified. Once fixed, we publish the GitHub Security Advisory with
  upgrade guidance and credit the reporter if requested.

## Security Model and Supply-Chain Verification

`rust-devcontainer` relies on defense-in-depth container hardening, immutable
digest pinning, verified binary downloads, and OCI attestations:

- **Container security model:** Non-root execution, `cap_drop: ALL`,
  `no-new-privileges`, resource limits, read-only offline `gate` and `rust-lsp`
  services with isolated ephemeral `CARGO_HOME`, and an opt-in egress firewall.
  See [Security model](README.md#security-model).
- **Supply-chain hardening and OCI attestations:** Digest-pinned `FROM`
  references, SHA-256 verification and the seven-day release-age rule in
  `image/tools.lock`, and BuildKit SLSA provenance and SBOM attestations. See
  [docs/supply-chain.md](docs/supply-chain.md).
- **Public contract and compatibility policy:** Frozen `copier.yml` and `RDC_*`
  interfaces, local-only opt-in analytics with automatic secret scrubbing, and
  the `v1.0.0+` SemVer and upgrade contract. See
  [docs/contract.md](docs/contract.md).
- **Bad-release recovery:** Procedures for inspecting digests, rolling back
  template pins (`scripts/rollback-pin`), and restoring consumer projects. See
  [docs/runbooks/image-release-recovery.md](docs/runbooks/image-release-recovery.md).

### Verifying Images and Release Health

You can check pinned OCI image attestations and kit release health from a
checkout of `rust-devcontainer` using the repository's verification tools
(Python 3 only; no Docker daemon required for Registry v2 HTTP checks). When
auditing a rendered consumer project, pass
`--pins-file /path/to/project/.kit-image-digest` or `--image <ref>` to
`scripts/verify-image-attestation` (`scripts/check-release-health.py` checks
a kit repository checkout's `template/` pins and accepts `--root <path>`):

```sh
# Offline dry-run: print resolved image digest and verification commands
scripts/verify-image-attestation

# Live OCI Registry v2 presence check for BuildKit attestation manifests (requiring an SBOM predicate annotation)
scripts/verify-image-attestation --verify --require-sbom

# Verify kit template pin consistency, live GHCR multi-arch manifest, and publish state
python3 scripts/check-release-health.py --no-docker --require-platforms linux/amd64,linux/arm64 --check-github
```

`scripts/verify-image-attestation --verify` checks OCI attestation-manifest
layer annotations (`in-toto.io/predicate-type`) rather than cryptographic
signatures or predicate payloads; `--require-sbom` additionally requires an
SBOM annotation (check `has_provenance` in `--json` output or inspect with
`docker buildx imagetools inspect` to confirm both). `--gh-attestation` queries
the separate GitHub Artifact Attestations API (cryptographic verification via
`gh attestation verify`) and applies only to forks or pipelines that separately
publish GitHub Artifact Attestations.

In rendered consumer projects, `just preflight` runs `scripts/kit-drift`
offline (use `KIT_DRIFT=strict` in CI) to confirm `.kit-image-digest`,
`.devcontainer/compose.yaml`, `.copier-answers.yml`, and
`/etc/rust-devcontainer/version` agree and that no `RDC_IMAGE` override is
active.
