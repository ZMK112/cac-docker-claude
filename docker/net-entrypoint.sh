#!/usr/bin/env bash
# Gateway router container entrypoint: runs sing-box TUN + LAN DNS + external SSH forwarding.
# Keeps all proxy binaries, configs, TUN interfaces, and routing rules strictly isolated from the main container.
set -euo pipefail

CAC_NET_READY_FILE="${CAC_NET_READY_FILE:-/run/cac-net/ready}"
CAC_NET_STATUS_FILE="${CAC_NET_STATUS_FILE:-/run/cac-net/status.json}"
CAC_NET_DNS_META_FILE="${CAC_NET_DNS_META_FILE:-/run/cac-net/dns-meta.json}"

_net_pid1_starttime() {
  local stat_line="" rest=""
  local -a fields=()
  [[ -r /proc/1/stat ]] || return 1
  IFS= read -r stat_line < /proc/1/stat || return 1
  rest="${stat_line##*) }"
  [[ "$rest" != "$stat_line" ]] || return 1
  read -ra fields <<<"$rest"
  [[ -n "${fields[19]:-}" ]] || return 1
  printf '%s\n' "${fields[19]}"
}

_net_json_escape() {
  local s="${1:-}"
  s="${s//$'\r'/}"
  s="${s//$'\n'/ }"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

_verify_gateway_nft_rules() {
  # Single nft invocation per healthcheck or supervisor tick (replaces 3 separate nft forks).
  local check_v6="${1:-}"
  if [[ -z "$check_v6" ]]; then
    check_v6=0
    if [[ "${DISABLE_IPV6:-0}" == "1" && "${_NET_IPV6_KERNEL_DISABLED:-0}" != "1" ]]; then
      check_v6=1
    fi
  fi
  nft list ruleset 2>/dev/null | awk -v check_v6="$check_v6" '
    /^table inet cac_killswitch[[:space:]]*\{/ { in_ks = 1; has_ks = 1; next }
    /^table ip6 cac_block_v6[[:space:]]*\{/    { in_ks = 0; has_v6 = 1; next }
    /^table /                                   { in_ks = 0; next }
    /^\}/                                       { in_ks = 0; next }
    in_ks && /^[[:space:]]*chain forward[[:space:]]*\{/ { has_fwd = 1 }
    in_ks && /^[[:space:]]*chain input[[:space:]]*\{/   { has_in  = 1 }
    END {
      if (!has_ks || !has_fwd || !has_in) exit 2
      if (check_v6 == "1" && !has_v6) exit 3
      exit 0
    }
  '
}

check_net_health() {
  local expected_id="${CAC_NET_TEST_INSTANCE_ID:-$(_net_pid1_starttime 2>/dev/null || true)}"
  [[ -n "$expected_id" && -r "$CAC_NET_STATUS_FILE" && -r "$CAC_NET_READY_FILE" ]] || return 1
  local ready_id=""
  IFS= read -r ready_id < "$CAC_NET_READY_FILE" 2>/dev/null || true
  ready_id="${ready_id//[[:space:]]/}"
  [[ "$ready_id" == "$expected_id" ]] || return 1

  # Strictly validate & parse flat status.json without spawning python3 (zero steady-state RSS
  # spikes in 512m cgroup). Rejects malformed JSON, trailing garbage, or missing required fields.
  local parsed=""
  parsed="$(
    awk -v expected="$expected_id" '
      BEGIN { content = "" }
      { content = content $0 " " }
      function skip_ws() {
        while (pos <= len && substr(content, pos, 1) ~ /[ \t\r\n]/) pos++
      }
      function parse_string(    s, ch, esc) {
        if (substr(content, pos, 1) != "\"") return "\034ERR"
        pos++
        s = ""
        while (pos <= len) {
          ch = substr(content, pos, 1)
          pos++
          if (ch == "\"") return s
          if (ch == "\\") {
            if (pos > len) return "\034ERR"
            esc = substr(content, pos, 1)
            pos++
            if (esc ~ /^["\\\/bfnrt]$/) {
              s = s esc
            } else if (esc == "u" && substr(content, pos, 4) ~ /^[0-9A-Fa-f]{4}$/) {
              s = s "\\u" substr(content, pos, 4)
              pos += 4
            } else {
              return "\034ERR"
            }
          } else if (ch ~ /[\001-\037]/) {
            return "\034ERR"
          } else {
            s = s ch
          }
        }
        return "\034ERR"
      }
      function parse_scalar(    rest, tok) {
        skip_ws()
        if (pos > len) return "\034ERR"
        if (substr(content, pos, 1) == "\"") {
          tok = parse_string()
          if (tok == "\034ERR") return "\034ERR"
          val_type = "str"
          return tok
        }
        rest = substr(content, pos)
        if (match(rest, /^(true|false)([ \t\r\n,}]|$)/)) {
          tok = (substr(rest, 1, 4) == "true" ? "true" : "false")
          pos += length(tok)
          val_type = "bool"
          return tok
        }
        if (match(rest, /^null([ \t\r\n,}]|$)/)) {
          pos += 4
          val_type = "null"
          return "null"
        }
        if (match(rest, /^-?(0|[1-9][0-9]*)([.][0-9]+)?([eE][+-]?[0-9]+)?([ \t\r\n,}]|$)/)) {
          match(rest, /^-?(0|[1-9][0-9]*)([.][0-9]+)?([eE][+-]?[0-9]+)?/)
          tok = substr(rest, 1, RLENGTH)
          pos += RLENGTH
          val_type = "num"
          return tok
        }
        return "\034ERR"
      }
      END {
        len = length(content)
        pos = 1
        skip_ws()
        if (substr(content, pos, 1) != "{") exit 1
        pos++
        skip_ws()
        if (substr(content, pos, 1) == "}") {
          pos++
        } else {
          while (1) {
            skip_ws()
            key = parse_string()
            if (key == "\034ERR") exit 1
            skip_ws()
            if (substr(content, pos, 1) != ":") exit 1
            pos++
            val = parse_scalar()
            if (val == "\034ERR") exit 1
            seen[key] = 1
            types[key] = val_type
            vals[key] = val
            skip_ws()
            ch = substr(content, pos, 1)
            if (ch == ",") {
              pos++
              continue
            }
            if (ch == "}") {
              pos++
              break
            }
            exit 1
          }
        }
        skip_ws()
        if (pos <= len) exit 1

        # Require complete expected schema with strict types.
        if (!seen["ready"] || types["ready"] != "bool" || vals["ready"] != "true") exit 1
        if (!seen["instance_id"] || types["instance_id"] != "str" || vals["instance_id"] != expected) exit 1
        if (!seen["backend"] || types["backend"] != "str") exit 1
        if (vals["backend"] !~ /^(none|sing-box|cac-ebpf)$/) exit 1
        if (!seen["backend_pid"] || types["backend_pid"] != "num" || vals["backend_pid"] !~ /^[0-9]+$/) exit 1
        if (!seen["tun_dev"] || types["tun_dev"] != "str") exit 1
        if (!seen["ssh_enabled"] || types["ssh_enabled"] != "bool") exit 1
        if (!seen["ssh_pid"] || types["ssh_pid"] != "num" || vals["ssh_pid"] !~ /^[0-9]+$/) exit 1
        if (!seen["ipv6_blocked"] || types["ipv6_blocked"] != "bool") exit 1
        v6_kdis = "0"
        if (seen["ipv6_kernel_disabled"]) {
          if (types["ipv6_kernel_disabled"] != "bool") exit 1
          v6_kdis = (vals["ipv6_kernel_disabled"] == "true" ? "1" : "0")
        }
        printf "%s|%s|%s|%s|%s|%s|%s\n", \
          vals["backend"], vals["backend_pid"], vals["tun_dev"], \
          (vals["ssh_enabled"] == "true" ? "1" : "0"), vals["ssh_pid"], \
          (vals["ipv6_blocked"] == "true" ? "1" : "0"), v6_kdis
      }
    ' "$CAC_NET_STATUS_FILE" 2>/dev/null || true
  )"
  [[ -n "$parsed" ]] || return 1
  local backend="" backend_pid="" tun_dev="" ssh_enabled="" ssh_pid="" ipv6_blocked="" ipv6_kernel_disabled=""
  IFS='|' read -r backend backend_pid tun_dev ssh_enabled ssh_pid ipv6_blocked ipv6_kernel_disabled <<<"$parsed"

  local check_v6=0
  if [[ "$ipv6_blocked" == "1" && "$ipv6_kernel_disabled" != "1" ]]; then
    check_v6=1
  fi
  _verify_gateway_nft_rules "$check_v6" || return 1
  if [[ "$backend" != "none" ]]; then
    [[ "$backend_pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$backend_pid" 2>/dev/null || return 1
    if [[ -n "$tun_dev" ]]; then
      [[ -d "/sys/class/net/${tun_dev}" ]] || ip -o link show "$tun_dev" >/dev/null 2>&1 || return 1
    fi
  fi
  if [[ "$ssh_enabled" == "1" ]]; then
    if [[ "$ssh_pid" =~ ^[1-9][0-9]*$ ]]; then
      kill -0 "$ssh_pid" 2>/dev/null || return 1
    else
      pgrep -P 1 -x socat >/dev/null 2>&1 || return 1
    fi
  fi
  return 0
}

if [[ "${1:-}" == "--healthcheck" ]]; then
  check_net_health
  exit $?
fi

if [[ "$(umask 2>/dev/null || true)" == "0000" || "$(umask 2>/dev/null || true)" == "000" ]]; then
  umask 022
fi

# Lock down IPv4 forwarding immediately at container start (closes the pre-killswitch
# startup window when Docker pre-enables net.ipv4.ip_forward=1 on non-privileged net).
if command -v nft >/dev/null 2>&1; then
  nft -f - <<'EOF' 2>/dev/null || true
table inet cac_boot_drop {
  chain forward { type filter hook forward priority filter - 1; policy drop; }
}
EOF
fi

SINGBOX_ENABLE="${SINGBOX_ENABLE:-1}"
DISABLE_IPV6="${DISABLE_IPV6:-1}"
CAC_PROXY_DNS_MODE="${CAC_PROXY_DNS_MODE:-auto}"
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
CAC_NET_INSTANCE_ID="$(awk '{print $22}' /proc/1/stat)"
_NET_CONFIGURED_MODE="sing-box"
[[ "$SINGBOX_ENABLE" == "0" ]] && _NET_CONFIGURED_MODE="ssh-only"
_NET_EFFECTIVE_MODE="$_NET_CONFIGURED_MODE"
_NET_EFFECTIVE_BACKEND="none"
_NET_BACKEND_PID=""
_NET_TUN_DEV=""
_NET_FALLBACK_REASON=""
_NET_REMOTE_DNS_CONFIGURED_MODE="$CAC_PROXY_DNS_MODE"
_NET_REMOTE_DNS_MODE="none"
_NET_REMOTE_DNS_SERVER=""
_NET_REMOTE_DNS_FALLBACK_REASON=""
_NET_REMOTE_DNS_PROBE_MS=""
_NET_DIRECT_DNS_SERVER=""
_NET_DIRECT_DNS_FAKEIP="0"
_NET_DIRECT_DNS_FAKEIP_DETAIL=""

_SINGBOX_PID=""
_SOCAT_PID=""
_KEEPALIVE_PID=""
_PROXY_ROUTE_SPECS=()
_WAN_ROUTE_SPECS=()
_NET_PROXY_URI="${PROXY_URI:-}"
_NET_SINGBOX_B64="${CAC_SINGBOX_CONFIG_B64:-}"

unset ALL_PROXY HTTP_PROXY HTTPS_PROXY all_proxy http_proxy https_proxy \
      NO_PROXY no_proxy PROXY_URI CAC_SINGBOX_CONFIG_B64 2>/dev/null || true

_net_valid_ipv4() {
  local ip="${1:-}"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o1 o2 o3 o4
  IFS='.' read -r o1 o2 o3 o4 <<<"$ip"
  (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

_net_valid_cidr() {
  local cidr="${1:-}" ip="${1%/*}" prefix="${1#*/}"
  [[ "$ip" != "$cidr" ]] || return 1
  _net_valid_ipv4 "$ip" || return 1
  [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 32 ))
}

[[ "$SINGBOX_ENABLE" == "0" || "$SINGBOX_ENABLE" == "1" ]] || { echo "SINGBOX_ENABLE must be 0 or 1" >&2; exit 1; }
[[ "$DISABLE_IPV6" == "0" || "$DISABLE_IPV6" == "1" ]] || { echo "DISABLE_IPV6 must be 0 or 1" >&2; exit 1; }
CAC_PROXY_DNS_MODE="$(printf '%s' "$CAC_PROXY_DNS_MODE" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
[[ -n "$CAC_PROXY_DNS_MODE" ]] || CAC_PROXY_DNS_MODE="auto"
case "$CAC_PROXY_DNS_MODE" in
  auto|hijack|doh) ;;
  *) echo "Invalid CAC_PROXY_DNS_MODE: ${CAC_PROXY_DNS_MODE} (expected auto, hijack, or doh)" >&2; exit 1 ;;
esac
_NET_REMOTE_DNS_CONFIGURED_MODE="$CAC_PROXY_DNS_MODE"
[[ "$CAC_ENABLE_SSH" == "0" || "$CAC_ENABLE_SSH" == "1" ]] || { echo "CAC_ENABLE_SSH must be 0 or 1" >&2; exit 1; }
[[ "$CAC_ENABLE_DIND" == "0" || "$CAC_ENABLE_DIND" == "1" ]] || { echo "CAC_ENABLE_DIND must be 0 or 1" >&2; exit 1; }
[[ "$CAC_SSH_CONTAINER_PORT" =~ ^[1-9][0-9]*$ ]] && (( 10#$CAC_SSH_CONTAINER_PORT <= 65535 )) || {
  echo "Invalid CAC_SSH_CONTAINER_PORT: ${CAC_SSH_CONTAINER_PORT}" >&2
  exit 1
}
_net_valid_ipv4 "$CAC_GATEWAY_IP" || { echo "Invalid CAC_GATEWAY_IP: ${CAC_GATEWAY_IP}" >&2; exit 1; }
_net_valid_ipv4 "$CAC_MAIN_IP" || { echo "Invalid CAC_MAIN_IP: ${CAC_MAIN_IP}" >&2; exit 1; }
_net_valid_cidr "$CAC_LAN_SUBNET" || { echo "Invalid CAC_LAN_SUBNET: ${CAC_LAN_SUBNET}" >&2; exit 1; }
if [[ "$CAC_ENABLE_DIND" == "1" ]]; then
  [[ -z "$CAC_DIND_GATEWAY_IP" ]] || _net_valid_ipv4 "$CAC_DIND_GATEWAY_IP" || { echo "Invalid CAC_DIND_GATEWAY_IP: ${CAC_DIND_GATEWAY_IP}" >&2; exit 1; }
  [[ -z "$CAC_DIND_IP" ]] || _net_valid_ipv4 "$CAC_DIND_IP" || { echo "Invalid CAC_DIND_IP: ${CAC_DIND_IP}" >&2; exit 1; }
  [[ -z "$CAC_DIND_LAN_SUBNET" ]] || _net_valid_cidr "$CAC_DIND_LAN_SUBNET" || { echo "Invalid CAC_DIND_LAN_SUBNET: ${CAC_DIND_LAN_SUBNET}" >&2; exit 1; }
fi

mkdir -p /run/cac-net /etc/sing-box
chmod 0700 /etc/sing-box
rm -f "$CAC_NET_READY_FILE" "$CAC_NET_STATUS_FILE" "$CAC_NET_DNS_META_FILE"
# Keep DNS recovery files across restarts. Only the live status belongs on tmpfs.
if [[ "$CAC_NET_STATUS_FILE" == /run/cac-net/status.json && -d /run/cac-net/live ]]; then
  CAC_NET_STATUS_FILE=/run/cac-net/live/status.json
  ln -s live/status.json /run/cac-net/status.json
fi

if ! command -v nft >/dev/null 2>&1; then
  echo "nftables binary is required in gateway container for fail-closed kill-switch" >&2
  exit 1
fi

# Hold IPv4 forwarding closed whenever /proc/sys is writable until nftables kill-switch is verified active.
if [[ -w /proc/sys/net/ipv4/ip_forward ]]; then
  printf '0\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
fi

_NET_IPV6_PROC_DIR="${CAC_NET_IPV6_PROC_DIR:-/proc/sys/net/ipv6}"
_NET_IPV6_KERNEL_DISABLED=0
if [[ ! -d "$_NET_IPV6_PROC_DIR" ]]; then
  _NET_IPV6_KERNEL_DISABLED=1
fi
if [[ "$DISABLE_IPV6" == "1" ]]; then
  if [[ "$_NET_IPV6_KERNEL_DISABLED" == "1" ]]; then
    echo "Kernel IPv6 is disabled (${_NET_IPV6_PROC_DIR} absent); skipping ip6 nftables block table"
  else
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
fi

iface_for_ip() {
  local target_ip="${1:-}" peer_ip="${2:-}" dev=""
  [[ -n "$target_ip" ]] || return 0
  dev="$(ip -o -4 addr show 2>/dev/null | awk -v ip="$target_ip" 'index($4, ip "/") == 1 {print $2; exit}' || true)"
  if [[ -z "$dev" && -n "$peer_ip" ]]; then
    # Only accept a direct on-link route to peer_ip; reject routed (`via`), local (`lo`), or tunnel (`tun0`)
    # routes so an unresolved internal LAN/DinD IP never falls back to the default WAN interface.
    dev="$(ip -o -4 route get "$peer_ip" 2>/dev/null | awk '!/^local / && !/ via / {for (i=1; i<NF; i++) if ($i == "dev") {d=$(i+1); if (d != "lo" && d != "tun0") {print d; exit}}}' || true)"
  fi
  printf '%s' "${dev%%@*}"
}

# Install and verify hard kill-switch (fail-closed forward + internal SSH port guard) BEFORE any Python/proxy boot.
install_killswitch() {
  local lan_dev="" dind_dev="" forward_extra="" input_rules="" ssh_port="${CAC_SSH_CONTAINER_PORT:-22}"
  lan_dev="$(iface_for_ip "${CAC_GATEWAY_IP:-}" "${CAC_MAIN_IP:-}")"
  if [[ "$CAC_ENABLE_DIND" == "1" ]]; then
    dind_dev="$(iface_for_ip "${CAC_DIND_GATEWAY_IP:-}" "${CAC_DIND_IP:-}")"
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
  # or any other local gateway listeners (e.g., sing-box internal ports, cross-LAN DNS, Clash API).
  # Outbound TCP redirected by sing-box auto_redirect arrives with `ct status dnat` and is permitted.
  # Fast-path loopback and established traffic first so >99% of input packets short-circuit on rules 1-2.
  # Initial SYN from LAN/DinD to gateway SSH port hits the drop rules below and never creates an established entry.
  input_rules+="    iifname \"lo\" accept"$'\n'
  input_rules+="    ct state established,related accept"$'\n'
  if [[ "$CAC_ENABLE_SSH" == "1" && "$ssh_port" =~ ^[1-9][0-9]*$ ]]; then
    if [[ -n "$lan_dev" ]]; then
      input_rules+="    iifname \"${lan_dev}\" tcp dport ${ssh_port} drop"$'\n'
    elif [[ -n "${CAC_LAN_SUBNET:-}" ]]; then
      input_rules+="    ip saddr ${CAC_LAN_SUBNET} tcp dport ${ssh_port} drop"$'\n'
      if [[ "$DISABLE_IPV6" == "0" ]]; then
        input_rules+="    ip6 saddr fe80::/10 tcp dport ${ssh_port} drop"$'\n'
        echo "Warning: LAN interface unresolved with DISABLE_IPV6=0; blocking link-local IPv6 access to SSH port ${ssh_port}" >&2
      fi
    fi
    if [[ "$CAC_ENABLE_DIND" == "1" ]]; then
      if [[ -n "$dind_dev" ]]; then
        input_rules+="    iifname \"${dind_dev}\" tcp dport ${ssh_port} drop"$'\n'
      elif [[ -n "${CAC_DIND_LAN_SUBNET:-}" ]]; then
        input_rules+="    ip saddr ${CAC_DIND_LAN_SUBNET} tcp dport ${ssh_port} drop"$'\n'
        if [[ "$DISABLE_IPV6" == "0" ]]; then
          input_rules+="    ip6 saddr fe80::/10 tcp dport ${ssh_port} drop"$'\n'
        fi
      fi
    fi
  fi
  input_rules+="    ct status dnat accept"$'\n'
  if [[ "${CAC_EBPF_TPROXY:-0}" == "1" ]]; then
    local tproxy_mark="${CAC_EBPF_TPROXY_MARK:-0x2080}"
    if [[ "$tproxy_mark" =~ ^(0x[0-9a-fA-F]+|[1-9][0-9]*)$ ]]; then
      input_rules+="    meta l4proto tcp meta mark ${tproxy_mark} socket transparent 1 accept"$'\n'
    else
      echo "Invalid CAC_EBPF_TPROXY_MARK: ${tproxy_mark}" >&2
      exit 1
    fi
  fi
  if [[ -n "$lan_dev" ]]; then
    input_rules+="    iifname \"${lan_dev}\" ip daddr ${CAC_GATEWAY_IP} udp dport 53 accept"$'\n'
    input_rules+="    iifname \"${lan_dev}\" ip daddr ${CAC_GATEWAY_IP} tcp dport 53 accept"$'\n'
    input_rules+="    iifname \"${lan_dev}\" ip daddr ${CAC_GATEWAY_IP} ip protocol icmp accept"$'\n'
    input_rules+="    iifname \"${lan_dev}\" drop"$'\n'
  elif [[ -n "${CAC_LAN_SUBNET:-}" ]]; then
    input_rules+="    ip saddr ${CAC_LAN_SUBNET} ip daddr ${CAC_GATEWAY_IP} udp dport 53 accept"$'\n'
    input_rules+="    ip saddr ${CAC_LAN_SUBNET} ip daddr ${CAC_GATEWAY_IP} tcp dport 53 accept"$'\n'
    input_rules+="    ip saddr ${CAC_LAN_SUBNET} ip daddr ${CAC_GATEWAY_IP} ip protocol icmp accept"$'\n'
    input_rules+="    ip saddr ${CAC_LAN_SUBNET} drop"$'\n'
  fi
  if [[ "$CAC_ENABLE_DIND" == "1" ]]; then
    if [[ -n "$dind_dev" ]]; then
      if [[ -n "${CAC_DIND_GATEWAY_IP:-}" ]]; then
        input_rules+="    iifname \"${dind_dev}\" ip daddr ${CAC_DIND_GATEWAY_IP} udp dport 53 accept"$'\n'
        input_rules+="    iifname \"${dind_dev}\" ip daddr ${CAC_DIND_GATEWAY_IP} tcp dport 53 accept"$'\n'
        input_rules+="    iifname \"${dind_dev}\" ip daddr ${CAC_DIND_GATEWAY_IP} ip protocol icmp accept"$'\n'
      fi
      input_rules+="    iifname \"${dind_dev}\" drop"$'\n'
    elif [[ -n "${CAC_DIND_LAN_SUBNET:-}" ]]; then
      if [[ -n "${CAC_DIND_GATEWAY_IP:-}" ]]; then
        input_rules+="    ip saddr ${CAC_DIND_LAN_SUBNET} ip daddr ${CAC_DIND_GATEWAY_IP} udp dport 53 accept"$'\n'
        input_rules+="    ip saddr ${CAC_DIND_LAN_SUBNET} ip daddr ${CAC_DIND_GATEWAY_IP} tcp dport 53 accept"$'\n'
        input_rules+="    ip saddr ${CAC_DIND_LAN_SUBNET} ip daddr ${CAC_DIND_GATEWAY_IP} ip protocol icmp accept"$'\n'
      fi
      input_rules+="    ip saddr ${CAC_DIND_LAN_SUBNET} drop"$'\n'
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
  nft delete table inet cac_boot_drop 2>/dev/null || true
}

install_killswitch

if [[ ( -z "$_NET_PROXY_URI" || -z "$_NET_SINGBOX_B64" ) && -r "$CAC_NET_SECRET_FILE" && -f "$CAC_NET_SECRET_FILE" ]]; then
  while IFS= read -r -d '' _sk && IFS= read -r -d '' _sv; do
    case "$_sk" in
      PROXY_URI) [[ -z "$_NET_PROXY_URI" ]] && _NET_PROXY_URI="$_sv" ;;
      CAC_SINGBOX_CONFIG_B64) [[ -z "$_NET_SINGBOX_B64" ]] && _NET_SINGBOX_B64="$_sv" ;;
    esac
  done < <(
    python3 - "$CAC_NET_SECRET_FILE" <<'PY' 2>/dev/null || true
from pathlib import Path
import sys
from ccimage.dotenv import parse

data = dict(parse(Path(sys.argv[1])))
for key in ("PROXY_URI", "CAC_SINGBOX_CONFIG_B64"):
    if key in data:
        sys.stdout.write(f"{key}\0{data[key]}\0")
PY
  )
fi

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
  [[ "${CAC_NET_TUNING:-1}" == "1" ]] || return 0
  local proc_root="${CAC_PROC_SYS_ROOT:-/proc/sys}"
  _TUNING_ACTIVE=()
  _TUNING_SKIPPED_RO=()
  _TUNING_FAILED=()

  apply_or_verify_sysctl net.ipv4.tcp_fastopen "${CAC_TCP_FASTOPEN:-3}" || true
  apply_or_verify_sysctl net.ipv4.tcp_mtu_probing "${CAC_TCP_MTU_PROBING:-1}" || true
  apply_or_verify_sysctl net.ipv4.tcp_keepalive_time "${CAC_TCP_KEEPALIVE_TIME:-600}" || true
  apply_or_verify_sysctl net.ipv4.tcp_keepalive_intvl "${CAC_TCP_KEEPALIVE_INTVL:-30}" || true
  apply_or_verify_sysctl net.ipv4.tcp_keepalive_probes "${CAC_TCP_KEEPALIVE_PROBES:-5}" || true
  if [[ -e "${proc_root}/net/ipv4/tcp_slow_start_after_idle" ]]; then
    apply_or_verify_sysctl net.ipv4.tcp_slow_start_after_idle "${CAC_TCP_SLOW_START_AFTER_IDLE:-0}" || true
  fi
  if [[ -e "${proc_root}/net/ipv4/tcp_tw_reuse" ]]; then
    apply_or_verify_sysctl net.ipv4.tcp_tw_reuse "${CAC_TCP_TW_REUSE:-1}" || true
  fi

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
    echo "Warning: gateway TCP tuning skipped on read-only /proc/sys: ${_TUNING_SKIPPED_RO[*]} (apply via docker/docker-compose.net-tuning.yml, docker/docker-compose.net-tuning-bbr.yml, or Compose sysctls)" >&2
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
  local seen_devs=" " spec dev lan_dev="" dind_dev="" rate="" burst="" latency="" wan_qdisc="fq_codel" tcp_cc=""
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

  if [[ -n "${CAC_GATEWAY_IP:-}" ]]; then
    lan_dev="$(iface_for_ip "$CAC_GATEWAY_IP")"
    if [[ -n "$lan_dev" && "$lan_dev" != "lo" && "$lan_dev" != "tun0" && "$seen_devs" != *" ${lan_dev} "* ]]; then
      seen_devs+="${lan_dev} "
      if tc qdisc replace dev "$lan_dev" root fq_codel 2>/dev/null; then
        applied+=("${lan_dev}:fq_codel")
      else
        skipped+=("${lan_dev}")
      fi
    fi
  fi

  if [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_GATEWAY_IP" ]]; then
    dind_dev="$(iface_for_ip "$CAC_DIND_GATEWAY_IP")"
    if [[ -n "$dind_dev" && "$dind_dev" != "lo" && "$dind_dev" != "tun0" && "$seen_devs" != *" ${dind_dev} "* ]]; then
      seen_devs+="${dind_dev} "
      rate="$(printf '%s' "${CAC_DIND_EGRESS_RATE:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
      if [[ -n "$rate" ]]; then
        burst="$(printf '%s' "${CAC_DIND_EGRESS_BURST:-1mbit}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
        latency="$(printf '%s' "${CAC_DIND_EGRESS_LATENCY:-50ms}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
        if [[ ! "$rate" =~ ^[0-9]+(\.[0-9]+)?(kbit|mbit|gbit|kbps|mbps|gbps)$ ]]; then
          echo "Warning: ignoring invalid CAC_DIND_EGRESS_RATE='${CAC_DIND_EGRESS_RATE}' (expected e.g. 50mbit); applying fq_codel only on ${dind_dev}" >&2
          rate=""
        else
          [[ "$burst" =~ ^[0-9]+(b|kb|mb|kbit|mbit|k|m)?$ ]] || burst="1mbit"
          [[ "$latency" =~ ^[0-9]+(us|ms|s)$ ]] || latency="50ms"
        fi
      fi
      if [[ -n "$rate" ]]; then
        if tc qdisc replace dev "$dind_dev" root handle 1: tbf rate "$rate" burst "$burst" latency "$latency" 2>/dev/null; then
          # Replacing TBF's inner bfifo with fq_codel disables TBF's latency bound (per tc-tbf(8));
          # derive an explicit fq_codel packet limit from rate * latency / 1500B so queue depth stays bounded.
          local fq_limit=""
          fq_limit="$(awk -v r="$rate" -v l="$latency" '
            BEGIN {
              bps = 0
              if (match(r, /^[0-9]+(\.[0-9]+)?/)) {
                num = substr(r, 1, RLENGTH) + 0
                unit = substr(r, RLENGTH + 1)
                if (unit == "kbit") bps = num * 125
                else if (unit == "mbit") bps = num * 125000
                else if (unit == "gbit") bps = num * 125000000
                else if (unit == "kbps") bps = num * 1000
                else if (unit == "mbps") bps = num * 1000000
                else if (unit == "gbps") bps = num * 1000000000
              }
              sec = 0.05
              if (match(l, /^[0-9]+/)) {
                lnum = substr(l, 1, RLENGTH) + 0
                lunit = substr(l, RLENGTH + 1)
                if (lunit == "us") sec = lnum / 1000000.0
                else if (lunit == "ms") sec = lnum / 1000.0
                else if (lunit == "s") sec = lnum + 0
              }
              pkts = int((bps * sec) / 1500.0 + 0.999)
              if (pkts < 64) pkts = 64
              if (pkts > 10240) pkts = 10240
              print pkts
            }' 2>/dev/null || echo 1024)"
          [[ "$fq_limit" =~ ^[0-9]+$ ]] || fq_limit=1024
          if tc qdisc replace dev "$dind_dev" parent 1:1 handle 10: fq_codel limit "$fq_limit" 2>/dev/null; then
            applied+=("${dind_dev}:tbf(${rate})+fq_codel(limit=${fq_limit})")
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
  local port="${CAC_SSH_CONTAINER_PORT:-22}"
  local spec dev ip_addr tid pref=85 used_sport_rule=0 chain_name

  if command -v nft >/dev/null 2>&1 && nft list table inet sing-box >/dev/null 2>&1; then
    local matched_chains=0
    while IFS= read -r chain_name; do
      [[ -n "$chain_name" ]] || continue
      case "$chain_name" in
        *output*)
          matched_chains=$((matched_chains + 1))
          if [[ "$CAC_ENABLE_SSH" == "1" ]]; then
            for spec in "${_WAN_ROUTE_SPECS[@]}"; do
              IFS='|' read -r dev ip_addr tid <<<"$spec"
              [[ -n "$ip_addr" ]] || continue
              nft insert rule inet sing-box "$chain_name" ip saddr "$ip_addr" tcp sport "$port" accept \
                || { echo "Failed to insert sing-box SSH output bypass rule on ${chain_name}" >&2; return 1; }
            done
          fi
          nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_LAN_SUBNET" accept \
            || { echo "Failed to insert sing-box LAN output bypass rule on ${chain_name}" >&2; return 1; }
          if [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_LAN_SUBNET" ]]; then
            nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_DIND_LAN_SUBNET" accept \
              || { echo "Failed to insert sing-box DinD LAN output bypass rule on ${chain_name}" >&2; return 1; }
          fi
          ;;
        *prerouting*|*input*)
          matched_chains=$((matched_chains + 1))
          # Scope inbound SSH bypass strictly to the gateway's own WAN IP(s) so outbound
          # SSH (e.g. git@github.com:22) from `cac`/`dind` still routes through sing-box.
          if [[ "$CAC_ENABLE_SSH" == "1" ]]; then
            for spec in "${_WAN_ROUTE_SPECS[@]}"; do
              IFS='|' read -r dev ip_addr tid <<<"$spec"
              [[ -n "$ip_addr" ]] || continue
              nft insert rule inet sing-box "$chain_name" ip daddr "$ip_addr" tcp dport "$port" accept \
                || { echo "Failed to insert sing-box SSH input bypass rule on ${chain_name}" >&2; return 1; }
            done
          fi
          nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_LAN_SUBNET" accept \
            || { echo "Failed to insert sing-box LAN input bypass rule on ${chain_name}" >&2; return 1; }
          if [[ "$CAC_ENABLE_DIND" == "1" && -n "$CAC_DIND_LAN_SUBNET" ]]; then
            nft insert rule inet sing-box "$chain_name" ip daddr "$CAC_DIND_LAN_SUBNET" accept \
              || { echo "Failed to insert sing-box DinD LAN input bypass rule on ${chain_name}" >&2; return 1; }
          fi
          ;;
      esac
    done < <(nft list table inet sing-box 2>/dev/null | awk '/^[[:space:]]*chain[[:space:]]+/ {print $2}')
    if [[ "$matched_chains" -eq 0 ]]; then
      echo "Warning: table inet sing-box has no output/prerouting/input chains for LAN/SSH bypass" >&2
    fi
  fi

  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0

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
    python3 -c '
import base64, json, sys
raw = sys.stdin.read().strip()
cfg = json.loads(base64.b64decode(raw).decode("utf-8"))
seen = set()
for out in cfg.get("outbounds") or []:
    if not isinstance(out, dict) or out.get("detour"):
        continue
    server = str(out.get("server") or "").strip()
    if server and server not in seen:
        seen.add(server)
        print(server)
' <<<"$_NET_SINGBOX_B64" 2>/dev/null || true
    return 0
  fi

  local proxy="$_NET_PROXY_URI"
  [[ -z "$proxy" ]] && return 0
  python3 -c '
import sys
from ccimage.protocols import parse
try:
    cfg = parse(sys.stdin.read().strip())
except Exception:
    raise SystemExit(0)
if cfg.server:
    print(cfg.server)
' <<<"$proxy" 2>/dev/null || true
}

capture_named_route() {
  local target="$1" resolved="" route_line="" host_alias="" first=1
  [[ -z "$target" ]] && return 0
  local -a addrs=()
  if [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    addrs=("$target")
  else
    while IFS= read -r resolved; do
      [[ -n "$resolved" ]] && addrs+=("$resolved")
    done < <(getent ahostsv4 "$target" 2>/dev/null | awk '!seen[$1]++ {print $1}' || true)
    host_alias="$target"
  fi
  [[ "${#addrs[@]}" -gt 0 ]] || return 0

  local dev="" via="" src="" alias_field="" tok="" next_field=""
  local -a _route_toks=()
  for resolved in "${addrs[@]}"; do
    # Deduplicate resolved IPs across calls when _CAC_SEEN_ROUTE_IPS is tracked by caller.
    if [[ -n "${_CAC_SEEN_ROUTE_IPS:-}" && "$_CAC_SEEN_ROUTE_IPS" == *"|${resolved}|"* ]]; then
      continue
    fi
    route_line="$(ip -4 route get "$resolved" 2>/dev/null || true)"
    route_line="${route_line%%$'\n'*}"
    [[ -z "$route_line" ]] && continue
    dev="" via="" src="" next_field=""
    read -ra _route_toks <<<"$route_line"
    for tok in "${_route_toks[@]}"; do
      case "$next_field" in
        dev) [[ -z "$dev" ]] && dev="$tok"; next_field="" ;;
        via) [[ -z "$via" ]] && via="$tok"; next_field="" ;;
        src) [[ -z "$src" ]] && src="$tok"; next_field="" ;;
        *)
          case "$tok" in
            dev|via|src) next_field="$tok" ;;
          esac
          ;;
      esac
    done
    [[ -z "$dev" ]] && continue
    alias_field=""
    if [[ "$first" -eq 1 && -n "$host_alias" ]]; then
      alias_field="$host_alias"
      first=0
    fi
    printf '%s|%s|%s|%s|%s\n' "${resolved}/32" "$dev" "$via" "$src" "$alias_field"
  done
}

pin_named_route() {
  local spec="$1"
  [[ -z "$spec" ]] && return 0
  local line dst dev via src _host
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    IFS='|' read -r dst dev via src _host <<<"$line"
    [[ -z "$dst" || -z "$dev" ]] && continue

    # Pin only the /32 kernel route for the current proxy IP(s).
    # Do NOT write external proxy domains into /etc/hosts: Docker already manages
    # static local aliases (e.g. host.docker.internal), while external domains must
    # remain dynamically resolvable via sing-box domain_resolver across restarts.
    local cmd=(ip route replace "$dst" dev "$dev")
    [[ -n "$via" ]] && cmd+=(via "$via")
    [[ -n "$src" ]] && cmd+=(src "$src")
    "${cmd[@]}" 2>/dev/null || true
  done <<<"$spec"
}

strip_pinned_proxy_hosts() {
  [[ -w /etc/hosts ]] || return 0
  grep -q '# cac-pinned-proxy' /etc/hosts 2>/dev/null || return 0
  local tmp_hosts=""
  tmp_hosts="$(mktemp /tmp/cac-hosts.XXXXXX)"
  grep -v '# cac-pinned-proxy' /etc/hosts > "$tmp_hosts" 2>/dev/null && cat "$tmp_hosts" > /etc/hosts 2>/dev/null || true
  rm -f "$tmp_hosts"
}

patch_gateway_singbox_config() {
  # Delegate to shared singbox.patch_gateway_config so URI mode and base64 Mihomo mode stay aligned.
  local cfg_path="$1" explicit_direct_dns="${2:-}" patch_tun_addr="${3:-}"
  python3 - "$cfg_path" "$CAC_GATEWAY_IP" "$CAC_LAN_SUBNET" "${CAC_ENABLE_DIND:-0}" "${CAC_DIND_GATEWAY_IP:-}" "${CAC_DIND_LAN_SUBNET:-}" "${CAC_DIND_IP:-}" "$explicit_direct_dns" "$patch_tun_addr" "${CAC_NET_DNS_META_FILE:-}" <<'PY'
import json, os, sys, tempfile
try:
    from ccimage.singbox import patch_gateway_config
except ImportError:
    from lib.singbox import patch_gateway_config
try:
    from ccimage.dns_probe import probe_direct_dns_fakeip, sanitize_dns_display
except ImportError:
    try:
        from lib.dns_probe import probe_direct_dns_fakeip, sanitize_dns_display
    except ImportError:
        probe_direct_dns_fakeip = None
        def sanitize_dns_display(s: str) -> str:
            return (s or "").strip()

path, gw_ip, lan_subnet, dind_enabled_raw, dind_gw_ip, dind_lan_subnet, dind_ip, direct_dns, tun_addr, meta_out = sys.argv[1:11]
allow_raw = os.environ["CAC_ALLOW_LAN_CIDRS"] if "CAC_ALLOW_LAN_CIDRS" in os.environ else None
direct_kw_raw = os.environ["CAC_DIRECT_DOMAIN_KEYWORDS"] if "CAC_DIRECT_DOMAIN_KEYWORDS" in os.environ else None
bootstrap_dns = os.environ.get("CAC_BOOTSTRAP_DNS_SERVER", "")
patch_gateway_config(
    path,
    gateway_ip=gw_ip,
    lan_subnet=lan_subnet,
    dind_enabled=(dind_enabled_raw == "1"),
    dind_gateway_ip=dind_gw_ip,
    dind_lan_subnet=dind_lan_subnet,
    dind_ip=dind_ip,
    allow_lan_cidrs_raw=allow_raw,
    direct_domain_keywords_raw=direct_kw_raw,
    direct_dns_server=direct_dns,
    bootstrap_dns_server=bootstrap_dns,
    tun_address=tun_addr,
)

def _fmt_srv(entry: dict | None) -> str:
    if not isinstance(entry, dict):
        return ""
    stype = str(entry.get("type") or "").strip().lower()
    host = str(entry.get("server") or "").strip()
    port = entry.get("server_port")
    path_s = str(entry.get("path") or "").strip()
    if not stype:
        return ""
    if stype == "local" or not host:
        return stype
    host_fmt = f"[{host}]" if ":" in host and not host.startswith("[") else host
    default_ports = {"udp": 53, "tcp": 53, "tls": 853, "quic": 853, "https": 443, "h3": 443}
    port_part = f":{port}" if port is not None and port != default_ports.get(stype) else ""
    if stype in {"https", "h3"}:
        return sanitize_dns_display(f"{stype}://{host_fmt}{port_part}{path_s or '/dns-query'}")
    return sanitize_dns_display(f"{stype}://{host_fmt}{port_part}")

with open(path, "r", encoding="utf-8") as fh:
    cfg = json.load(fh)

dns_cfg = cfg.get("dns") or {}
servers = dns_cfg.get("servers") or []
remote_entry = next((s for s in servers if isinstance(s, dict) and s.get("tag") == "remote-dns"), None)
direct_entry = next((s for s in servers if isinstance(s, dict) and s.get("tag") == "direct-dns"), None)
remote_disp = _fmt_srv(remote_entry)
direct_disp = _fmt_srv(direct_entry)
has_direct_kw = any(
    isinstance(r, dict) and bool(r.get("domain_keyword"))
    for r in (dns_cfg.get("rules") or [])
) or any(
    isinstance(r, dict) and bool(r.get("domain_keyword")) and r.get("outbound") in {"direct", "internal-direct"}
    for r in ((cfg.get("route") or {}).get("rules") or [])
)

direct_fakeip = False
direct_fakeip_detail = ""
if probe_direct_dns_fakeip is not None and os.environ.get("CAC_PROXY_DNS_PROBE", "0").strip() == "1" and has_direct_kw and direct_disp:
    res = probe_direct_dns_fakeip(direct_disp, bootstrap_dns_server=bootstrap_dns, timeout=0.5)
    if res.get("fakeip"):
        direct_fakeip = True
        direct_fakeip_detail = str(res.get("reason") or "direct-dns returned 198.18.0.0/15 FakeIP")
        print(
            f"Warning: {direct_fakeip_detail}; direct domain keywords will fail under ip_is_private: reject. "
            "Fix: cac docker direct dns https://223.5.5.5/dns-query",
            file=sys.stderr,
        )

if meta_out:
    meta = {
        "remote_dns_configured_mode": os.environ.get("CAC_PROXY_DNS_MODE", "auto").strip() or "auto",
        "remote_dns_mode": "mihomo",
        "remote_dns_server": remote_disp,
        "remote_dns_fallback_reason": "",
        "remote_dns_probe_ms": "",
        "direct_dns_server": direct_disp,
        "direct_dns_fakeip": direct_fakeip,
        "direct_dns_fakeip_detail": direct_fakeip_detail,
    }
    parent = os.path.dirname(os.path.abspath(meta_out))
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".dns-meta.", dir=parent)
    try:
        os.fchmod(fd, 0o644)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(meta, fh, ensure_ascii=False, sort_keys=True)
            fh.write("\n")
        os.replace(tmp_path, meta_out)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
PY
}

load_dns_meta() {
  local meta_file="${1:-$CAC_NET_DNS_META_FILE}" k="" v=""
  [[ -r "$meta_file" ]] || return 0
  while IFS= read -r -d '' k && IFS= read -r -d '' v; do
    case "$k" in
      remote_dns_configured_mode) _NET_REMOTE_DNS_CONFIGURED_MODE="$v" ;;
      remote_dns_mode)            _NET_REMOTE_DNS_MODE="$v" ;;
      remote_dns_server)          _NET_REMOTE_DNS_SERVER="$v" ;;
      remote_dns_fallback_reason) _NET_REMOTE_DNS_FALLBACK_REASON="$v" ;;
      remote_dns_probe_ms)        _NET_REMOTE_DNS_PROBE_MS="$v" ;;
      direct_dns_server)          _NET_DIRECT_DNS_SERVER="$v" ;;
      direct_dns_fakeip)          _NET_DIRECT_DNS_FAKEIP="$v" ;;
      direct_dns_fakeip_detail)   _NET_DIRECT_DNS_FAKEIP_DETAIL="$v" ;;
    esac
  done < <(
    python3 - "$meta_file" <<'PY' 2>/dev/null || true
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
if isinstance(data, dict):
    for key in (
        "remote_dns_configured_mode",
        "remote_dns_mode",
        "remote_dns_server",
        "remote_dns_fallback_reason",
        "remote_dns_probe_ms",
        "direct_dns_server",
        "direct_dns_fakeip",
        "direct_dns_fakeip_detail",
    ):
        val = data.get(key)
        if key == "direct_dns_fakeip":
            s = "1" if val is True else "0"
        elif val is None:
            s = ""
        else:
            s = str(val)
        sys.stdout.write(f"{key}\0{s}\0")
PY
  )
}

compute_tun_dns() {
  python3 - "${1:-${TUN_ADDRESS:-198.18.0.1/30}}" <<'PY'
import ipaddress, sys
iface = ipaddress.ip_interface(sys.argv[1])
net = iface.network
if net.prefixlen <= 30:
    candidate = iface.ip + 1
    if candidate not in net or candidate == net.broadcast_address:
        candidate = net.network_address + 1
        if candidate == iface.ip:
            candidate = net.network_address + 2
    print(str(candidate))
elif net.prefixlen == 31:
    candidate = net.network_address + 1 if iface.ip == net.network_address else net.network_address
    print(str(candidate))
else:
    print(str(iface.ip))
PY
}

restore_pre_tun_resolv_conf() {
  local tun_dns="$1" saved_ns_file="${CAC_NET_ORIG_NS_FILE:-/run/cac-net/orig-nameserver}"
  local last_tun_file="${CAC_NET_TUN_NS_FILE:-/run/cac-net/tun-nameserver}"
  local resolv_file="${CAC_NET_RESOLV_CONF:-/etc/resolv.conf}"
  local cur_ns="" orig_ns="" prev_tun_ns=""
  cur_ns="$(awk '/^nameserver[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/{print $2; exit}' "$resolv_file" 2>/dev/null || true)"
  if [[ -r "$last_tun_file" ]]; then
    prev_tun_ns="$(tr -d '[:space:]' < "$last_tun_file" 2>/dev/null || true)"
  fi
  if [[ -n "$cur_ns" && "$cur_ns" != "$tun_dns" && ( -z "$prev_tun_ns" || "$cur_ns" != "$prev_tun_ns" ) ]]; then
    # Record real pre-TUN nameserver (e.g. Docker 127.0.0.11) for future in-place restarts.
    printf '%s\n' "$cur_ns" > "$saved_ns_file"
    return 0
  fi
  # In-place restart detected (/etc/resolv.conf still points at TUN_DNS from the prior run).
  if [[ -r "$saved_ns_file" ]]; then
    orig_ns="$(tr -d '[:space:]' < "$saved_ns_file" 2>/dev/null || true)"
  fi
  if [[ -z "$orig_ns" || "$orig_ns" == "$tun_dns" || ( -n "$prev_tun_ns" && "$orig_ns" == "$prev_tun_ns" ) ]] || ! _net_valid_ipv4 "$orig_ns"; then
    orig_ns="127.0.0.11"
  fi
  printf 'nameserver %s\noptions ndots:0 timeout:2 attempts:2\n' "$orig_ns" > "$resolv_file"
}

extract_b64_tun_v4_cidr() {
  python3 -c '
import base64, ipaddress, json, sys
raw = sys.stdin.read().strip()
if not raw:
    raise SystemExit(0)
try:
    cfg = json.loads(base64.b64decode(raw).decode("utf-8"))
except Exception:
    raise SystemExit(0)
for ib in cfg.get("inbounds") or []:
    if not isinstance(ib, dict) or ib.get("type") != "tun":
        continue
    addrs = ib.get("address") or []
    if isinstance(addrs, str):
        addrs = [addrs]
    for item in addrs:
        try:
            iface = ipaddress.ip_interface(str(item).strip())
        except ValueError:
            continue
        if iface.version == 4:
            print(str(iface))
            raise SystemExit(0)
' 2>/dev/null || true
}

extract_config_tun_v4_cidr() {
  python3 - "$1" <<'PY' 2>/dev/null || true
import ipaddress, json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    cfg = json.load(fh)
for ib in cfg.get("inbounds") or []:
    if not isinstance(ib, dict) or ib.get("type") != "tun":
        continue
    addrs = ib.get("address") or []
    if isinstance(addrs, str):
        addrs = [addrs]
    for raw in addrs:
        try:
            iface = ipaddress.ip_interface(str(raw).strip())
        except ValueError:
            continue
        if iface.version == 4:
            print(str(iface))
            raise SystemExit(0)
PY
}

validate_tun_address_no_overlap() {
  local cfg_path="${1:-}" from_b64="${2:-}" fallback_tun="${TUN_ADDRESS:-198.18.0.1/30}" iface_lines=""
  if [[ -z "$from_b64" ]]; then
    if [[ -n "${_NET_SINGBOX_B64:-}" ]]; then
      from_b64="1"
    else
      from_b64="0"
    fi
  fi
  iface_lines="$(ip -o -4 addr show scope global 2>/dev/null || true)"
  python3 - "$cfg_path" "$fallback_tun" "$iface_lines" "$from_b64" <<'PY'
import ipaddress, json, sys

cfg_path, fallback_tun, iface_lines, from_b64_raw = sys.argv[1:5]
from_b64 = from_b64_raw == "1"
tun_cidrs: list[str] = []
if cfg_path:
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            cfg = json.load(fh)
        for ib in cfg.get("inbounds") or []:
            if not isinstance(ib, dict) or ib.get("type") != "tun":
                continue
            addrs = ib.get("address") or []
            if isinstance(addrs, str):
                addrs = [addrs]
            for raw in addrs:
                text = str(raw).strip()
                if text and text not in tun_cidrs:
                    tun_cidrs.append(text)
    except Exception:
        pass
if not tun_cidrs and fallback_tun:
    tun_cidrs.append(fallback_tun)

tun_nets: list[tuple[str, ipaddress.IPv4Network]] = []
for raw in tun_cidrs:
    try:
        iface = ipaddress.ip_interface(raw)
    except ValueError as exc:
        print(f"error: invalid TUN_ADDRESS {raw!r}: {exc}", file=sys.stderr)
        raise SystemExit(1)
    if iface.version == 4:
        tun_nets.append((raw, iface.network))

for line in iface_lines.splitlines():
    parts = line.split()
    if len(parts) < 4:
        continue
    dev = parts[1].split("@", 1)[0]
    if dev in ("lo", "tun0"):
        continue
    try:
        idx = parts.index("inet")
        cidr = parts[idx + 1]
    except (ValueError, IndexError):
        continue
    try:
        dev_iface = ipaddress.ip_interface(cidr)
    except ValueError:
        continue
    if dev_iface.version != 4:
        continue
    for raw_tun, tun_net in tun_nets:
        if tun_net.overlaps(dev_iface.network):
            if from_b64:
                print(
                    f"error: baked TUN address ({raw_tun}) in CAC_SINGBOX_CONFIG_B64 overlaps gateway interface {dev} ({cidr}); "
                    f"set a non-overlapping TUN_ADDRESS (e.g. 198.18.0.1/30) in docker/.env and re-import your Mihomo YAML "
                    f"with 'cac docker net proxy <mihomo.yaml>' (or regenerate CAC_SINGBOX_CONFIG_B64)",
                    file=sys.stderr,
                )
            else:
                print(
                    f"error: TUN_ADDRESS ({raw_tun}) overlaps gateway interface {dev} ({cidr}); "
                    f"set a non-overlapping TUN_ADDRESS (e.g. 198.18.0.1/30) in docker/.env and run 'cac docker net restart'",
                    file=sys.stderr,
                )
            raise SystemExit(1)
PY
}

_configured_tun_cidr="${TUN_ADDRESS:-198.18.0.1/30}"
_effective_tun_cidr="$_configured_tun_cidr"
_patch_b64_tun_cidr=""
if [[ -n "$_NET_SINGBOX_B64" ]]; then
  _b64_tun_cidr="$(extract_b64_tun_v4_cidr <<<"$_NET_SINGBOX_B64")"
  if [[ -n "$_b64_tun_cidr" ]]; then
    # Transparently migrate legacy v0.2.35 default 172.19.0.1/30 baked into CAC_SINGBOX_CONFIG_B64
    # (or apply any explicit custom TUN_ADDRESS configured in docker/.env) even if the source YAML was moved.
    if [[ "$_b64_tun_cidr" == "172.19.0.1/30" && "$_configured_tun_cidr" != "172.19.0.1/30" ]]; then
      _patch_b64_tun_cidr="$_configured_tun_cidr"
      _effective_tun_cidr="$_configured_tun_cidr"
    elif [[ -n "${TUN_ADDRESS:-}" && "${TUN_ADDRESS}" != "198.18.0.1/30" && "${TUN_ADDRESS}" != "172.19.0.1/30" && "$_b64_tun_cidr" != "${TUN_ADDRESS}" ]]; then
      _patch_b64_tun_cidr="${TUN_ADDRESS}"
      _effective_tun_cidr="${TUN_ADDRESS}"
    else
      _effective_tun_cidr="$_b64_tun_cidr"
    fi
  fi
fi
TUN_DNS="$(compute_tun_dns "$_effective_tun_cidr")"
restore_pre_tun_resolv_conf "$TUN_DNS"
strip_pinned_proxy_hosts

capture_wan_routes
apply_net_qos
while IFS= read -r _proxy_target; do
  [[ -n "$_proxy_target" ]] || continue
  while IFS= read -r _spec; do
    [[ -n "$_spec" ]] && _PROXY_ROUTE_SPECS+=("$_spec")
  done < <(capture_named_route "$_proxy_target")
done < <(proxy_host_targets)

if [[ "$SINGBOX_ENABLE" == "1" ]]; then
  umask 077
  # Resolve pre-TUN upstream DNS before either Mihomo base64 or URI rendering.
  # Also rewrite `local` to the pre-TUN IP so overwriting /etc/resolv.conf with TUN_DNS cannot self-loop.
  _orig_ns="$(awk '/^nameserver[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  if [[ -z "$_orig_ns" || "$_orig_ns" == "$TUN_DNS" ]]; then
    _orig_ns="127.0.0.11"
  fi
  export CAC_BOOTSTRAP_DNS_SERVER="$_orig_ns"
  _direct_dns_raw="${CAC_DIRECT_DNS_SERVER:-}"
  _direct_dns_norm="$(printf '%s' "$_direct_dns_raw" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
  _explicit_b64_direct_dns=""
  if [[ -n "$_direct_dns_norm" ]]; then
    if [[ "$_direct_dns_norm" == "local" ]]; then
      _explicit_b64_direct_dns="$_orig_ns"
    else
      _explicit_b64_direct_dns="$_direct_dns_raw"
    fi
  fi
  if [[ -z "$_direct_dns_norm" || "$_direct_dns_norm" == "local" ]]; then
    export CAC_DIRECT_DNS_SERVER="$_orig_ns"
  fi
  _remote_dns_norm="$(printf '%s' "${DNS_SERVER:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
  if [[ "$_remote_dns_norm" == "local" ]]; then
    echo "Refusing DNS_SERVER=local: remote DNS must not use container /etc/resolv.conf (would bypass proxy or self-loop)" >&2
    exit 1
  fi
  _config_from_b64=0
  if [[ -n "$_NET_SINGBOX_B64" ]]; then
    _config_from_b64=1
    python3 -c '
import base64, sys
try:
    sys.stdout.write(base64.b64decode(sys.stdin.read().strip()).decode("utf-8"))
except Exception as exc:
    print(f"Failed to decode CAC_SINGBOX_CONFIG_B64: {exc}", file=sys.stderr)
    raise SystemExit(1)
' <<<"$_NET_SINGBOX_B64" > /etc/sing-box/config.json
    CAC_PROXY_DNS_MODE="$CAC_PROXY_DNS_MODE" CAC_PROXY_DNS_PROBE=1 \
      patch_gateway_singbox_config /etc/sing-box/config.json "$_explicit_b64_direct_dns" "$_patch_b64_tun_cidr"
  else
    export CAC_GATEWAY_IP CAC_LAN_SUBNET CAC_ENABLE_DIND CAC_DIND_GATEWAY_IP CAC_DIND_LAN_SUBNET CAC_DIND_IP
    PROXY_URI="$_NET_PROXY_URI" \
    CAC_PROXY_DNS_MODE="$CAC_PROXY_DNS_MODE" \
    CAC_PROXY_DNS_PROBE=1 \
    CAC_DNS_META_OUT="$CAC_NET_DNS_META_FILE" \
    python3 -m ccimage > /etc/sing-box/config.json \
      || { echo "Failed to generate sing-box config" >&2; exit 1; }
  fi
  chmod 0600 /etc/sing-box/config.json
  load_dns_meta "$CAC_NET_DNS_META_FILE"
  _NET_PROXY_URI=""
  _NET_SINGBOX_B64=""
  umask 022

  validate_tun_address_no_overlap /etc/sing-box/config.json "$_config_from_b64"
  _cfg_tun_cidr="$(extract_config_tun_v4_cidr /etc/sing-box/config.json)"
  if [[ -n "$_cfg_tun_cidr" ]]; then
    TUN_DNS="$(compute_tun_dns "$_cfg_tun_cidr")"
  fi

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

  # Wait for sing-box auto_redirect to finish populating BOTH output and prerouting/input
  # chains in `table inet sing-box` before inserting SSH bypass rules.
  _sb_auto_redirect=0
  if grep -Eq '"auto_redirect"[[:space:]]*:[[:space:]]*true' /etc/sing-box/config.json 2>/dev/null; then
    _sb_auto_redirect=1
  fi
  _sb_chains_ready=0
  if [[ "$_sb_auto_redirect" == "1" ]]; then
    for _ in $(seq 1 160); do
      if _sb_tbl="$(nft list table inet sing-box 2>/dev/null)" &&
         grep -Eq '^[[:space:]]*chain[[:space:]]+.*output' <<<"$_sb_tbl" &&
         grep -Eq '^[[:space:]]*chain[[:space:]]+.*(prerouting|input)' <<<"$_sb_tbl"; then
        _sb_chains_ready=1
        break
      fi
      kill -0 "$_SINGBOX_PID" 2>/dev/null || { echo "sing-box exited while populating nftables chains" >&2; exit 1; }
      sleep 0.05
    done
    if [[ "$_sb_chains_ready" != "1" ]]; then
      echo "sing-box auto_redirect did not populate both output and prerouting/input chains in table inet sing-box within timeout" >&2
      exit 1
    fi
  fi

  _NET_EFFECTIVE_MODE="sing-box"
  _NET_EFFECTIVE_BACKEND="sing-box"
  _NET_BACKEND_PID="$_SINGBOX_PID"
  _NET_TUN_DEV="tun0"

  printf '%s\n' "$TUN_DNS" > /run/cac-net/tun-nameserver
  printf 'nameserver %s\noptions ndots:0 timeout:2 attempts:2\n' "$TUN_DNS" > /etc/resolv.conf

  for _spec in "${_PROXY_ROUTE_SPECS[@]}"; do
    pin_named_route "$_spec"
  done
  install_ssh_bypass_routes || { echo "Failed to install SSH bypass routes" >&2; exit 1; }
  echo "Gateway sing-box TUN active (LAN gateway: ${CAC_GATEWAY_IP}, DNS: ${CAC_GATEWAY_IP}:53)"
elif [[ "$SINGBOX_ENABLE" == "0" ]]; then
  _NET_EFFECTIVE_MODE="ssh-only"
  _NET_EFFECTIVE_BACKEND="none"
  _NET_BACKEND_PID=""
  _NET_TUN_DEV=""
  echo "Gateway running with SINGBOX_ENABLE=0 (SSH forwarding only; no internet routing)."
fi

if [[ "$CAC_ENABLE_SSH" == "1" ]]; then
  _max_conn="${CAC_SSH_MAX_CONN:-64}"
  [[ "$_max_conn" =~ ^[0-9]+$ ]] && (( _max_conn > 0 )) || _max_conn=64
  socat -b 65536 "TCP4-LISTEN:${CAC_SSH_CONTAINER_PORT},reuseaddr,fork,max-children=${_max_conn},nodelay,keepalive" "TCP4:${CAC_MAIN_IP}:${CAC_SSH_CONTAINER_PORT},nodelay,keepalive" &
  _SOCAT_PID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$_SOCAT_PID" 2>/dev/null || break
    _ss_out="$(ss -ltnH "sport = :${CAC_SSH_CONTAINER_PORT}" 2>/dev/null || true)"
    if [[ -n "$_ss_out" ]]; then
      break
    fi
    sleep 0.02
  done
  kill -0 "$_SOCAT_PID" 2>/dev/null || { echo "SSH port forwarder failed to start" >&2; exit 1; }
  echo "Gateway SSH forwarder active (:${CAC_SSH_CONTAINER_PORT} -> ${CAC_MAIN_IP}:${CAC_SSH_CONTAINER_PORT}, max-children=${_max_conn})"
fi

announce_gateway_arp_on() {
  local target_gw="$1" peer_ip="${2:-}" peer_port="${3:-0}" lan_dev=""
  [[ -n "$target_gw" ]] || return 0
  lan_dev="$(iface_for_ip "$target_gw")"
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
        c = socket.create_connection((peer_ip, peer_port), timeout=0.3)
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

write_net_status() {
  local ready_flag="${1:-1}" tmp_status="" now_ts=""
  local ready_json="false" ssh_json="false" v6_blk_json="false" v6_kdis_json="false" direct_fakeip_json="false"
  local bpid="${_NET_BACKEND_PID:-0}" spid="${_SOCAT_PID:-0}"
  [[ "$ready_flag" == "1" ]] && ready_json="true"
  [[ "$CAC_ENABLE_SSH" == "1" ]] && ssh_json="true"
  [[ "$DISABLE_IPV6" == "1" ]] && v6_blk_json="true"
  [[ "$_NET_IPV6_KERNEL_DISABLED" == "1" ]] && v6_kdis_json="true"
  [[ "$_NET_DIRECT_DNS_FAKEIP" == "1" ]] && direct_fakeip_json="true"
  [[ "$bpid" =~ ^[0-9]+$ ]] || bpid=0
  [[ "$spid" =~ ^[0-9]+$ ]] || spid=0
  printf -v now_ts '%(%s)T' -1
  tmp_status="${CAC_NET_STATUS_FILE}.tmp.$$"
  printf '{"backend":"%s","backend_pid":%s,"configured_mode":"%s","direct_dns_fakeip":%s,"direct_dns_fakeip_detail":"%s","direct_dns_server":"%s","effective_mode":"%s","fallback_reason":"%s","instance_id":"%s","ipv6_blocked":%s,"ipv6_kernel_disabled":%s,"killswitch_active":true,"ready":%s,"remote_dns_configured_mode":"%s","remote_dns_fallback_reason":"%s","remote_dns_mode":"%s","remote_dns_probe_ms":"%s","remote_dns_server":"%s","schema_version":1,"ssh_enabled":%s,"ssh_pid":%s,"tun_dev":"%s","updated_at":%s}\n' \
    "$(_net_json_escape "$_NET_EFFECTIVE_BACKEND")" \
    "$bpid" \
    "$(_net_json_escape "$_NET_CONFIGURED_MODE")" \
    "$direct_fakeip_json" \
    "$(_net_json_escape "$_NET_DIRECT_DNS_FAKEIP_DETAIL")" \
    "$(_net_json_escape "$_NET_DIRECT_DNS_SERVER")" \
    "$(_net_json_escape "$_NET_EFFECTIVE_MODE")" \
    "$(_net_json_escape "$_NET_FALLBACK_REASON")" \
    "$(_net_json_escape "$CAC_NET_INSTANCE_ID")" \
    "$v6_blk_json" \
    "$v6_kdis_json" \
    "$ready_json" \
    "$(_net_json_escape "$_NET_REMOTE_DNS_CONFIGURED_MODE")" \
    "$(_net_json_escape "$_NET_REMOTE_DNS_FALLBACK_REASON")" \
    "$(_net_json_escape "$_NET_REMOTE_DNS_MODE")" \
    "$(_net_json_escape "$_NET_REMOTE_DNS_PROBE_MS")" \
    "$(_net_json_escape "$_NET_REMOTE_DNS_SERVER")" \
    "$ssh_json" \
    "$spid" \
    "$(_net_json_escape "$_NET_TUN_DEV")" \
    "$now_ts" > "$tmp_status"
  chmod 0644 "$tmp_status"
  mv -f "$tmp_status" "$CAC_NET_STATUS_FILE"
}

verify_net_backend_alive() {
  [[ "$_NET_EFFECTIVE_BACKEND" == "none" ]] && return 0
  [[ "${_NET_BACKEND_PID:-}" =~ ^[1-9][0-9]*$ ]] && kill -0 "$_NET_BACKEND_PID" 2>/dev/null || return 1
  if [[ -n "$_NET_TUN_DEV" ]]; then
    [[ -d "/sys/class/net/${_NET_TUN_DEV}" ]] || ip -o link show "$_NET_TUN_DEV" >/dev/null 2>&1 || return 1
  fi
  return 0
}

write_net_status 1
printf '%s\n' "$CAC_NET_INSTANCE_ID" > "$CAC_NET_READY_FILE"
chmod 0644 "$CAC_NET_READY_FILE"
# Run GARP/peer refresh asynchronously after signaling readiness so cold boot never stalls on nonexistent peers.
announce_gateway_arp &

_shutdown() {
  local status=$?
  trap - EXIT INT TERM
  rm -f "$CAC_NET_READY_FILE" "$CAC_NET_STATUS_FILE"
  [[ -n "$_KEEPALIVE_PID" ]] && kill -TERM "$_KEEPALIVE_PID" 2>/dev/null || true
  [[ -n "$_SOCAT_PID" ]] && kill -TERM "$_SOCAT_PID" 2>/dev/null || true
  [[ -n "$_SINGBOX_PID" ]] && kill -TERM "$_SINGBOX_PID" 2>/dev/null && wait "$_SINGBOX_PID" 2>/dev/null || true
  exit "$status"
}
trap _shutdown EXIT INT TERM

while true; do
  _nft_rc=0
  _verify_gateway_nft_rules || _nft_rc=$?
  if [[ "$_nft_rc" -eq 3 ]]; then
    echo "Gateway IPv6 block nftables table missing; stopping gateway immediately" >&2
    exit 1
  elif [[ "$_nft_rc" -ne 0 ]]; then
    echo "Gateway nftables kill-switch missing; stopping gateway immediately" >&2
    exit 1
  fi
  if ! verify_net_backend_alive; then
    echo "Gateway backend (${_NET_EFFECTIVE_BACKEND}${_NET_TUN_DEV:+/${_NET_TUN_DEV}}) unavailable; stopping gateway for automatic recovery" >&2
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
