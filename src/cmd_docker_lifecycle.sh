# ── cac docker — stack lifecycle, rebuild, destroy, update, image cleanup ────────────────────────────
# shellcheck disable=SC2154  # globals are defined in sibling src/cmd_docker_*.sh modules

_dk_cmd_create() {
  _dk_init || return 1
  if [[ ! -f "$_dk_env_file" || -z "$(_dk_read_env PROXY_URI)" ]]; then
    _warn "No config found, running setup first..."
    _dk_cmd_setup || return 1
  fi
  _dk_load_env
  _dk_prepare_ssh_password_env || return 1
  echo ""
  if _dk_should_build_local; then
    _dk_build_runtime_image_locally || return 1
  else
    _dk_prepare_pinned_runtime_image || return 1
  fi
  echo ""
  _ok "Image ready"
  _info "Start with: \033[1mcac docker start\033[0m"
}

# shellcheck disable=SC2120
_dk_cmd_start() {
  local override_workspace="${1:-}"
  if [[ -n "$override_workspace" ]]; then
    # shellcheck disable=SC2034
    local CAC_WORKSPACE_HOST="$override_workspace"
  fi
  _dk_init || return 1
  local ssh_enabled ssh_port current_state net_state running_workspace requested_workspace runtime_user
  if [[ ! -f "$_dk_env_file" || -z "$(_dk_read_env PROXY_URI)" ]]; then
    _warn "No config found, running setup first..."
    _dk_cmd_setup || return 1
  fi
  _dk_load_env
  if [[ -n "$override_workspace" ]]; then
    CAC_WORKSPACE_HOST="$override_workspace"
  fi
  local _dk_pinned_compose_project="${_dk_pinned_compose_project:-}"
  if [[ -z "$_dk_pinned_compose_project" ]]; then
    _dk_preserve_existing_compose_project || return 1
    _dk_pinned_compose_project="$_dk_preserved_compose_project"
  fi
  _dk_prepare_ssh_password_env || return 1
  local dind_on=0 dind_state=""
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  _dk_query_compose_service_states "$dind_on"
  current_state="$_dk_ps_main_state"
  net_state="$_dk_ps_net_state"
  dind_state="$_dk_ps_dind_state"
  if [[ "$_dk_ps_matched_any" -eq 0 ]]; then
    # Fallback for test mocks returning unstructured output or non-Compose containers.
    if ! _dk_fn_has_marker _dk_container_state "_dk_compose ps --all"; then
      current_state="$(_dk_container_state)"
    fi
    if [[ "$dind_on" -eq 1 ]] && ! _dk_fn_has_marker _dk_dind_state "_dk_dind_container_name"; then
      dind_state="$(_dk_dind_state)"
    fi
  elif [[ "$current_state" == "running" && "$net_state" == "running" && "$dind_on" -eq 1 && -z "$dind_state" ]]; then
    dind_state="$(_dk_dind_state)"
  fi
  if [[ "$current_state" == "running" && "$net_state" == "running" && ( "$dind_on" -eq 0 || "$dind_state" == "running" ) ]]; then
    if ! _dk_wait_runtime_ready; then
      _err "Existing containers are not ready. Check cac docker status and cac docker check."
      return 1
    fi
    requested_workspace="$(_dk_workspace_host_abs 2>/dev/null || echo "")"
    ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
    ssh_enabled="${ssh_enabled:-1}"
    _ok "Container already running"
    local _cname="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}" _cfg_ws_img="" _cfg_ws_id="" _run_ws_id="" _run_ws_ref=""
    _cname="${_cname:-boris-main}"
    if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
      _cfg_ws_img="$(_dk_effective_workstation_image_ref)"
    else
      _cfg_ws_img="$_dk_image"
    fi
    local _run_ws_meta=""
    _run_ws_meta="$(_dk_host_docker inspect -f '{{.Image}}|{{.Config.Image}}|{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$_cname" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
    if [[ "$_run_ws_meta" == *"|"* ]]; then
      IFS='|' read -r _run_ws_id _run_ws_ref running_workspace <<<"$_run_ws_meta"
    else
      _run_ws_id="$_run_ws_meta"
      _run_ws_ref=""
      running_workspace=""
    fi
    if [[ -z "$running_workspace" ]] || ! _dk_fn_has_marker _dk_workspace_host_current "_dk_workspace_host_mounted" || ! _dk_fn_has_marker _dk_workspace_host_mounted 'Destination "/workspace"'; then
      running_workspace="$(_dk_workspace_host_current 2>/dev/null || echo "")"
    fi
    _dk_image_id_into _cfg_ws_id "$_cfg_ws_img"
    if [[ -n "$_run_ws_id" ]] && { [[ -n "$_cfg_ws_id" && "$_run_ws_id" != "$_cfg_ws_id" ]] || [[ -z "$_cfg_ws_id" && -n "$_run_ws_ref" && "$_run_ws_ref" != "$_cfg_ws_img" ]]; }; then
      _warn "Running container image (${_run_ws_ref:-$_run_ws_id}) differs from configured image (${_cfg_ws_img})."
      _info "Apply the updated image with: \033[1mcac docker restart\033[0m"
    fi
    _dk_clip_autostart_if_supported
    _info "Base data:    \033[1m$(_dk_data_dir_display)\033[0m (container /home & /root login/config)"
    [[ -n "$running_workspace" ]] && _info "Workspace:    \033[1m/workspace\033[0m (host: ${running_workspace})"
    if [[ -n "$requested_workspace" && -n "$running_workspace" && "$requested_workspace" != "$running_workspace" ]]; then
      _info "Current directory would mount as /workspace after restart: \033[1m${requested_workspace}\033[0m"
      _info "Use: \033[1mcac docker restart\033[0m"
    fi
    [[ "$ssh_enabled" != "0" ]] && _info "Remote clip:  \033[1m$(_dk_clip_remote_command_hint)\033[0m"
    _info "Enter with:   \033[1mcac docker enter\033[0m"
    _info "Check with:   \033[1mcac docker check\033[0m"
    return 0
  fi
  if [[ "${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}" == "mihomo-chain" ]]; then
    local start_chain_src=""
    start_chain_src="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
    if [[ -n "$start_chain_src" && -f "$start_chain_src" ]]; then
      if ! _dk_refresh_mihomo_chain_configs "$start_chain_src"; then
        _err "Failed to refresh Mihomo proxy chain config from ${start_chain_src}; refusing to start with stale cached config."
        return 1
      fi
      _dk_load_env
      if [[ -n "$override_workspace" ]]; then
        CAC_WORKSPACE_HOST="$override_workspace"
      fi
    elif [[ -n "$start_chain_src" ]]; then
      _warn "Mihomo proxy chain source file not found (${start_chain_src}); using cached sing-box config."
    fi
  fi
  _dk_prepare_host_ports || return 1
  local target_platform start_workspace="" data_dir_abs=""
  data_dir_abs="$(_dk_data_dir_abs)" || return 1
  _dk_assert_safe_data_dir_path "$data_dir_abs" || return 1
  start_workspace="$(_dk_workspace_host_abs)" || {
    _err "Workspace directory does not exist: ${CAC_WORKSPACE_HOST:-$(pwd)}"
    return 1
  }
  _dk_assert_safe_host_mount_path "$start_workspace" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
  if [[ "$dind_on" -eq 1 ]]; then
    local start_dind_mode=""
    start_dind_mode="$(_dk_dind_mode)" || return 1
    _dk_dind_assert_mode_allowed "$start_dind_mode" || return 1
    if declare -F _dk_dind_preflight_rootless_host >/dev/null 2>&1; then
      _dk_dind_preflight_rootless_host "$start_dind_mode" || return 1
    fi
  fi
  _dk_docker_platform_into target_platform || return 1
  local need_prepare=0 dind_img="" cpp_on=0 ws_img=""
  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    cpp_on=1
  fi
  if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
    ws_img="$(_dk_effective_workstation_image_ref)"
  else
    ws_img="$_dk_image"
  fi
  if [[ "$dind_on" -eq 1 ]]; then
    dind_img="$(_dk_dind_image_ref 2>/dev/null || true)"
  fi
  _dk_image_meta_prefetch "$ws_img" "$_dk_net_image" ${dind_img:+"$dind_img"}
  if ! _dk_local_image_matches_platform "$ws_img" "$target_platform" \
    || ! _dk_local_image_matches_platform "$_dk_net_image" "$target_platform"; then
    need_prepare=1
  fi
  if [[ "$dind_on" -eq 1 && -n "$dind_img" ]] && ! _dk_local_image_matches_platform "$dind_img" "$target_platform"; then
    need_prepare=1
  fi
  local stack_extras=""
  [[ "$cpp_on" -eq 1 ]] && stack_extras="${stack_extras} + cpp"
  [[ "$dind_on" -eq 1 ]] && stack_extras="${stack_extras} + dind"
  _info "Starting isolated stack (gateway + workstation${stack_extras}, ${target_platform})..."
  if _dk_should_build_local; then
    if _dk_force_local_rebuild || [[ "$need_prepare" -eq 1 ]]; then
      _dk_build_runtime_image_locally || return 1
    fi
  elif [[ "$need_prepare" -eq 1 ]]; then
    _dk_prepare_pinned_runtime_image || return 1
  fi
  _dk_skip_dind_host_preflight=1 _dk_compose up -d || return 1
  _dk_ro_cache_reset

  local state
  if _dk_wait_runtime_ready; then
    runtime_user="$(_dk_runtime_user_name)"
    ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
    ssh_enabled="${ssh_enabled:-1}"
    ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
    ssh_port="${ssh_port:-2222}"
    _ok "Container running"
    _dk_clip_autostart_if_supported
    _info "Enter with:   \033[1mcac docker enter\033[0m"
    _info "Check with:   \033[1mcac docker check\033[0m"
    if [[ "$ssh_enabled" != "0" ]]; then
      _info "SSH with:     \033[1mssh -p ${ssh_port} ${runtime_user}@$(_dk_ssh_connect_host)\033[0m"
      _info "Remote clip:  \033[1m$(_dk_clip_remote_command_hint)\033[0m"
    fi
    _dk_warn_ssh_exposure
    _info "Forward port: \033[1mcac docker port <port>\033[0m"
    _info "Base data:    \033[1m$(_dk_data_dir_display)\033[0m (container /home & /root login/config)"
    _info "Workspace:    \033[1m/workspace\033[0m (host: $(_dk_workspace_host_current 2>/dev/null || echo unset))"
  else
    state="$(_dk_container_state)"
    _err "Container state: $state"
    _dk_abort_startup
    return 1
  fi
}

_dk_cmd_stop() {
  _dk_init_readonly || return 1
  local _dk_pinned_compose_project="${_dk_pinned_compose_project:-}"
  if [[ -z "$_dk_pinned_compose_project" ]]; then
    _dk_preserve_existing_compose_project --best-effort || return 1
    _dk_pinned_compose_project="$_dk_preserved_compose_project"
  fi
  _dk_port_stop_all
  _dk_clip_stop --quiet || true
  _info "Stopping container..."
  _dk_compose down --remove-orphans || return $?
  _ok "Stopped"
}

_dk_cmd_restart() {
  local target="${1:-}"
  case "$target" in
    net|network|gateway)
      if [[ -n "${2:-}" ]]; then
        _dk_net_set_proxy "$2"
      else
        _dk_restart_net_only
      fi
      return $?
      ;;
    ""|all) ;;
    *)
      _err "Usage: cac docker restart [net [proxy_uri|mihomo.yaml]]"
      return 1
      ;;
  esac
  local workspace_host=""
  workspace_host="$(_dk_workspace_host_abs)" || {
    _err "Workspace directory does not exist: ${CAC_WORKSPACE_HOST:-$(pwd 2>/dev/null || echo unknown)}"
    return 1
  }
  _dk_assert_safe_host_mount_path "$workspace_host" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
  # Validate .env, mounts.json, and secret files BEFORE tearing down the active session.
  _dk_init || return 1
  local _dk_pinned_compose_project=""
  _dk_preserve_existing_compose_project || return 1
  _dk_pinned_compose_project="$_dk_preserved_compose_project"
  _info "Restarting with workspace: \033[1m${workspace_host}\033[0m → /workspace"
  local snapshot=""
  snapshot="$(_dk_recovery_snapshot 2>/dev/null)" || snapshot=""
  _dk_cmd_stop || return $?
  if ! _dk_cmd_start "$workspace_host"; then
    _dk_recover_stack "$snapshot" || true
    return 1
  fi
}

_dk_docker_err_is_not_found() {
  local msg=""
  msg="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  case "$msg" in
    *"no such image"*|*"no such object"*|*"no such container"*|*"not found"*) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_project_image_cleanup_candidates() {
  local current_id="" err_out="" protected_file="" images_file="" container_id=""
  local ps_out="" ls_out="" ref=""
  local -a protect_refs=("$_dk_image" "$_dk_net_image")

  protected_file="$(mktemp)" || return 1
  images_file="$(mktemp)" || { rm -f "$protected_file"; return 1; }

  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    local cpp_ref=""
    cpp_ref="$(_dk_cpp_image_ref 2>/dev/null || true)"
    [[ -n "$cpp_ref" ]] && protect_refs+=("$cpp_ref")
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    local dind_ref=""
    dind_ref="$(_dk_dind_image_ref 2>/dev/null || true)"
    [[ -n "$dind_ref" ]] && protect_refs+=("$dind_ref")
  fi

  for ref in "${protect_refs[@]}"; do
    [[ -n "$ref" ]] || continue
    if current_id="$(_dk_host_docker image inspect -f '{{.Id}}' "$ref" 2>&1)"; then
      [[ -n "$current_id" ]] && printf '%s\n' "$current_id" >> "$protected_file"
    elif ! _dk_docker_err_is_not_found "$current_id"; then
      _err "Failed to inspect protected image ${ref}: ${current_id:-unknown error}"
      rm -f "$protected_file" "$images_file"
      return 1
    fi
  done

  if ! ps_out="$(_dk_host_docker ps -aq 2>&1)"; then
    _err "Failed to list containers before old image cleanup: ${ps_out:-unknown error}"
    rm -f "$protected_file" "$images_file"
    return 1
  fi
  local -a container_ids=()
  while IFS= read -r container_id; do
    [[ -n "$container_id" ]] && container_ids+=("$container_id")
  done <<< "$ps_out"
  if (( ${#container_ids[@]} > 0 )); then
    if err_out="$(_dk_host_docker inspect -f '{{.Image}}' "${container_ids[@]}" 2>&1)"; then
      [[ -n "$err_out" ]] && printf '%s\n' "$err_out" >> "$protected_file"
    else
      for container_id in "${container_ids[@]}"; do
        if err_out="$(_dk_host_docker inspect -f '{{.Image}}' "$container_id" 2>&1)"; then
          [[ -n "$err_out" ]] && printf '%s\n' "$err_out" >> "$protected_file"
        elif ! _dk_docker_err_is_not_found "$err_out"; then
          _err "Failed to inspect container ${container_id} before old image cleanup: ${err_out:-unknown error}"
          rm -f "$protected_file" "$images_file"
          return 1
        fi
      done
    fi
  fi

  if ! ls_out="$(_dk_host_docker image ls --no-trunc --filter "label=com.cac-docker-claude.project=true" \
    --format '{{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}' 2>&1)"; then
    _err "Failed to list labeled project images: ${ls_out:-unknown error}"
    rm -f "$protected_file" "$images_file"
    return 1
  fi
  [[ -n "$ls_out" ]] && printf '%s\n' "$ls_out" >> "$images_file"

  if ! ls_out="$(_dk_host_docker image ls --no-trunc \
    --format '{{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}\t{{.CreatedSince}}' 2>&1)"; then
    _err "Failed to list local Docker images: ${ls_out:-unknown error}"
    rm -f "$protected_file" "$images_file"
    return 1
  fi
  if [[ -n "$ls_out" ]]; then
    printf '%s\n' "$ls_out" | awk -F '\t' '
      $2 == "ghcr.io/zmk112/cac-docker-claude" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-cpp" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-cpp-dind-client" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-net" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-dind" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-dind-rootless" ||
      $2 == "ghcr.io/zmk112/cac-docker-claude-dind-client" ||
      $2 == "ghcr.io/zmk112/claude-docker" ||
      $2 == "ghcr.io/zmk112/claude-docker-net" ||
      $2 == "ghcr.io/zmk112/cac-docker" ||
      $2 == "ghcr.io/nmhjklnm/cac-docker" { print }
    ' >> "$images_file"
  fi

  local rc=0
  awk -F '\t' -v mode="${1:-all}" '
    FILENAME == ARGV[1] { if ($1 != "") protected[$1] = 1; next }
    {
      id=$1; repo=$2; tag=$3
      if (id == "" || seen[id "|" repo "|" tag]++) next
      if (mode == "retain") {
        if (repo == "<none>" || tag !~ /^v[0-9]+\.[0-9]+\.[0-9]+$/) next
        split(substr(tag, 2), v, /\./)
        ver=sprintf("v%012d.%012d.%012d", v[1], v[2], v[3])
        if (ver > first[repo]) { second[repo]=first[repo]; first[repo]=ver }
        else if (ver != first[repo] && ver > second[repo]) second[repo]=ver
        version[NR]=ver
      }
      if (id in protected) next
      ref = (repo == "<none>" || tag == "<none>") ? id : (repo ":" tag)
      row[NR]=ref "\t" repo "\t" tag "\t" $4 "\t" $5
      repos[NR]=repo
    }
    END {
      for (i=1; i<=NR; i++) if (i in row) {
        if (mode == "retain" && version[i] >= second[repos[i]]) continue
        print row[i]
      }
    }
  ' "$protected_file" "$images_file" || rc=$?

  rm -f "$protected_file" "$images_file"
  return "$rc"
}

_dk_cleanup_project_images_now() {
  local candidates ref _repo _tag _size _created removed=0 failed=0
  local approved="${1:-}"
  if ! candidates="$(_dk_project_image_cleanup_candidates retain)"; then
    _err "Aborted old project image cleanup because Docker image discovery failed."
    return 1
  fi
  [[ -n "$candidates" ]] || return 0

  while IFS=$'\t' read -r ref _repo _tag _size _created; do
    [[ -n "$ref" ]] || continue
    if [[ -n "$approved" ]] && ! cut -f1 <<<"$approved" | grep -Fxq -- "$ref"; then continue; fi
    if _dk_host_docker image rm "$ref"; then
      removed=$((removed + 1))
    else
      failed=$((failed + 1))
    fi
  done <<< "$candidates"

  if [[ "$failed" -eq 0 ]]; then
    _ok "Removed ${removed} old project image(s)"
  else
    _warn "Removed ${removed} old project image(s); ${failed} image(s) could not be removed"
    return 1
  fi
}

_dk_prompt_cleanup_project_images() {
  local candidates ref _repo _tag size created
  if ! candidates="$(_dk_project_image_cleanup_candidates retain)"; then
    _warn "Skipping old project image cleanup because Docker image discovery failed."
    return 1
  fi
  [[ -n "$candidates" ]] || return 0

  echo ""
  _warn "Found old cac-docker-claude images that are not used by current containers."
  while IFS=$'\t' read -r ref _repo _tag size created; do
    [[ -n "$ref" ]] || continue
    printf '  %s  %s  %s\n' "$ref" "${size:-unknown-size}" "${created:-unknown-age}"
  done <<< "$candidates"

  if ! _dk_prompt_yes_no "Remove these old project images now?" "N"; then
    _info "Skipped old image cleanup."
    return 0
  fi

  _dk_cleanup_project_images_now "$candidates"
}

_dk_cmd_rebuild() {
  local refresh_claude=0 refresh_codex=0 refresh_agy=0 disable_seed_cache="${CAC_DISABLE_SEED_CACHE:-0}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --refresh-agents)
        refresh_claude=1
        refresh_codex=1
        refresh_agy=1
        shift
        ;;
      --refresh-claude)
        refresh_claude=1
        shift
        ;;
      --refresh-codex)
        refresh_codex=1
        shift
        ;;
      --refresh-agy)
        refresh_agy=1
        shift
        ;;
      --no-seed-cache)
        disable_seed_cache=1
        shift
        ;;
      -h|--help)
        cat <<'EOF'
Usage: cac docker rebuild [options]

Rebuild local Docker images using cached base/agent layers and host seed cache
(~/.cac/cache/seeds/<arch>) so Claude Code (320 MB) and Agy (317 MB) are NOT
re-downloaded unless explicitly requested.

Options:
  --refresh-agents   Force re-download latest Claude Code, Codex, and Agy
  --refresh-claude   Force re-download latest Claude Code only
  --refresh-codex    Force re-download latest Codex CLI only
  --refresh-agy      Force re-download latest Agy CLI only
  --no-seed-cache    Ignore host local seed cache for this build
  -h, --help         Show this help
EOF
        return 0
        ;;
      *)
        _err "Unknown option for 'cac docker rebuild': $1"
        _info "Use: cac docker rebuild --help"
        return 1
        ;;
    esac
  done

  _dk_init || return 1
  local state="not created" recreate_workspace="" bust_ts="" built_locally=1
  if ! _dk_can_build_local; then
    built_locally=0
    _warn "Local Dockerfiles are not present in $(_docker_dir); refreshing pinned prebuilt images instead of rebuilding locally."
    if [[ "$refresh_claude" -eq 1 || "$refresh_codex" -eq 1 || "$refresh_agy" -eq 1 ]]; then
      _warn "--refresh-* flags only apply to local Dockerfile builds and will be ignored for prebuilt images."
    fi
  fi
  state="$(_dk_container_state)"
  recreate_workspace="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)"
  local snapshot=""
  if [[ "$state" == running ]]; then snapshot="$(_dk_recovery_snapshot 2>/dev/null)" || snapshot=""; fi
  bust_ts="$(date +%s)"

  local c_bust="${CAC_CLAUDE_CACHE_BUST:-0}" x_bust="${CAC_CODEX_CACHE_BUST:-0}" a_bust="${CAC_AGY_CACHE_BUST:-0}"
  [[ "$refresh_claude" -eq 1 ]] && c_bust="$bust_ts"
  [[ "$refresh_codex" -eq 1 ]] && x_bust="$bust_ts"
  [[ "$refresh_agy" -eq 1 ]] && a_bust="$bust_ts"

  CAC_DOCKER_REBUILD=1 \
    CAC_CLAUDE_CACHE_BUST="$c_bust" \
    CAC_CODEX_CACHE_BUST="$x_bust" \
    CAC_AGY_CACHE_BUST="$a_bust" \
    CAC_DISABLE_SEED_CACHE="$disable_seed_cache" \
    _dk_cmd_create || return 1

  echo ""
  if [[ "$state" == "running" || "$state" == "exited" || "$state" == "created" || "$state" == "restarting" ]]; then
    _dk_load_env
    if [[ "${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}" == "mihomo-chain" ]]; then
      local start_chain_src=""
      start_chain_src="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
      if [[ -n "$start_chain_src" && -f "$start_chain_src" ]]; then
        if ! _dk_refresh_mihomo_chain_configs "$start_chain_src"; then
          _err "Failed to refresh Mihomo proxy chain config from ${start_chain_src}; refusing to recreate container with stale cached config."
          return 1
        fi
        _dk_load_env
      elif [[ -n "$start_chain_src" ]]; then
        _warn "Mihomo proxy chain source file not found (${start_chain_src}); using cached sing-box config."
      fi
    fi
    _dk_prepare_host_ports || return 1
    if [[ "$built_locally" -eq 1 ]]; then
      _info "Recreating existing container to use the rebuilt image..."
    else
      _info "Recreating existing container to use the refreshed prebuilt image..."
    fi
    if CAC_WORKSPACE_HOST="$recreate_workspace" _dk_compose up -d --force-recreate &&
       CAC_WORKSPACE_HOST="$recreate_workspace" _dk_wait_runtime_ready; then
      if [[ "$built_locally" -eq 1 ]]; then
        _ok "Container recreated with rebuilt image"
      else
        _ok "Container recreated with refreshed prebuilt image"
      fi
      _info "Next: \033[1mcac docker check\033[0m"
    else
      _err "Container did not finish initialization after rebuild"
      _dk_abort_startup
      _dk_recover_stack "$snapshot" || true
      return 1
    fi
  else
    _info "Next: \033[1mcac docker start\033[0m"
  fi
  _dk_prompt_cleanup_project_images
}

_dk_cmd_enter() {
  _dk_init_readonly || return 1
  local shell_path runtime_user
  runtime_user="$(_dk_runtime_user_name)"
  shell_path="${CAC_FAKE_SHELL:-$(_dk_read_env CAC_FAKE_SHELL)}"
  shell_path="${shell_path:-/bin/bash}"
  _dk_compose exec -u "$runtime_user" "$_dk_service" "$shell_path" -l
}

_dk_cmd_root() {
  _dk_init_readonly || return 1
  if [[ $# -gt 0 ]]; then
    _dk_compose exec -u root -e HOME=/root -e USER=root -e LOGNAME=root "$_dk_service" "$@"
  else
    _dk_compose exec -u root -e HOME=/root -e USER=root -e LOGNAME=root "$_dk_service" /bin/bash -l
  fi
}

_dk_cmd_destroy_usage() {
  cat <<'EOF'
Usage: cac docker destroy [options]

Remove containers, networks, and local images while preserving DinD persistent
data volumes (cac_dind_data, cac_dind_rootless_data) by default.

Options:
  --purge-dind-data   Inspect and, after a separate confirmation listing the
                      actual existing DinD persistent data volumes, remove them.
  -h, --help          Show this help
EOF
}

_dk_cmd_destroy() {
  local purge_dind_data=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --purge-dind-data)
        purge_dind_data=1
        shift
        ;;
      -h|--help)
        _dk_cmd_destroy_usage
        return 0
        ;;
      *)
        _err "Unknown option for 'cac docker destroy': $1"
        _dk_cmd_destroy_usage
        return 1
        ;;
    esac
  done

  _dk_init_readonly || return 1
  local down_rc=0 dind_mode="privileged" proj_name="" vol="" existing_out=""
  local -a existing_dind_vols=()
  if _dk_prompt_yes_no "Remove containers, networks, and local images? (DinD persistent data volumes will be preserved)" "N"; then
    _dk_port_stop_all
    _dk_clip_stop --quiet || true
    if declare -F _dk_dind_mode >/dev/null 2>&1; then
      dind_mode="$(_dk_dind_mode 2>/dev/null || echo privileged)"
    fi
    local _dk_pinned_compose_project=""
    if [[ "$purge_dind_data" -eq 0 ]]; then
      _dk_preserve_existing_compose_project --best-effort --include-dind || return 1
      _dk_pinned_compose_project="$_dk_preserved_compose_project"
    else
      _dk_pinned_compose_project="$(_dk_resolve_compose_project --include-dind)" || return 1
    fi
    proj_name="$_dk_pinned_compose_project"
    if [[ -z "$proj_name" ]]; then
      proj_name="$(_dk_normalize_compose_project_name "$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)")"
    fi
    if [[ -z "$proj_name" ]]; then
      proj_name="$(_dk_compose config --format json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))' 2>/dev/null || true)"
    fi
    if [[ -z "$proj_name" ]]; then
      proj_name="$(_dk_default_compose_project)"
    fi
    if [[ -f "$(_docker_dir)/docker-compose.dind.yml" ]] && declare -F _dk_dind_compose_with_files >/dev/null 2>&1; then
      _dk_dind_compose_with_files "$dind_mode" down --rmi local --remove-orphans || down_rc=$?
    else
      _dk_compose down --rmi local --remove-orphans || down_rc=$?
    fi
    if [[ -n "$proj_name" ]]; then
      # Remove only ephemeral DinD runtime transport resources; persistent data volumes stay untouched by default.
      _dk_host_docker volume rm "${proj_name}_cac_dind_sock" >/dev/null 2>&1 || true
      _dk_host_docker network rm "${proj_name}_cac_dind_lan" >/dev/null 2>&1 || true
    fi
    if [[ "$down_rc" -ne 0 ]]; then
      if [[ "$purge_dind_data" -eq 1 && -n "$proj_name" ]]; then
        _dk_persist_compose_project_if_needed "$proj_name" 1
      fi
      _err "Failed to remove one or more containers/networks/images (exit ${down_rc})"
      return "$down_rc"
    fi
    _ok "Removed containers, networks, and local images"

    if [[ -n "$proj_name" ]] && declare -F _dk_dind_list_existing_data_volumes >/dev/null 2>&1; then
      if [[ "$purge_dind_data" -eq 1 ]]; then
        if ! existing_out="$(_dk_dind_list_existing_data_volumes "$proj_name")"; then
          _dk_persist_compose_project_if_needed "$proj_name" 1
          return 1
        fi
        while IFS= read -r vol; do
          [[ -n "$vol" ]] && existing_dind_vols+=("$vol")
        done <<< "$existing_out"
        if [[ "${#existing_dind_vols[@]}" -eq 0 ]]; then
          _info "No persistent DinD data volumes found."
        else
          echo ""
          _warn "The following persistent DinD data volume(s) store inner Docker images, containers, named volumes, and database state:"
          for vol in "${existing_dind_vols[@]}"; do
            printf '  • %s\n' "$vol"
          done
          if _dk_prompt_yes_no "Permanently delete these DinD persistent data volume(s)?" "N"; then
            if ! _dk_dind_purge_data_volumes "$proj_name" "${existing_dind_vols[@]}"; then
              _dk_persist_compose_project_if_needed "$proj_name" 1
              return 1
            fi
          else
            _dk_persist_compose_project_if_needed "$proj_name" 1
            _info "Kept DinD persistent data volume(s): ${existing_dind_vols[*]}"
          fi
        fi
      else
        if existing_out="$(_dk_dind_list_existing_data_volumes "$proj_name" 2>/dev/null)"; then
          while IFS= read -r vol; do
            [[ -n "$vol" ]] && existing_dind_vols+=("$vol")
          done <<< "$existing_out"
          if [[ "${#existing_dind_vols[@]}" -gt 0 ]]; then
            _info "Preserved DinD persistent data volume(s): ${existing_dind_vols[*]} (use 'cac docker destroy --purge-dind-data' to delete them)"
          fi
        fi
      fi
    elif [[ "$purge_dind_data" -eq 1 ]]; then
      _err "Could not determine Compose project name to inspect DinD data volumes."
      return 1
    fi
  fi
}

_dk_cmd_update() {
  local repo="" ref="" force=0 use_lan=0 explicit_lan=0 expected_sha256="" verify_pubkey="" ca_bundle=""
  [[ "${CAC_UPDATE_SOURCE:-}" == "lan" ]] && use_lan=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --lan|--gitea)
        use_lan=1
        explicit_lan=1
        shift
        ;;
      --ref|--branch|--tag)
        ref="${2:-}"
        [[ -n "$ref" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        use_lan=1
        explicit_lan=1
        shift 2
        ;;
      --ref=*|--branch=*|--tag=*)
        ref="${1#*=}"
        [[ -n "$ref" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        use_lan=1
        explicit_lan=1
        shift
        ;;
      --repo)
        repo="${2:-}"
        [[ -n "$repo" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        shift 2
        ;;
      --repo=*)
        repo="${1#--repo=}"
        [[ -n "$repo" ]] || { _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"; return 1; }
        shift
        ;;
      --sha256)
        expected_sha256="${2:-}"
        [[ -n "$expected_sha256" ]] || { _err "--sha256 requires a 64-char hex digest"; return 1; }
        shift 2
        ;;
      --sha256=*)
        expected_sha256="${1#--sha256=}"
        [[ -n "$expected_sha256" ]] || { _err "--sha256 requires a 64-char hex digest"; return 1; }
        shift
        ;;
      --verify-pubkey)
        verify_pubkey="${2:-}"
        [[ -n "$verify_pubkey" ]] || { _err "--verify-pubkey requires an SSH public key or file path"; return 1; }
        shift 2
        ;;
      --verify-pubkey=*)
        verify_pubkey="${1#--verify-pubkey=}"
        [[ -n "$verify_pubkey" ]] || { _err "--verify-pubkey requires an SSH public key or file path"; return 1; }
        shift
        ;;
      --ca-cert)
        ca_bundle="${2:-}"
        [[ -n "$ca_bundle" ]] || { _err "--ca-cert requires a PEM file path"; return 1; }
        shift 2
        ;;
      --ca-cert=*)
        ca_bundle="${1#--ca-cert=}"
        [[ -n "$ca_bundle" ]] || { _err "--ca-cert requires a PEM file path"; return 1; }
        shift
        ;;
      --force)
        force=1
        shift
        ;;
      -h|--help|help)
        cat <<'EOF'
Usage: cac update [options]
       cac docker update [options]

Update the local ~/.cac install with atomic backup and automatic rollback.

Options:
  --lan, --gitea          Update from internal Gitea/Git over verified SSH (2222) or HTTPS
  --ref <branch|tag>      Branch, tag, or commit to install via LAN/Git (default: main)
  --repo <target>         GitHub owner/repo (default: ZMK112/cac-docker-claude) or SSH/HTTPS Git URL
  --sha256 <hex>          Expected SHA-256 digest for archive downloads
  --verify-pubkey <spec>  SSH signing public key (file or inline) to verify .sig / signed Git ref
  --ca-cert <pem>         Custom TLS CA bundle for internal HTTPS Gitea
  --force                 Reinstall even if version matches

Environment overrides:
  CAC_UPDATE_SOURCE=lan   Default 'cac update' to internal Gitea
  CAC_LAN_SSH_REPO        Private SSH mirror URL (or ~/.cac/lan-ssh-repo)
  CAC_LAN_HTTPS_URL       Optional verified HTTPS Gitea URL
  CAC_VERIFY_PUBKEY       SSH public key for signature verification
  CAC_HTTPS_CA_BUNDLE     Custom TLS CA bundle path for HTTPS
  GITEA_TOKEN             Optional token for private HTTPS Gitea (never sent over HTTP or cross-origin)
EOF
        return 0
        ;;
      *)
        _err "Usage: cac update [--lan] [--ref <branch|tag>] [--repo <url|owner/repo>] [--sha256 <hex>] [--verify-pubkey <key>] [--ca-cert <pem>] [--force]"
        return 1
        ;;
    esac
  done
  case "$repo" in
    http://*|https://*|ssh://*|git@*|/*) use_lan=1 ;;
    */*)
      if [[ "$explicit_lan" -eq 0 && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        use_lan=0
      fi
      ;;
  esac
  if [[ "$use_lan" -eq 1 ]]; then
    _self_cmd_update_lan "$repo" "${ref:-${CAC_LAN_REF:-main}}" "$force" "$expected_sha256" "$verify_pubkey" "$ca_bundle"
  else
    if [[ -n "$expected_sha256" || -n "$ca_bundle" ]]; then
      _err "--sha256 and --ca-cert are only supported with --lan / internal URL updates"
      return 1
    fi
    _self_cmd_update_stable "$repo" "$force" "$verify_pubkey"
  fi
}

_dk_cmd_ssh_password() {
  _dk_init_readonly || return 1
  _dk_load_env
  local pw=""
  pw="${CAC_SSH_PASSWORD:-$(_dk_read_env CAC_SSH_PASSWORD)}"
  if [[ -z "$pw" ]]; then
    _err "CAC_SSH_PASSWORD is not configured yet. Run 'cac docker setup' or 'cac docker start' first."
    return 1
  fi
  printf '%s\n' "$pw"
}

# ── Docker command dispatcher ────────────────────────────────────────
