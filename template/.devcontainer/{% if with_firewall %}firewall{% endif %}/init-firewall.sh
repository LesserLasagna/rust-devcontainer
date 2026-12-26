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

# A clean filter table, permissive while it is being built: the policy turns
# to DROP only once every rule is in.
iptables -P OUTPUT ACCEPT
iptables -F
iptables -X

iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# DNS: Docker's embedded resolver (127.0.0.11, on lo) forwards queries to the
# upstream resolvers listed in /etc/resolv.conf (nameserver or ExtServers,
# excluding host(...) entries forwarded outside this netns). Restrict port 53
# to those resolver IPs so arbitrary hosts on port 53 cannot be reached.
resolvers=$(
  sed -E 's/host\([^)]*\)//g' /etc/resolv.conf \
    | awk '/^(nameserver|# ExtServers:)/ { print }' \
    | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' \
    | grep -Ev '^127\.' \
    | sort -u || true
)
for ns in $resolvers; do
  iptables -A OUTPUT -d "$ns" -p udp --dport 53 -j ACCEPT
  iptables -A OUTPUT -d "$ns" -p tcp --dport 53 -j ACCEPT
done
if [ -n "$resolvers" ]; then
  say "allowed DNS resolvers: $(tr '\n' ' ' <<<"$resolvers")"
else
  say "no external IPv4 DNS resolvers in /etc/resolv.conf (using loopback/host DNS)"
fi

# HTTPS to each allowed host's current IPv4 addresses.
count=0
first=''
for host in $allow; do
  [ -n "$first" ] || first=$host
  addresses=$(getent ahostsv4 "$host" | awk '{ print $1 }' | sort -u || true)
  [ -n "$addresses" ] || { say "cannot resolve $host"; exit 1; }
  for address in $addresses; do
    iptables -A OUTPUT -d "$address" -p tcp --dport 443 -j ACCEPT
    count=$((count + 1))
  done
  say "allowed $host: $(tr '\n' ' ' <<<"$addresses")"
done
[ "$count" -gt 0 ] || { say 'RDC_FIREWALL_ALLOW has no hosts'; exit 1; }

iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

# IPv6: nothing allowed. Without a working ip6tables, IPv6 must be off.
if ip6tables -P OUTPUT DROP 2>/dev/null; then
  ip6tables -P INPUT DROP
  ip6tables -P FORWARD DROP
  ip6tables -F
  ip6tables -A INPUT -i lo -j ACCEPT
  ip6tables -A OUTPUT -o lo -j ACCEPT
elif [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != 1 ]; then
  say 'ip6tables unavailable while IPv6 is enabled: refusing to start'
  exit 1
fi

# Self-test. A host outside the list must be unreachable; that one is fatal.
# An allowed host that does not answer is only a warning (an offline host).
if curl -fsS --max-time 5 -o /dev/null https://example.com 2>/dev/null; then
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
