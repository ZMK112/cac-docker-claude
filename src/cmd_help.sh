# ── cmd: help ──────────────────────────────────────────────────

cmd_help() {
    echo
    echo "  $(_bold "cac-docker-claude") $(_dim "$CAC_VERSION") — Docker Claude Code runtime & SSH clipboard client"
    echo

    echo "  $(_bold "Docker Host")"
    echo "    $(_green "cac docker setup")        Configure proxy and Docker network"
    echo "    $(_green "cac docker create")       Build local runtime images"
    echo "    $(_green "cac docker start")        Start the protected container"
    echo "    $(_green "cac docker net restart")  Hot-restart only the network gateway"
    echo "    $(_green "cac docker enter")        Open a shell in the container"
    echo "    $(_green "cac docker root")         Run root shell/command from host (for apt/admin)"
    echo "    $(_green "cac docker check")        Validate network and identity"
    echo "    $(_green "cac docker stats")        Monitor CPU, memory and I/O (--watch, --alerts)"
    echo "    $(_green "cac docker disk")         Inspect Docker disk usage (clean previews old images)"
    echo "    $(_green "cac docker help")         Show all Docker commands"
    echo

    echo "  $(_bold "Clipboard Sync") $(_dim "(Local Docker host or Remote macOS/Linux SSH client — no Docker required)")"
    echo "    $(_green "cac clip start --ssh <u@host:port>")  Remember remote SSH target & start hotkey sync"
    echo "    $(_green "cac clip push [--ssh <u@host:port>]") Push current clipboard image/files once via CLI"
    echo "    $(_green "cac clip connect <u@host:port>")      Verify and save remote SSH target"
    echo "    $(_green "cac clip [status|stop|check|help]")   Inspect or control clipboard sync"
    echo

    echo "  $(_bold "Update & Migrate")"
    echo "    $(_green "cac update [--lan]")      Update cac & cac-clip from GitHub Release or Gitea (--lan)"
    echo "    $(_green "cac migrate [--dry-run]") Migrate older cac/claude-docker config, layout, and containers"
    echo
}
