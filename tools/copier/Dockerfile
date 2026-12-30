# copier, for scripts/install-into and the kit's self-test: never installed
# on the host. Python, copier, and every transitive dependency are pinned by
# hash; git is copier's own dependency.
FROM python:3.13-slim-bookworm@sha256:f0fa218d5b06f9b9235024fa061cde2cb141f726de52134471053d2d9b5324a3

ARG COPIER_VERSION=9.19.1

COPY requirements.txt /tmp/requirements.txt

RUN apt-get update && apt-get install -y --no-install-recommends git \
    && rm -rf /var/lib/apt/lists/* \
    && grep -qE "^copier==${COPIER_VERSION}([[:space:]]|\\\\|$)" /tmp/requirements.txt \
    && pip install --no-cache-dir --disable-pip-version-check --root-user-action=ignore \
      --require-hashes --only-binary=:all: -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt \
    && git config --system --add safe.directory '*'

ENV HOME=/tmp
ENTRYPOINT ["copier"]
