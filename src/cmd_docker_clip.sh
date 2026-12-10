# ── cac docker clip — host & remote image clipboard sync helpers ───────
# shellcheck disable=SC2154  # globals are defined in cmd_docker_common.sh before sourcing

_dk_clip_base_dir() {
  printf '%s\n' "${CAC_DIR:-$HOME/.cac}"
}

_dk_clip_bin_path() {
  printf '%s/bin/cac-clip\n' "$(_dk_clip_base_dir)"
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

_dk_clip_running_hotkey() {
  local hk_file=""
  hk_file="$(_dk_clip_hotkey_file)"
  if [[ -s "$hk_file" ]]; then
    tr -d '[:space:]' < "$hk_file"
  else
    _dk_clip_effective_hotkey
  fi
}

_dk_clip_source_dir() {
  local candidate="" docker_dir=""
  for candidate in \
    "${CAC_CLIP_SOURCE_DIR:-}" \
    "${CAC_ROOT:-}/cac-clip" \
    "$HOME/.cac/source/cac-clip"
  do
    if [[ -n "$candidate" && -f "${candidate}/go.mod" ]]; then
      (cd "$candidate" && pwd -P)
      return 0
    fi
  done
  docker_dir="$(_docker_dir 2>/dev/null || true)"
  if [[ -n "$docker_dir" && -f "${docker_dir%/docker}/cac-clip/go.mod" ]]; then
    (cd "${docker_dir%/docker}/cac-clip" && pwd -P)
    return 0
  fi
  return 1
}

_dk_clip_host_artifact_name() {
  local host_os host_arch
  host_os="$(_cac_host_os)" || return 1
  host_arch="$(_cac_host_arch)" || return 1
  case "$host_os" in
    macos) printf 'cac-clip-darwin-%s\n' "$host_arch" ;;
    linux) printf 'cac-clip-linux-%s\n' "$host_arch" ;;
    *) return 1 ;;
  esac
}

_dk_clip_default_hotkey() {
  local host_os
  host_os="$(_cac_host_os 2>/dev/null || printf 'linux')"
  if [[ "$host_os" == "macos" ]]; then
    printf 'ctrl+opt+v\n'
  else
    printf 'ctrl+alt+v\n'
  fi
}

_dk_clip_effective_hotkey() {
  local hk=""
  hk="${CAC_CLIP_HOTKEY:-$(_dk_read_env CAC_CLIP_HOTKEY 2>/dev/null || true)}"
  [[ -n "$hk" ]] && { printf '%s\n' "$hk"; return 0; }
  _dk_clip_default_hotkey
}

_dk_clip_autostart_mode() {
  local mode=""
  mode="${CAC_CLIP_AUTOSTART:-$(_dk_read_env CAC_CLIP_AUTOSTART 2>/dev/null || true)}"
  printf '%s\n' "${mode:-auto}"
}

_dk_clip_host_has_desktop() {
  [[ "${CAC_CLIP_ASSUME_HEADLESS:-0}" == "1" ]] && return 1
  local host_os
  host_os="$(_cac_host_os 2>/dev/null || printf 'unknown')"
  case "$host_os" in
    macos) return 0 ;;
    linux) [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]] ;;
    *) return 1 ;;
  esac
}

_dk_clip_pid_is_cac_clip() {
  local pid="$1" cmdline=""
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if command -v ps >/dev/null 2>&1; then
    cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    if [[ -n "$cmdline" && "$cmdline" != *"cac-clip"* ]]; then
      return 1
    fi
  fi
  return 0
}

_dk_clip_read_pid() {
  local pid_file pid=""
  pid_file="$(_dk_clip_pid_file)"
  [[ -f "$pid_file" ]] || return 1
  pid="$(tr -d '[:space:]' < "$pid_file" 2>/dev/null || true)"
  if _dk_clip_pid_is_cac_clip "$pid"; then
    printf '%s\n' "$pid"
    return 0
  fi
  rm -f "$pid_file"
  return 1
}

_dk_clip_prebuilt_path() {
  local art="" clip_src="" candidate=""
  art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 1
  clip_src="$(_dk_clip_source_dir 2>/dev/null || true)"
  for candidate in \
    "${CAC_ROOT:-}/dist/clip/${art}" \
    "${clip_src:+${clip_src}/dist/${art}}"
  do
    if [[ -n "$candidate" && -s "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

_dk_clip_download_release_binary() {
  local bin_path="$1" art="" tmp_bin="" repo="" release_json="" url=""
  art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 1
  declare -F _self_curl_github >/dev/null 2>&1 || return 1
  repo="${CAC_STABLE_REPO:-${CAC_RELEASE_REPO:-ZMK112/cac-docker-claude}}"

  release_json="$(mktemp "${TMPDIR:-/tmp}/cac-clip-rel.XXXXXX")"
  tmp_bin="${bin_path}.dl.$$"
  if ! _self_curl_github "https://api.github.com/repos/${repo}/releases/latest" "$release_json" "application/vnd.github+json" >/dev/null 2>&1; then
    rm -f "$release_json"
    return 1
  fi

  url="$(python3 - "$release_json" "$art" <<'PY' 2>/dev/null || true
import json, sys
path, want = sys.argv[1:3]
data = json.load(open(path, "r", encoding="utf-8"))
for a in data.get("assets") or []:
    if a.get("name") == want:
        print(a.get("url") or a.get("browser_download_url") or "")
        raise SystemExit(0)
PY
)"
  rm -f "$release_json"
  [[ -n "$url" ]] || return 1

  mkdir -p "$(dirname "$bin_path")"
  if _self_curl_github "$url" "$tmp_bin" "application/octet-stream" >/dev/null 2>&1 && [[ -s "$tmp_bin" ]]; then
    chmod 0755 "$tmp_bin"
    mv -f "$tmp_bin" "$bin_path"
    return 0
  fi
  rm -f "$tmp_bin"
  return 1
}

_dk_clip_ensure_binary() {
  local quiet="${1:-0}" bin_path="" prebuilt="" cur_ver="" clip_src="" tmp_bin=""
  bin_path="$(_dk_clip_bin_path)"
  mkdir -p "$(dirname "$bin_path")"

  if prebuilt="$(_dk_clip_prebuilt_path 2>/dev/null)"; then
    if [[ ! -x "$bin_path" ]] || ! cmp -s "$prebuilt" "$bin_path"; then
      tmp_bin="${bin_path}.tmp.$$"
      cp "$prebuilt" "$tmp_bin"
      chmod 0755 "$tmp_bin"
      mv -f "$tmp_bin" "$bin_path"
    fi
    return 0
  fi

  if [[ -x "$bin_path" ]]; then
    cur_ver="$("$bin_path" version --short 2>/dev/null || true)"
    if [[ -n "$cur_ver" && "$cur_ver" == "${CAC_VERSION:-}" ]]; then
      return 0
    fi
  fi

  if clip_src="$(_dk_clip_source_dir 2>/dev/null)" && command -v go >/dev/null 2>&1; then
    [[ "$quiet" != "1" ]] && _info "Building host clipboard helper (\033[1mcac-clip\033[0m)..."
    tmp_bin="${bin_path}.tmp.$$"
    if (
      cd "$clip_src"
      go build -trimpath -ldflags "-s -w -X main.Version=${CAC_VERSION:-dev}" -o "$tmp_bin" .
    ) >/dev/null 2>&1; then
      chmod 0755 "$tmp_bin"
      mv -f "$tmp_bin" "$bin_path"
      return 0
    fi
    rm -f "$tmp_bin"
  fi

  if [[ "${CAC_CLIP_DOWNLOAD:-1}" == "1" ]] && _dk_clip_download_release_binary "$bin_path"; then
    return 0
  fi

  if [[ -x "$bin_path" ]]; then
    return 0
  fi

  [[ "$quiet" != "1" ]] && _err "cac-clip binary is missing; install Go 1.22+ and run 'cac clip build' or download a release binary into ${bin_path}"
  return 1
}

_dk_clip_stop() {
  local quiet=0 pid="" pid_file="" sock_file="" hk_file=""
  [[ "${1:-}" == "--quiet" ]] && quiet=1
  pid_file="$(_dk_clip_pid_file)"
  sock_file="$(_dk_clip_sock_file)"
  hk_file="$(_dk_clip_hotkey_file)"

  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      _dk_clip_pid_is_cac_clip "$pid" || break
      sleep 0.1
    done
    if _dk_clip_pid_is_cac_clip "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$pid_file" "$sock_file" "$hk_file"
    [[ "$quiet" != "1" ]] && _ok "Stopped clipboard sync (pid ${pid})"
    return 0
  fi

  rm -f "$pid_file" "$sock_file" "$hk_file"
  [[ "$quiet" != "1" ]] && _info "Clipboard sync is not running."
  return 0
}

_dk_clip_start() {
  local quiet=0 hotkey="" bin_path="" pid_file="" log_file="" sock_file=""
  local container_name="" runtime_user="" state="" pid=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --quiet) quiet=1; shift ;;
      --hotkey)
        shift
        hotkey="${1:-}"
        [[ -n "$hotkey" ]] || { _err "--hotkey requires a key combination"; return 1; }
        shift
        ;;
      --hotkey=*)
        hotkey="${1#--hotkey=}"
        [[ -n "$hotkey" ]] || { _err "--hotkey requires a key combination"; return 1; }
        shift
        ;;
      *)
        _err "Unknown option for cac clip start: $1"
        return 1
        ;;
    esac
  done

  _dk_init || return 1
  _dk_load_env
  state="$(_dk_container_state)"
  if [[ "$state" != "running" ]]; then
    [[ "$quiet" != "1" ]] && _err "Main container is not running (state: ${state}); start it first with: cac docker start"
    return 1
  fi

  _dk_clip_ensure_binary "$quiet" || return 1
  bin_path="$(_dk_clip_bin_path)"
  pid_file="$(_dk_clip_pid_file)"
  log_file="$(_dk_clip_log_file)"
  sock_file="$(_dk_clip_sock_file)"

  [[ -n "$hotkey" ]] || hotkey="$(_dk_clip_effective_hotkey)"
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  runtime_user="$(_dk_runtime_user_name)"

  _dk_clip_stop --quiet || true
  mkdir -p "$(dirname "$pid_file")"
  : > "$log_file"

  nohup "$bin_path" daemon \
    --docker "$container_name" \
    --docker-user "$runtime_user" \
    --clean-docker-env \
    --hotkey "$hotkey" \
    --socket "$sock_file" \
    >>"$log_file" 2>&1 </dev/null &
  pid=$!

  local ready=0
  for _ in $(seq 1 30); do
    if ! _dk_clip_pid_is_cac_clip "$pid"; then
      ready=0
      break
    fi
    if [[ -S "$sock_file" ]] && grep -q 'connected target=' "$log_file" 2>/dev/null; then
      ready=1
      break
    fi
    sleep 0.1
  done

  if _dk_clip_pid_is_cac_clip "$pid" && [[ "$ready" -eq 1 || -S "$sock_file" ]]; then
    printf '%s\n' "$pid" > "$pid_file"
    printf '%s\n' "$hotkey" > "$(_dk_clip_hotkey_file)"
    if [[ "$quiet" != "1" ]]; then
      _ok "Clipboard sync running (pid ${pid}, hotkey: \033[1m${hotkey}\033[0m, image-only)"
    fi
    return 0
  fi

  if _dk_clip_pid_is_cac_clip "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  rm -f "$pid_file" "$sock_file" "$(_dk_clip_hotkey_file)"
  if [[ "$quiet" != "1" ]]; then
    _err "Clipboard sync failed to stay running."
    [[ -s "$log_file" ]] && tail -n 10 "$log_file" >&2 || true
  fi
  return 1
}

_dk_clip_autostart_if_supported() {
  local desktop_enabled="" mode="" pid="" hotkey="" log_file=""
  desktop_enabled="${CAC_ENABLE_DESKTOP:-$(_dk_read_env CAC_ENABLE_DESKTOP)}"
  desktop_enabled="${desktop_enabled:-1}"
  [[ "$desktop_enabled" == "1" ]] || return 0

  mode="$(_dk_clip_autostart_mode)"
  case "$mode" in
    0|false|False|FALSE|off|OFF|disabled)
      return 0
      ;;
    auto|"")
      _dk_clip_host_has_desktop || return 0
      ;;
    1|true|True|TRUE|on|ON|always)
      ;;
    *)
      _warn "Unknown CAC_CLIP_AUTOSTART value '${mode}'; skipping clipboard autostart"
      return 0
      ;;
  esac

  hotkey="$(_dk_clip_effective_hotkey)"
  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    _ok "Clipboard sync: running (pid ${pid}, hotkey: $(_dk_clip_running_hotkey), image-only)"
    return 0
  fi

  log_file="$(_dk_clip_log_file)"
  if _dk_clip_start --quiet; then
    pid="$(_dk_clip_read_pid 2>/dev/null || true)"
    _ok "Clipboard sync: running (pid ${pid:-?}, hotkey: ${hotkey}, image-only)"
  else
    _warn "Host clipboard hotkey sync skipped/unavailable (see ${log_file} or run: cac clip status)"
  fi
  return 0
}

_dk_clip_remote_command_hint() {
  local ssh_port runtime_user connect_host
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"
  runtime_user="$(_dk_runtime_user_name)"
  connect_host="$(_dk_ssh_connect_host)"
  printf 'cac-clip --ssh %s@%s:%s\n' "$runtime_user" "$connect_host" "$ssh_port"
}

_dk_clip_cmd_status() {
  _dk_init || return 1
  _dk_load_env
  local bin_path pid="" mode hotkey sock_file log_file ssh_enabled desktop_status
  bin_path="$(_dk_clip_bin_path)"
  mode="$(_dk_clip_autostart_mode)"
  hotkey="$(_dk_clip_effective_hotkey)"
  sock_file="$(_dk_clip_sock_file)"
  log_file="$(_dk_clip_log_file)"
  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    hotkey="$(_dk_clip_running_hotkey)"
  fi
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"

  if _dk_clip_host_has_desktop; then
    desktop_status="detected"
  else
    desktop_status="headless (host hotkey skipped)"
  fi

  echo ""
  printf "\033[1mcac docker clip\033[0m\n"
  echo ""
  printf "  Autostart:  %s (host GUI: %s)\n" "$mode" "$desktop_status"
  printf "  Hotkey:     %s (image-only -> container Xvfb)\n" "$hotkey"
  if [[ -x "$bin_path" ]]; then
    printf "  Binary:     %s (%s)\n" "$bin_path" "$("$bin_path" version --short 2>/dev/null || echo installed)"
  else
    printf "  Binary:     \033[33mnot built/installed yet\033[0m (%s)\n" "$bin_path"
  fi
  if [[ -n "$pid" ]]; then
    printf "  Daemon:     \033[32mrunning\033[0m (pid %s, socket: %s)\n" "$pid" "$sock_file"
  else
    printf "  Daemon:     \033[33mstopped\033[0m\n"
  fi
  printf "  Log:        %s\n" "$log_file"
  if [[ "$ssh_enabled" != "0" ]]; then
    printf "  Remote SSH: %s\n" "$(_dk_clip_remote_command_hint)"
  fi
  echo ""
}

_dk_clip_cmd_push() {
  _dk_init || return 1
  _dk_load_env
  _dk_clip_ensure_binary 0 || return 1
  local bin_path sock_file container_name runtime_user has_file_or_stdin=0 arg
  bin_path="$(_dk_clip_bin_path)"
  sock_file="$(_dk_clip_sock_file)"
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  runtime_user="$(_dk_runtime_user_name)"

  for arg in "$@"; do
    case "$arg" in
      --file|--file=*|--stdin) has_file_or_stdin=1 ;;
    esac
  done

  if [[ "$has_file_or_stdin" -eq 0 && -S "$sock_file" ]] && _dk_clip_read_pid >/dev/null 2>&1; then
    "$bin_path" push --socket "$sock_file" "$@"
    return $?
  fi

  "$bin_path" push --docker "$container_name" --docker-user "$runtime_user" --clean-docker-env "$@"
}

_dk_clip_cmd_build() {
  local clip_src="" build_all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) build_all=1; shift ;;
      *) _err "Usage: cac clip build [--all]"; return 1 ;;
    esac
  done
  clip_src="$(_dk_clip_source_dir)" || {
    _err "Cannot find cac-clip/ source tree"
    return 1
  }
  command -v go >/dev/null 2>&1 || {
    _err "Go toolchain is required to build cac-clip"
    return 1
  }
  if [[ "$build_all" -eq 1 ]]; then
    bash "${clip_src}/scripts/build.sh"
  else
    bash "${clip_src}/scripts/build.sh" --host-only
    local art="" bin_path=""
    art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
    bin_path="$(_dk_clip_bin_path)"
    if [[ -n "$art" && -f "${clip_src}/dist/${art}" ]]; then
      mkdir -p "$(dirname "$bin_path")"
      cp "${clip_src}/dist/${art}" "$bin_path"
      chmod 0755 "$bin_path"
      _ok "Installed host binary: ${bin_path}"
    fi
  fi
}

_dk_cmd_clip() {
  local subcmd="${1:-status}"
  shift 2>/dev/null || true

  case "$subcmd" in
    status)
      _dk_clip_cmd_status
      ;;
    start)
      _dk_clip_start "$@"
      ;;
    stop)
      _dk_clip_stop
      ;;
    restart)
      _dk_clip_stop --quiet || true
      _dk_clip_start "$@"
      ;;
    push)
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
Usage: cac clip <subcommand>
       cac docker clip <subcommand>

  status              Show host clipboard daemon, hotkey, and remote SSH client hint
  start [--hotkey k]  Start host hotkey clipboard sync (auto-started on `cac docker start`)
  stop                Stop host hotkey clipboard sync
  restart [--hotkey]  Restart host hotkey clipboard sync
  push [--file p]     Sync current clipboard image (or image file) once to container
  build [--all]       Build host binary (or all Win/Linux/macOS binaries with --all)
  logs                Show ~/.cac/clip.log

Remote machines (Windows / Linux / macOS):
  cac-clip --ssh <user>@<host-ip>:<port>
EOF
      ;;
    *)
      _err "Unknown clip subcommand: $subcmd"
      _info "Use: cac clip help"
      return 1
      ;;
  esac
}
