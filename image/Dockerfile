# The Rust dev image for humans and AI coding agents: the pinned toolchain
# with every component an agent needs (rustfmt, clippy, rust-src,
# rust-analyzer, llvm-tools), the gate's tools, the linters and the
# rust-analyzer MCP adapter, owned by root and read-only to the `dev` user.
#
# Published to ghcr.io by .github/workflows/publish.yml and consumed by
# digest from each project's .devcontainer/compose.yaml, where one image
# serves four services: `dev` (the devcontainer), `gate` and `fetch` (the
# hooks and CI), and `rust-lsp` (the offline language server for agents). The
# image holds no project file and no template file. Pins live in two places:
#   - the FROM lines below, every image by digest;
#   - tools.lock, every downloaded binary by version and sha256.
# The base image is pinned to the release in rust-toolchain.toml; bump both
# together. scripts/preflight.sh fails when they differ.

# --- rust-analyzer MCP adapter --------------------------------------------
# isaacphi/mcp-language-server v0.1.1 (2025-05-16) at an immutable commit,
# verified by the Go checksum database, with a small compatibility patch
# (rust-lsp/compatibility.patch, see docs in README.md) applied fail-closed and
# its regressions run 100 times each before the build is accepted.
FROM golang:1.24.13-bookworm@sha256:1a6d4452c65dea36aac2e2d606b01b4a029ec90cc1ae53890540ce6173ea77ac AS lsp-adapter
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN GOTOOLCHAIN=local \
    go mod download github.com/isaacphi/mcp-language-server@46e2950b7969334780675e7797e13f140d2d42ac
COPY rust-lsp/compatibility.patch /tmp/compatibility.patch
COPY rust-lsp/observability.go /tmp/rdc_observability.go
COPY rust-lsp/transport_test.go /tmp/rdc_transport_test.go
WORKDIR /go/pkg/mod/github.com/isaacphi/mcp-language-server@v0.1.1
RUN chmod u+w tools.go main.go internal/lsp/transport.go internal/lsp/client.go internal/lsp \
    && git apply --unidiff-zero --check /tmp/compatibility.patch \
    && git apply --unidiff-zero /tmp/compatibility.patch \
    && cp /tmp/rdc_observability.go internal/lsp/rdc_observability.go \
    && cp /tmp/rdc_transport_test.go internal/lsp/rdc_transport_test.go \
    && gofmt -w tools.go main.go internal/lsp/transport.go internal/lsp/client.go internal/lsp/rdc_observability.go \
    && GOTOOLCHAIN=local go test ./internal/lsp -run 'TestConcurrentFramesStayAtomic|TestSavedChangesNotifyCheckOnSave|TestObservability' -count=100 \
    && GOTOOLCHAIN=local CGO_ENABLED=0 go build -mod=readonly -o /go/bin/mcp-language-server .

# --- linters: static binaries copied out of their own pinned images ---------
FROM koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d AS shellcheck
FROM hadolint/hadolint:v2.15.1@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d AS hadolint
FROM rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667 AS actionlint
FROM mstruebing/editorconfig-checker:4.0.2@sha256:2ba6232bfa0058f72f5f7d7816711590aa764afab1542af30b3ecb4553587918 AS editorconfig
FROM ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f AS gitleaks
# taplo 0.10.0 publishes no checksum for its release binary; its own image,
# pinned by digest, carries the same static binary.
FROM tamasfe/taplo:0.10.0@sha256:e0e247250609d2c0f3a77bc8003dc21eaa16ffd1b07ef4bad16c35f6845eec2b AS taplo

# --- cargo-mutants: no static release binary, so built from its lockfile ----
FROM rust:1.100.1-bookworm@sha256:ee8a3230f0354f37138a93947f3e75893448215e160623e125340aa2da114b1d AS mutants
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
COPY tools.lock /tmp/tools.lock
RUN . /tmp/tools.lock \
    && cargo install --locked --root /opt/mutants cargo-mutants --version "${CARGO_MUTANTS_VERSION}"

# --- the dev image ------------------------------------------------------------
FROM rust:1.100.1-bookworm@sha256:ee8a3230f0354f37138a93947f3e75893448215e160623e125340aa2da114b1d AS dev
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git jq procps util-linux \
    && rm -rf /var/lib/apt/lists/*

# Every component rust-toolchain.toml names, installed now: the toolchain is
# made read-only below and RUSTUP_AUTO_INSTALL=0, so a component missing here
# fails loudly at run time instead of being fetched.
RUN rustup component add rustfmt clippy rust-src rust-analyzer llvm-tools \
    && rustup target add wasm32-unknown-unknown

ARG TARGETARCH
COPY tools.lock install-tools.sh /tmp/tools/
RUN bash /tmp/tools/install-tools.sh /tmp/tools/tools.lock "${TARGETARCH}" && rm -rf /tmp/tools

COPY --from=shellcheck /bin/shellcheck /usr/local/bin/shellcheck
COPY --from=hadolint /bin/hadolint /usr/local/bin/hadolint
COPY --from=actionlint /usr/local/bin/actionlint /usr/local/bin/actionlint
COPY --from=editorconfig /usr/bin/editorconfig-checker /usr/local/bin/editorconfig-checker
COPY --from=gitleaks /usr/bin/gitleaks /usr/local/bin/gitleaks
COPY --from=taplo /taplo /usr/local/bin/taplo
COPY --from=mutants /opt/mutants/bin/cargo-mutants /usr/local/bin/cargo-mutants
COPY --from=lsp-adapter /go/bin/mcp-language-server /usr/local/bin/mcp-language-server

# The base image leaves CARGO_HOME and RUSTUP_HOME writable by all: without
# this, any process in the container could replace cargo, rustc or a
# component for every later run of the image.
RUN chmod -R go-w /usr/local/cargo /usr/local/rustup /usr/local/bin

# The unprivileged user, with the host's ids so files written to the bind
# mount stay the host user's. -o: macOS gids such as 20 clash with Debian's.
# The cache mount points are 1777, and a fresh named volume copies its mount
# point's mode, so the caches are writable whatever UID the container runs
# as (including after devcontainer's updateRemoteUserUID), with no root step
# and no sudo.
ARG HOST_UID=1000
ARG HOST_GID=1000
RUN [ "${HOST_UID}" != 0 ] || { echo 'HOST_UID must not be 0' >&2; exit 1; } \
    && groupadd -o --gid "${HOST_GID}" dev \
    && useradd -o --uid "${HOST_UID}" --gid "${HOST_GID}" --create-home --shell /bin/bash dev \
    && mkdir -p /cache/cargo /cache/target /workspace \
    && chmod 1777 /cache/cargo /cache/target \
    && chown dev:dev /workspace

# The kit release this image was built for, readable from inside a container
# (labels are not): scripts/kit-drift compares it with the project's pins.
ARG KIT_VERSION=dev
LABEL org.opencontainers.image.title="rust-devcontainer" \
      org.opencontainers.image.description="Strict Rust toolchain and gate tools for AI coding agents" \
      org.opencontainers.image.version="${KIT_VERSION}"
RUN mkdir -p /etc/rust-devcontainer \
    && printf '%s\n' "${KIT_VERSION}" >/etc/rust-devcontainer/version

# CARGO_HOME (registry, git checkouts) and CARGO_TARGET_DIR live on named
# volumes, off the bind mount; cargo, rustc and the proxies still come from
# the read-only /usr/local/cargo/bin. RUSTUP_AUTO_INSTALL=0: a toolchain or
# component the image lacks is an error, never a download.
ENV CARGO_HOME=/cache/cargo \
    CARGO_TARGET_DIR=/cache/target \
    RUSTUP_HOME=/usr/local/rustup \
    RUSTUP_AUTO_INSTALL=0 \
    CARGO_TERM_COLOR=auto \
    RUST_DEVCONTAINER=1 \
    PATH=/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Numeric, so the host and the runtime resolve it without the image's passwd.
USER ${HOST_UID}:${HOST_GID}
WORKDIR /workspace
HEALTHCHECK --interval=60s --timeout=5s --start-period=5s --retries=3 \
  CMD ["sh", "-c", "test -s /etc/rust-devcontainer/version && rustc --version >/dev/null"]
CMD ["sleep", "infinity"]
