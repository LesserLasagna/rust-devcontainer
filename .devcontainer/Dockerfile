# Lightweight maintainer dev container for developing rust-devcontainer itself.
# Distinct from template/.devcontainer/ (which is rendered into consumer Rust
# projects via Copier's `_subdirectory: template`).
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git jq python3 shellcheck \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 1000 dev \
    && useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash dev

# Numeric, so the host and the runtime resolve it without the image's passwd.
USER 1000:1000
WORKDIR /workspace
