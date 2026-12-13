#!/usr/bin/env bash
# Gateway router container entrypoint: runs sing-box TUN + LAN DNS + external SSH forwarding.
# Keeps all proxy binaries, configs, TUN interfaces, and routing rules strictly isolated from the main container.
set -euo pipefail

SINGBOX_ENABLE="${SINGBOX_ENABLE:-1}"
DISABLE_IPV6="${DISABLE_IPV6:-1}"
CAC_ENABLE_SSH="${CAC_ENABLE_SSH:-1}"
CAC_SSH_CONTAINER_PORT="${CAC_SSH_CONTAINER_PORT:-22}"
CAC_SSH_MAX_CONN="${CAC_SSH_MAX_CONN:-64}"
CAC_GATEWAY_IP="${CAC_GATEWAY_IP:-192.168.188.2}"
CAC_MAIN_IP="${CAC_MAIN_IP:-192.168.188.10}"
CAC_LAN_SUBNET="${CAC_LAN_SUBNET:-192.168.188.0/24}"
CAC_ENABLE_DIND="${CAC_ENABLE_DIND:-0}"
CAC_DIND_GATEWAY_IP="${CAC_DIND_GATEWAY_IP:-}"
CAC_DIND_LAN_SUBNET="${CAC_DIND_LAN_SUBNET:-}"
CAC_DIND_IP="${CAC_DIND_IP:-}"
CAC_NET_SECRET_FILE="${CAC_NET_SECRET_FILE:-/run/cac-secrets/net.env}"
CAC_NET_READY_FILE="/run/cac-net/ready"
CAC_NET_INSTANCE_ID="$(awk '{print $22}' /proc/1/stat)"

_SINGBOX_PID=""
_SOCAT_PID=""
_KEEPALIVE_PID=""
_PROXY_ROUTE_SPECS=()
_WAN_ROUTE_SPECS=()
_NET_PROXY_URI="${PROXY_URI:-}"
_NET_SINGBOX_B64="${CAC_SINGBOX_CONFIG_B64:-}"

unset ALL_PROXY HTTP_PROXY HTTPS_PROXY all_proxy http_proxy https_proxy \
      NO_PROXY no_proxy PROXY_URI CAC_SINGBOX_CONFIG_B64 2>/dev/null || true

read_net_secret_key() {
  local key="$1"
  [[ -r "$CAC_NET_SECRET_FILE" && -f "$CAC_NET_SECRET_FILE" ]] || return 0
  python3 - "$CAC_NET_SECRET_FILE" "$key" <<'PY'
from pathlib import Path
import sys
from ccimage.dotenv import parse

data = dict(parse(Path(sys.argv[1])))
if sys.argv[2] in data:
    sys.stdout.write(data[sys.argv[2]])
PY
}

if [[ -z "$_NET_PROXY_URI" ]]; then
  _NET_PROXY_URI="$(read_net_secret_key PROXY_URI)"
fi
if [[ -z "$_NET_SINGBOX_B64" ]]; then
  _NET_SINGBOX_B64="$(read_net_secret_key CAC_SINGBOX_CONFIG_B64)"
fi

mkdir -p /run/cac-net /etc/sing-box
chmod 0700 /etc/sing-box
rm -f "$CAC_NET_READY_FILE"

if ! command -v nft >/dev/null 2>&1; then
  echo "nftables binary is required in gateway container for fail-closed kill-switch" >&2
  exit 1
fi

# Hold IPv4 forwarding closed whenever /proc/sys is writable until nftables kill-switch is verified active.
if [[ -w /proc/sys/net/ipv4/ip_forward ]]; then
  printf '0\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
fi

if [[ "$DISABLE_IPV6" == "1" ]]; then
  sysctl -w net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true
  sysctl -w net.ipv6.conf.default.disable_ipv6=1 2>/dev/null || true
  sysctl -w net.ipv6.conf.lo.disable_ipv6=1 2>/dev/null || true
  for _v6 in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
    [[ -w "$_v6" ]] && printf '1\n' > "$_v6" 2>/dev/null || true
  done
  nft delete table ip6 cac_block_v6 2>/dev/null || true
  nft -f - <<'EOF' || { echo "Failed to install IPv6 block nftables rules" >&2; exit 1; }
table ip6 cac_block_v6 {
  chain input   { type filter hook input priority filter; policy drop; }
  chain forward { type filter hook forward priority filter; policy drop; }
  chain output  { type filter hook output priority filter; policy drop; }
}
EOF
  nft list table ip6 cac_block_v6 >/dev/null 2>&1 || {
    echo "IPv6 block nftables table verification failed" >&2
    exit 1
  }
fi

# Install and verify hard kill-switch (fail-closed forward + internal SSH port guard) BEFORE forwarding traffic.
install_killswitch() {
  local lan_dev="" dind_dev="" forward_extra="" input_rules="" ssh_port="${CAC_SSH_CONTAINER_PORT:-22}"
  if [[ -n "${CAC_GATEWAY_IP:-}" ]]; then
    lan_dev="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$CAC_GATEWAY_IP" '$4 ~ ("^" ip "/") {print $2; exit}' || true)"
    lan_dev="${lan_dev%%@*}"
  fi
  if [[ "$CAC_ENABLE_DIND" == "1" && -n "${CAC_DIND_GATEWAY_IP:-}" ]]; then
    dind_dev="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$CAC_DIND_GATEWAY_IP" '$4 ~ ("^" ip "/") {print $2; exit}' || true)"
    dind_dev="${dind_dev%%@*}"
  fi

  # When isolated DinD is enabled, permit strictly scoped one-way stateful traffic
  # from workstation ($CAC_MAIN_IP) -> DinD engine ($CAC_DIND_IP) across the two
  # internal-only LAN interfaces so published container ports (`dind:<port>`,
  # TESTCONTAINERS_HOST_OVERRIDE=dind) work without weakening WAN fail-closed isolation
  # or permitting DinD containers to initiate connections back to the workstation.
  if [[ "$CAC_ENABLE_DIND" == "1" ]]; then
    if [[ -n "$lan_dev" && -n "$dind_dev" && "$lan_dev" != "$dind_dev" ]] &&
       [[ "${CAC_MAIN_IP:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] &&
       [[ "${CAC_DIND_IP:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      forward_extra+="    iifname \"${lan_dev}\" oifname \"${dind_dev}\" ip saddr ${CAC_MAIN_IP} ip daddr ${CAC_DIND_IP} accept"$'\n'
      forward_extra+="    iifname \"${dind_dev}\" oifname \"${lan_dev}\" ip saddr ${CAC_DIND_IP} ip daddr ${CAC_MAIN_IP} ct state established,related accept"$'\n'
    else
      echo "Warning: skipping workstation->DinD forward rule (unresolved LAN/DinD interfaces or IPs)" >&2
    fi
  fi

  # Prevent internal LAN/DinD containers from reaching the gateway's external SSH forwarder
  # (socat listens on TCP :22 for WAN-published host SSH only; outbound SSH to external hosts
  # is already redirected to sing-box's ephemeral port in dstnat or routed via tun0).
  if [[ "$CAC_ENABLE_SSH" == "1" && "$ssh_port" =~ ^[0-9]+$ ]]; then
    if [[ -n "$lan_dev" ]]; then
      input_rules+="    iifname \"${lan_dev}\" tcp dport ${ssh_port} drop"$'\n'
    fi
    if [[ "$CAC_ENABLE_DIND" == "1" ]]; then
      if [[ -n "$dind_dev" ]]; then
        input_rules+="    iifname \"${dind_dev}\" tcp dport ${ssh_port} drop"$'\n'
      elif [[ -n "${CAC_DIND_LAN_SUBNET:-}" ]]; then
        input_rules+="    ip saddr ${CAC_DIND_LAN_SUBNET} tcp dport ${ssh_port} drop"$'\n'
      fi
    fi
  fi

  nft delete table inet cac_killswitch 2>/dev/null || true
  nft -f - <<EOF || { echo "Failed to install gateway forward kill-switch" >&2; exit 1; }
table inet cac_killswitch {
  chain input {
    type filter hook input priority filter; policy accept;
${input_rules}  }
  chain forward {
    type filter hook forward priority filter; policy drop;
    iifname "tun0" accept
    oifname "tun0" accept
${forward_extra}  }
}
EOF
  nft list chain inet cac_killswitch forward >/dev/null 2>&1 || {
    echo "Gateway forward kill-switch verification failed" >&2
    exit 1
  }
  nft list chain inet cac_killswitch input >/dev/null 2>&1 || {
    echo "Gateway input kill-switch verification failed" >&2
    exit 1
  }
}

install_killswitch

# Enable IPv4 forwarding and loose rp_filter (pre-set via compose sysctls when non-privileged).
if [[ -w /proc/sys/net/ipv4/ip_forward ]]; then
  sysctl -w net.ipv4.ip_forward=1 >/dev/null || { echo "Failed to enable net.ipv4.ip_forward" >&2; exit 1; }
fi
if [[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)" != "1" ]]; then
  echo "Gateway net.ipv4.ip_forward is not enabled" >&2
  exit 1
fi
sysctl -w net.ipv4.conf.all.rp_filter=0 2>/dev/null || true
sysctl -w net.ipv4.conf.default.rp_filter=0 2>/dev/null || true
for _rp in /proc/sys/net/ipv4/conf/*/rp_filter; do
  [[ -w "$_rp" ]] && printf '0\n' > "$_rp" 2>/dev/null || true
done

apply_or_verify_sysctl() {
  local key="$1" desired="$2"
  local proc_root="${CAC_PROC_SYS_ROOT:-/proc/sys}"
  local path="${proc_root}/${key//./\/}"
  local current=""
  if [[ -r "$path" ]]; then
    current="$(tr -d '\r\n' < "$path" 2>/dev/null || true)"
  fi
  if [[ "$current" == "$desired" ]]; then
    _TUNING_ACTIVE+=("${key}=${desired}")
    return 0
  fi
  if [[ -w "$path" ]]; then
    if [[ "$proc_root" == "/proc/sys" ]] && command -v sysctl >/dev/null 2>&1; then
      sysctl -w "${key}=${desired}" >/dev/null 2>&1 || true
    else
      printf '%s\n' "$desired" > "$path" 2>/dev/null || true
    fi
    current="$(tr -d '\r\n' < "$path" 2>/dev/null || true)"
    if [[ "$current" == "$desired" ]]; then
      _TUNING_ACTIVE+=("${key}=${desired}")
      return 0
    fi
    _TUNING_FAILED+=("${key}=${desired}(actual=${current:-unknown})")
    return 1
  fi
  _TUNING_SKIPPED_RO+=("${key}=${desired}(actual=${current:-unknown})")
  return 1
}

apply_net_tuning() {
  [[ "${CAC_NET_TUNING:-0}" == "1" ]] || return 0
  local proc_root="${CAC_PROC_SYS_ROOT:-/proc/sys}"
  _TUNING_ACTIVE=()
  _TUNING_SKIPPED_RO=()
  _TUNING_FAILED=()

  apply_or_verify_sysctl net.ipv4.tcp_fastopen "${CAC_TCP_FASTOPEN:-3}" || true
  apply_or_verify_sysctl net.ipv4.tcp_mtu_probing "${CAC_TCP_MTU_PROBING:-1}" || true
  apply_or_verify_sysctl net.ipv4.tcp_keepalive_time "${CAC_TCP_KEEPALIVE_TIME:-600}" || true
  apply_or_verify_sysctl net.ipv4.tcp_keepalive_intvl "${CAC_TCP_KEEPALIVE_INTVL:-30}" || true
  apply_or_verify_sysctl net.ipv4.tcp_keepalive_probes "${CAC_TCP_KEEPALIVE_PROBES:-5}" || true

  local bbr_mode="${CAC_NET_TUNING_BBR:-auto}" available=""
  available="$(tr -d '\r\n' < "${proc_root}/net/ipv4/tcp_available_congestion_control" 2>/dev/null || true)"
  case "$bbr_mode" in
    0|false|False|FALSE|off|OFF) ;;
    1|true|True|TRUE|on|ON|auto|"")
      if grep -qw bbr <<<"$available"; then
        apply_or_verify_sysctl net.ipv4.tcp_congestion_control bbr || true
      else
        echo "Gateway TCP BBR skipped (mode=${bbr_mode}): kernel exposes '${available:-none}'"
      fi
      ;;
  esac

  if (( ${#_TUNING_ACTIVE[@]} > 0 )); then
    echo "Gateway TCP tuning active: ${_TUNING_ACTIVE[*]}"
  fi
  if (( ${#_TUNING_SKIPPED_RO[@]} > 0 )); then
    echo "Warning: gateway TCP tuning skipped on read-only /proc/sys: ${_TUNING_SKIPPED_RO[*]} (apply via docker/docker-compose.net-tuning.yml or Compose sysctls)" >&2
  fi
  if (( ${#_TUNING_FAILED[@]} > 0 )); then
    echo "Warning: gateway TCP tuning failed to apply: ${_TUNING_FAILED[*]}" >&2
  fi
}

apply_net_tuning

apply_net_qos() {
  local qos_mode="${CAC_NET_QOS:-auto}"
  case "$qos_mode" in
    0|false|False|FALSE|off|OFF) return 0 ;;
    1|true|True|TRUE|on|ON|auto|"") ;;
    *)
      echo "Warning: ignoring unrecognized CAC_NET_QOS='${qos_mode}' (expected auto|1|0)" >&2
      return 0
      ;;
  esac

  if ! command -v tc >/dev/null 2>&1; then
    [[ "$qos_mode" == "auto" || -z "$qos_mode" ]] || echo "Warning: tc binary missing; skipping gateway QoS" >&2
    return 0
  fi

  local -a applied=() skipped=()
  local seen_devs=" " spec dev dind_dev="" rate="" burst="" latency="" wan_qdisc="fq_codel" tcp_cc=""
  local proc_root="${CAC_PROC_SYS_ROOT:-/proc/sys}"
  tcp_cc="$(tr -d '\r\n' < "${proc_root}/net/ipv4/tcp_congestion_control" 2>/dev/null || true)"
  if [[ "$tcp_cc" == "bbr" ]]; then
    wan_qdisc="fq"
  fi

  for spec in "${_WAN_ROUTE_SPECS[@]}"; do
    IFS='|' read -r dev _ _ <<<"$spec"
    [[ -n "$dev" && "$dev" != "lo" && "$dev" != "tun0" ]] || continue
    [[ "$seen_devs" == *" ${dev} "* ]] && continue
    seen_devs+="${dev} "
    if tc qdisc replace dev "$dev" root "$wan_qdisc" 2>/dev/null; then
      applied+=("${dev}:${wan_qdisc}")
    elif [[ "$wan_qdisc" != "fq_codel" ]] && tc qdisc replace dev "$dev" root fq_codel 2>/dev/null; then
      applied+=("${dev}:fq_codel")
    else
      skipped+=("${dev}")
    fi
  done

  if [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_GATEWAY_IP" ]]; then
    dind_dev="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$CAC_DIND_GATEWAY_IP" '$4 ~ ("^" ip "/") {print $2; exit}' || true)"
    if [[ -n "$dind_dev" && "$dind_dev" != "lo" && "$dind_dev" != "tun0" && "$seen_devs" != *" ${dind_dev} "* ]]; then
      seen_devs+="${dind_dev} "
      rate="$(printf '%s' "${CAC_DIND_EGRESS_RATE:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
      if [[ -n "$rate" ]]; then
        burst="$(printf '%s' "${CAC_DIND_EGRESS_BURST:-256kbit}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
        latency="$(printf '%s' "${CAC_DIND_EGRESS_LATENCY:-50ms}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
        if [[ ! "$rate" =~ ^[0-9]+(\.[0-9]+)?(kbit|mbit|gbit|kbps|mbps|gbps)$ ]]; then
          echo "Warning: ignoring invalid CAC_DIND_EGRESS_RATE='${CAC_DIND_EGRESS_RATE}' (expected e.g. 50mbit); applying fq_codel only on ${dind_dev}" >&2
          rate=""
        else
          [[ "$burst" =~ ^[0-9]+(b|kb|mb|kbit|mbit|k|m)?$ ]] || burst="256kbit"
          [[ "$latency" =~ ^[0-9]+(us|ms|s)$ ]] || latency="50ms"
        fi
      fi
      if [[ -n "$rate" ]]; then
        if tc qdisc replace dev "$dind_dev" root handle 1: tbf rate "$rate" burst "$burst" latency "$latency" 2>/dev/null; then
          if tc qdisc replace dev "$dind_dev" parent 1:1 handle 10: fq_codel 2>/dev/null; then
            applied+=("${dind_dev}:tbf(${rate})+fq_codel")
          else
            applied+=("${dind_dev}:tbf(${rate})")
          fi
        elif tc qdisc replace dev "$dind_dev" root fq_codel 2>/dev/null; then
          echo "Warning: tbf qdisc unavailable for CAC_DIND_EGRESS_RATE=${rate} on ${dind_dev}; fell back to fq_codel" >&2
          applied+=("${dind_dev}:fq_codel")
        else
          skipped+=("${dind_dev}")
        fi
      else
        if tc qdisc replace dev "$dind_dev" root fq_codel 2>/dev/null; then
          applied+=("${dind_dev}:fq_codel")
        else
          skipped+=("${dind_dev}")
        fi
      fi
    fi
  fi

  if (( ${#applied[@]} > 0 )); then
    echo "Gateway QoS active: ${applied[*]}"
  fi
  if (( ${#skipped[@]} > 0 )); then
    if [[ "$qos_mode" == "auto" || -z "$qos_mode" ]]; then
      echo "Gateway QoS skipped on ${skipped[*]} (kernel qdisc module unavailable)"
    else
      echo "Warning: gateway QoS could not be applied on ${skipped[*]} (kernel qdisc module unavailable)" >&2
    fi
  fi
}

capture_wan_routes() {
  local tid=100 line dev cidr ip_addr net_gw default_gw route_line
  _WAN_ROUTE_SPECS=()
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    dev="$(awk '{print $2}' <<<"$line")"
    cidr="$(awk '{print $4}' <<<"$line")"
    [[ -n "$dev" && -n "$cidr" && "$dev" != "lo" && "$dev" != "tun0" ]] || continue
    ip_addr="${cidr%/*}"
    # Skip the internal LAN interface(s); external SSH arrives on WAN interface(s).
    [[ "$ip_addr" == "$CAC_GATEWAY_IP" ]] && continue
    [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_GATEWAY_IP" && "$ip_addr" == "$CAC_DIND_GATEWAY_IP" ]] && continue
    ip -4 route flush table "$tid" 2>/dev/null || true

    while IFS= read -r route_line; do
      [[ -n "$route_line" ]] || continue
      if [[ "$route_line" == *" dev "* ]]; then
        # shellcheck disable=SC2086
        ip -4 route replace $route_line table "$tid" 2>/dev/null || true
      else
        # shellcheck disable=SC2086
        ip -4 route replace $route_line dev "$dev" table "$tid" 2>/dev/null || true
      fi
    done < <(ip -4 route show dev "$dev" 2>/dev/null || true)

    default_gw="$(ip -4 route show default dev "$dev" 2>/dev/null | awk '/via/{print $3; exit}' || true)"
    if [[ -z "$default_gw" ]]; then
      net_gw="$(python3 - "$cidr" <<'PY' 2>/dev/null || true
import ipaddress, sys
net = ipaddress.ip_interface(sys.argv[1]).network
if net.prefixlen <= 30:
    print(str(net.network_address + 1))
PY
)"
      [[ -n "$net_gw" && "$net_gw" != "$ip_addr" ]] && default_gw="$net_gw"
    fi
    if [[ -n "$default_gw" ]]; then
      ip -4 route replace default via "$default_gw" dev "$dev" src "$ip_addr" table "$tid" 2>/dev/null || \
        ip -4 route replace default via "$default_gw" dev "$dev" table "$tid" 2>/dev/null || true
    fi
    _WAN_ROUTE_SPECS+=("${dev}|${ip_addr}|${tid}")
    tid=$((tid + 1))
  done < <(ip -o -4 addr show scope global 2>/dev/null || true)
}

install_ssh_bypass_routes() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  local port="${CAC_SSH_CONTAINER_PORT:-22}"
  local spec dev ip_addr tid pref=85 used_sport_rule=0 chain_name

  if command -v nft >/dev/null 2>&1 && nft list table inet sing-box >/dev/null 2>&1; then
    while IFS= read -r chain_name; do
      [[ -n "$chain_name" ]] || continue
      case "$chain_name" in
        *output*)
          for spec in "${_WAN_ROUTE_SPECS[@]}"; do
            IFS='|' read -r dev ip_addr tid <<<"$spec"
            [[ -n "$ip_addr" ]] || continue
            nft insert rule inet sing-box "$chain_name" ip saddr "$ip_addr" tcp sport "$port" accept 2>/dev/null || true
          done
          nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_LAN_SUBNET" accept 2>/dev/null || true
          [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_LAN_SUBNET" ]] && \
            nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_DIND_LAN_SUBNET" accept 2>/dev/null || true
          ;;
        *prerouting*|*input*)
          # Scope inbound SSH bypass strictly to the gateway's own WAN IP(s) so outbound
          # SSH (e.g. git@github.com:22) from `cac`/`dind` still routes through sing-box.
          for spec in "${_WAN_ROUTE_SPECS[@]}"; do
            IFS='|' read -r dev ip_addr tid <<<"$spec"
            [[ -n "$ip_addr" ]] || continue
            nft insert rule inet sing-box "$chain_name" ip daddr "$ip_addr" tcp dport "$port" accept 2>/dev/null || true
          done
          nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_LAN_SUBNET" accept 2>/dev/null || true
          [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_LAN_SUBNET" ]] && \
            nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_DIND_LAN_SUBNET" accept 2>/dev/null || true
          ;;
      esac
    done < <(nft list table inet sing-box 2>/dev/null | awk '/^[[:space:]]*chain[[:space:]]+/ {print $2}')
  fi

  for spec in "${_WAN_ROUTE_SPECS[@]}"; do
    IFS='|' read -r dev ip_addr tid <<<"$spec"
    [[ -n "$ip_addr" && -n "$tid" ]] || continue
    ip -4 rule del pref "$pref" 2>/dev/null || true
    if ip -4 rule add pref "$pref" from "${ip_addr}/32" ipproto tcp sport "$port" lookup "$tid" 2>/dev/null; then
      used_sport_rule=1
    fi
    pref=$((pref + 1))
  done

  if [[ "$used_sport_rule" -eq 0 ]] && command -v nft >/dev/null 2>&1; then
    local bypass_rules=""
    for spec in "${_WAN_ROUTE_SPECS[@]}"; do
      IFS='|' read -r dev ip_addr tid <<<"$spec"
      [[ -n "$ip_addr" ]] || continue
      bypass_rules+="    ip saddr ${ip_addr} tcp sport ${port} meta mark set 0x1022"$'\n'
    done
    if [[ -n "$bypass_rules" ]]; then
      nft delete table inet cac_ssh_bypass 2>/dev/null || true
      nft -f - <<EOF 2>/dev/null || true
table inet cac_ssh_bypass {
  chain output {
    type route hook output priority mangle - 20; policy accept;
${bypass_rules}  }
}
EOF
    fi
    pref=85
    for spec in "${_WAN_ROUTE_SPECS[@]}"; do
      IFS='|' read -r dev ip_addr tid <<<"$spec"
      [[ -n "$ip_addr" && -n "$tid" ]] || continue
      ip -4 rule del pref "$pref" 2>/dev/null || true
      ip -4 rule add pref "$pref" from "${ip_addr}/32" fwmark 0x1022 lookup "$tid" 2>/dev/null || true
      pref=$((pref + 1))
    done
  fi
}

proxy_host_targets() {
  if [[ -n "$_NET_SINGBOX_B64" ]]; then
    python3 - "$_NET_SINGBOX_B64" <<'PY' 2>/dev/null || true
import base64, json, sys
raw = sys.argv[1]
cfg = json.loads(base64.b64decode(raw).decode("utf-8"))
seen = set()
for out in cfg.get("outbounds") or []:
    if not isinstance(out, dict) or out.get("detour"):
        continue
    server = str(out.get("server") or "").strip()
    if server and server not in seen:
        seen.add(server)
        print(server)
PY
    return 0
  fi

  local proxy="$_NET_PROXY_URI"
  [[ -z "$proxy" ]] && return 0
  python3 - "$proxy" <<'PY' 2>/dev/null || true
import sys
from ccimage.protocols import parse
try:
    cfg = parse(sys.argv[1])
except Exception:
    raise SystemExit(0)
if cfg.server:
    print(cfg.server)
PY
}

capture_named_route() {
  local target="$1" resolved="" route_line="" host_alias=""
  [[ -z "$target" ]] && return 0
  if [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    resolved="$target"
  else
    resolved="$(getent ahostsv4 "$target" 2>/dev/null | awk 'NR==1{print $1}' || true)"
    host_alias="$target"
  fi
  [[ -z "$resolved" ]] && return 0

  route_line="$(ip -4 route get "$resolved" 2>/dev/null | head -n1 || true)"
  [[ -z "$route_line" ]] && return 0

  local dev via src
  dev="$(awk '{for (i = 1; i <= NF; i++) if ($i == "dev") {print $(i + 1); exit}}' <<<"$route_line")"
  via="$(awk '{for (i = 1; i <= NF; i++) if ($i == "via") {print $(i + 1); exit}}' <<<"$route_line")"
  src="$(awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<<"$route_line")"
  [[ -z "$dev" ]] && return 0
  printf '%s|%s|%s|%s|%s\n' "${resolved}/32" "$dev" "$via" "$src" "$host_alias"
}

pin_named_route() {
  local spec="$1"
  [[ -z "$spec" ]] && return 0
  local dst dev via src host
  IFS='|' read -r dst dev via src host <<<"$spec"
  [[ -z "$dst" || -z "$dev" ]] && return 0

  local cmd=(ip route replace "$dst" dev "$dev")
  [[ -n "$via" ]] && cmd+=(via "$via")
  [[ -n "$src" ]] && cmd+=(src "$src")
  "${cmd[@]}" 2>/dev/null || true
  if [[ -n "$host" ]]; then
    grep -qE "(^|[[:space:]])${host}([[:space:]]|$)" /etc/hosts 2>/dev/null || \
      printf '%s %s\n' "${dst%/32}" "$host" >> /etc/hosts
  fi
}

patch_gateway_singbox_config() {
  # Ensure base64 Mihomo configs also expose LAN DNS (CAC_GATEWAY_IP:53 + optional DinD LAN DNS),
  # exclude internal LAN subnet(s) from tun0, allow configured/default private LAN + Tailscale CIDRs,
  # and reject unapproved private/link-local destinations (such as 169.254.0.0/16 metadata).
  python3 - "$1" "$CAC_GATEWAY_IP" "$CAC_LAN_SUBNET" "${CAC_ENABLE_DIND:-0}" "${CAC_DIND_GATEWAY_IP:-}" "${CAC_DIND_LAN_SUBNET:-}" "${CAC_DIND_IP:-}" <<'PY'
import ipaddress, json, os, sys

DEFAULT_ALLOW_LAN_CIDRS = (
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "100.64.0.0/10",
)

path, gw_ip, lan_subnet, dind_enabled_raw, dind_gw_ip, dind_lan_subnet, dind_ip = sys.argv[1:8]
dind_enabled = dind_enabled_raw == "1"
with open(path, "r", encoding="utf-8") as fh:
    cfg = json.load(fh)

inbounds = cfg.setdefault("inbounds", [])
for ib in inbounds:
    if ib.get("type") == "tun":
        excludes = list(ib.get("route_exclude_address") or [])
        if lan_subnet and lan_subnet not in excludes:
            excludes.append(lan_subnet)
        if dind_enabled and dind_lan_subnet and dind_lan_subnet not in excludes:
            excludes.append(dind_lan_subnet)
        ib["route_exclude_address"] = excludes

if not any(ib.get("tag") == "dns-in" for ib in inbounds):
    inbounds.append({
        "type": "direct",
        "tag": "dns-in",
        "listen": gw_ip,
        "listen_port": 53,
    })

if dind_enabled and dind_gw_ip and dind_gw_ip != gw_ip and not any(ib.get("tag") == "dns-in-dind" for ib in inbounds):
    inbounds.append({
        "type": "direct",
        "tag": "dns-in-dind",
        "listen": dind_gw_ip,
        "listen_port": 53,
    })

route = cfg.setdefault("route", {})
rules = list(route.get("rules") or [])
if not any(r.get("inbound") == "dns-in" or (isinstance(r.get("inbound"), list) and "dns-in" in r.get("inbound")) for r in rules):
    rules.insert(0, {"inbound": "dns-in", "action": "hijack-dns"})
if dind_enabled and dind_gw_ip and dind_gw_ip != gw_ip:
    if not any(r.get("inbound") == "dns-in-dind" or (isinstance(r.get("inbound"), list) and "dns-in-dind" in r.get("inbound")) for r in rules):
        rules.insert(1, {"inbound": "dns-in-dind", "action": "hijack-dns"})

direct_tag = next((o.get("tag") for o in cfg.get("outbounds", []) if o.get("type") == "direct"), "direct")
if "CAC_ALLOW_LAN_CIDRS" in os.environ:
    raw_allow = os.environ["CAC_ALLOW_LAN_CIDRS"]
else:
    raw_allow = ",".join(DEFAULT_ALLOW_LAN_CIDRS)

allow_cidrs = []
seen_allow = set()
for part in raw_allow.split(","):
    part = part.strip()
    if part:
        norm = str(ipaddress.ip_network(part, strict=False))
        if norm not in seen_allow:
            seen_allow.add(norm)
            allow_cidrs.append(norm)
if dind_enabled and dind_ip:
    dind_cidr = str(ipaddress.ip_network(f"{dind_ip}/32", strict=False))
    if dind_cidr not in seen_allow:
        seen_allow.add(dind_cidr)
        allow_cidrs.append(dind_cidr)

# Strip legacy broad metadata/lan_subnet direct rules and enforce reject on unapproved private/link-local IPs.
filtered_rules = []
existing_direct_cidrs = set()
for r in rules:
    cidrs = r.get("ip_cidr")
    if isinstance(cidrs, list) and r.get("outbound") in {"direct", "internal-direct"}:
        kept = [c for c in cidrs if c not in {"169.254.0.0/16", lan_subnet}]
        if not kept:
            continue
        r = dict(r)
        r["ip_cidr"] = kept
        existing_direct_cidrs.update(kept)
    if r.get("ip_is_private") is True and r.get("outbound"):
        continue
    filtered_rules.append(r)

missing_allow = [c for c in allow_cidrs if c not in existing_direct_cidrs]
if missing_allow:
    reject_idx = next(
        (i for i, r in enumerate(filtered_rules) if r.get("ip_is_private") is True and r.get("action") == "reject"),
        len(filtered_rules),
    )
    filtered_rules.insert(reject_idx, {"ip_cidr": missing_allow, "outbound": direct_tag})

if not any(r.get("ip_is_private") is True and r.get("action") == "reject" for r in filtered_rules):
    filtered_rules.append({"ip_is_private": True, "action": "reject"})
route["rules"] = filtered_rules

with open(path, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
}

capture_wan_routes
apply_net_qos
while IFS= read -r _proxy_target; do
  [[ -n "$_proxy_target" ]] || continue
  _spec="$(capture_named_route "$_proxy_target")"
  [[ -n "$_spec" ]] && _PROXY_ROUTE_SPECS+=("$_spec")
done < <(proxy_host_targets)

if [[ "$SINGBOX_ENABLE" == "1" ]]; then
  umask 077
  if [[ -n "$_NET_SINGBOX_B64" ]]; then
    python3 - "$_NET_SINGBOX_B64" <<'PY' > /etc/sing-box/config.json
import base64, sys
try:
    sys.stdout.write(base64.b64decode(sys.argv[1]).decode("utf-8"))
except Exception as exc:
    print(f"Failed to decode CAC_SINGBOX_CONFIG_B64: {exc}", file=sys.stderr)
    raise SystemExit(1)
PY
    patch_gateway_singbox_config /etc/sing-box/config.json
  else
    if [[ -z "${CAC_DIRECT_DNS_SERVER:-}" ]]; then
      _orig_ns="$(awk '/^nameserver[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
      [[ -n "$_orig_ns" ]] && export CAC_DIRECT_DNS_SERVER="$_orig_ns"
    fi
    export CAC_GATEWAY_IP CAC_LAN_SUBNET CAC_ENABLE_DIND CAC_DIND_GATEWAY_IP CAC_DIND_LAN_SUBNET CAC_DIND_IP
    PROXY_URI="$_NET_PROXY_URI" python3 -m ccimage > /etc/sing-box/config.json \
      || { echo "Failed to generate sing-box config" >&2; exit 1; }
  fi
  chmod 0600 /etc/sing-box/config.json
  _NET_PROXY_URI=""
  _NET_SINGBOX_B64=""
  umask 022

  sing-box run -c /etc/sing-box/config.json &
  _SINGBOX_PID=$!

  for _ in $(seq 1 150); do
    ip -o link show tun0 >/dev/null 2>&1 && break
    kill -0 "$_SINGBOX_PID" 2>/dev/null || { echo "sing-box exited before TUN came up" >&2; exit 1; }
    sleep 0.05
  done
  if ! ip -o link show tun0 >/dev/null 2>&1; then
    echo "sing-box did not bring up tun0 in time" >&2
    exit 1
  fi

  _net="${TUN_ADDRESS:-172.19.0.1/30}"
  _base="${_net%/*}"
  _prefix="${_base%.*}"
  _last="${_base##*.}"
  TUN_DNS="${_prefix}.$(( _last + 1 ))"
  printf 'nameserver %s\noptions ndots:0\n' "$TUN_DNS" > /etc/resolv.conf

  for _spec in "${_PROXY_ROUTE_SPECS[@]}"; do
    pin_named_route "$_spec"
  done
  install_ssh_bypass_routes
  echo "Gateway sing-box TUN active (LAN gateway: ${CAC_GATEWAY_IP}, DNS: ${CAC_GATEWAY_IP}:53)"
elif [[ "$SINGBOX_ENABLE" == "0" ]]; then
  echo "Gateway running with SINGBOX_ENABLE=0 (SSH forwarding only; no internet routing)."
else
  echo "SINGBOX_ENABLE must be 0 or 1" >&2
  exit 1
fi

if [[ "$CAC_ENABLE_SSH" == "1" ]]; then
  _max_conn="${CAC_SSH_MAX_CONN:-64}"
  [[ "$_max_conn" =~ ^[0-9]+$ ]] && (( _max_conn > 0 )) || _max_conn=64
  socat "TCP4-LISTEN:${CAC_SSH_CONTAINER_PORT},reuseaddr,fork,max-children=${_max_conn}" "TCP4:${CAC_MAIN_IP}:${CAC_SSH_CONTAINER_PORT}" &
  _SOCAT_PID=$!
  sleep 0.2
  kill -0 "$_SOCAT_PID" 2>/dev/null || { echo "SSH port forwarder failed to start" >&2; exit 1; }
  echo "Gateway SSH forwarder active (:${CAC_SSH_CONTAINER_PORT} -> ${CAC_MAIN_IP}:${CAC_SSH_CONTAINER_PORT}, max-children=${_max_conn})"
fi

announce_gateway_arp_on() {
  local target_gw="$1" peer_ip="${2:-}" peer_port="${3:-0}" lan_dev=""
  [[ -n "$target_gw" ]] || return 0
  lan_dev="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$target_gw" '$4 ~ ("^" ip "/") {print $2; exit}' || true)"
  [[ -n "$lan_dev" ]] || return 0
  python3 - "$lan_dev" "$target_gw" "$peer_ip" "$peer_port" <<'PY' 2>/dev/null || true
import socket, struct, sys, time

iface, gw_ip, peer_ip, peer_port = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4] or 0)
try:
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
    s.bind((iface, 0))
    mac = s.getsockname()[4]
    ip_bytes = socket.inet_aton(gw_ip)
    bcast = b"\xff" * 6
    # Send gratuitous ARP reply + request (updates both bridge FDB and peer ARP caches).
    for op, target_mac in ((2, bcast), (1, b"\x00" * 6)):
        frame = (
            bcast + mac + struct.pack("!H", 0x0806)
            + struct.pack("!HHBBH", 1, 0x0800, 6, 4, op)
            + mac + ip_bytes + target_mac + ip_bytes
        )
        for _ in range(3):
            s.send(frame)
            time.sleep(0.05)
    s.close()
except Exception:
    pass

# Also poke the peer briefly over LAN to trigger bidirectional ARP update if already running.
if peer_ip and peer_port > 0:
    try:
        c = socket.create_connection((peer_ip, peer_port), timeout=0.5)
        c.close()
    except Exception:
        pass
PY
}

announce_gateway_arp() {
  # Refresh the LAN bridge FDB and running workstation/DinD ARP caches immediately after gateway recreate
  # so connected containers reconnect in milliseconds without restarting.
  announce_gateway_arp_on "$CAC_GATEWAY_IP" "$CAC_MAIN_IP" "$CAC_SSH_CONTAINER_PORT"
  if [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_GATEWAY_IP" ]]; then
    announce_gateway_arp_on "$CAC_DIND_GATEWAY_IP" "" 0
  fi
}

announce_gateway_arp

printf '%s\n' "$CAC_NET_INSTANCE_ID" > "$CAC_NET_READY_FILE"
chmod 0644 "$CAC_NET_READY_FILE"

_shutdown() {
  local status=$?
  trap - EXIT INT TERM
  rm -f "$CAC_NET_READY_FILE"
  [[ -n "$_KEEPALIVE_PID" ]] && kill -TERM "$_KEEPALIVE_PID" 2>/dev/null || true
  [[ -n "$_SOCAT_PID" ]] && kill -TERM "$_SOCAT_PID" 2>/dev/null || true
  [[ -n "$_SINGBOX_PID" ]] && kill -TERM "$_SINGBOX_PID" 2>/dev/null && wait "$_SINGBOX_PID" 2>/dev/null || true
  exit "$status"
}
trap _shutdown EXIT INT TERM

while true; do
  if ! nft list chain inet cac_killswitch forward >/dev/null 2>&1 ||
     ! nft list chain inet cac_killswitch input >/dev/null 2>&1; then
    echo "Gateway nftables kill-switch missing; stopping gateway immediately" >&2
    exit 1
  fi
  if [[ "$DISABLE_IPV6" == "1" ]] && ! nft list table ip6 cac_block_v6 >/dev/null 2>&1; then
    echo "Gateway IPv6 block nftables table missing; stopping gateway immediately" >&2
    exit 1
  fi
  if [[ "$SINGBOX_ENABLE" == "1" ]] && ! kill -0 "$_SINGBOX_PID" 2>/dev/null; then
    echo "sing-box exited; stopping gateway for automatic recovery" >&2
    exit 1
  fi
  if [[ "$CAC_ENABLE_SSH" == "1" ]] && ! kill -0 "$_SOCAT_PID" 2>/dev/null; then
    echo "SSH forwarder exited; stopping gateway for automatic recovery" >&2
    exit 1
  fi
  sleep 2 &
  _KEEPALIVE_PID=$!
  wait "$_KEEPALIVE_PID" || true
done
