#!/bin/sh
# Isolated Docker-in-Docker sidecar entrypoint for cac-docker-claude.
# Runs on an internal-only LAN (`cac_dind_lan`), routes all egress through `net` gateway,
# disables IPv6, and exposes `dockerd` ONLY over a dedicated Unix socket directory volume.
set -eu

CAC_DIND_MODE="${CAC_DIND_MODE:-privileged}"
CAC_DIND_GATEWAY_IP="${CAC_DIND_GATEWAY_IP:-192.168.189.2}"
CAC_DIND_BIP="${CAC_DIND_BIP:-172.26.0.1/16}"
CAC_DIND_POOL_BASE="${CAC_DIND_POOL_BASE:-172.27.0.0/16}"
CAC_DIND_POOL_SIZE="${CAC_DIND_POOL_SIZE:-24}"
CAC_DIND_SOCK_DIR="${CAC_DIND_SOCK_DIR:-/run/cac-dind}"
CAC_DIND_SOCK_GID="${CAC_DIND_SOCK_GID:-${CAC_FAKE_GID:-1001}}"
DISABLE_IPV6="${DISABLE_IPV6:-1}"

# Never expose TCP 2375/2376 listeners on the sidecar; control plane is strictly Unix socket.
export DOCKER_TLS_CERTDIR=""

if [ "$DISABLE_IPV6" = "1" ]; then
  for p in \
    /proc/sys/net/ipv6/conf/all/disable_ipv6 \
    /proc/sys/net/ipv6/conf/default/disable_ipv6 \
    /proc/sys/net/ipv6/conf/lo/disable_ipv6
  do
    [ -w "$p" ] && printf '1\n' > "$p" 2>/dev/null || true
  done
fi

if [ -n "$CAC_DIND_GATEWAY_IP" ]; then
  lan_dev="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $2; exit}' || true)"
  lan_dev="${lan_dev%%@*}"
  lan_cidr="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $4; exit}' || true)"
  lan_ip="${lan_cidr%/*}"
  if [ -n "$lan_dev" ]; then
    ip -4 route replace default via "$CAC_DIND_GATEWAY_IP" dev "$lan_dev" 2>/dev/null || {
      echo "error: failed to set default route via gateway ${CAC_DIND_GATEWAY_IP}" >&2
      exit 1
    }
    # Block direct L2 probing of Docker internal bridge host-side IP (typically .1) so DinD stays fail-closed.
    net_cidr="$(ip -4 route show dev "$lan_dev" proto kernel scope link 2>/dev/null | awk '{print $1; exit}' || true)"
    net_addr="${net_cidr%/*}"
    net_prefix="${net_cidr#*/}"
    if [ -n "$net_addr" ] && [ -n "$net_prefix" ] && [ "$net_prefix" -le 30 ] 2>/dev/null; then
      bridge_ip="$(printf '%s\n' "$net_addr" | awk -F. 'NF==4 {printf "%d.%d.%d.%d\n", $1, $2, $3, $4+1}')"
      if [ -n "$bridge_ip" ] && [ "$bridge_ip" != "$CAC_DIND_GATEWAY_IP" ] && [ "$bridge_ip" != "$lan_ip" ]; then
        ip -4 route replace unreachable "${bridge_ip}/32" 2>/dev/null || true
      fi
    fi
  else
    ip -4 route replace default via "$CAC_DIND_GATEWAY_IP" 2>/dev/null || {
      echo "error: failed to set default route via gateway ${CAC_DIND_GATEWAY_IP}" >&2
      exit 1
    }
  fi
  printf 'nameserver %s\noptions ndots:0\n' "$CAC_DIND_GATEWAY_IP" > /etc/resolv.conf
fi

write_daemon_json() {
  target_path="$1"
  mkdir -p "$(dirname "$target_path")"
  cat > "$target_path" <<EOF
{
  "bip": "${CAC_DIND_BIP}",
  "default-address-pools": [
    {
      "base": "${CAC_DIND_POOL_BASE}",
      "size": ${CAC_DIND_POOL_SIZE}
    }
  ],
  "dns": ["${CAC_DIND_GATEWAY_IP}"],
  "ipv6": false,
  "features": {
    "buildkit": true
  },
  "live-restore": false
}
EOF
}

mkdir -p "$CAC_DIND_SOCK_DIR"
rm -f "${CAC_DIND_SOCK_DIR}/docker.sock"

if [ "$CAC_DIND_MODE" = "rootless" ]; then
  chown 1000:"${CAC_DIND_SOCK_GID}" "$CAC_DIND_SOCK_DIR"
  chmod 2770 "$CAC_DIND_SOCK_DIR"
  write_daemon_json /home/rootless/.config/docker/daemon.json
  chown -R 1000:1000 /home/rootless/.config /home/rootless/.local 2>/dev/null || true
  umask 007
  # Pass explicit `dockerd` as $1 so upstream dockerd-entrypoint.sh does NOT inject tcp://0.0.0.0:2375.
  exec su-exec rootless dockerd-entrypoint.sh \
    dockerd \
    --host="unix://${CAC_DIND_SOCK_DIR}/docker.sock" \
    "$@"
else
  chown 0:"${CAC_DIND_SOCK_GID}" "$CAC_DIND_SOCK_DIR"
  chmod 2750 "$CAC_DIND_SOCK_DIR"
  write_daemon_json /etc/docker/daemon.json
  # Pass explicit `dockerd` as $1 so upstream dockerd-entrypoint.sh does NOT inject tcp://0.0.0.0:2375 or /var/run/docker.sock.
  exec dockerd-entrypoint.sh \
    dockerd \
    --host="unix://${CAC_DIND_SOCK_DIR}/docker.sock" \
    --group="${CAC_DIND_SOCK_GID}" \
    "$@"
fi
