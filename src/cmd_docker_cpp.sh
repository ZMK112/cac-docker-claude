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
  local reg="" tag=""
  if declare -F _dk_effective_image_registry >/dev/null 2>&1; then
    reg="$(_dk_effective_image_registry)"
    tag="$(_dk_effective_image_tag)"
  else
    reg="${CAC_IMAGE_REGISTRY:-ghcr.io/zmk112}"
    reg="${reg%/}"
    tag="${CAC_DOCKER_IMAGE_TAG}"
  fi
  if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
    printf '%s/cac-docker-claude-cpp:%s\n' "$reg" "$tag"
  else
    printf '%s:%s\n' "${CAC_CPP_IMAGE_REPO}" "$tag"
  fi
}

_dk_cpp_image_ref() {
  if declare -F _dk_resolved_cpp_image_ref >/dev/null 2>&1; then
    _dk_resolved_cpp_image_ref
    return $?
  fi
  local raw="${CAC_CPP_IMAGE:-}"
  if [[ -z "$raw" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    raw="$(_dk_read_env CAC_CPP_IMAGE 2>/dev/null || true)"
  fi
  printf '%s\n' "${raw:-$(_dk_default_cpp_image_ref)}"
}

_dk_effective_workstation_image_ref() {
  if _dk_cpp_enabled; then
    _dk_cpp_image_ref
  elif declare -F _dk_resolved_base_image_ref >/dev/null 2>&1; then
    _dk_resolved_base_image_ref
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

Preinstalled C++ toolchain versions (21 pinned tools when enabled):
  GCC 13.3.0, G++ 13.3.0, binutils 2.42, CMake 4.3.5, Ninja 1.11.1, Make 4.3,
  ccache 4.9.1, Conan 2.32.0, clangd/clang-format/clang-tidy 19.1.1,
  gdb 15.1, perf 6.8.x, Valgrind 3.22.0, hyperfine 1.18.0,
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

      active_img="$(CAC_ENABLE_CPP=1 _dk_effective_workstation_image_ref)"

      if [[ "$no_apply" -eq 1 ]]; then
        _dk_write_env CAC_ENABLE_CPP "1" || return 1
        _ok "Optional C++ development toolchain enabled in ${_dk_env_file} (image: ${active_img})."
        _info "Apply with: \033[1mcac docker create && cac docker restart\033[0m"
        return 0
      fi

      # Build or pull the C++ image BEFORE persisting CAC_ENABLE_CPP=1 so a failed
      # download/build or Ctrl-C never leaves .env half-enabled.
      if _dk_should_build_local; then
        CAC_ENABLE_CPP=1 _dk_build_runtime_image_locally || return 1
      else
        CAC_ENABLE_CPP=1 _dk_prepare_pinned_runtime_image || return 1
      fi

      _dk_write_env CAC_ENABLE_CPP "1" || return 1

      main_state="$(_dk_container_state)"
      net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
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

      active_img="$(CAC_ENABLE_CPP=0 _dk_effective_workstation_image_ref)"

      if [[ "$no_apply" -eq 1 ]]; then
        _dk_write_env CAC_ENABLE_CPP "0" || return 1
        _ok "Optional C++ development toolchain disabled in ${_dk_env_file} (image: ${active_img})."
        _info "Apply with: \033[1mcac docker restart\033[0m"
        return 0
      fi

      main_state="$(_dk_container_state)"
      net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
      if [[ "$main_state" == "running" || "$net_state" == "running" ]]; then
        target_platform="$(_dk_docker_platform)" || return 1
        # Prepare lean base image BEFORE mutating .env so a failed pull/build or Ctrl-C
        # never leaves CAC_ENABLE_CPP=0 while the running container stays on C++.
        if ! _dk_local_image_matches_platform "$active_img" "$target_platform"; then
          if _dk_should_build_local; then
            _dk_suppress_cpp_compose=1 CAC_ENABLE_CPP=0 _dk_build_runtime_image_locally || return 1
          else
            _dk_suppress_cpp_compose=1 CAC_ENABLE_CPP=0 _dk_prepare_pinned_runtime_image || return 1
          fi
        fi
        _dk_write_env CAC_ENABLE_CPP "0" || return 1
        ws_host="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)" || return 1
        _info "Returning workstation container to lean image (${active_img})..."
        CAC_WORKSPACE_HOST="$ws_host" _dk_compose up -d --force-recreate "$_dk_service" || return 1
        _dk_wait_runtime_ready || { _err "Workstation did not become ready after disabling C++ toolchain"; return 1; }
        _ok "C++ development toolchain disabled; workstation returned to ${active_img}."
      else
        _dk_write_env CAC_ENABLE_CPP "0" || return 1
        _ok "C++ development toolchain disabled in ${_dk_env_file} (next start uses ${active_img})."
      fi
      ;;

    status)
      local enabled="disabled" active_img="" cpp_img="" active_plat="" cpp_plat="" state=""
      _dk_cpp_enabled && enabled="enabled"
      active_img="$(_dk_effective_workstation_image_ref)"
      cpp_img="$(_dk_cpp_image_ref)"
      active_plat="$(_dk_image_platform "$active_img")"
      cpp_plat="$(_dk_image_platform "$cpp_img")"
      state="$(_dk_container_state)"

      echo ""
      printf "\033[1mcac docker cpp status\033[0m\n"
      echo ""
      printf "  Enabled:        %s\n" "$enabled"
      printf "  Active image:   %s (%s)\n" "$active_img" "${active_plat:-not built}"
      printf "  C++ image:      %s (%s)\n" "$cpp_img" "${cpp_plat:-not built}"
      printf "  Container:      %s (%s)\n" "${CAC_CONTAINER_NAME:-boris-main}" "$state"

      if [[ "$enabled" == "enabled" && "$state" == "running" ]]; then
        local runtime_user=""
        runtime_user="$(_dk_runtime_user_name)"
        echo ""
        if _dk_compose exec -T -u "$runtime_user" "$_dk_service" test -x /usr/local/bin/cac-cpp-check 2>/dev/null; then
          _dk_compose exec -T -u "$runtime_user" "$_dk_service" /usr/local/bin/cac-cpp-check || return 1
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
