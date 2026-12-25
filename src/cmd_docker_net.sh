# ── cac docker — network gateway proxy and status commands ────────────────────────────
# shellcheck disable=SC2154  # globals are defined in sibling src/cmd_docker_*.sh modules

_dk_net_set_proxy() {
  local raw_proxy="${1:-}" proxy="" proxy_chain_yaml="" direct_keywords=""
  local chain_main_b64="" chain_policy="" host_os=""
  local had_prev_env=0 prev_had_proxy=0 k=""
  local -a env_ops=() rollback_ops=()
  local saved_msg=""
  if [[ "$raw_proxy" == --stdin ]]; then
    raw_proxy=""
    if [[ -t 0 ]]; then
      raw_proxy="$(_dk_prompt_secret "Proxy URI or Mihomo YAML path (input hidden)")" || return 1
    else
      IFS= read -r raw_proxy || [[ -n "$raw_proxy" ]] || return 1
      raw_proxy="${raw_proxy%$'\r'}"
    fi
  fi
  if [[ -z "$raw_proxy" ]]; then
    _err "Usage: cac docker net proxy <proxy_uri|mihomo.yaml|--stdin>"
    return 1
  fi
  _dk_init || return 1
  _dk_load_env
  host_os="$(_cac_host_os)" || return 1

  if proxy_chain_yaml="$(_dk_yaml_file_abs "$raw_proxy" 2>/dev/null)"; then
    local rendered_chain=""
    direct_keywords="$(_dk_effective_direct_keywords)"
    _info "Mihomo YAML detected; generating sing-box TUN chain config..."
    rendered_chain="$(_dk_render_mihomo_chain_b64 "$proxy_chain_yaml" "$direct_keywords")" || return 1
    IFS=$'\t' read -r chain_main_b64 chain_policy <<<"$rendered_chain"
    [[ -n "$chain_main_b64" ]] || return 1
    env_ops=(
      set PROXY_URI "mihomo-chain://generated"
      set CAC_PROXY_CONFIG_KIND "mihomo-chain"
      set CAC_SINGBOX_CONFIG_B64 "$chain_main_b64"
      set CAC_PROXY_CHAIN_POLICY "$chain_policy"
      set CAC_PROXY_CHAIN_SOURCE "$proxy_chain_yaml"
    )
    saved_msg="Saved Mihomo chain proxy (policy: ${chain_policy})"
  else
    local allow_unverified_hy2_pin=""
    allow_unverified_hy2_pin="${CAC_ALLOW_UNVERIFIED_HY2_PIN:-$(_dk_read_env CAC_ALLOW_UNVERIFIED_HY2_PIN)}"
    allow_unverified_hy2_pin="${allow_unverified_hy2_pin:-0}"
    proxy="$(_dk_normalize_proxy_uri "$raw_proxy")"
    _dk_validate_proxy_uri_for_singbox "$proxy" "$allow_unverified_hy2_pin" "$raw_proxy" || return 1
    case "$proxy" in
      host.docker.internal:*|*://*host.docker.internal:*)
        _info "Rewrote loopback proxy to \033[1m$(_dk_mask_proxy_display "$proxy")\033[0m for gateway access"
        if [[ "$host_os" == "linux" ]]; then
          _warn "On Linux, ensure the host proxy listens on 0.0.0.0 (or docker0) so host.docker.internal can reach it."
        fi
        ;;
    esac
    env_ops=(
      set PROXY_URI "$proxy"
      set CAC_PROXY_CONFIG_KIND "uri"
      del CAC_SINGBOX_CONFIG_B64
      del CAC_PROXY_CHAIN_SOURCE
      del CAC_PROXY_CHAIN_POLICY
    )
    saved_msg="Saved proxy: $(_dk_mask_proxy_display "$proxy")"
  fi

  # Capture only the 5 proxy keys in memory for locked, secret-file-free rollback that
  # never clobbers concurrent updates to unrelated keys in .env.
  if [[ -f "$_dk_env_file" && ! -L "$_dk_env_file" ]]; then
    had_prev_env=1
    if [[ -n "$(_dk_read_env PROXY_URI)" || -n "$(_dk_read_env CAC_SINGBOX_CONFIG_B64)" ]]; then
      prev_had_proxy=1
    fi
  fi
  for k in PROXY_URI CAC_PROXY_CONFIG_KIND CAC_SINGBOX_CONFIG_B64 CAC_PROXY_CHAIN_SOURCE CAC_PROXY_CHAIN_POLICY; do
    if [[ "$had_prev_env" -eq 1 ]] && _dk_has_env "$k"; then
      rollback_ops+=(set "$k" "$(_dk_read_env "$k")")
    else
      rollback_ops+=(del "$k")
    fi
  done

  _dk_write_env_batch "${env_ops[@]}" || return 1
  _ok "$saved_msg"

  if _dk_skip_mihomo_refresh=1 _dk_restart_net_only; then
    return 0
  fi

  _warn "New proxy gateway failed to become ready; rolling back previous proxy configuration..."
  if _dk_write_env_batch "${rollback_ops[@]}"; then
    if [[ "$had_prev_env" -eq 0 && -f "$_dk_env_file" && ! -s "$_dk_env_file" ]]; then
      rm -f "$_dk_env_file" 2>/dev/null || true
    fi
    _dk_env_reset_loaded
    _dk_load_env || true
    if declare -F _dk_sync_secret_files >/dev/null 2>&1; then
      _dk_sync_secret_files >/dev/null 2>&1 || true
    fi
    if [[ "$prev_had_proxy" -eq 1 ]]; then
      if _dk_skip_mihomo_refresh=1 _dk_restart_net_only; then
        _warn "Rolled back to previous proxy configuration and restored network gateway."
      else
        _err "Restored previous ${_dk_env_file}, but automatic rollback restart of network gateway failed; check: cac docker net logs"
      fi
    else
      _warn "Restored previous ${_dk_env_file}."
    fi
  else
    _err "Failed to roll back previous proxy keys in ${_dk_env_file}"
  fi
  return 1
}

_dk_cmd_net_status() {
  _dk_init_readonly || return 1
  _dk_load_env
  local net_state net_health net_platform main_state proxy_kind proxy _h _p _rest
  local ssh_enabled ssh_bind ssh_port tun_status="inactive" ks_status="inactive" v6_status="unknown"
  _dk_inspect_stack_containers 0
  net_state="$_dk_insp_net_state"
  net_health="$_dk_insp_net_health"
  main_state="$_dk_insp_main_state"
  if ! _dk_fn_has_marker _dk_container_state "_dk_compose ps --all"; then
    main_state="$(_dk_container_state)"
  fi
  _dk_image_platform_into net_platform "$_dk_net_image"
  proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
  proxy="$(_dk_read_env PROXY_URI)"
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"

  echo ""
  printf "\033[1mcac docker net status\033[0m\n"
  echo ""
  printf "  Gateway:    %s (%s%s)\n" "${CAC_NET_CONTAINER_NAME:-boris-net}" "${net_state:-not created}" "${net_health:+, $net_health}"
  printf "  Net image:  %s (%s)\n" "$_dk_net_image" "${net_platform:-not built}"
  if [[ "$proxy_kind" == "mihomo-chain" ]]; then
    printf "  Proxy:      mihomo-chain (%s)\n" "${CAC_PROXY_CHAIN_POLICY:-auto}"
    [[ -n "${CAC_PROXY_CHAIN_SOURCE:-}" ]] && printf "  Source:     %s\n" "$CAC_PROXY_CHAIN_SOURCE"
  elif [[ -n "$proxy" ]]; then
    printf "  Proxy:      %s\n" "$(_dk_mask_proxy_display "$proxy")"
  else
    printf "  Proxy:      \033[33mnot configured\033[0m\n"
  fi
  printf "  LAN subnet: %s (gw %s -> main %s)\n" "${CAC_LAN_SUBNET:-192.168.188.0/24}" "${CAC_GATEWAY_IP:-192.168.188.2}" "${CAC_MAIN_IP:-192.168.188.10}"
  if [[ "$ssh_enabled" == "0" ]]; then
    printf "  SSH listen: disabled (CAC_ENABLE_SSH=0)\n"
  else
    printf "  SSH listen: %s:%s -> %s:%s\n" "$ssh_bind" "$ssh_port" "${CAC_MAIN_IP:-192.168.188.10}" "${CAC_SSH_CONTAINER_PORT:-22}"
  fi

  if [[ "$net_state" == "running" ]]; then
    local _net_probe_out="" _net_probe_line=""
    _net_probe_out="$(_dk_compose exec -T "$_dk_net_service" sh -c '
      backend_line="inactive"
      if [ -r /run/cac-net/status.json ]; then
        parsed="$(python3 -c '\''import json; d=json.load(open("/run/cac-net/status.json")); b=d.get("backend","none"); t=d.get("tun_dev",""); m=d.get("effective_mode",b); r=d.get("ready",False); print(("active (%s%s)" % (m, (" + " + t) if t else "")) if r else ("not ready (%s)" % m))'\'' 2>/dev/null || true)"
        [ -n "$parsed" ] && backend_line="$parsed"
      elif [ -d /sys/class/net/tun0 ] && pgrep -x sing-box >/dev/null 2>&1; then
        backend_line="active (sing-box + tun0)"
      elif ip -o link show tun0 >/dev/null 2>&1 && pgrep -x sing-box >/dev/null 2>&1; then
        backend_line="active (sing-box + tun0)"
      fi
      ks_line="inactive"
      nft list table inet cac_killswitch 2>/dev/null | grep -q "policy drop" && ks_line="enforced (forward drop)"
      v6_line="partial"
      if [ ! -d /proc/sys/net/ipv6 ]; then
        v6_line="blocked (kernel disabled)"
      elif [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = "1" ] && nft list table ip6 cac_block_v6 2>/dev/null | grep -q "policy drop"; then
        v6_line="blocked"
      fi
      printf "BACKEND=%s\nKS=%s\nV6=%s\n" "$backend_line" "$ks_line" "$v6_line"
    ' 2>/dev/null | tr -d '\r' || true)"
    while IFS= read -r _net_probe_line; do
      case "$_net_probe_line" in
        BACKEND=*) tun_status="${_net_probe_line#BACKEND=}" ;;
        KS=*)      ks_status="${_net_probe_line#KS=}" ;;
        V6=*)      v6_status="${_net_probe_line#V6=}" ;;
      esac
    done <<<"$_net_probe_out"
    [[ -n "$v6_status" ]] || v6_status="unknown"
    printf "  Backend:    %s\n" "$tun_status"
    printf "  KillSwitch: %s\n" "$ks_status"
    printf "  IPv6:       %s\n" "$v6_status"
  fi
  printf "  Main state: %s\n" "${main_state:-not created}"
  echo ""
}

_dk_cmd_net() {
  local action="${1:-}"
  shift 2>/dev/null || true
  case "$action" in
    restart)
      if [[ -n "${1:-}" ]]; then
        _dk_net_set_proxy "$1"
      else
        _dk_restart_net_only
      fi
      ;;
    proxy|set-proxy)
      _dk_net_set_proxy "${1:-}"
      ;;
    status)
      _dk_cmd_net_status
      ;;
    logs)
      _dk_init_readonly || return 1
      _dk_compose logs --tail=50 -f "$_dk_net_service"
      ;;
    ""|help|-h|--help)
      cat <<'EOF'
Usage: cac docker net <subcommand>

  restart [proxy|yaml]  Hot-restart ONLY the network gateway (main container stays running)
  proxy <proxy|yaml>    Update proxy URI or Mihomo YAML and hot-restart ONLY the gateway
  proxy --stdin         Read one URI or YAML path privately from stdin or a hidden prompt
  status                Show gateway container, TUN, kill-switch, IPv6, and SSH forwarding state
  logs                  Follow network gateway container logs
EOF
      ;;
    *)
      _err "Unknown net subcommand: $action"
      _info "Use: cac docker net help"
      return 1
      ;;
  esac
}
