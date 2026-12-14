# The opt-in egress firewall sidecar (compose.firewall.yaml). Root with
# NET_ADMIN, in a namespace of its own that the dev container joins; it runs
# nothing but iptables, getent and a curl self-test.
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl iptables \
    && rm -rf /var/lib/apt/lists/*

COPY init-firewall.sh /usr/local/bin/init-firewall
RUN chmod 0755 /usr/local/bin/init-firewall

CMD ["/usr/local/bin/init-firewall"]
