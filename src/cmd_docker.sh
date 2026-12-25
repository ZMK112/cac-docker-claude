# ── cac docker — command dispatcher ────────────────────────────
# shellcheck disable=SC2154  # globals are defined in sibling src/cmd_docker_*.sh modules
_dk_cmd_docker_dir="${BASH_SOURCE[0]%/*}"
for _dk_cmd_sub in   "cmd_docker_setup.sh:_dk_cmd_setup"   "cmd_docker_lifecycle.sh:_dk_cmd_start"   "cmd_docker_net.sh:_dk_cmd_net"   "cmd_docker_diag.sh:_dk_cmd_status"
do
  _dk_sub_file="${_dk_cmd_sub%%:*}"
  _dk_sub_fn="${_dk_cmd_sub#*:}"
  if ! declare -F "$_dk_sub_fn" >/dev/null 2>&1 && [[ -f "${_dk_cmd_docker_dir}/${_dk_sub_file}" ]]; then
    # shellcheck disable=SC1090
    source "${_dk_cmd_docker_dir}/${_dk_sub_file}"
  fi
done
unset _dk_cmd_docker_dir _dk_cmd_sub _dk_sub_file _dk_sub_fn

_dk_reject_extra_args() {
  local sub="$1"
  shift
  [[ "$#" -eq 0 ]] && return 0
  case "$1" in
    -h|--help)
      printf 'Usage: cac docker %s\n' "$sub"
      printf 'Run "cac docker help" for full documentation.\n'
      return 2
      ;;
    *)
      _err "Unknown option for 'cac docker ${sub}': $1"
      _info "Use: cac docker help"
      return 1
      ;;
  esac
}

cmd_docker() {
  local subcmd="${1:-}"
  shift 2>/dev/null || true

  case "$subcmd" in
    setup|create|start|stop|enter|status|ssh-password)
      local _arg_rc=0
      _dk_reject_extra_args "$subcmd" "$@" || _arg_rc=$?
      [[ "$_arg_rc" -eq 2 ]] && return 0
      [[ "$_arg_rc" -ne 0 ]] && return "$_arg_rc"
      case "$subcmd" in
        setup)        _dk_cmd_setup ;;
        create)       _dk_cmd_create ;;
        start)        _dk_cmd_start ;;
        stop)         _dk_cmd_stop ;;
        enter)        _dk_cmd_enter ;;
        status)       _dk_cmd_status ;;
        ssh-password) _dk_cmd_ssh_password ;;
      esac
      ;;
    rebuild)  _dk_cmd_rebuild "$@" ;;
    restart)  _dk_cmd_restart "$@" ;;
    net|network) _dk_cmd_net "$@" ;;
    dind)     _dk_cmd_dind "$@" ;;
    cpp)      _dk_cmd_cpp "$@" ;;
    root)     _dk_cmd_root "$@" ;;
    mount)    _dk_cmd_mount "$@" ;;
    direct)   _dk_cmd_direct "$@" ;;
    clip)     _dk_cmd_clip "$@" ;;
    stats)    _dk_cmd_stats "$@" ;;
    disk)
      case "$*" in
        "") _dk_host_docker system df ;;
        -h|--help) echo "Usage: cac docker disk (Docker host totals)" ;;
        *) _err "Usage: cac docker disk"; return 1 ;;
      esac
      ;;
    clean)    _dk_cmd_clean "$@" ;;
    check)    _dk_cmd_check "$@" ;;
    port)     _dk_cmd_port "$@" ;;
    logs)     _dk_cmd_logs "$@" ;;
    update)   _dk_cmd_update "$@" ;;
    migrate)  _dk_cmd_migrate "$@" ;;
    destroy)  _dk_cmd_destroy "$@" ;;
    ""|help|-h|--help)
      cat <<'EOF'
Usage: cac docker <subcommand>

  setup      Configure proxy, SSH, shell, and data directory (interactive)
  create     Build or pull the image
  rebuild    Force rebuild, recreate if needed, then offer old-image cleanup
  start      Start the container; no-op if already running
  stop       Stop the container
  restart    Restart and remount the current directory as /workspace (or 'restart net' for gateway only)
  net        Hot-restart, switch proxy, inspect, or view logs for the network gateway only
  dind       Manage optional isolated Docker-in-Docker sidecar (on/off/status/logs/prune)
  cpp        Manage optional C++ development toolchain workstation image (on/off/status)
  enter      Shell into the container
  root       Run an admin shell or command as root inside the container (from host)
  ssh-password Print the configured SSH password from host .env
  clip       Manage host/remote image & file clipboard sync (hotkey -> container)
  mount      Manage extra host-directory mounts
  direct     Manage domain keywords that use direct DNS and direct route
  check      Diagnostics (network + identity)
  port       Forward a localhost port to the container
  status     Show current status
  stats      Show CAC container resource use (--watch, --alerts)
  disk       Show Docker host disk usage
  clean      Preview old CAC images or shared --cache (requires --apply to delete)
  logs       Follow container logs
  update     Update from GitHub Release or internal Gitea (--lan) with rollback
  migrate    Migrate legacy/older config, layout, secrets, and containers to the current architecture
  destroy    Remove containers/networks/local images (preserves DinD data volumes unless --purge-dind-data)
EOF
      ;;
    *)
      _err "Unknown docker subcommand: $subcmd"
      _info "Use: cac docker help"
      return 1 ;;
  esac
}
