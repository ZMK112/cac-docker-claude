# ── cac docker runtime — readiness waits, stack inspect, diagnostics & recovery ──
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

# shellcheck disable=SC2034  # populated by _dk_parse_compose_ps_states / _dk_inspect_stack_containers
_dk_ps_main_state=""
# shellcheck disable=SC2034
_dk_ps_main_health=""
# shellcheck disable=SC2034
_dk_ps_net_state=""
# shellcheck disable=SC2034
_dk_ps_net_health=""
# shellcheck disable=SC2034
_dk_ps_dind_state=""
# shellcheck disable=SC2034
_dk_ps_dind_health=""
# shellcheck disable=SC2034
_dk_ps_unhealthy_svc=""
# shellcheck disable=SC2034
_dk_ps_matched_any=0
# shellcheck disable=SC2034
_dk_insp_main_found=0
# shellcheck disable=SC2034
_dk_insp_main_state="not created"
# shellcheck disable=SC2034
_dk_insp_main_health=""
# shellcheck disable=SC2034
_dk_insp_main_img_id=""
# shellcheck disable=SC2034
_dk_insp_main_img_ref=""
# shellcheck disable=SC2034
_dk_insp_main_workspace=""
# shellcheck disable=SC2034
_dk_insp_net_found=0
# shellcheck disable=SC2034
_dk_insp_net_state="not created"
# shellcheck disable=SC2034
_dk_insp_net_health=""
# shellcheck disable=SC2034
_dk_insp_dind_found=0
# shellcheck disable=SC2034
_dk_insp_dind_state="not created"
# shellcheck disable=SC2034
_dk_insp_dind_health=""

_dk_timeout_seconds() {
  local value="$1"
  if [[ "$value" =~ ^[0-9]{1,9}$ ]] && (( 10#$value > 0 )); then
    echo "$((10#$value))"
  else
    echo "$2"
  fi
}

_dk_parse_compose_ps_states() {
  local ps_out="$1" dind_on="${2:-0}"
  local ps_svc="" ps_state="" ps_health=""
  _dk_ps_main_state=""
  _dk_ps_main_health=""
  _dk_ps_net_state=""
  _dk_ps_net_health=""
  _dk_ps_dind_state=""
  _dk_ps_dind_health=""
  _dk_ps_unhealthy_svc=""
  _dk_ps_matched_any=0

  while read -r ps_svc ps_state ps_health _; do
    ps_svc="${ps_svc%$'\r'}"
    ps_state="${ps_state%$'\r'}"
    ps_health="${ps_health%$'\r'}"
    case "$ps_svc" in
      "$_dk_service"|"$_dk_net_service") ;;
      dind) [[ "$dind_on" == "1" ]] || continue ;;
      *) continue ;;
    esac
    [[ -n "$ps_state" ]] || continue
    _dk_ps_matched_any=1
    if [[ "$ps_state" == "running" && "$ps_health" == "unhealthy" && -z "$_dk_ps_unhealthy_svc" ]]; then
      _dk_ps_unhealthy_svc="$ps_svc"
    fi
    case "$ps_svc" in
      "$_dk_net_service")
        if [[ "$_dk_ps_net_state" != "running" ]]; then
          _dk_ps_net_state="$ps_state"
          _dk_ps_net_health="$ps_health"
        fi
        ;;
      "$_dk_service")
        if [[ "$_dk_ps_main_state" != "running" ]]; then
          _dk_ps_main_state="$ps_state"
          _dk_ps_main_health="$ps_health"
        fi
        ;;
      dind)
        if [[ "$_dk_ps_dind_state" != "running" ]]; then
          _dk_ps_dind_state="$ps_state"
          _dk_ps_dind_health="$ps_health"
        fi
        ;;
    esac
  done <<<"$ps_out"
}

_dk_query_compose_service_states() {
  local dind_on="${1:-0}" ps_out=""
  if [[ "${_dk_compose_prepared:-0}" != "1" ]] && _dk_fn_has_marker _dk_compose "_dk_compose_files_result"; then
    local _dk_compose_prepared=1 _dk_prepared_workspace_host="" _dk_prepared_platform="" _dk_prepared_ssh_bind="" _dk_prepared_compose_project=""
    local _dk_prepared_uid="" _dk_prepared_gid="" _dk_prepared_dind_mode="privileged" _dk_prepared_dind_ws_mode="rw"
    local _dk_prepared_base_image="" _dk_prepared_net_image="" _dk_prepared_cpp_image="" _dk_prepared_dind_image="" _dk_prepared_dind_rootless_image="" _dk_prepared_image_version=""
    local -a _dk_prepared_compose_files=()
    if _dk_compose_prepare_context 2>/dev/null; then
      ps_out="$(_dk_compose ps --all --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null || true)"
      _dk_parse_compose_ps_states "$ps_out" "$dind_on"
      return 0
    fi
  fi
  ps_out="$(_dk_compose ps --all --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null || true)"
  _dk_parse_compose_ps_states "$ps_out" "$dind_on"
}

# Batch read-only container metadata for stack services in a single `docker inspect`.
# Missing containers are skipped without failing; existing services keep their fields.
_dk_inspect_stack_containers() {
  local include_dind="${1:-0}"
  local main_name="" net_name="" dind_name="" raw="" line=""
  local cname="" svc="" st="" hl="" img_id="" img_ref="" ws=""
  local -a names=()

  _dk_insp_main_found=0
  _dk_insp_main_state="not created"
  _dk_insp_main_health=""
  _dk_insp_main_img_id=""
  _dk_insp_main_img_ref=""
  _dk_insp_main_workspace=""
  _dk_insp_net_found=0
  _dk_insp_net_state="not created"
  _dk_insp_net_health=""
  _dk_insp_dind_found=0
  _dk_insp_dind_state="not created"
  _dk_insp_dind_health=""

  main_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)}"
  main_name="${main_name:-boris-main}"
  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  names=("$main_name" "$net_name")
  if [[ "$include_dind" == "1" ]]; then
    if declare -F _dk_dind_container_name >/dev/null 2>&1; then
      dind_name="$(_dk_dind_container_name 2>/dev/null || true)"
    else
      dind_name="${CAC_DIND_CONTAINER_NAME:-$(_dk_read_env CAC_DIND_CONTAINER_NAME 2>/dev/null || true)}"
    fi
    dind_name="${dind_name:-boris-dind}"
    names+=("$dind_name")
  fi

  raw="$(_dk_host_docker inspect -f '{{.Name}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.Image}}|{{.Config.Image}}|{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "${names[@]}" 2>/dev/null || true)"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" == *"|"* ]] || continue
    IFS='|' read -r cname svc st hl img_id img_ref ws <<<"$line"
    cname="${cname#/}"
    [[ "$svc" == "<no value>" ]] && svc=""
    if [[ "$cname" == "$main_name" || "$svc" == "$_dk_service" ]]; then
      _dk_insp_main_found=1
      _dk_insp_main_state="${st:-not created}"
      _dk_insp_main_health="$hl"
      _dk_insp_main_img_id="$img_id"
      _dk_insp_main_img_ref="$img_ref"
      _dk_insp_main_workspace="$ws"
    elif [[ "$cname" == "$net_name" || "$svc" == "$_dk_net_service" ]]; then
      _dk_insp_net_found=1
      _dk_insp_net_state="${st:-not created}"
      _dk_insp_net_health="$hl"
    elif [[ "$include_dind" == "1" && ( "$cname" == "$dind_name" || "$svc" == "dind" ) ]]; then
      _dk_insp_dind_found=1
      _dk_insp_dind_state="${st:-not created}"
      _dk_insp_dind_health="$hl"
    fi
  done <<<"$raw"
}

_dk_wait_runtime_ready() {
  local last_restart_id="" initial_restarts=0 restart_id="" restarts=""
  local net_state="" dind_state="" state="" runtime_rc="" runtime_user="" runtime_home="" phase="" detail="" last_detail="" dind_on=0
  local timeout_sec="" deadline=0
  local _dk_compose_prepared=1 _dk_prepared_workspace_host="" _dk_prepared_platform="" _dk_prepared_ssh_bind="" _dk_prepared_compose_project=""
  local _dk_prepared_uid="" _dk_prepared_gid="" _dk_prepared_dind_mode="privileged" _dk_prepared_dind_ws_mode="rw"
  local _dk_prepared_base_image="" _dk_prepared_net_image="" _dk_prepared_cpp_image="" _dk_prepared_dind_image="" _dk_prepared_dind_rootless_image="" _dk_prepared_image_version=""
  local -a _dk_prepared_compose_files=()

  runtime_user="$(_dk_runtime_user_name)"
  runtime_home="${CAC_FAKE_HOME:-$(_dk_read_env CAC_FAKE_HOME)}"
  runtime_home="${runtime_home:-/home/${runtime_user}}"
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  _dk_compose_prepare_context || return 1

  timeout_sec="$(_dk_timeout_seconds "${CAC_RUNTIME_READY_TIMEOUT:-}" 90)"
  deadline=$((SECONDS + timeout_sec))

  while true; do
    _dk_query_compose_service_states "$dind_on"
    if [[ -n "$_dk_ps_unhealthy_svc" ]]; then
      _err "$_dk_ps_unhealthy_svc is running but unhealthy"
      return 1
    fi
    net_state="$_dk_ps_net_state"
    [[ "$net_state" == "running" && "$_dk_ps_net_health" == "starting" ]] && net_state="starting"
    state="$_dk_ps_main_state"
    [[ "$state" == "running" && "$_dk_ps_main_health" == "starting" ]] && state="starting"
    dind_state="$_dk_ps_dind_state"
    [[ "$dind_state" == "running" && "$_dk_ps_dind_health" == "starting" ]] && dind_state="starting"

    if [[ "$net_state" != "running" ]]; then
      phase="gateway"
      detail="${net_state:-starting}"
    elif [[ "$dind_on" -eq 1 && "$dind_state" != "running" ]]; then
      phase="dind"
      detail="${dind_state:-starting}"
    elif [[ "$state" != "running" ]]; then
      phase="state"
      detail="${state:-starting}"
    else
      local _rem_sec=$(( deadline - SECONDS )) _inner_tries=1
      (( _rem_sec < 1 )) && _rem_sec=1
      _inner_tries=$(( _rem_sec * 2 ))
      (( _inner_tries > 6 )) && _inner_tries=6
      runtime_rc="$(
        _dk_compose exec -T -u "$runtime_user" -e CAC_RUNTIME_HOME="$runtime_home" -e CAC_WAIT_TRIES="$_inner_tries" "$_dk_service" sh -c \
          'i=0; max="${CAC_WAIT_TRIES:-1}"; rc=1; while [ "$i" -lt "$max" ]; do if test "$(id -u)" != "0" && test -f /run/cac/runtime-ready && test "$(cat /run/cac/runtime-ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)" && test -f "$CAC_RUNTIME_HOME/.cac-env" && test -d "$CAC_RUNTIME_HOME/.cac/shim-bin"; then rc=0; break; fi; i=$((i + 1)); [ "$i" -lt "$max" ] && sleep 0.5; done; printf "%s" "$rc"' \
          2>/dev/null | tr -d '\r\n'
      )"
      if [[ "$runtime_rc" == "0" ]]; then
        return 0
      fi
      phase="runtime"
      detail="${runtime_rc:-waiting}"
    fi

    if [[ "$detail" == restarting ]]; then
      local service="$_dk_service" cid=""
      case "$phase" in gateway) service="$_dk_net_service" ;; dind) service=dind ;; esac
      cid="$(_dk_compose ps -aq "$service" 2>/dev/null || true)"
      if [[ "$cid" =~ ^[a-f0-9]{12,64}$ ]]; then
        read -r restart_id restarts <<<"$(_dk_host_docker inspect -f '{{.Id}} {{.RestartCount}}' "$cid" 2>/dev/null || true)"
        if [[ -n "$restart_id" && "$restarts" =~ ^[0-9]+$ ]]; then
          if [[ "$restart_id" != "$last_restart_id" ]]; then
            initial_restarts="$restarts"
            last_restart_id="$restart_id"
          elif (( restarts - initial_restarts >= 3 )); then
            _err "$service restarted repeatedly during startup (restart count $restarts)"
            return 1
          fi
        fi
      fi
    fi
    if [[ "$phase:$detail" != "$last_detail" ]]; then
      case "$phase" in
        gateway) _info "Waiting for network gateway state: \033[1m${detail}\033[0m" ;;
        dind)    _info "Waiting for isolated DinD sidecar state: \033[1m${detail}\033[0m" ;;
        state)   _info "Waiting for main container state: \033[1m${detail}\033[0m" ;;
        runtime) _info "Container running; waiting for workstation runtime environment..." ;;
      esac
      last_detail="$phase:$detail"
    fi
    (( SECONDS >= deadline )) && break
    sleep 0.5
  done
  return 1
}

_dk_wait_net_ready() {
  local net_state="" ready_rc="" singbox_enabled="" ps_out="" ps_svc="" ps_state="" timeout_sec="" deadline=0
  local _dk_compose_prepared=1 _dk_prepared_workspace_host="" _dk_prepared_platform="" _dk_prepared_ssh_bind="" _dk_prepared_compose_project=""
  local _dk_prepared_uid="" _dk_prepared_gid="" _dk_prepared_dind_mode="privileged" _dk_prepared_dind_ws_mode="rw"
  local _dk_prepared_base_image="" _dk_prepared_net_image="" _dk_prepared_cpp_image="" _dk_prepared_dind_image="" _dk_prepared_dind_rootless_image="" _dk_prepared_image_version=""
  local -a _dk_prepared_compose_files=()

  singbox_enabled="${SINGBOX_ENABLE:-$(_dk_read_env SINGBOX_ENABLE)}"
  singbox_enabled="${singbox_enabled:-1}"
  [[ "$singbox_enabled" == "0" || "$singbox_enabled" == "1" ]] || {
    _err "Invalid SINGBOX_ENABLE value: ${singbox_enabled} (expected 0 or 1)"
    return 1
  }
  _dk_compose_prepare_context || return 1

  timeout_sec="$(_dk_timeout_seconds "${CAC_NET_READY_TIMEOUT:-}" 60)"
  deadline=$((SECONDS + timeout_sec))

  while true; do
    net_state=""
    ps_out="$(_dk_compose ps --all --format '{{.Service}} {{.State}}' 2>/dev/null || true)"
    while read -r ps_svc ps_state _; do
      ps_state="${ps_state%$'\r'}"
      if [[ "$ps_svc" == "$_dk_net_service" && "$net_state" != "running" ]]; then
        net_state="$ps_state"
      fi
    done <<<"$ps_out"
    if [[ "$net_state" == "running" ]]; then
      local _net_rem=$(( deadline - SECONDS )) _net_tries=1
      (( _net_rem < 1 )) && _net_rem=1
      _net_tries=$(( _net_rem * 2 ))
      (( _net_tries > 6 )) && _net_tries=6
      ready_rc="$(
        _dk_compose exec -T -e SINGBOX_ENABLE="$singbox_enabled" -e CAC_WAIT_TRIES="$_net_tries" "$_dk_net_service" sh -c \
          'i=0; max="${CAC_WAIT_TRIES:-1}"; rc=1; while [ "$i" -lt "$max" ]; do if [ -x /usr/local/bin/net-entrypoint.sh ] && grep -q -- "--healthcheck" /usr/local/bin/net-entrypoint.sh 2>/dev/null; then /usr/local/bin/net-entrypoint.sh --healthcheck && { rc=0; break; }; else if test -f /run/cac-net/ready && test "$(cat /run/cac-net/ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)" && { [ "$SINGBOX_ENABLE" != "1" ] || { ip -o link show tun0 >/dev/null 2>&1 && pgrep -x sing-box >/dev/null 2>&1; }; }; then rc=0; break; fi; fi; i=$((i + 1)); [ "$i" -lt "$max" ] && sleep 0.5; done; printf "%s" "$rc"' \
          2>/dev/null | tr -d '\r\n'
      )"
      [[ "$ready_rc" == "0" ]] && return 0
    fi
    (( SECONDS >= deadline )) && break
    sleep 0.5
  done
  return 1
}

_dk_check_main_net_restart_drift() {
  local container_name="" target_ref="" raw_inspect="" line="" k="" v="" desired="" drifted=""
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  if [[ ${#_dk_compose_base[@]} -gt 0 ]]; then
    target_ref="$(_dk_compose ps -aq "$_dk_service" 2>/dev/null | head -n 1 || true)"
    target_ref="${target_ref%$'\r'}"
  fi
  target_ref="${target_ref:-$container_name}"
  raw_inspect="$(_dk_host_docker inspect -f '{{range .Config.Env}}ENV:{{println .}}{{end}}{{range .NetworkSettings.Networks}}IP:{{println .IPAddress}}{{end}}' "$target_ref" 2>/dev/null || true)"
  [[ -n "$raw_inspect" ]] || return 0

  local run_gw="" run_main="" run_lan="" run_ssh_port="" run_ssh_en="" run_ips="" ip_matched=0 ip_item=""
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
      ENV:*)
        line="${line#ENV:}"
        [[ "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
          CAC_GATEWAY_IP) run_gw="$v" ;;
          CAC_MAIN_IP) run_main="$v" ;;
          CAC_LAN_SUBNET) run_lan="$v" ;;
          CAC_SSH_CONTAINER_PORT) run_ssh_port="$v" ;;
          CAC_ENABLE_SSH) run_ssh_en="$v" ;;
        esac
        ;;
      IP:*)
        ip_item="${line#IP:}"
        [[ -n "$ip_item" ]] && run_ips+="${run_ips:+,}${ip_item}"
        ;;
    esac
  done <<<"$raw_inspect"

  if [[ -n "$run_gw" ]]; then
    desired="${CAC_GATEWAY_IP:-$(_dk_read_env CAC_GATEWAY_IP)}"
    desired="${desired:-192.168.188.2}"
    [[ "$run_gw" != "$desired" ]] && drifted+="  - CAC_GATEWAY_IP: running=${run_gw} vs config=${desired}"$'\n'
  fi
  desired="${CAC_MAIN_IP:-$(_dk_read_env CAC_MAIN_IP)}"
  desired="${desired:-192.168.188.10}"
  if [[ -n "$run_main" ]]; then
    [[ "$run_main" != "$desired" ]] && drifted+="  - CAC_MAIN_IP: running=${run_main} vs config=${desired}"$'\n'
  elif [[ -n "$run_ips" ]]; then
    ip_matched=0
    case ",${run_ips}," in
      *",${desired},"*) ip_matched=1 ;;
    esac
    [[ "$ip_matched" -eq 0 ]] && drifted+="  - CAC_MAIN_IP: running=${run_ips} vs config=${desired}"$'\n'
  fi
  if [[ -n "$run_lan" ]]; then
    desired="${CAC_LAN_SUBNET:-$(_dk_read_env CAC_LAN_SUBNET)}"
    desired="${desired:-192.168.188.0/24}"
    [[ "$run_lan" != "$desired" ]] && drifted+="  - CAC_LAN_SUBNET: running=${run_lan} vs config=${desired}"$'\n'
  fi
  if [[ -n "$run_ssh_port" ]]; then
    desired="${CAC_SSH_CONTAINER_PORT:-$(_dk_read_env CAC_SSH_CONTAINER_PORT)}"
    desired="${desired:-22}"
    [[ "$run_ssh_port" != "$desired" ]] && drifted+="  - CAC_SSH_CONTAINER_PORT: running=${run_ssh_port} vs config=${desired}"$'\n'
  fi
  if [[ -n "$run_ssh_en" ]]; then
    desired="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
    desired="${desired:-1}"
    [[ "$run_ssh_en" != "$desired" ]] && drifted+="  - CAC_ENABLE_SSH: running=${run_ssh_en} vs config=${desired}"$'\n'
  fi

  if [[ -n "$drifted" ]]; then
    _err "Refusing net-only restart: running workstation container (${container_name}) differs from current gateway config:"
    printf '%s' "$drifted" >&2
    _info "Run full stack restart instead so workstation and gateway stay aligned: \033[1mcac docker restart\033[0m"
    return 1
  fi
  return 0
}

_dk_restart_net_only() {
  local workspace_host="" main_state="" proxy_kind="" proxy_source=""
  _dk_init || return 1
  _dk_load_env
  main_state="$(_dk_container_state)"
  case "$main_state" in
    running|restarting|paused)
      _dk_check_main_net_restart_drift || return 1
      ;;
  esac
  proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
  proxy_source="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
  if [[ "${_dk_skip_mihomo_refresh:-0}" != "1" && "$proxy_kind" == "mihomo-chain" && -n "$proxy_source" ]]; then
    if [[ -f "$proxy_source" ]]; then
      _info "Refreshing sing-box config from Mihomo YAML: \033[1m${proxy_source}\033[0m"
      if ! _dk_refresh_mihomo_chain_configs "$proxy_source"; then
        _err "Failed to refresh Mihomo proxy chain config from ${proxy_source}; refusing to restart gateway with stale cached config."
        return 1
      fi
      _dk_load_env
    else
      _warn "Mihomo proxy chain source file not found (${proxy_source}); using cached sing-box config."
    fi
  fi
  workspace_host="$(_dk_workspace_host_mounted 2>/dev/null || _dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
  _info "Restarting network gateway only (workstation container stays running)..."
  _dk_net_only_compose=1 _dk_skip_dind_host_preflight=1 CAC_WORKSPACE_HOST="$workspace_host" _dk_compose up -d --no-deps --force-recreate "$_dk_net_service" || return 1
  if _dk_wait_net_ready; then
    if [[ "$main_state" == "running" ]]; then
      _ok "Network gateway restarted; workstation container stayed running and reconnected automatically"
    else
      _ok "Network gateway restarted (workstation state: ${main_state:-not created})"
    fi
    return 0
  fi
  _err "Network gateway did not become ready after restart"
  _info "Logs: cac docker net logs"
  return 1
}

# Keep only known startup messages. The ERR trap can include commands with secrets.
_dk_startup_diagnostics() {
  local id ids
  ids="$(_dk_compose ps -aq 2>/dev/null)" || return 1
  [[ -n "$ids" ]] || return 1
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    _dk_host_docker inspect -f '{{.Name}} state={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} restarts={{.RestartCount}}{{if .State.Health}} health={{.State.Health.Status}} failures={{.State.Health.FailingStreak}}{{end}}' "$id" 2>/dev/null || continue
    _dk_host_docker logs --tail 80 "$id" 2>&1 | LC_ALL=C awk '
      { sub(/\r$/, "") }
      /^CAC_ENABLE_(DESKTOP|SSH)=1 but (openbox|Xvfb|xauth|dbus-daemon|sshd) is not installed$/ ||
      /^(Xvfb|Openbox|D-Bus session daemon) exited unexpectedly$/ ||
      /^SSH service failed to start$/ { print; next }
      /^\[entrypoint\] failed at line [0-9]+:/ { print substr($0, 1, index($0, ":") - 1); next }
      /^(Xvfb|Openbox) failed to become ready on / { print $1 " failed to become ready"; next }
      /^D-Bus session socket failed to appear at / { print "D-Bus session socket missing"; next }
      {
        if (match($0, /^(Preparing runtime user|Detecting exit geolocation|Writing runtime shims|Starting SSH service|Starting virtual desktop)/)) print substr($0, 1, RLENGTH)
      }
    ' || true
  done <<<"$ids"
}

_dk_abort_startup() {
  local report="" summary=""
  summary="$(_dk_startup_diagnostics)" || true
  if [[ -n "$summary" ]]; then
    printf '%s\n' "$summary" >&2
    if report="$(mktemp "${CAC_DIR:-$HOME/.cac}/startup-failure.XXXXXX" 2>/dev/null)" &&
       printf '%s\n' "$summary" >"$report"; then
      _info "Startup diagnostics: $report"
    fi
  fi
  _warn "Startup readiness failed; stopping the Docker container to avoid a half-started state"
  _dk_compose down >/dev/null 2>&1 || true
}

# Capture only healthy members of this Compose project, before replacing images.
_dk_recovery_snapshot() {
  local id ids rows svc image health privileged main="" net="" dind="-" workspace
  workspace="$(_dk_workspace_host_mounted)" || return 1
  [[ -d "$workspace" && "$workspace" != *$'\n'* ]] || return 1
  ids="$(_dk_compose ps -q)" || return 1
  local -a targets=()
  while IFS= read -r id; do
    [[ "$id" =~ ^[0-9a-f]{12,64}$ ]] || return 1
    targets+=("$id")
  done <<<"$ids"
  rows="$(_dk_host_docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.Image}} {{if .State.Health}}{{.State.Health.Status}}{{else}}unknown{{end}} {{.HostConfig.Privileged}}' "${targets[@]}")" || return 1
  while read -r svc image health privileged; do
    [[ "$health" == healthy && "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    case "$svc" in
      "$_dk_service") main="$image" ;;
      "$_dk_net_service") net="$image" ;;
      dind)
        if [[ "$(_dk_dind_mode)" == privileged ]]; then
          [[ "$privileged" == true ]] || return 1
        else
          [[ "$privileged" == false ]] || return 1
        fi
        dind="$image" ;;
      *) return 1 ;;
    esac
  done <<<"$rows"
  [[ -n "$main" && -n "$net" ]] || return 1
  if _dk_dind_enabled; then [[ "$dind" != - ]] || return 1
  else [[ "$dind" == - ]] || return 1
  fi
  printf '%s %s %s %s\n' "$main" "$net" "$dind" "$workspace"
}

_dk_recover_stack() {
  [[ -n "${1:-}" ]] || return 0
  local _dk_restore_main _dk_restore_net _dk_restore_dind workspace
  read -r _dk_restore_main _dk_restore_net _dk_restore_dind workspace <<<"$1"
  [[ -d "$workspace" ]] || return 1
  _warn "Trying the previous healthy images and workspace with current settings."
  if CAC_WORKSPACE_HOST="$workspace" \
       _dk_compose up -d --no-build --pull never --force-recreate &&
     CAC_WORKSPACE_HOST="$workspace" _dk_wait_runtime_ready; then
    _warn "Previous images restored. The requested change failed."
    _dk_clip_autostart_if_supported
    return 0
  fi
  _err "Recovery failed. Inspect startup diagnostics before retrying."
  _dk_abort_startup
  return 1
}
