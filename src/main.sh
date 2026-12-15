# ── entry: Docker-only command dispatcher ──────────────────────────────

cac_main() {
  [[ $# -eq 0 ]] && { cmd_help; return 0; }

  case "$1" in
    docker)         cmd_docker "${@:2}" ;;
    clip)           cmd_docker clip "${@:2}" ;;
    update)         cmd_docker update "${@:2}" ;;
    migrate)        cmd_docker migrate "${@:2}" ;;
    -v|--version)   cmd_version         ;;
    help|--help|-h) cmd_help            ;;
    *)              printf '%s unknown command: cac %s\n  use: cac docker help\n' "$(_red "error:")" "$1" >&2; exit 1 ;;
  esac
}
