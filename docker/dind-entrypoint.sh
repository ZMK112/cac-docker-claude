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

case "$CAC_DIND_MODE" in
  privileged|rootless) ;;
  *)
    echo "error: invalid CAC_DIND_MODE: ${CAC_DIND_MODE} (expected privileged or rootless)" >&2
    exit 1
    ;;
esac

validate_ipv4() {
  printf '%s\n' "$1" | awk -F. 'NF==4 {for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i+0<0 || $i+0>255) exit 1; exit 0} {exit 1}'
}

validate_cidr() {
  ip_part="${1%/*}"
  mask_part="${1#*/}"
  [ "$ip_part" != "$1" ] || return 1
  validate_ipv4 "$ip_part" || return 1
  case "$mask_part" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$mask_part" -ge 0 ] && [ "$mask_part" -le 32 ]
}

cidrs_overlap() {
  awk -v a="$1" -v b="$2" '
    function parse(cidr,   p, o, ip, m, size, net) {
      split(cidr, p, "/")
      split(p[1], o, ".")
      ip = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
      m = p[2] + 0
      size = 2 ^ (32 - m)
      net = int(ip / size) * size
      return net " " (net + size - 1)
    }
    BEGIN {
      split(parse(a), r1, " ")
      split(parse(b), r2, " ")
      if (r1[1] <= r2[2] && r2[1] <= r1[2]) exit 0
      exit 1
    }
  '
}

if [ -n "$CAC_DIND_GATEWAY_IP" ] && ! validate_ipv4 "$CAC_DIND_GATEWAY_IP"; then
  echo "error: invalid CAC_DIND_GATEWAY_IP: ${CAC_DIND_GATEWAY_IP}" >&2
  exit 1
fi
validate_cidr "$CAC_DIND_BIP" || { echo "error: invalid CAC_DIND_BIP: ${CAC_DIND_BIP}" >&2; exit 1; }
validate_cidr "$CAC_DIND_POOL_BASE" || { echo "error: invalid CAC_DIND_POOL_BASE: ${CAC_DIND_POOL_BASE}" >&2; exit 1; }
case "$CAC_DIND_POOL_SIZE" in
  ''|*[!0-9]*) echo "error: invalid CAC_DIND_POOL_SIZE: ${CAC_DIND_POOL_SIZE}" >&2; exit 1 ;;
esac
if [ "$CAC_DIND_POOL_SIZE" -lt 8 ] || [ "$CAC_DIND_POOL_SIZE" -gt 30 ]; then
  echo "error: invalid CAC_DIND_POOL_SIZE: ${CAC_DIND_POOL_SIZE} (expected 8-30)" >&2
  exit 1
fi
pool_base_prefix="${CAC_DIND_POOL_BASE#*/}"
if [ "$CAC_DIND_POOL_SIZE" -lt "$pool_base_prefix" ]; then
  echo "error: CAC_DIND_POOL_SIZE (${CAC_DIND_POOL_SIZE}) must be >= prefix of CAC_DIND_POOL_BASE (${CAC_DIND_POOL_BASE})" >&2
  exit 1
fi
if cidrs_overlap "$CAC_DIND_BIP" "$CAC_DIND_POOL_BASE"; then
  echo "error: CAC_DIND_BIP (${CAC_DIND_BIP}) overlaps CAC_DIND_POOL_BASE (${CAC_DIND_POOL_BASE})" >&2
  exit 1
fi
if [ "$CAC_DIND_MODE" = "rootless" ]; then
  if cidrs_overlap "$CAC_DIND_BIP" "10.0.2.0/24" || cidrs_overlap "$CAC_DIND_POOL_BASE" "10.0.2.0/24"; then
    echo "error: DinD bridge/pool overlaps rootless slirp4netns subnet 10.0.2.0/24" >&2
    exit 1
  fi
fi
for peer_cidr in "${CAC_DIND_LAN_SUBNET:-}" "${CAC_LAN_SUBNET:-}" "${TUN_ADDRESS:-}"; do
  [ -n "$peer_cidr" ] || continue
  validate_cidr "$peer_cidr" || continue
  if cidrs_overlap "$CAC_DIND_BIP" "$peer_cidr" || cidrs_overlap "$CAC_DIND_POOL_BASE" "$peer_cidr"; then
    echo "error: DinD bridge/pool (${CAC_DIND_BIP}, ${CAC_DIND_POOL_BASE}) overlaps ${peer_cidr}" >&2
    exit 1
  fi
done
case "$CAC_DIND_SOCK_GID" in
  ''|*[!0-9]*) echo "error: invalid CAC_DIND_SOCK_GID: ${CAC_DIND_SOCK_GID}" >&2; exit 1 ;;
esac
if [ "$CAC_DIND_SOCK_GID" -lt 1 ] || [ "$CAC_DIND_SOCK_GID" -ge 100000 ]; then
  echo "error: invalid CAC_DIND_SOCK_GID: ${CAC_DIND_SOCK_GID} (expected 1-99999)" >&2
  exit 1
fi

if [ "$DISABLE_IPV6" = "1" ]; then
  for p in \
    /proc/sys/net/ipv6/conf/all/disable_ipv6 \
    /proc/sys/net/ipv6/conf/default/disable_ipv6 \
    /proc/sys/net/ipv6/conf/lo/disable_ipv6 \
    /proc/sys/net/ipv6/conf/*/disable_ipv6
  do
    { [ -w "$p" ] && printf '1\n' > "$p"; } 2>/dev/null || true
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
  dns_line=""
  if [ -n "$CAC_DIND_GATEWAY_IP" ]; then
    dns_line="  \"dns\": [\"${CAC_DIND_GATEWAY_IP}\"],"
  fi
  {
    printf '{\n'
    printf '  "bip": "%s",\n' "${CAC_DIND_BIP}"
    printf '  "default-address-pools": [\n'
    printf '    {\n'
    printf '      "base": "%s",\n' "${CAC_DIND_POOL_BASE}"
    printf '      "size": %s\n' "${CAC_DIND_POOL_SIZE}"
    printf '    }\n'
    printf '  ],\n'
    if [ -n "$dns_line" ]; then
      printf '%s\n' "$dns_line"
    fi
    printf '  "ipv6": false,\n'
    printf '  "features": {\n'
    printf '    "buildkit": true\n'
    printf '  },\n'
    printf '  "live-restore": false\n'
    printf '}\n'
  } > "$target_path"
}

mkdir -p "$CAC_DIND_SOCK_DIR"
rm -f "${CAC_DIND_SOCK_DIR}/docker.sock"

if [ "$CAC_DIND_MODE" = "rootless" ]; then
  # Align rootless primary GID with CAC_DIND_SOCK_GID so newuidmap pw_gid matches
  # and dockerd (--group="") creates /run/cac-dind/docker.sock owned by 1000:CAC_DIND_SOCK_GID (0660).
  cur_rootless_gid="$(awk -F: '$1=="rootless"{print $4; exit}' /etc/passwd 2>/dev/null || true)"
  if [ "$cur_rootless_gid" != "$CAC_DIND_SOCK_GID" ]; then
    sed -i "s|^rootless:x:1000:[0-9]*:|rootless:x:1000:${CAC_DIND_SOCK_GID}:|" /etc/passwd
    if ! grep -qE "^[^:]+:x:${CAC_DIND_SOCK_GID}:" /etc/group; then
      sed -i "s|^rootless:x:[0-9]*:|rootless:x:${CAC_DIND_SOCK_GID}:|" /etc/group
    fi
  fi
  chown 1000:"${CAC_DIND_SOCK_GID}" "$CAC_DIND_SOCK_DIR"
  chmod 2750 "$CAC_DIND_SOCK_DIR"
  write_daemon_json /home/rootless/.config/docker/daemon.json
  mkdir -p /home/rootless/.local/share/docker /run/user/1000
  # Only chown .config recursively; never recursively chown /home/rootless/.local/share/docker
  # because rootless image layers and container volumes use mapped subordinate UIDs (100000+).
  chown -R 1000:"${CAC_DIND_SOCK_GID}" /home/rootless/.config 2>/dev/null || true
  chown 1000:"${CAC_DIND_SOCK_GID}" /home/rootless /home/rootless/.local /home/rootless/.local/share /home/rootless/.local/share/docker 2>/dev/null || true
  chown 1000:"${CAC_DIND_SOCK_GID}" /run/user/1000
  chmod 0700 /run/user/1000
  umask 007
  aa_userns_path="${CAC_APPARMOR_USERNS_SYSCTL_PATH:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"
  if [ -r "$aa_userns_path" ] && [ "$(tr -d ' \t\r\n' < "$aa_userns_path" 2>/dev/null || true)" = "1" ]; then
    if ! command -v unshare >/dev/null 2>&1 || ! su-exec rootless unshare --user --map-root-user --pid --fork --mount-proc true >/dev/null 2>&1; then
      echo "error: host kernel restricts unprivileged user namespaces (kernel.apparmor_restrict_unprivileged_userns=1, Ubuntu 24.04+ default), which blocks rootlesskit." >&2
      echo "hint: on the Linux host, persist the sysctl override:" >&2
      echo "  echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-cac-userns.conf" >&2
      echo "  sudo sysctl -p /etc/sysctl.d/99-cac-userns.conf" >&2
      echo "hint: or switch DinD mode on the host: cac docker dind on --mode privileged --allow-linux-privileged (or: cac docker dind off)" >&2
      exit 1
    fi
  fi
  # Pass explicit `dockerd` as $1 so upstream dockerd-entrypoint.sh does NOT inject tcp://0.0.0.0:2375.
  # Pass `--group=""` so dockerd skips chowning the socket to Alpine's `docker` group (2375), which fails
  # or mismatches CAC_DIND_SOCK_GID inside rootlesskit's user namespace.
  # Explicitly reset HOME/USER/XDG_RUNTIME_DIR because `su-exec` preserves root's environment.
  exec env \
    HOME=/home/rootless \
    USER=rootless \
    XDG_RUNTIME_DIR=/run/user/1000 \
    su-exec rootless dockerd-entrypoint.sh \
    dockerd \
    --host="unix://${CAC_DIND_SOCK_DIR}/docker.sock" \
    --group="" \
    "$@"
elif [ "$CAC_DIND_MODE" = "privileged" ]; then
  chown 0:"${CAC_DIND_SOCK_GID}" "$CAC_DIND_SOCK_DIR"
  chmod 2750 "$CAC_DIND_SOCK_DIR"
  write_daemon_json /etc/docker/daemon.json
  # Pass explicit `dockerd` as $1 so upstream dockerd-entrypoint.sh does NOT inject tcp://0.0.0.0:2375 or /var/run/docker.sock.
  exec dockerd-entrypoint.sh \
    dockerd \
    --host="unix://${CAC_DIND_SOCK_DIR}/docker.sock" \
    --group="${CAC_DIND_SOCK_GID}" \
    "$@"
else
  echo "error: unsupported CAC_DIND_MODE: ${CAC_DIND_MODE}" >&2
  exit 1
fi
