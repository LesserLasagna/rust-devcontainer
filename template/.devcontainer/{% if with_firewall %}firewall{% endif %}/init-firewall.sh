#!/usr/bin/env bash
# Egress allowlist for the network namespace this container owns (and the
# dev container joins, compose.firewall.yaml). Modeled on the init-firewall.sh
# of Anthropic's reference Claude Code devcontainer, simplified: rules per
# resolved address instead of ipset (no host kernel module needed), and only
# the filter table is touched, so Docker's embedded-DNS NAT rules stay.
#
# Runs as root with NET_ADMIN in the sidecar, never through sudo. Fails
# closed: any error leaves the healthcheck unmet, so dev never starts.
set -euo pipefail

allow=${RDC_FIREWALL_ALLOW:?RDC_FIREWALL_ALLOW lists the allowed hosts}
ready=/run/firewall-ready
rm -f "$ready"

say() { printf 'firewall: %s\n' "$*" >&2; }

# DNS: Docker's embedded resolver (127.0.0.11, on lo) forwards queries to the
# upstream resolvers listed in /etc/resolv.conf (nameserver or ExtServers,
# excluding host(...) entries forwarded outside this netns). Restrict port 53
# to those resolver IPs so arbitrary hosts on port 53 cannot be reached.
resolvers=()
while IFS= read -r ns; do
  [ -n "$ns" ] && resolvers+=("$ns")
done < <(
  sed -E 's/host\([^)]*\)//g' /etc/resolv.conf \
    | awk '/^(nameserver|# ExtServers:)/ { print }' \
    | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
    | grep -Ev '^127\.' \
    | sort -u || true
)

base_rules=(
  '*filter'
  ':INPUT DROP [0:0]'
  ':FORWARD DROP [0:0]'
  ':OUTPUT DROP [0:0]'
  '-A INPUT -i lo -j ACCEPT'
  '-A OUTPUT -o lo -j ACCEPT'
  '-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT'
  '-A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT'
)
if [ "${#resolvers[@]}" -gt 0 ]; then
  for ns in "${resolvers[@]}"; do
    base_rules+=(
      "-A OUTPUT -d $ns -p udp --dport 53 -j ACCEPT"
      "-A OUTPUT -d $ns -p tcp --dport 53 -j ACCEPT"
    )
  done
fi

apply_ipv4_rules() {
  {
    printf '%s\n' "${base_rules[@]}"
    if [ "$#" -gt 0 ]; then
      printf '%s\n' "$@"
    fi
    printf '%s\n' '-A OUTPUT -j REJECT --reject-with icmp-admin-prohibited' 'COMMIT'
  } | iptables-restore
}

# Lock down IPv4 and IPv6 atomically before resolving RDC_FIREWALL_ALLOW so
# restarting the sidecar never opens an OUTPUT ACCEPT egress window. Only the
# filter table is replaced; Docker's embedded-DNS NAT rules stay intact.
apply_ipv4_rules

# IPv6: nothing allowed except loopback. Without a working ip6tables, IPv6 must
# be disabled in the kernel (either booted with ipv6.disable=1 or via sysctl).
ip6_rules=(
  '*filter'
  ':INPUT DROP [0:0]'
  ':FORWARD DROP [0:0]'
  ':OUTPUT DROP [0:0]'
  '-A INPUT -i lo -j ACCEPT'
  '-A OUTPUT -o lo -j ACCEPT'
  'COMMIT'
)
if printf '%s\n' "${ip6_rules[@]}" | ip6tables-restore 2>/dev/null; then
  :
elif [ ! -d /proc/sys/net/ipv6 ] \
  || [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" = 1 ]; then
  say 'IPv6 is disabled in the kernel; skipping ip6tables'
else
  say 'ip6tables unavailable while IPv6 is enabled: refusing to start'
  exit 1
fi

if [ "${#resolvers[@]}" -gt 0 ]; then
  say "allowed DNS resolvers: ${resolvers[*]}"
else
  say "no external IPv4 DNS resolvers in /etc/resolv.conf (using loopback/host DNS)"
fi

# Split RDC_FIREWALL_ALLOW on whitespace without pathname globbing (*, ?, [).
hosts=()
IFS=$' \t\r\n' read -r -d '' -a hosts < <(printf '%s\0' "$allow") || true
[ "${#hosts[@]}" -gt 0 ] || { say 'RDC_FIREWALL_ALLOW has no hosts'; exit 1; }

# HTTPS to each allowed host's current IPv4 addresses, committed atomically.
https_rules=()
count=0
first=${hosts[0]}
for host in "${hosts[@]}"; do
  addresses=()
  while IFS= read -r address; do
    [ -n "$address" ] && addresses+=("$address")
  done < <(getent ahostsv4 -- "$host" | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $1 }' | sort -u || true)
  [ "${#addresses[@]}" -gt 0 ] || { say "cannot resolve $host"; exit 1; }
  for address in "${addresses[@]}"; do
    https_rules+=("-A OUTPUT -d $address -p tcp --dport 443 -j ACCEPT")
    count=$((count + 1))
  done
  say "allowed $host: ${addresses[*]}"
done

apply_ipv4_rules "${https_rules[@]}"

# Self-test. A host outside the list must be unreachable; that one is fatal.
# Omit -f so any HTTP answer (including 4xx/5xx from a shared CDN) counts as
# reachable and fails the block check. An allowed host that does not answer is
# only a warning (an offline host).
if curl -sS --max-time 5 -o /dev/null https://example.com 2>/dev/null; then
  say 'self-test: https://example.com is reachable, the allowlist is not in force'
  exit 1
fi
# Any HTTP answer counts: the point is that the connection is let through.
if ! curl -sS --max-time 10 -o /dev/null "https://$first/" 2>/dev/null; then
  say "self-test: warning, https://$first/ did not answer (offline?)"
fi

say "ready: $count address rules, everything else dropped"
touch "$ready"
exec sleep infinity
