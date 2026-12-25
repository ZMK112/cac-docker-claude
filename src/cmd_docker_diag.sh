# ── cac docker — diagnostics, status, stats, clean, check, port, logs ────────────────────────────
# shellcheck disable=SC2154  # globals are defined in sibling src/cmd_docker_*.sh modules

_dk_run_cac_check() {
  local runtime_user
  runtime_user="$(_dk_runtime_user_name)"
  _dk_compose exec -T -u "$runtime_user" "$_dk_service" \
    timeout 90 sh -c 'unset CAC_GATEWAY_IP; exec /usr/local/bin/cac-check "$@"' _ "$@"
}

_dk_stats_alerts() {
  local states stats require_dind=0
  if _dk_dind_enabled; then require_dind=1; fi
  states="$(_dk_host_docker inspect -f '{{.Name}} {{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{index .Config.Labels "com.docker.compose.service"}}' "$@")" || return 1
  stats="$(_dk_host_docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemPerc}} {{.PIDs}}' "$@")" || return 1
  printf '%s\n' "$states" "$stats" | LC_ALL=C awk -v dind="$require_dind" '
    /^\// {
      seen[$5]=1
      if ($2 != "running" || $3+0 >= 3 || $4 == "unhealthy") {
        print "WARN", $1, $2, "restarts=" $3, $4; alert=1
      }
      next
    }
    NF {
      high = ($2+0 >= 95 || $3+0 >= 85 || $4+0 >= 512)
      if (high) alert=1
      print (high ? "WARN" : "OK"), $1, "cpu=" $2, "memory=" $3, "pids=" $4
    }
    END {
      if (!seen["cac"]) { print "WARN missing workstation (cac)"; alert=1 }
      if (!seen["net"]) { print "WARN missing gateway (net)"; alert=1 }
      if (dind && !seen["dind"]) { print "WARN missing dind"; alert=1 }
      if (alert) exit 2
    }'
}

_dk_cmd_stats() {
  local ids id arg watch=0 alerts=0 rc=0 usage="Usage: cac docker stats [--watch] [--alerts]"
  local -a args=() targets=()
  for arg in "$@"; do
    case "$arg" in
      --watch) watch=1 ;;
      --alerts) alerts=1 ;;
      -h|--help) echo "$usage"; return 0 ;;
      *) _err "$usage"; return 1 ;;
    esac
  done
  _dk_init_readonly || return 1
  if (( ! watch )); then args+=(--no-stream); fi
  while true; do
    targets=()
    if (( alerts )); then ids="$(_dk_compose ps -aq)" || return 1
    else ids="$(_dk_compose ps -q)" || return 1
    fi
    while IFS= read -r id; do
      [[ -n "$id" ]] && targets+=("$id")
    done <<< "$ids"
    if (( ! ${#targets[@]} )); then
      _info "No running CAC containers"
      if (( alerts )); then return 2; fi
      return 0
    fi
    if (( ! alerts )); then
      _dk_host_docker stats ${args[@]+"${args[@]}"} "${targets[@]}"
      return
    fi
    rc=0
    _dk_stats_alerts "${targets[@]}" || rc=$?
    if (( ! watch || rc == 1 )); then return "$rc"; fi
    sleep 10
  done
}

_dk_cmd_clean() {
  local apply=0 preview=0 cache=0 candidates="" ref rest failed=0
  local usage="Usage: cac docker clean [--cache] [--dry-run | --apply]"
  while (( $# )); do
    case "$1" in
      --cache) cache=1 ;;
      --apply) apply=1 ;;
      --dry-run) preview=1 ;;
      -h|--help) echo "$usage"; return 0 ;;
      *) _err "$usage"; return 1 ;;
    esac
    shift
  done
  if (( apply && preview )); then _err "$usage"; return 1; fi
  if (( cache )); then
    _warn "Shared Docker builder cache across ALL projects, unused for at least 14 days."
    if (( apply )); then
      _dk_host_docker builder prune --filter until=336h --force
    else
      _info "Preview only. The Build Cache row is the host total, not a deletion estimate."
      _dk_host_docker system df
    fi
    return
  fi
  _dk_init_readonly || return 1
  candidates="$(_dk_project_image_cleanup_candidates retain)" || return 1
  _info "Unused CAC release images, excluding the two newest versions per repository"
  if [[ -z "$candidates" ]]; then _info "No eligible images"; return 0; fi
  if (( ! apply )); then
    printf '%s\n' "$candidates" | cut -f1,4,5
    _info "Preview only. Use --apply to remove these image tags."
    return 0
  fi
  while IFS=$'\t' read -r ref rest; do
    [[ -n "$ref" ]] || continue
    _dk_host_docker image rm "$ref" || failed=1
  done <<< "$candidates"
  return "$failed"
}

_dk_valid_exit_ipv4() {
  local octet
  [[ "${1:-}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1}"; do
    [[ "$octet" != 0?* ]] && (( 10#$octet <= 255 )) || return 1
  done
}

_dk_check_exit_ipv4() {
  # Accept both current and legacy check output. Never parse durations or a failed probe.
  LC_ALL=C awk '
    { sub(/\r$/, ""); gsub(/\033\[[0-9;]*[A-Za-z]/, "") }
    /^\[EXIT[[:space:]]*\][[:space:]]+(ok|PASS)[[:space:]]+/ {
      sub(/^\[EXIT[[:space:]]*\][[:space:]]+(ok|PASS)[[:space:]]+/, "")
      if (split($1, a, /\./) != 4) next
      for (i=1; i<=4; i++) if (a[i] !~ /^[0-9]+$/ || a[i] ~ /^0[0-9]/ || length(a[i])>3 || a[i]+0>255) next
      print $1
      exit
    }'
}

_dk_cmd_check() {
  local quick_arg="" verbose_arg=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --quick) quick_arg="--quick"; shift ;;
      -v|--verbose) verbose_arg="--verbose"; shift ;;
      -h|--help)
        echo "Usage: cac docker check [--quick] [--verbose|-v]"
        return 0
        ;;
      *)
        _err "Unknown option for 'cac docker check': $1"
        return 1
        ;;
    esac
  done
  _dk_init_readonly || return 1
  local rc=0 ssh_enabled ssh_port runtime_user target_platform net_actual_platform net_state singbox_enabled
  local container_name="" ws_state="" configured_ws_img="" configured_ws_id="" configured_ws_plat=""
  local running_ws_id="" running_ws_ref="" ws_plat=""
  runtime_user="$(_dk_runtime_user_name)"
  _dk_docker_platform_into target_platform || return 1
  if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
    configured_ws_img="$(_dk_effective_workstation_image_ref)"
  else
    configured_ws_img="$_dk_image"
  fi
  local check_dind_img=""
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    check_dind_img="$(_dk_dind_image_ref 2>/dev/null || true)"
  fi
  _dk_image_meta_prefetch "$_dk_net_image" "$configured_ws_img" ${check_dind_img:+"$check_dind_img"}
  _dk_image_platform_into net_actual_platform "$_dk_net_image"
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  singbox_enabled="${SINGBOX_ENABLE:-$(_dk_read_env SINGBOX_ENABLE)}"
  singbox_enabled="${singbox_enabled:-1}"

  printf "\033[1mGateway Container\033[0m\n"
  net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
  if [[ "$net_state" == "running" ]]; then
    if [[ "$singbox_enabled" == "1" ]]; then
      local _gw_check_out="" _gw_check_rc=0 _gw_dns_line="" _gw_fakeip="0" _gw_fakeip_detail="" _gw_direct_dns="" _gw_line=""
      _gw_check_out="$(_dk_compose exec -T "$_dk_net_service" sh -c '
        if [ -x /usr/local/bin/net-entrypoint.sh ] && grep -q -- "--healthcheck" /usr/local/bin/net-entrypoint.sh 2>/dev/null; then
          /usr/local/bin/net-entrypoint.sh --healthcheck || exit 1
        else
          ip -o link show tun0 >/dev/null 2>&1 && pgrep -x sing-box >/dev/null 2>&1 || exit 1
        fi
        if [ -r /run/cac-net/status.json ]; then
          python3 -c '\''
import json
d = json.load(open("/run/cac-net/status.json"))
rd_cfg = d.get("remote_dns_configured_mode", "")
rd_mode = d.get("remote_dns_mode", "")
rd_srv = d.get("remote_dns_server", "")
rd_fb = d.get("remote_dns_fallback_reason", "")
rd_ms = d.get("remote_dns_probe_ms", "")
if rd_mode and rd_mode != "none":
    lbl = ("%s -> %s" % (rd_cfg, rd_mode)) if (rd_cfg and rd_cfg != rd_mode) else rd_mode
    parts = [rd_srv + " via proxy"] if rd_srv else []
    if rd_ms:
        parts.append("probe " + str(rd_ms) + "ms")
    if rd_fb:
        parts.append("fallback: " + rd_fb)
    print("DNS=" + lbl + ((" (" + ", ".join(parts) + ")") if parts else ""))
dd_srv = d.get("direct_dns_server", "")
if dd_srv:
    print("DIRECT_DNS=" + dd_srv)
if d.get("direct_dns_fakeip") is True:
    print("DIRECT_FAKEIP=1")
    print("DIRECT_FAKEIP_DETAIL=" + str(d.get("direct_dns_fakeip_detail", "")))
'\'' 2>/dev/null || true
        fi
      ' 2>/dev/null | tr -d '\r')" || _gw_check_rc=$?
      if [[ "$_gw_check_rc" -eq 0 ]]; then
        _ok "Gateway running and healthy in ${_dk_net_service} (${net_actual_platform:-unknown})"
        while IFS= read -r _gw_line; do
          case "$_gw_line" in
            DNS=*) _gw_dns_line="${_gw_line#DNS=}" ;;
            DIRECT_DNS=*) _gw_direct_dns="${_gw_line#DIRECT_DNS=}" ;;
            DIRECT_FAKEIP=*) _gw_fakeip="${_gw_line#DIRECT_FAKEIP=}" ;;
            DIRECT_FAKEIP_DETAIL=*) _gw_fakeip_detail="${_gw_line#DIRECT_FAKEIP_DETAIL=}" ;;
          esac
        done <<<"$_gw_check_out"
        [[ -n "$_gw_dns_line" ]] && _info "Gateway DNS: ${_gw_dns_line}"
        if [[ "$_gw_fakeip" == "1" ]]; then
          _warn "Direct DNS (${_gw_direct_dns:-127.0.0.11}) returned FakeIP (198.18.0.0/15): ${_gw_fakeip_detail:-direct keywords will be blocked by ip_is_private: reject}"
          _info "Fix without leaking non-direct DNS: \033[1mcac docker direct dns https://223.5.5.5/dns-query\033[0m"
        fi
      else
        _err "Gateway running, but healthcheck failed (backend/kill-switch not active)"
        rc=1
      fi
    else
      _ok "Gateway running (SINGBOX_ENABLE=0)"
    fi
  else
    _err "Gateway container state: ${net_state:-not running}"
    rc=1
  fi
  echo ""

  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    _dk_dind_run_host_inspect_check || rc=1
  fi

  local _host_ip_tmp="" _host_ip_pid="" _cac_check_tmp="" _cac_check_rc=0
  if [[ -z "$quick_arg" ]]; then
    _host_ip_tmp="$(mktemp 2>/dev/null || true)"
    if [[ -n "$_host_ip_tmp" ]]; then
      (
        _hi=""
        for _ip_url in https://ifconfig.me https://api.ipify.org https://icanhazip.com https://ipinfo.io/ip; do
          _hi="$(curl -4 --connect-timeout 5 --max-time 8 -sf "$_ip_url" 2>/dev/null | tr -d '[:space:]' || true)"
          if _dk_valid_exit_ipv4 "$_hi"; then
            printf '%s\n' "$_hi" > "$_host_ip_tmp"
            break
          fi
        done
      ) &
      _host_ip_pid=$!
    fi
    _cac_check_tmp="$(mktemp 2>/dev/null || true)"
  fi

  local -a _cac_check_args=()
  [[ -n "$quick_arg" ]] && _cac_check_args+=("$quick_arg")
  [[ -n "$verbose_arg" ]] && _cac_check_args+=("$verbose_arg")

  if [[ -n "$_cac_check_tmp" ]]; then
    _dk_run_cac_check ${_cac_check_args[@]+"${_cac_check_args[@]}"} | tee "$_cac_check_tmp" || _cac_check_rc=$?
    [[ "$_cac_check_rc" -eq 0 ]] || rc=1
  else
    _dk_run_cac_check ${_cac_check_args[@]+"${_cac_check_args[@]}"} || rc=1
  fi

  ws_state="$(_dk_container_state 2>/dev/null || true)"
  if [[ "$ws_state" == "running" ]]; then
    local _ws_meta=""
    _ws_meta="$(_dk_host_docker inspect -f '{{.Image}}|{{.Config.Image}}' "$container_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
    if [[ "$_ws_meta" == *"|"* ]]; then
      running_ws_id="${_ws_meta%%|*}"
      running_ws_ref="${_ws_meta#*|}"
    else
      running_ws_id="${_ws_meta:-$(_dk_host_docker inspect -f '{{.Image}}' "$container_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)}"
      running_ws_ref="$(_dk_host_docker inspect -f '{{.Config.Image}}' "$container_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
    fi
  fi
  if [[ -n "$running_ws_id" ]]; then
    _dk_image_platform_into ws_plat "$running_ws_id"
    if [[ -n "$ws_plat" && "$ws_plat" != "$target_platform" ]]; then
      _err "Workstation running image platform mismatch (${running_ws_ref:-$running_ws_id}): running image is ${ws_plat}, expected ${target_platform}"
      rc=1
    fi
    _dk_image_id_into configured_ws_id "$configured_ws_img"
    if [[ ( -n "$configured_ws_id" && "$running_ws_id" != "$configured_ws_id" ) || ( -z "$configured_ws_id" && -n "$running_ws_ref" && "$running_ws_ref" != "$configured_ws_img" ) ]]; then
      _warn "Workstation image differs from configuration: running ${running_ws_ref:-$running_ws_id}, configured ${configured_ws_img} (apply with: cac docker restart)"
      _dk_image_platform_into configured_ws_plat "$configured_ws_img"
      if [[ -n "$configured_ws_plat" && "$configured_ws_plat" != "$target_platform" ]]; then
        _err "Configured workstation image platform mismatch (${configured_ws_img}): local image is ${configured_ws_plat}, expected ${target_platform}"
        rc=1
      fi
    fi
  else
    _dk_image_platform_into ws_plat "$configured_ws_img"
    if [[ -n "$ws_plat" && "$ws_plat" != "$target_platform" ]]; then
      _err "Workstation image platform mismatch (${configured_ws_img}): local image is ${ws_plat}, expected ${target_platform}"
      rc=1
    fi
  fi

  if [[ -n "$net_actual_platform" && "$net_actual_platform" != "$target_platform" ]]; then
    _err "Gateway image platform mismatch: local image is ${net_actual_platform}, expected ${target_platform}"
    rc=1
  fi
  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    local _cpp_probe_status=""
    _cpp_probe_status="$(_dk_compose exec -T -u "$runtime_user" "$_dk_service" sh -c '
      if [ ! -x /usr/local/bin/cac-cpp-check ]; then
        printf "MISSING\n"
      elif grep -q "check_cpp_toolchain" /usr/local/bin/cac-check 2>/dev/null; then
        printf "EMBEDDED\n"
      elif /usr/local/bin/cac-cpp-check >/dev/null 2>&1; then
        printf "OK\n"
      else
        printf "FAIL\n"
      fi
    ' 2>/dev/null | tr -d '\r\n' || echo "MISSING")"
    case "$_cpp_probe_status" in
      EMBEDDED) ;;
      OK)
        printf "\033[1mC++ Toolchain\033[0m\n"
        _ok "All 21 pinned C++ development tools verified (details: cac docker cpp status)"
        echo ""
        ;;
      FAIL)
        printf "\033[1mC++ Toolchain\033[0m\n"
        _err "C++ toolchain version check failed (run: cac docker cpp status)"
        rc=1
        echo ""
        ;;
      *)
        printf "\033[1mC++ Toolchain\033[0m\n"
        _err "C++ toolchain enabled in .env, but running container lacks /usr/local/bin/cac-cpp-check (apply: cac docker cpp on)"
        rc=1
        echo ""
        ;;
    esac
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    local dind_img="$check_dind_img" dind_plat=""
    [[ -n "$dind_img" ]] || dind_img="$(_dk_dind_image_ref 2>/dev/null || true)"
    if [[ -n "$dind_img" ]]; then
      _dk_image_platform_into dind_plat "$dind_img"
      if [[ -n "$dind_plat" && "$dind_plat" != "$target_platform" ]]; then
        _err "DinD image platform mismatch (${dind_img}): local image is ${dind_plat}, expected ${target_platform}"
        rc=1
      fi
    fi
  fi
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"
  local ssh_bind="" ssh_probe_host="127.0.0.1"
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  case "$ssh_bind" in
    0.0.0.0|""|::|localhost) ssh_probe_host="127.0.0.1" ;;
    *) ssh_probe_host="$ssh_bind" ;;
  esac

  if [[ "$ssh_enabled" != "0" ]]; then
    printf "\033[1mHost Access\033[0m\n"
    if _dk_tcp_probe "$ssh_probe_host" "$ssh_port"; then
      _ok "SSH: \033[1mssh -p ${ssh_port} ${runtime_user}@$(_dk_ssh_connect_host)\033[0m"
    else
      _err "SSH port ${ssh_probe_host}:${ssh_port} is not reachable"
      rc=1
    fi
    echo ""
  fi

  if [[ -n "$quick_arg" ]]; then
    echo ""
    _info "Exit IP Comparison skipped (--quick)"
    echo ""
    return "$rc"
  fi

  echo ""
  printf "\033[1mExit IP Comparison\033[0m\n"
  echo ""

  local container_ip="" host_ip="" ip_url=""
  if [[ -n "$_cac_check_tmp" && -f "$_cac_check_tmp" ]]; then
    # Reuse the validated IPv4 already obtained by cac-check's [EXIT ] probe instead of
    # spawning a duplicate container exec + external HTTP request.
    container_ip="$(_dk_check_exit_ipv4 < "$_cac_check_tmp" || true)"
    rm -f "$_cac_check_tmp" 2>/dev/null || true
  fi
  if [[ -z "$container_ip" ]]; then
    for ip_url in https://ifconfig.me https://api.ipify.org https://icanhazip.com https://ipinfo.io/ip; do
      container_ip="$(_dk_compose exec -T -u "$runtime_user" "$_dk_service" timeout 8 curl -4 -sf "$ip_url" 2>/dev/null | tr -d '[:space:]' || true)"
      if _dk_valid_exit_ipv4 "$container_ip"; then
        break
      fi
      container_ip=""
    done
  fi
  if [[ -n "$container_ip" ]]; then
    _ok "Container exit: \033[1m${container_ip}\033[0m"
  else
    _err "Container cannot reach exit IP probe endpoints"
    rc=1
  fi

  if [[ -n "$_host_ip_pid" ]]; then
    wait "$_host_ip_pid" 2>/dev/null || true
    host_ip="$(tr -d '[:space:]' < "$_host_ip_tmp" 2>/dev/null || true)"
    rm -f "$_host_ip_tmp" 2>/dev/null || true
  else
    for ip_url in https://ifconfig.me https://api.ipify.org https://icanhazip.com https://ipinfo.io/ip; do
      host_ip="$(curl -4 --connect-timeout 5 --max-time 8 -sf "$ip_url" 2>/dev/null | tr -d '[:space:]' || true)"
      if _dk_valid_exit_ipv4 "$host_ip"; then
        break
      fi
      host_ip=""
    done
  fi
  if [[ -n "$host_ip" ]]; then
    _ok "Host exit:      \033[1m${host_ip}\033[0m"
  else
    _info "Host exit IP probe unavailable (host curl missing, blocked, or timed out)"
  fi

  echo ""
  if [[ -n "$container_ip" && -n "$host_ip" ]]; then
    if [[ "$container_ip" != "$host_ip" ]]; then
      _ok "Exit IPs differ — container uses a different network path than host"
    else
      _info "Exit IPs are the same — verify \033[1m${container_ip}\033[0m is your proxy's exit IP"
    fi
  elif [[ -n "$container_ip" && -z "$host_ip" ]]; then
    _info "Host exit IP comparison unavailable — verify \033[1m${container_ip}\033[0m is your proxy's exit IP"
  fi
  echo ""
  return "$rc"
}

_dk_cmd_port() {
  local subcmd="${1:-}" port="${2:-}"
  case "$subcmd" in
    ""|ls|list)
      _dk_init_readonly || return 1
      _dk_port_list
      ;;
    stop)
      _dk_init_readonly || return 1
      if [[ -z "$port" ]]; then
        _dk_port_stop_all; _ok "All port forwarders stopped"
      else
        _dk_port_stop "$port"
      fi ;;
    *)
      if _dk_validate_port "$subcmd"; then
        _dk_init_readonly || return 1
        _dk_port_forward "$subcmd"
      else
        echo "Usage:"
        echo "  cac docker port <port>       Forward localhost:port to container (1-65535)"
        echo "  cac docker port list         List active forwarders"
        echo "  cac docker port stop [port]  Stop forwarder(s)"
        [[ "$subcmd" == "help" || "$subcmd" == "-h" || "$subcmd" == "--help" ]] && return 0
        return 1
      fi ;;
  esac
}

_dk_cmd_logs() {
  case "${1:-}" in
    -h|--help|help)
      printf 'Usage: cac docker logs [cac|main|net|gateway|dind]\n'
      return 0
      ;;
  esac
  if [[ "$#" -gt 1 ]]; then
    _err "Unexpected argument for 'cac docker logs': $2"
    _info "Usage: cac docker logs [cac|main|net|gateway|dind]"
    return 1
  fi
  _dk_init_readonly || return 1
  local svc="${1:-$_dk_service}"
  [[ "$svc" == "main" ]] && svc="$_dk_service"
  [[ "$svc" == "gateway" ]] && svc="$_dk_net_service"
  if [[ "$svc" == "dind" ]]; then
    if ! (declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled); then
      _err "DinD sidecar is disabled. Enable it with: cac docker dind on"
      return 1
    fi
  fi
  _dk_compose logs --tail=50 -f "$svc"
}

_dk_cmd_status() {
  _dk_init_readonly || return 1
  _dk_load_env
  echo ""
  printf "\033[1mcac docker status\033[0m\n"
  echo ""

  local host_os host_arch target_platform effective_ws_img="" local_platform="" net_local_platform="" net_state="" main_img_note="" net_img_note=""
  local dind_on=0
  host_os="$(_cac_host_os)" || return 1
  host_arch="$(_cac_host_arch)" || return 1
  _dk_docker_platform_into target_platform || return 1
  if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
    effective_ws_img="$(_dk_effective_workstation_image_ref)"
  else
    effective_ws_img="$_dk_image"
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  _dk_image_meta_prefetch "$effective_ws_img" "$_dk_net_image"
  _dk_image_platform_into local_platform "$effective_ws_img"
  _dk_image_platform_into net_local_platform "$_dk_net_image"
  _dk_inspect_stack_containers "$dind_on"
  net_state="$_dk_insp_net_state"
  [[ -n "${_dk_pending_main_image:-}" && "$effective_ws_img" == "$_dk_image" ]] && main_img_note="; pending update: ${_dk_pending_main_image}"
  [[ -n "${_dk_pending_net_image:-}" ]] && net_img_note="; pending update: ${_dk_pending_net_image}"
  printf "  Platform:   %s/%s (target: %s)\n" "$host_os" "$host_arch" "$target_platform"
  printf "  Main image: %s (%s%s)\n" "$effective_ws_img" "${local_platform:-not pulled/built}" "$main_img_note"
  printf "  Net image:  %s (%s, gateway: %s%s)\n" "$_dk_net_image" "${net_local_platform:-not pulled/built}" "${net_state:-not created}" "$net_img_note"

  local proxy
  proxy=$(_dk_read_env PROXY_URI)
  if [[ -n "$proxy" ]]; then
    printf "  Proxy:      %s\n" "$(_dk_mask_proxy_display "$proxy")"
  else
    printf "  Proxy:      \033[33mnot configured\033[0m\n"
  fi

  local workspace_host ssh_enabled ssh_port data_dir_raw data_dir_abs data_state_summary mount_lines host_path target_path mode state health
  workspace_host="$_dk_insp_main_workspace"
  if [[ -z "$workspace_host" ]] && ! _dk_fn_has_marker _dk_workspace_host_mounted 'Destination "/workspace"'; then
    workspace_host=$(_dk_workspace_host_mounted 2>/dev/null || echo "")
  fi
  ssh_enabled=$(_dk_read_env CAC_ENABLE_SSH)
  ssh_enabled="${ssh_enabled:-1}"
  ssh_port=$(_dk_read_env CAC_HOST_SSH_PORT)
  ssh_port="${ssh_port:-2222}"
  data_dir_raw="$(_dk_data_dir_raw)"
  data_dir_abs="$(_dk_data_dir_abs "$data_dir_raw")"
  data_state_summary="$(_dk_claude_state_summary "$data_dir_abs")"

  printf "  Data dir:   %s\n" "$data_dir_raw"
  printf "  Data path:  %s\n" "$data_dir_abs"
  printf "  Claude:     %s\n" "$data_state_summary"
  [[ -n "$workspace_host" ]] && printf "  Workspace:  %s -> /workspace\n" "$workspace_host"
  mount_lines="$(_dk_mounts_list_tsv)"
  if [[ -n "$mount_lines" ]]; then
    printf "  Extra mounts:\n"
    while IFS=$'\t' read -r host_path target_path mode; do
      [[ -n "$target_path" ]] || continue
      printf "    %s -> %s (%s)\n" "$host_path" "$target_path" "${mode:-rw}"
    done <<< "$mount_lines"
  fi
  [[ "$ssh_enabled" != "0" ]] && printf "  SSH:        ssh -p %s %s@%s\n" "$ssh_port" "${CAC_FAKE_USER:-cherny}" "$(_dk_ssh_connect_host)"

  state="$_dk_insp_main_state"
  if ! _dk_fn_has_marker _dk_container_state "_dk_compose ps --all"; then
    state="$(_dk_container_state)"
  fi
  case "$state" in
    running) printf "  Status:     \033[32mrunning\033[0m\n" ;;
    *)       printf "  Status:     \033[33m%s\033[0m\n" "$state" ;;
  esac

  health="$_dk_insp_main_health"
  [[ -n "$health" ]] && printf "  Health:     %s\n" "$health"

  if [[ "$dind_on" -eq 1 ]]; then
    local dind_mode dind_state dind_health dind_ws_mode
    dind_mode="$(_dk_dind_mode 2>/dev/null || echo privileged)"
    dind_state="$_dk_insp_dind_state"
    dind_health="$_dk_insp_dind_health"
    if ! _dk_fn_has_marker _dk_dind_state "_dk_dind_container_name"; then
      dind_state="$(_dk_dind_state)"
    fi
    if ! _dk_fn_has_marker _dk_dind_health "_dk_dind_container_name"; then
      dind_health="$(_dk_dind_health)"
    fi
    dind_ws_mode="$(_dk_dind_workspace_mode)"
    printf "  DinD:       enabled (mode=%s, state=%s%s, /workspace=%s)\n" "$dind_mode" "$dind_state" "${dind_health:+, $dind_health}" "$dind_ws_mode"
  else
    printf "  DinD:       disabled (enable: cac docker dind on)\n"
  fi

  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    local cpp_active_img="" cpp_active_plat=""
    cpp_active_img="$effective_ws_img"
    cpp_active_plat="$local_platform"
    printf "  C++ dev:    enabled (%s, %s)\n" "$cpp_active_img" "${cpp_active_plat:-not built}"
  else
    printf "  C++ dev:    disabled (enable: cac docker cpp on)\n"
  fi

  local clip_mode clip_hotkey clip_pid=""
  clip_mode="$(_dk_clip_autostart_mode)"
  clip_hotkey="$(_dk_clip_effective_hotkey)"
  if clip_pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    printf "  Clipboard:  \033[32mrunning\033[0m (pid %s, hotkey: %s, image+file)\n" "$clip_pid" "$(_dk_clip_running_hotkey)"
  elif [[ "$clip_mode" == "0" || "$clip_mode" == "false" || "$clip_mode" == "off" || "$clip_mode" == "disabled" ]]; then
    printf "  Clipboard:  disabled (hotkey: %s)\n" "$clip_hotkey"
  elif ! _dk_clip_host_has_desktop; then
    if [[ "$ssh_enabled" == "0" ]]; then
      printf "  Clipboard:  headless host (enable CAC_ENABLE_SSH=1 for remote clipboard tunnel)\n"
    else
      printf "  Clipboard:  headless host (remote: %s)\n" "$(_dk_clip_remote_command_hint)"
    fi
  else
    printf "  Clipboard:  \033[33mstopped\033[0m (hotkey: %s; run: cac clip start)\n" "$clip_hotkey"
  fi

  echo ""
  _dk_warn_ssh_exposure
  echo ""
  printf "\033[1mPorts\033[0m\n"
  _dk_port_list
  echo ""
}
