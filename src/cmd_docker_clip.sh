# ── cac clip — config storage, clipboard transfer & CLI dispatch ──────────────────────────
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

_dk_clip_mod_dir="${BASH_SOURCE[0]%/*}"
if ! declare -F _dk_kv_cache_ensure >/dev/null 2>&1 && [[ -f "${_dk_clip_mod_dir}/cmd_docker_env.sh" ]]; then
  # shellcheck disable=SC1090
  source "${_dk_clip_mod_dir}/cmd_docker_env.sh"
fi
for _dk_clip_sub in \
  "cmd_docker_clip_install.sh:_dk_clip_ensure_binary" \
  "cmd_docker_clip_daemon.sh:_dk_clip_start"
do
  _dk_clip_file="${_dk_clip_sub%%:*}"
  _dk_clip_fn="${_dk_clip_sub#*:}"
  if ! declare -F "$_dk_clip_fn" >/dev/null 2>&1 && [[ -f "${_dk_clip_mod_dir}/${_dk_clip_file}" ]]; then
    # shellcheck disable=SC1090
    source "${_dk_clip_mod_dir}/${_dk_clip_file}"
  fi
done
unset _dk_clip_mod_dir _dk_clip_sub _dk_clip_file _dk_clip_fn

_dk_clip_base_dir() {
  printf '%s\n' "${CAC_DIR:-$HOME/.cac}"
}

_dk_clip_bin_path() {
  printf '%s/bin/cac-clip\n' "$(_dk_clip_base_dir)"
}

_dk_clip_conf_file() {
  printf '%s/clip.env\n' "$(_dk_clip_base_dir)"
}

_dk_clip_pid_file() {
  printf '%s/clip.pid\n' "$(_dk_clip_base_dir)"
}

_dk_clip_log_file() {
  printf '%s/clip.log\n' "$(_dk_clip_base_dir)"
}

_dk_clip_sock_file() {
  printf '%s/clip.sock\n' "$(_dk_clip_base_dir)"
}

_dk_clip_hotkey_file() {
  printf '%s/clip.hotkey\n' "$(_dk_clip_base_dir)"
}

_dk_clip_target_file() {
  printf '%s/clip.target\n' "$(_dk_clip_base_dir)"
}

_dk_clip_dotenv_tool_cache_key=""
_dk_clip_dotenv_tool_cache_val=""
# shellcheck disable=SC2034  # managed via indirect names in _dk_kv_cache_*
_dk_clip_conf_cache_file=""
# shellcheck disable=SC2034
_dk_clip_conf_cache_sig=""
# shellcheck disable=SC2034
_dk_clip_conf_cache_keys=""

_dk_clip_conf_cache_clear() {
  _dk_kv_cache_clear "_dk_clip_conf_cache" "_DK_CLIP_CONF"
}

_dk_clip_dotenv_tool_into() {
  local _out_var="$1" base="" candidate="" script_dir="" cache_key=""
  printf -v "$_out_var" '%s' ""
  base="$(_dk_clip_base_dir)"
  cache_key="${CAC_ROOT:-}|${base}"
  if [[ -n "$_dk_clip_dotenv_tool_cache_val" && "$cache_key" == "$_dk_clip_dotenv_tool_cache_key" && -f "$_dk_clip_dotenv_tool_cache_val" ]]; then
    printf -v "$_out_var" '%s' "$_dk_clip_dotenv_tool_cache_val"
    return 0
  fi
  if [[ -n "${CAC_ROOT:-}" && -f "${CAC_ROOT}/docker/lib/dotenv.py" ]]; then
    _dk_clip_dotenv_tool_cache_key="$cache_key"
    _dk_clip_dotenv_tool_cache_val="${CAC_ROOT}/docker/lib/dotenv.py"
    printf -v "$_out_var" '%s' "$_dk_clip_dotenv_tool_cache_val"
    return 0
  fi
  if declare -F _dk_script_dir_into >/dev/null 2>&1; then
    _dk_script_dir_into script_dir 2>/dev/null || script_dir=""
  else
    script_dir="$(_dk_script_dir 2>/dev/null || true)"
  fi
  for candidate in \
    "${script_dir:+${script_dir}/docker/lib/dotenv.py}" \
    "${script_dir:+${script_dir}/../docker/lib/dotenv.py}" \
    "${base}/source/docker/lib/dotenv.py" \
    "${base}/docker/lib/dotenv.py"
  do
    if [[ -n "$candidate" && -f "$candidate" ]]; then
      _dk_clip_dotenv_tool_cache_key="$cache_key"
      _dk_clip_dotenv_tool_cache_val="$candidate"
      printf -v "$_out_var" '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

_dk_clip_dotenv_tool() {
  local _tool=""
  _dk_clip_dotenv_tool_into _tool || return 1
  printf '%s\n' "$_tool"
}

_dk_clip_conf_cache_ensure() {
  local conf="${1:-$(_dk_clip_conf_file)}"
  _dk_kv_cache_ensure "_dk_clip_conf_cache" "_DK_CLIP_CONF" "$conf" "_dk_clip_dotenv_tool_into" 1
}

_dk_clip_conf_get_into() {
  local key="$1" _out_var="$2" conf=""
  printf -v "$_out_var" '%s' ""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  conf="$(_dk_clip_conf_file)"
  [[ -f "$conf" ]] || return 0
  _dk_clip_conf_cache_ensure "$conf" || return 0
  _dk_kv_cache_get_into "_DK_CLIP_CONF" "$key" "$_out_var" || true
}

_dk_clip_conf_get() {
  local key="$1" val=""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  local conf=""
  conf="$(_dk_clip_conf_file)"
  [[ -f "$conf" ]] || return 0
  _dk_clip_conf_cache_ensure "$conf" || return 0
  if _dk_kv_cache_get_into "_DK_CLIP_CONF" "$key" val; then
    printf '%s\n' "$val"
  fi
}

_dk_clip_conf_set() {
  local key="$1" val="$2" base="" conf="" tool=""
  base="$(_dk_clip_base_dir)"
  conf="$(_dk_clip_conf_file)"
  _dk_clip_dotenv_tool_into tool || {
    _err "Cannot find dotenv helper to save ${conf}"
    return 1
  }
  mkdir -p "$base"
  printf '%s' "$val" | python3 "$tool" "$conf" set --value-stdin --mode 0600 -- "$key" || return 1
  _dk_clip_conf_cache_clear
}

_dk_clip_conf_batch() {
  local base="" conf="" tool="" op="" j=0 n=$#
  local -a arg_list=("$@")
  (( n > 0 )) || return 0
  base="$(_dk_clip_base_dir)"
  conf="$(_dk_clip_conf_file)"
  _dk_clip_dotenv_tool_into tool || {
    _err "Cannot find dotenv helper to save ${conf}"
    return 1
  }
  mkdir -p "$base"
  {
    while (( j < n )); do
      op="${arg_list[j]}"
      j=$((j + 1))
      if [[ "$op" == "set" ]]; then
        printf 'S\0%s\0%s\0' "${arg_list[j]}" "${arg_list[j + 1]}"
        j=$((j + 2))
      else
        printf 'D\0%s\0' "${arg_list[j]}"
        j=$((j + 1))
      fi
    done
  } | python3 "$tool" "$conf" set-batch --mode 0600 --nul || return 1
  _dk_clip_conf_cache_clear
}

_dk_clip_conf_delete() {
  local conf="" tool=""
  conf="$(_dk_clip_conf_file)"
  [[ -f "$conf" ]] || return 0
  _dk_clip_dotenv_tool_into tool || return 1
  python3 "$tool" "$conf" delete --mode 0600 -- "$@" || return 1
  _dk_clip_conf_cache_clear
}

_dk_clip_cmd_connect() {
  _dk_clip_parse_opts "connect" "$@" || return 1
  if [[ -z "$_clip_opt_ssh" && -z "${CAC_CLIP_SSH:-}" ]]; then
    _err "Usage: cac clip connect <[user@]host[:port]> [--target-os auto|linux|macos] [--port <p>] [--identity <key>] [--hotkey <combo>]"
    return 1
  fi
  _clip_opt_mode="ssh"
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config 0 0 || return 1

  if [[ "$_clip_eff_switching_ssh_target" -eq 1 || "$_clip_eff_target_os" == "macos" ]]; then
    _dk_clip_print_target_summary
  fi

  local detected_os="" check_out=""
  if [[ "$_clip_opt_no_check" -eq 0 ]]; then
    _dk_clip_ensure_binary 0 || return 1
    local bin_path
    bin_path="$(_dk_clip_bin_path)"
    _dk_clip_build_target_args
    local -a check_args=("${_clip_target_args[@]}")
    [[ "$_clip_opt_password_stdin" -eq 1 ]] && check_args+=(--password-stdin)
    _info "Checking remote SSH clipboard target (\033[1m${_clip_eff_ssh}\033[0m)..."
    check_out="$(env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" check "${check_args[@]}")" || return 1
    [[ -n "$check_out" ]] && printf '%s\n' "$check_out"
    detected_os="$(_dk_clip_parse_check_target_os "$check_out")"
    if [[ "$detected_os" == "macos" ]]; then
      _clip_eff_target_os="macos"
      _dk_clip_refresh_ssh_target_key
      _dk_clip_notice_macos_text_policy
    fi
  fi

  _dk_clip_persist_ssh_config || return 1
  if _dk_clip_read_pid >/dev/null 2>&1; then
    local prev_target=""
    prev_target="$(_dk_clip_running_target 2>/dev/null || true)"
    if [[ -n "$prev_target" && "$prev_target" != "$_clip_eff_target_key" ]]; then
      _dk_clip_stop --quiet || true
      _warn "Stopped previous clipboard sync daemon (was connected to ${prev_target%%|*})"
    fi
  fi
  _ok "Saved remote clipboard target: \033[1m${_clip_eff_ssh}\033[0m (target-os: ${_clip_eff_target_os}, $(_dk_clip_conf_file))"
  _info "Start background hotkey sync: \033[1mcac clip start\033[0m"
  _info "Or push once via CLI:         \033[1mcac clip push\033[0m"
}

_dk_clip_cmd_disconnect() {
  _dk_clip_stop --quiet || true
  _dk_clip_conf_delete \
    CAC_CLIP_MODE \
    CAC_CLIP_SSH \
    CAC_CLIP_SSH_USER \
    CAC_CLIP_SSH_PORT \
    CAC_CLIP_SSH_IDENTITY \
    CAC_CLIP_SSH_CONFIG \
    CAC_CLIP_KNOWN_HOSTS \
    CAC_CLIP_HOST_KEY_MODE \
    CAC_CLIP_SSH_CMD \
    CAC_CLIP_DISPLAY \
    CAC_CLIP_REMOTE_DIR \
    CAC_CLIP_MAX_FILE_BYTES \
    CAC_CLIP_TARGET_OS \
    CAC_CLIP_NO_TEXT || return 1
  _ok "Cleared remote SSH clipboard target (defaulted back to local Docker mode when available)"
}

_dk_clip_cmd_check() {
  _dk_clip_parse_opts "check" "$@" || return 1
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config 0 1 || return 1
  _dk_clip_ensure_binary 0 || return 1

  local bin_path
  bin_path="$(_dk_clip_bin_path)"
  _dk_clip_build_target_args
  local -a check_args=("${_clip_target_args[@]}")
  [[ "$_clip_opt_password_stdin" -eq 1 ]] && check_args+=(--password-stdin)
  env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" check "${check_args[@]}"
}

_dk_clip_cmd_status() {
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1

  local bin_path pid="" mode hotkey compress_th="" compress_lower="" remote_dir="" sock_file log_file conf_file desktop_status
  local saved_mode="" saved_ssh="" active_target="" mode_summary="" target_os="" no_text=""
  bin_path="$(_dk_clip_bin_path)"
  conf_file="$(_dk_clip_conf_file)"
  _dk_clip_conf_cache_ensure "$conf_file" >/dev/null 2>&1 || true
  mode="$(_dk_clip_autostart_mode)"
  hotkey="$(_dk_clip_effective_hotkey)"
  compress_th="$(_dk_clip_effective_compress_threshold)"
  remote_dir="$(_dk_clip_effective_remote_dir)"
  sock_file="$(_dk_clip_sock_file)"
  log_file="$(_dk_clip_log_file)"
  saved_mode="$(_dk_clip_conf_get CAC_CLIP_MODE)"
  saved_ssh="${CAC_CLIP_SSH:-$(_dk_clip_conf_get CAC_CLIP_SSH)}"
  target_os="$(_dk_clip_effective_target_os)"
  no_text="$(_dk_clip_effective_no_text)"

  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    hotkey="$(_dk_clip_running_hotkey)"
    compress_th="$(_dk_clip_running_compress_threshold)"
    remote_dir="$(_dk_clip_running_remote_dir)"
    active_target="$(_dk_clip_running_target_display)"
    local running_os="" running_nt=""
    running_os="$(_dk_clip_running_target_os)"
    running_nt="$(_dk_clip_running_no_text)"
    [[ -n "$running_os" ]] && target_os="$running_os"
    [[ -n "$running_nt" ]] && no_text="$running_nt"
  fi

  local local_running=0
  if [[ "$saved_mode" != "ssh" || -z "$saved_ssh" ]]; then
    if _dk_clip_probe_local_docker; then
      local_running=1
    fi
  else
    _clip_local_docker_has_env=0
    _clip_local_docker_state="unavailable"
  fi

  local is_ssh_mode=0
  if [[ "$saved_mode" == "ssh" || ( "$saved_mode" != "docker" && -n "$saved_ssh" ) ]]; then
    is_ssh_mode=1
    mode_summary="remote-ssh (${saved_ssh:-unconfigured})"
  elif [[ "$local_running" -eq 1 ]]; then
    mode_summary="local-docker (container: ${_clip_local_container})"
    target_os="linux"
  elif [[ "$_clip_local_docker_has_env" -eq 1 ]]; then
    mode_summary="local-docker (container ${_clip_local_docker_state})"
    target_os="linux"
  else
    mode_summary="unconfigured (pass --ssh <user@host:port> for remote mode)"
  fi

  if _dk_clip_host_has_desktop; then
    desktop_status="detected"
  else
    desktop_status="headless (hotkey disabled; use 'cac clip push')"
  fi

  echo ""
  printf "\033[1mcac clip status\033[0m\n"
  echo ""
  printf "  Mode:       %s\n" "$mode_summary"
  [[ "$is_ssh_mode" -eq 1 ]] && printf "  Target OS:  %s\n" "${target_os:-auto}"
  [[ -f "$conf_file" ]] && printf "  Config:     %s\n" "$conf_file"
  [[ "$saved_mode" != "ssh" && "$_clip_local_docker_has_env" -eq 1 ]] && printf "  Autostart:  %s (host GUI: %s)\n" "$mode" "$desktop_status"
  if [[ "$target_os" == "macos" ]]; then
    if [[ "$no_text" == "1" || "$no_text" == "true" ]]; then
      printf "  Hotkey:     %s (image+file, text disabled -> remote macOS)\n" "$hotkey"
      printf "  Plain text: disabled (--no-text)\n"
    else
      printf "  Hotkey:     %s (text+image+file -> remote macOS)\n" "$hotkey"
      printf "  Plain text: enabled (up to 1MB)\n"
    fi
    printf "  Inbox:      ~/Library/Application Support/cac-clip/inbox/ (on remote Mac)\n"
  else
    printf "  Hotkey:     %s (image+file -> remote Xvfb)\n" "$hotkey"
    printf "  Remote dir: %s (synced files)\n" "$remote_dir"
  fi
  compress_lower="$(printf '%s' "$compress_th" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "$compress_lower" in
    0|off|none|false|disabled)
      printf "  Compress:   disabled\n"
      ;;
    *)
      printf "  Compress:   auto above %s (PNG)\n" "$compress_th"
      ;;
  esac
  if [[ -x "$bin_path" ]]; then
    printf "  Binary:     %s (%s)\n" "$bin_path" "$("$bin_path" version --short 2>/dev/null || echo installed)"
  else
    printf "  Binary:     \033[33mnot built/installed yet\033[0m (%s)\n" "$bin_path"
  fi
  if [[ -n "$pid" ]]; then
    printf "  Daemon:     \033[32mrunning\033[0m (pid %s%s, socket: %s)\n" "$pid" "${active_target:+, target: $active_target}" "$sock_file"
  else
    printf "  Daemon:     \033[33mstopped\033[0m\n"
  fi
  printf "  Log:        %s\n" "$log_file"
  if [[ "$saved_mode" != "ssh" && "$_clip_local_docker_has_env" -eq 1 ]]; then
    local ssh_enabled
    ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_clip_read_docker_env_optional CAC_ENABLE_SSH)}"
    ssh_enabled="${ssh_enabled:-1}"
    if [[ "$ssh_enabled" != "0" ]]; then
      printf "  Remote use: %s\n" "$(_dk_clip_remote_command_hint)"
    fi
  fi
  echo ""
}

_dk_clip_cmd_push() {
  _dk_clip_parse_opts "push" "$@" || return 1
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config 0 1 || return 1
  _dk_clip_validate_effective_compress_threshold "" "$_clip_eff_compress_threshold" 0 || return 1
  if [[ "$_clip_eff_target_os" != "macos" ]]; then
    if ! _dk_clip_validate_remote_dir "$_clip_eff_remote_dir"; then
      _err "Invalid remote directory '${_clip_eff_remote_dir}' (must be an absolute Unix path without '..' and not '/')"
      return 1
    fi
  fi
  if ! _dk_clip_validate_max_file_bytes "$_clip_eff_max_file_bytes"; then
    _err "Invalid max file bytes '${_clip_eff_max_file_bytes}' (use e.g. 50MB, 10MB, up to 128MiB)"
    return 1
  fi
  _dk_clip_ensure_binary 0 || return 1

  local bin_path sock_file active_target="" rc=0
  bin_path="$(_dk_clip_bin_path)"
  _dk_clip_validate_effective_compress_threshold "$bin_path" "$_clip_eff_compress_threshold" 0 || return 1
  sock_file="$(_dk_clip_sock_file)"

  local -a push_extra=() socket_extra=()
  local _fitem=""
  for _fitem in ${_clip_opt_files[@]+"${_clip_opt_files[@]}"}; do
    push_extra+=(--file "$_fitem")
  done
  [[ "$_clip_opt_stdin" -eq 1 ]] && push_extra+=(--stdin)
  [[ "$_clip_opt_quiet_no_image" -eq 1 ]] && push_extra+=(--quiet-no-image)
  [[ "$_clip_opt_force" -eq 1 ]] && push_extra+=(--force)

  if [[ "$_clip_opt_password_stdin" -eq 0 && -S "$sock_file" ]] && _dk_clip_read_pid >/dev/null 2>&1; then
    active_target="$(_dk_clip_running_target)"
    if [[ -n "$active_target" && "$active_target" == "$_clip_eff_target_key" ]]; then
      local running_ct="" running_rd="" running_mfb=""
      running_ct="$(_dk_clip_running_compress_threshold)"
      running_rd="$(_dk_clip_running_remote_dir)"
      running_mfb="$(_dk_clip_running_max_file_bytes)"
      if [[ -n "$_clip_opt_compress_threshold" || "$_clip_eff_compress_threshold" != "$running_ct" ]]; then
        socket_extra+=(--compress-threshold "$_clip_eff_compress_threshold")
      fi
      if [[ "$_clip_eff_target_os" != "macos" ]]; then
        if [[ -n "$_clip_opt_remote_dir" || "$_clip_eff_remote_dir" != "$running_rd" ]]; then
          socket_extra+=(--remote-dir "$_clip_eff_remote_dir")
        fi
      fi
      if [[ -n "$_clip_opt_max_file_bytes" || "$_clip_eff_max_file_bytes" != "$running_mfb" ]]; then
        socket_extra+=(--max-file-bytes "$_clip_eff_max_file_bytes")
      fi
      if [[ "$_clip_eff_target_os" == "macos" ]]; then
        socket_extra+=(--target-os macos)
        [[ "$_clip_eff_no_text" == "1" ]] && socket_extra+=(--no-text)
      fi
      if env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" push --socket "$sock_file" ${push_extra[@]+"${push_extra[@]}"} ${socket_extra[@]+"${socket_extra[@]}"}; then
        if [[ "$_clip_eff_should_save_ssh" -eq 1 ]]; then
          _dk_clip_persist_ssh_config || true
        fi
        return 0
      else
        rc=$?
        return "$rc"
      fi
    fi
  fi

  _dk_clip_build_target_args
  [[ "$_clip_opt_password_stdin" -eq 1 ]] && _clip_target_args+=(--password-stdin)
  local -a direct_extra=(--compress-threshold "$_clip_eff_compress_threshold" --max-file-bytes "$_clip_eff_max_file_bytes")
  if [[ "$_clip_eff_target_os" != "macos" ]]; then
    direct_extra+=(--remote-dir "$_clip_eff_remote_dir")
  fi
  if env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" push "${_clip_target_args[@]}" "${direct_extra[@]}" ${push_extra[@]+"${push_extra[@]}"}; then
    if [[ "$_clip_eff_should_save_ssh" -eq 1 ]]; then
      _dk_clip_persist_ssh_config || true
    fi
    return 0
  else
    rc=$?
    return "$rc"
  fi
}

_dk_cmd_clip() {
  local subcmd="${1:-status}"
  shift 2>/dev/null || true

  case "$subcmd" in
    status)
      _dk_clip_cmd_status
      ;;
    connect|set-remote)
      _dk_clip_cmd_connect "$@"
      ;;
    disconnect|unset-remote|reset)
      _dk_clip_cmd_disconnect
      ;;
    check)
      _dk_clip_cmd_check "$@"
      ;;
    start)
      _dk_clip_start "$@"
      ;;
    stop)
      _dk_clip_stop
      ;;
    restart)
      _dk_clip_start "$@"
      ;;
    push|sync)
      _dk_clip_cmd_push "$@"
      ;;
    build)
      _dk_clip_cmd_build "$@"
      ;;
    logs)
      local log_file
      log_file="$(_dk_clip_log_file)"
      if [[ -f "$log_file" ]]; then
        tail -n 50 "$log_file"
      else
        _info "No clipboard log file yet (${log_file})"
      fi
      ;;
    help|-h|--help)
      cat <<'EOF'
Usage: cac clip <subcommand> [options]

Works in TWO modes (no local Docker required on remote macOS/Linux clients):
  1. Remote SSH Client Mode (to remote cac Linux container OR remote macOS desktop):
       cac clip start --ssh cherny@<host-ip>:2222                     # remote Linux Xvfb container
       cac clip start --ssh dev@mac-mini.local:22 --target-os macos   # remote macOS host (text+image+file)
       cac clip push                                                  # push current clipboard once via CLI
  2. Local Docker Host Mode (auto-started on `cac docker start` when host has GUI):
       cac clip status / start / stop / push

Subcommands:
  status                         Show mode (remote-ssh / local-docker), target OS, hotkey, binary, and daemon state
  connect <user@host[:port]>     Verify and save remote SSH target in ~/.cac/clip.env
  disconnect                     Stop daemon and clear saved remote SSH target
  check [--ssh <target>]         Verify SSH/Docker connectivity and remote clipboard capability
  start [--ssh <target>]         Start background hotkey sync (prompts once for SSH password if needed)
  stop                           Stop background clipboard sync daemon
  restart [options]              Restart background clipboard sync daemon
  push [--ssh <t>] [--file <p>...] Push current clipboard content (or local file(s)) once (--force skips cache reuse)
  build [--all]                  Build cac-clip from local Go source (or all platforms with --all)
  logs                           Show ~/.cac/clip.log

Common SSH & Hotkey Options:
  --ssh <[user@]host[:port]>     Remote SSH target or ~/.ssh/config alias (saved unless --no-save)
  --target-os <auto|linux|macos> Target OS protocol (default: auto; use macos for remote Mac host)
  --no-text                      Disable plain-text pushing on macOS targets
  --allow-text                   Re-enable plain-text pushing on macOS targets
  -p, --port <port>              SSH port override
  -l, --user <user>              SSH user override (default: cherny or ~/.ssh/config)
  -i, --identity <key>           SSH private key path
  --ssh-config <path>            Custom SSH config file
  --known-hosts <path>           Custom SSH known_hosts file
  --host-key-mode <mode>         accept-new (default), strict, or ignore
  --ssh-cmd                      Use native system 'ssh -T' (key/agent/ControlMaster)
  --hotkey <combo>               Custom hotkey (default: ctrl+opt+v on macOS, ctrl+alt+v on Linux)
  --no-hotkey                    Run persistent background SSH session without grabbing a global hotkey
  --remote-dir <path>            Remote Unix directory for synced files (Linux targets; default: /tmp/cac-clip/files)
  --max-file-bytes <size>        Max per-file upload size (default: 50MB; up to 128MiB)
  --compress-threshold <size>    Auto-compress PNGs larger than threshold (default: 1MB; 0 to disable)
  --local                        Target local Docker container instead of saved remote SSH target
  --no-save                      Do not persist --ssh options to ~/.cac/clip.env

Windows Remote Client (standalone executable):
  cac-clip-windows-amd64.exe --ssh cherny@<host-ip>:2222
  cac-clip-windows-amd64.exe --ssh dev@mac-mini.local:22 --target-os macos
EOF
      ;;
    *)
      _err "Unknown clip subcommand: $subcmd"
      _info "Use: cac clip help"
      return 1
      ;;
  esac
}
