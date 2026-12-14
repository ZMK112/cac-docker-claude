# ── cac docker cpp — optional C++ development toolchain variant ──────
# shellcheck disable=SC2154  # globals are initialized in cmd_docker_common/runtime

_dk_cpp_enabled() {
  local flag=""
  if [[ -n "${CAC_ENABLE_CPP+x}" ]]; then
    flag="$CAC_ENABLE_CPP"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_ENABLE_CPP; then
    flag="$(_dk_read_env CAC_ENABLE_CPP)"
  else
    flag="0"
  fi
  case "$flag" in
    1|true|True|TRUE|on|ON|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_default_cpp_image_ref() {
  printf '%s\n' "${CAC_CPP_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}"
}

_dk_default_cpp_dind_client_image_ref() {
  printf '%s\n' "${CAC_CPP_DIND_CLIENT_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}"
}

_dk_cpp_image_ref() {
  local raw="${CAC_CPP_IMAGE:-}"
  if [[ -z "$raw" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    raw="$(_dk_read_env CAC_CPP_IMAGE 2>/dev/null || true)"
  fi
  printf '%s\n' "${raw:-$(_dk_default_cpp_image_ref)}"
}

_dk_cpp_dind_client_image_ref() {
  local raw="${CAC_CPP_DIND_CLIENT_IMAGE:-}"
  if [[ -z "$raw" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    raw="$(_dk_read_env CAC_CPP_DIND_CLIENT_IMAGE 2>/dev/null || true)"
  fi
  printf '%s\n' "${raw:-$(_dk_default_cpp_dind_client_image_ref)}"
}

_dk_effective_workstation_image_ref() {
  local cpp_on=0 dind_on=0
  _dk_cpp_enabled && cpp_on=1
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  if [[ "$cpp_on" -eq 1 && "$dind_on" -eq 1 ]]; then
    _dk_cpp_dind_client_image_ref
  elif [[ "$cpp_on" -eq 1 ]]; then
    _dk_cpp_image_ref
  elif [[ "$dind_on" -eq 1 ]]; then
    _dk_dind_client_image_ref
  else
    printf '%s\n' "${_dk_image:-$(_dk_default_image_ref)}"
  fi
}

_dk_cmd_cpp_usage() {
  cat <<'EOF'
Usage: cac docker cpp <subcommand> [options]

Manage the optional C++ development toolchain workstation image.
When disabled (default), the workstation uses the lean base image.
When enabled, the workstation layers the pinned C++ toolchain on top
(composable with both DinD off and DinD on).

Subcommands:
  on [--no-apply]     Enable C++ toolchain image (CAC_ENABLE_CPP=1)
                      Builds/pulls the image and recreates the workstation if running.
  off [--no-apply]    Disable C++ toolchain image (CAC_ENABLE_CPP=0)
                      Returns to the lean workstation image (recreates if running).
  status              Show C++ toolchain status, active image, and verify installed versions
  help                Show this help

Preinstalled C++ toolchain versions (when enabled):
  GCC 13.3.0, binutils 2.42, CMake 4.3.5, Ninja 1.11.1, Make 4.3,
  ccache 4.9.1, Conan 2.32.0, clangd/clang-format/clang-tidy 19.1.1,
  gdb 15.1, perf 6.8.0, Valgrind 3.22.0, hyperfine 1.18.0,
  heaptrack 1.5.0, strace 6.8, nvim 0.12.7, git 2.43.0,
  curl 8.5.0, Python 3.12.3
EOF
}

_dk_cmd_cpp() {
  local subcmd="${1:-status}"
  shift 2>/dev/null || true

  case "$subcmd" in
    help|-h|--help)
      _dk_cmd_cpp_usage
      return 0
      ;;
  esac

  if [[ "$subcmd" == "status" ]]; then
    _dk_init_readonly || return 1
  else
    _dk_init || return 1
  fi
  _dk_load_env

  case "$subcmd" in
    on|enable)
      local no_apply=0 ws_host="" main_state="" net_state="" active_img=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --no-apply)
            no_apply=1
            shift
            ;;
          -h|--help)
            _dk_cmd_cpp_usage
            return 0
            ;;
          *)
            _err "Unknown option for 'cac docker cpp on': $1"
            _dk_cmd_cpp_usage
            return 1
            ;;
        esac
      done

      _dk_write_env CAC_ENABLE_CPP "1" || return 1
      active_img="$(_dk_effective_workstation_image_ref)"

      if [[ "$no_apply" -eq 1 ]]; then
        _ok "Optional C++ development toolchain enabled in ${_dk_env_file} (image: ${active_img})."
        _info "Apply with: \033[1mcac docker create && cac docker restart\033[0m"
        return 0
      fi

      if _dk_should_build_local; then
        _dk_build_runtime_image_locally || return 1
      else
        _dk_prepare_pinned_runtime_image || return 1
      fi

      main_state="$(_dk_container_state)"
      net_state="$(_dk_compose ps --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
      if [[ "$main_state" == "running" || "$net_state" == "running" ]]; then
        ws_host="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)" || return 1
        _info "Applying C++ development workstation image (${active_img})..."
        CAC_WORKSPACE_HOST="$ws_host" _dk_compose up -d --force-recreate "$_dk_service" || return 1
        _dk_wait_runtime_ready || { _err "C++ workstation did not become ready in time"; return 1; }
        _ok "C++ development toolchain enabled and active (${active_img}). Verify with: cac docker cpp status"
      else
        _ok "C++ development toolchain enabled and image ready (${active_img})."
        _info "Start the stack with: \033[1mcac docker start\033[0m"
      fi
      ;;

    off|disable)
      local no_apply=0 ws_host="" main_state="" net_state="" active_img="" target_platform=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --no-apply)
            no_apply=1
            shift
            ;;
          -h|--help)
            _dk_cmd_cpp_usage
            return 0
            ;;
          *)
            _err "Unknown option for 'cac docker cpp off': $1"
            _dk_cmd_cpp_usage
            return 1
            ;;
        esac
      done

      _dk_write_env CAC_ENABLE_CPP "0" || return 1
      active_img="$(_dk_effective_workstation_image_ref)"

      if [[ "$no_apply" -eq 1 ]]; then
        _ok "Optional C++ development toolchain disabled in ${_dk_env_file} (image: ${active_img})."
        _info "Apply with: \033[1mcac docker restart\033[0m"
        return 0
      fi

      main_state="$(_dk_container_state)"
      net_state="$(_dk_compose ps --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
      if [[ "$main_state" == "running" || "$net_state" == "running" ]]; then
        target_platform="$(_dk_docker_platform)" || return 1
        if ! _dk_local_image_matches_platform "$active_img" "$target_platform"; then
          if _dk_should_build_local; then
            _dk_build_runtime_image_locally || return 1
          else
            _dk_prepare_pinned_runtime_image || return 1
          fi
        fi
        ws_host="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)" || return 1
        _info "Returning workstation container to lean image (${active_img})..."
        CAC_WORKSPACE_HOST="$ws_host" _dk_compose up -d --force-recreate "$_dk_service" || return 1
        _dk_wait_runtime_ready || { _err "Workstation did not become ready after disabling C++ toolchain"; return 1; }
        _ok "C++ development toolchain disabled; workstation returned to ${active_img}."
      else
        _ok "C++ development toolchain disabled in ${_dk_env_file} (next start uses ${active_img})."
      fi
      ;;

    status)
      local enabled="disabled" active_img="" cpp_img="" cpp_dind_img="" active_plat="" cpp_plat="" state=""
      local dind_on=0
      _dk_cpp_enabled && enabled="enabled"
      if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
        dind_on=1
      fi
      active_img="$(_dk_effective_workstation_image_ref)"
      cpp_img="$(_dk_cpp_image_ref)"
      cpp_dind_img="$(_dk_cpp_dind_client_image_ref)"
      active_plat="$(_dk_image_platform "$active_img")"
      cpp_plat="$(_dk_image_platform "$cpp_img")"
      state="$(_dk_container_state)"

      echo ""
      printf "\033[1mcac docker cpp status\033[0m\n"
      echo ""
      printf "  Enabled:        %s\n" "$enabled"
      printf "  Active image:   %s (%s)\n" "$active_img" "${active_plat:-not built}"
      printf "  C++ image:      %s (%s)\n" "$cpp_img" "${cpp_plat:-not built}"
      if [[ "$dind_on" -eq 1 ]]; then
        local cpp_dind_plat=""
        cpp_dind_plat="$(_dk_image_platform "$cpp_dind_img")"
        printf "  C++ DinD image: %s (%s)\n" "$cpp_dind_img" "${cpp_dind_plat:-not built}"
      fi
      printf "  Container:      %s (%s)\n" "${CAC_CONTAINER_NAME:-boris-main}" "$state"

      if [[ "$enabled" == "enabled" && "$state" == "running" ]]; then
        echo ""
        if _dk_compose exec -T "$_dk_service" test -x /usr/local/bin/cac-cpp-check 2>/dev/null; then
          _dk_compose exec -T "$_dk_service" /usr/local/bin/cac-cpp-check || return 1
        else
          _warn "Running container does not have /usr/local/bin/cac-cpp-check (it may still be on the lean image)."
          _info "Apply the C++ image with: \033[1mcac docker cpp on\033[0m"
        fi
      fi
      echo ""
      ;;

    *)
      _err "Unknown cpp subcommand: $subcmd"
      _dk_cmd_cpp_usage
      return 1
      ;;
  esac
}
