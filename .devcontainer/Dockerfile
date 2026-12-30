# Lightweight maintainer dev container for developing rust-devcontainer itself.
# Distinct from template/.devcontainer/ (which is rendered into consumer Rust
# projects via Copier's `_subdirectory: template`).
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

ARG TARGETARCH
ARG DOCKER_GID=999
# Pinned to match image/tools.lock (just 1.60.0).
ARG JUST_VERSION=1.60.0
ARG JUST_SHA256_AMD64=c8f0c3c43a4ad4061857a491dce23427f2828f24cff2ebb6dd8d8024ba79a131
ARG JUST_SHA256_ARM64=0f87f3faa0b6de4316e75e599543d9011476299702015191ad085870466125ca

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN set -euo pipefail \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
      bash ca-certificates curl gh git gnupg jq python3 ripgrep shellcheck sudo \
    && install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL --proto '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg \
      -o /tmp/docker.asc \
    && gpg --show-keys --with-colons /tmp/docker.asc | awk -F: ' \
         $1 == "pub" { pubs++; want_fpr = 1; next } \
         want_fpr && $1 == "fpr" { fpr = $10; want_fpr = 0 } \
         END { exit !(pubs == 1 && fpr == "9DC858229FC7DD38854AE2D88D81803C0EBFCD88") } \
       ' \
    && gpghome=$(mktemp -d) \
    && chmod 0700 "$gpghome" \
    && gpg --batch --homedir "$gpghome" --import /tmp/docker.asc \
    && gpg --batch --homedir "$gpghome" --export 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 \
      > /etc/apt/keyrings/docker.gpg \
    && test -s /etc/apt/keyrings/docker.gpg \
    && chmod a+r /etc/apt/keyrings/docker.gpg \
    && rm -rf "$gpghome" /tmp/docker.asc \
    && arch=$(dpkg --print-architecture) \
    && printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian bookworm stable\n' "$arch" \
      > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
      docker-ce-cli docker-compose-plugin \
    && rm -rf /var/lib/apt/lists/* \
    && target_arch="${TARGETARCH:-$arch}" \
    && case "$target_arch" in \
         amd64) just_triple="x86_64-unknown-linux-musl"; just_sha="${JUST_SHA256_AMD64}" ;; \
         arm64) just_triple="aarch64-unknown-linux-musl"; just_sha="${JUST_SHA256_ARM64}" ;; \
         *) printf 'unsupported architecture: %s\n' "$target_arch" >&2; exit 1 ;; \
       esac \
    && tmpdir=$(mktemp -d) \
    && curl -fsSL --proto '=https' --tlsv1.2 \
      "https://github.com/casey/just/releases/download/${JUST_VERSION}/just-${JUST_VERSION}-${just_triple}.tar.gz" \
      -o "${tmpdir}/just.tar.gz" \
    && printf '%s  %s\n' "$just_sha" "${tmpdir}/just.tar.gz" | sha256sum --check --strict - \
    && tar -xzf "${tmpdir}/just.tar.gz" -C "$tmpdir" just \
    && install -m 0755 "${tmpdir}/just" /usr/local/bin/just \
    && rm -rf "$tmpdir" \
    && groupadd --gid 1000 dev \
    && useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash dev \
    && if [[ "$DOCKER_GID" =~ ^[1-9][0-9]*$ ]] && ! getent group "$DOCKER_GID" >/dev/null 2>&1; then \
         groupadd --gid "$DOCKER_GID" docker; \
       elif ! getent group docker >/dev/null 2>&1; then \
         groupadd docker; \
       fi \
    && if [[ "$DOCKER_GID" =~ ^[1-9][0-9]*$ ]]; then \
         sock_group=$(getent group "$DOCKER_GID" | cut -d: -f1); \
       else \
         sock_group=docker; \
       fi \
    && usermod -aG "${sock_group:-docker}" dev \
    && printf '%s\n' \
      "#!/usr/bin/env bash" \
      "set -euo pipefail" \
      "sock=/var/run/docker.sock" \
      "[ -S \"\$sock\" ] || exit 0" \
      "gid=\$(stat -c '%g' \"\$sock\")" \
      "[ \"\$gid\" -gt 0 ] || exit 0" \
      "if existing=\$(getent group \"\$gid\" | cut -d: -f1) && [ -n \"\$existing\" ]; then" \
      "  usermod -aG \"\$existing\" dev" \
      "else" \
      "  groupmod -o -g \"\$gid\" docker" \
      "  usermod -aG docker dev" \
      "fi" \
      > /usr/local/sbin/sync-docker-gid \
    && chmod 0755 /usr/local/sbin/sync-docker-gid \
    && printf 'dev ALL=(root) NOPASSWD: /usr/local/sbin/sync-docker-gid\n' > /etc/sudoers.d/docker-gid \
    && chmod 0440 /etc/sudoers.d/docker-gid

# Numeric, so the host and the runtime resolve it without the image's passwd;
# devcontainer.json sets containerUser/remoteUser to "dev" so supplementary
# groups (including the synced Docker socket group) apply inside Dev Containers.
USER 1000:1000
WORKDIR /workspace
