# ── cac docker dind — isolated Docker-in-Docker sidecar management ──
# shellcheck disable=SC2154  # globals are initialized in cmd_docker_common/runtime

_dk_dind_enabled() {
  local flag=""
  if [[ -n "${CAC_ENABLE_DIND+x}" ]]; then
    flag="$CAC_ENABLE_DIND"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_ENABLE_DIND; then
    flag="$(_dk_read_env CAC_ENABLE_DIND)"
  else
    flag="1"
  fi
  [[ -z "$flag" ]] && flag="1"
  [[ "$flag" == "1" || "$flag" == "true" ]]
}

_dk_dind_mode() {
  local mode="" host_os=""
  if [[ -n "${CAC_DIND_MODE+x}" && -n "${CAC_DIND_MODE}" ]]; then
    mode="$CAC_DIND_MODE"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_DIND_MODE; then
    mode="$(_dk_read_env CAC_DIND_MODE)"
  fi
  if [[ -z "$mode" ]]; then
    host_os="$(_cac_host_os 2>/dev/null || echo macos)"
    if [[ "$host_os" == "linux" ]]; then
      mode="rootless"
    else
      mode="privileged"
    fi
  fi
  case "$mode" in
    privileged|rootless) printf '%s\n' "$mode" ;;
    *)
      _err "Invalid CAC_DIND_MODE '${mode}' (supported: privileged, rootless)"
      return 1
      ;;
  esac
}

_dk_dind_workspace_mode() {
  local ro=""
  if [[ -n "${CAC_DIND_WORKSPACE_RO+x}" ]]; then
    ro="$CAC_DIND_WORKSPACE_RO"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_DIND_WORKSPACE_RO; then
    ro="$(_dk_read_env CAC_DIND_WORKSPACE_RO)"
  fi
  if [[ "$ro" == "1" || "$ro" == "true" ]]; then
    printf 'ro\n'
  else
    printf 'rw\n'
  fi
}

_dk_dind_container_name() {
  local name=""
  if [[ -n "${CAC_DIND_CONTAINER_NAME+x}" && -n "${CAC_DIND_CONTAINER_NAME}" ]]; then
    name="$CAC_DIND_CONTAINER_NAME"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_DIND_CONTAINER_NAME; then
    name="$(_dk_read_env CAC_DIND_CONTAINER_NAME)"
  fi
  printf '%s\n' "${name:-boris-dind}"
}

_dk_default_dind_image_ref() {
  local mode="${1:-}" reg="" tag=""
  [[ -n "$mode" ]] || mode="$(_dk_dind_mode)" || return 1
  if declare -F _dk_effective_image_registry >/dev/null 2>&1; then
    reg="$(_dk_effective_image_registry)"
    tag="$(_dk_effective_image_tag)"
  else
    reg="${CAC_IMAGE_REGISTRY:-ghcr.io/zmk112}"
    reg="${reg%/}"
    tag="${CAC_DOCKER_IMAGE_TAG}"
  fi
  if [[ "$mode" == "rootless" ]]; then
    if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
      printf '%s/cac-docker-claude-dind-rootless:%s\n' "$reg" "$tag"
    else
      printf '%s:%s\n' "${CAC_DIND_ROOTLESS_IMAGE_REPO}" "$tag"
    fi
  else
    if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
      printf '%s/cac-docker-claude-dind:%s\n' "$reg" "$tag"
    else
      printf '%s:%s\n' "${CAC_DIND_IMAGE_REPO}" "$tag"
    fi
  fi
}

_dk_dind_image_ref() {
  local mode="" env_key="" raw=""
  mode="$(_dk_dind_mode)" || return 1
  if declare -F _dk_resolved_dind_image_ref >/dev/null 2>&1; then
    _dk_resolved_dind_image_ref "$mode"
    return $?
  fi
  if [[ "$mode" == "rootless" ]]; then
    env_key="CAC_DIND_ROOTLESS_IMAGE"
    raw="${CAC_DIND_ROOTLESS_IMAGE:-}"
  else
    env_key="CAC_DIND_IMAGE"
    raw="${CAC_DIND_IMAGE:-}"
  fi
  if [[ -z "$raw" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    raw="$(_dk_read_env "$env_key" 2>/dev/null || true)"
  fi
  printf '%s\n' "${raw:-$(_dk_default_dind_image_ref "$mode")}"
}

_dk_dind_allow_linux_privileged() {
  local allow=""
  if [[ -n "${CAC_DIND_ALLOW_LINUX_PRIVILEGED+x}" ]]; then
    allow="$CAC_DIND_ALLOW_LINUX_PRIVILEGED"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_DIND_ALLOW_LINUX_PRIVILEGED; then
    allow="$(_dk_read_env CAC_DIND_ALLOW_LINUX_PRIVILEGED)"
  fi
  [[ "$allow" == "1" || "$allow" == "true" ]]
}

_dk_linux_apparmor_userns_restricted() {
  local host_os="" sysctl_path="" val=""
  host_os="$(_cac_host_os 2>/dev/null || echo macos)"
  [[ "$host_os" == "linux" ]] || return 1
  sysctl_path="${CAC_APPARMOR_USERNS_SYSCTL_PATH:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"
  [[ -r "$sysctl_path" ]] || return 1
  val="$(tr -d '[:space:]' < "$sysctl_path" 2>/dev/null || true)"
  [[ "$val" == "1" ]]
}

_dk_linux_apparmor_userns_apply_sysctl() {
  local conf_path="${CAC_APPARMOR_USERNS_CONF_PATH:-/etc/sysctl.d/99-cac-userns.conf}"
  if [[ "$(id -u)" -eq 0 ]]; then
    printf 'kernel.apparmor_restrict_unprivileged_userns = 0\n' > "$conf_path" || return 1
    sysctl -p "$conf_path" >/dev/null 2>&1 || sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 >/dev/null 2>&1 || return 1
  else
    command -v sudo >/dev/null 2>&1 || return 1
    printf 'kernel.apparmor_restrict_unprivileged_userns = 0\n' | sudo tee "$conf_path" >/dev/null || return 1
    sudo sysctl -p "$conf_path" >/dev/null 2>&1 || sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 >/dev/null 2>&1 || return 1
  fi
  ! _dk_linux_apparmor_userns_restricted
}

_dk_dind_preflight_rootless_host() {
  local mode="${1:-}" conf_path="${CAC_APPARMOR_USERNS_CONF_PATH:-/etc/sysctl.d/99-cac-userns.conf}"
  [[ "${CAC_SKIP_USERNS_PREFLIGHT:-0}" == "1" ]] && return 0
  [[ -n "$mode" ]] || mode="$(_dk_dind_mode)" || return 1
  [[ "$mode" == "rootless" ]] || return 0
  _dk_linux_apparmor_userns_restricted || return 0

  _err "Host Linux kernel restricts unprivileged user namespaces (kernel.apparmor_restrict_unprivileged_userns = 1, Ubuntu 24.04+ default)."
  _info "This blocks rootless DinD (rootlesskit fails with 'operation not permitted') and in-container agy auto mode."
  _info "Recommended fix (persists across reboots):"
  _info "  \033[1mecho 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee ${conf_path}\033[0m"
  _info "  \033[1msudo sysctl -p ${conf_path}\033[0m"
  _info "Or keep host sysctl unchanged and switch DinD mode:"
  _info "  \033[1mcac docker dind on --mode privileged --allow-linux-privileged\033[0m   (or: \033[1mcac docker dind off\033[0m)"

  if [[ "${CAC_NONINTERACTIVE:-0}" != "1" && -t 0 && -t 1 ]] && declare -F _dk_prompt_yes_no >/dev/null 2>&1; then
    if [[ "$(id -u)" -eq 0 ]] || command -v sudo >/dev/null 2>&1; then
      if _dk_prompt_yes_no "Configure ${conf_path} (kernel.apparmor_restrict_unprivileged_userns = 0) now and continue?" "N"; then
        if _dk_linux_apparmor_userns_apply_sysctl; then
          _ok "Enabled unprivileged user namespaces via ${conf_path}"
          return 0
        fi
        _err "Failed to apply ${conf_path} (or kernel.apparmor_restrict_unprivileged_userns is still 1)."
      fi
    fi
  fi
  return 1
}

_dk_dind_assert_mode_allowed() {
  local mode="${1:-}" host_os=""
  [[ -n "$mode" ]] || mode="$(_dk_dind_mode)" || return 1
  host_os="$(_cac_host_os)" || return 1
  if [[ "$mode" == "privileged" && "$host_os" == "linux" ]]; then
    if ! _dk_dind_allow_linux_privileged; then
      _err "Refusing privileged DinD by default on native Linux hosts (shares host Linux kernel)."
      _info "Recommended (non-privileged): \033[1mcac docker dind on --mode rootless\033[0m"
      _info "Explicit opt-in (trusted single-user Linux host): \033[1mcac docker dind on --allow-linux-privileged\033[0m"
      return 1
    fi
  fi
  return 0
}

_dk_dind_warn_sensitive_workspace() {
  local workspace_host="${1:-}" rel="" found=()
  [[ -n "$workspace_host" && -d "$workspace_host" ]] || return 0
  for rel in ".secrets" "docker/.secrets" ".ssh" ".aws" ".gnupg"; do
    if [[ -e "${workspace_host}/${rel}" ]]; then
      found+=("$rel")
    fi
  done
  if [[ "${#found[@]}" -gt 0 ]]; then
    _warn "Workspace mounted into DinD contains sensitive subpath(s): ${found[*]}"
    _info "Consider moving secrets outside /workspace or enabling read-only DinD mount: \033[1mcac docker dind on --ro\033[0m"
  fi
}

_dk_dind_compose_with_files() {
  local force_mode="${1:-}"
  shift
  # shellcheck disable=SC2034
  _dk_force_dind_compose=1 _dk_force_dind_mode="$force_mode" _dk_compose "$@"
}

_dk_dind_state() {
  local dind_name state
  dind_name="$(_dk_dind_container_name)"
  state="$(_dk_host_docker inspect -f '{{.State.Status}}' "$dind_name" 2>/dev/null || true)"
  printf '%s\n' "${state:-not created}"
}

_dk_dind_health() {
  local dind_name health
  dind_name="$(_dk_dind_container_name)"
  health="$(_dk_host_docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$dind_name" 2>/dev/null || true)"
  printf '%s\n' "$health"
}

_dk_dind_host_inspect_check() {
  local dind_name main_name="" mode ws_mode dind_json main_json
  dind_name="$(_dk_dind_container_name)"
  main_name="${CAC_CONTAINER_NAME:-}"
  if [[ -z "$main_name" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    main_name="$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)"
  fi
  main_name="${main_name:-boris-main}"
  mode="$(_dk_dind_mode)" || return 1
  ws_mode="$(_dk_dind_workspace_mode)"

  printf "\033[1mIsolated DinD Sidecar (Host Audit)\033[0m\n"
  dind_json="$(_dk_host_docker inspect "$dind_name" 2>/dev/null)" || dind_json=""
  if [[ -z "$dind_json" || "$dind_json" == "[]" ]]; then
    _err "DinD container '${dind_name}' is not created (run: cac docker start)"
    return 1
  fi
  main_json="$(_dk_host_docker inspect "$main_name" 2>/dev/null)" || main_json=""

  local py_rc=0
  python3 - "$mode" "$ws_mode" 3<<<"$dind_json" 4<<<"$main_json" <<'PY' || py_rc=$?
import json, os, sys

def load_first(raw: str):
    if not raw.strip():
        return None
    try:
        parsed = json.loads(raw)
    except Exception:
        return None
    if isinstance(parsed, list) and parsed and isinstance(parsed[0], dict):
        return parsed[0]
    return None

expected_mode, expected_ws_mode = sys.argv[1:3]
with os.fdopen(3, "r", encoding="utf-8") as fh:
    dind_raw = fh.read()
with os.fdopen(4, "r", encoding="utf-8") as fh:
    main_raw = fh.read()
dind = load_first(dind_raw)
if dind is None:
    print("FAIL:dind container inspect returned empty result")
    raise SystemExit(1)
main = load_first(main_raw)

errors = []
state = (dind.get("State") or {}).get("Status") or "unknown"
health = ((dind.get("State") or {}).get("Health") or {}).get("Status") or ""
if state != "running":
    errors.append(f"dind state is '{state}' (expected running)")
if health == "unhealthy":
    errors.append("dind container health status is 'unhealthy'")

host_cfg = dind.get("HostConfig") or {}
priv = bool(host_cfg.get("Privileged"))
if expected_mode == "rootless" and priv:
    errors.append("dind mode is rootless, but container is running privileged=true")

port_bindings = host_cfg.get("PortBindings") or {}
if port_bindings:
    errors.append(f"dind exposes unexpected host port bindings: {sorted(port_bindings.keys())}")

nets = sorted((dind.get("NetworkSettings") or {}).get("Networks", {}).keys())
if not nets or not all("cac_dind_lan" in n for n in nets):
    errors.append(f"dind attached to unexpected networks: {nets} (expected only cac_dind_lan)")

for m in dind.get("Mounts") or []:
    dst = m.get("Destination") or ""
    src = m.get("Source") or ""
    mtype = m.get("Type") or ""
    if "docker.sock" in src or "docker.sock" in dst:
        errors.append(f"unexpected docker.sock mount in dind: {src} -> {dst}")
    if mtype == "bind":
        if dst != "/workspace":
            errors.append(f"unexpected host bind mount in dind: {src} -> {dst}")
        else:
            is_rw = bool(m.get("RW", True))
            actual_mode = "rw" if is_rw else "ro"
            if actual_mode != expected_ws_mode:
                errors.append(f"dind /workspace mount is {actual_mode} (expected {expected_ws_mode})")

if main is None:
    errors.append("main container inspect returned empty result")
else:
    for m in main.get("Mounts") or []:
        dst = m.get("Destination") or ""
        src = m.get("Source") or ""
        mtype = m.get("Type") or ""
        if dst in {"/var/run/docker.sock", "/run/docker.sock"} or src.endswith("/docker.sock"):
            errors.append(f"host docker.sock mounted into workstation: {src} -> {dst}")
        elif mtype == "bind" and src.rstrip("/") in {"/var/run", "/run"}:
            errors.append(f"host runtime socket dir mounted into workstation: {src} -> {dst}")

if errors:
    for err in errors:
        print(f"FAIL:{err}")
    raise SystemExit(1)

summary = f"dind running ({health or state}, mode={expected_mode}, nets={','.join(nets)}, /workspace={expected_ws_mode}, no host docker.sock)"
print(f"OK:{summary}")
PY
  return "$py_rc"
}

_dk_dind_run_host_inspect_check() {
  local out="" line="" rc=0
  out="$(_dk_dind_host_inspect_check 2>&1)" || rc=$?
  while IFS= read -r line; do
    case "$line" in
      OK:*)   _ok "${line#OK:}" ;;
      FAIL:*) _err "${line#FAIL:}" ;;
      *)      printf '%s\n' "$line" ;;
    esac
  done <<<"$out"
  echo ""
  return "$rc"
}

_dk_cmd_dind_usage() {
  cat <<'EOF'
Usage: cac docker dind <subcommand> [options]

  on [--mode privileged|rootless] [--ro|--rw] [--allow-linux-privileged]
                                Enable isolated DinD sidecar (enabled by default: privileged on macOS,
                                rootless on native Linux; privileged on Linux requires --allow-linux-privileged)
  off [--purge-data]            Disable DinD sidecar, remove socket/DOCKER_HOST (read-only Docker CLI remains in base image)
  status                        Show DinD status, mode, socket/cache volumes, and container health
  logs                          Follow isolated DinD daemon logs
  prune [--all]                 Prune unused containers/images/cache inside isolated DinD only
EOF
}

_dk_dind_volume_is_not_found() {
  local msg=""
  msg="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  case "$msg" in
    *"no such volume"*|*"not found"*) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_dind_list_existing_data_volumes() {
  local proj_name="$1" vol="" inspect_err=""
  [[ -n "$proj_name" ]] || return 0
  for vol in "${proj_name}_cac_dind_data" "${proj_name}_cac_dind_rootless_data" "${proj_name}_cac_dind_rootless_meta"; do
    if inspect_err="$(_dk_host_docker volume inspect "$vol" 2>&1 >/dev/null)"; then
      printf '%s\n' "$vol"
    elif ! _dk_dind_volume_is_not_found "$inspect_err"; then
      _err "Failed to inspect DinD data volume ${vol}: ${inspect_err:-unknown error}"
      return 1
    fi
  done
}

_dk_dind_purge_data_volumes() {
  local proj_name="$1"
  shift
  local vol="" inspect_err="" rm_err=""
  local -a targets=() purged=() absent=() failed=()
  if [[ "$#" -gt 0 ]]; then
    targets=("$@")
  else
    [[ -n "$proj_name" ]] || return 0
    targets=("${proj_name}_cac_dind_data" "${proj_name}_cac_dind_rootless_data" "${proj_name}_cac_dind_rootless_meta")
  fi

  for vol in "${targets[@]}"; do
    [[ -n "$vol" ]] || continue
    if inspect_err="$(_dk_host_docker volume inspect "$vol" 2>&1 >/dev/null)"; then
      if rm_err="$(_dk_host_docker volume rm "$vol" 2>&1)"; then
        purged+=("$vol")
      else
        failed+=("$vol")
        _err "Failed to remove DinD data volume ${vol}: ${rm_err:-unknown error}"
      fi
    elif _dk_dind_volume_is_not_found "$inspect_err"; then
      absent+=("$vol")
    else
      failed+=("$vol")
      _err "Failed to inspect DinD data volume ${vol}: ${inspect_err:-unknown error}"
    fi
  done

  if [[ "${#purged[@]}" -gt 0 ]]; then
    _ok "Purged DinD data volume(s): ${purged[*]}"
  fi
  if [[ "${#absent[@]}" -gt 0 && "${#purged[@]}" -eq 0 && "${#failed[@]}" -eq 0 ]]; then
    _info "No DinD data volumes present (already clean): ${absent[*]}"
  fi
  if [[ "${#failed[@]}" -gt 0 ]]; then
    _err "Failed to purge ${#failed[@]} DinD data volume(s): ${failed[*]}"
    return 1
  fi
  return 0
}

_dk_cmd_dind() {
  local subcmd="${1:-status}"
  shift 2>/dev/null || true

  case "$subcmd" in
    help|-h|--help)
      _dk_cmd_dind_usage
      return 0
      ;;
    status|logs)
      _dk_init_readonly || return 1
      _dk_load_env
      ;;
    *)
      _dk_init || return 1
      _dk_load_env
      ;;
  esac

  case "$subcmd" in
    on|enable)
      local mode="" ws_ro="" allow_linux_priv=0 main_state="" net_state="" ws_host=""
      mode="$(_dk_dind_mode)" || return 1
      if [[ "$(_dk_dind_workspace_mode)" == "ro" ]]; then
        ws_ro="1"
      else
        ws_ro="0"
      fi
      _dk_dind_allow_linux_privileged && allow_linux_priv=1

      while [[ $# -gt 0 ]]; do
        case "$1" in
          --mode)
            mode="${2:-}"
            [[ -n "$mode" ]] || { _err "--mode requires privileged or rootless"; return 1; }
            shift 2
            ;;
          --mode=*)
            mode="${1#--mode=}"
            shift
            ;;
          --ro|--read-only)
            ws_ro="1"
            shift
            ;;
          --rw)
            ws_ro="0"
            shift
            ;;
          --allow-linux-privileged)
            allow_linux_priv=1
            shift
            ;;
          -h|--help)
            _dk_cmd_dind_usage
            return 0
            ;;
          *)
            _err "Unknown option for 'cac docker dind on': $1"
            _dk_cmd_dind_usage
            return 1
            ;;
        esac
      done

      case "$mode" in
        privileged|rootless) ;;
        *)
          _err "Invalid DinD mode '${mode}' (supported: privileged, rootless)"
          return 1
          ;;
      esac

      CAC_DIND_ALLOW_LINUX_PRIVILEGED="$allow_linux_priv" _dk_dind_assert_mode_allowed "$mode" || return 1
      _dk_dind_preflight_rootless_host "$mode" || return 1

      if [[ "$(_cac_host_os)" == "macos" && "$mode" == "privileged" ]]; then
        _info "Using DinD mode \033[1mprivileged\033[0m (isolated inside Docker's Linux VM on macOS; shares VM kernel, zero host docker.sock)."
      fi

      local prev_mode=""
      if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && _dk_has_env CAC_DIND_MODE; then
        prev_mode="$(_dk_read_env CAC_DIND_MODE)"
      else
        prev_mode="$(CAC_DIND_MODE="" _dk_dind_mode 2>/dev/null || echo "privileged")"
      fi

      ws_host="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)"
      _dk_dind_warn_sensitive_workspace "$ws_host"

      # Build or pull DinD image BEFORE mutating .env or tearing down the previous
      # DinD container so a failed pull/build never leaves .env broken.
      if _dk_should_build_local; then
        CAC_ENABLE_DIND=1 CAC_DIND_MODE="$mode" _dk_build_runtime_image_locally || return 1
      else
        CAC_ENABLE_DIND=1 CAC_DIND_MODE="$mode" _dk_prepare_pinned_runtime_image || return 1
      fi

      if _dk_dind_enabled && [[ "$prev_mode" != "$mode" ]]; then
        _info "Switching DinD mode from ${prev_mode} to ${mode}; removing previous DinD container..."
        _dk_dind_compose_with_files "$prev_mode" stop dind >/dev/null 2>&1 || true
        _dk_dind_compose_with_files "$prev_mode" rm -f dind >/dev/null 2>&1 || true
      fi

      local -a dind_env_ops=(
        set CAC_ENABLE_DIND "1"
        set CAC_DIND_MODE "$mode"
        set CAC_DIND_WORKSPACE_RO "$ws_ro"
      )
      if [[ "$mode" == "privileged" && "$allow_linux_priv" == "1" ]]; then
        dind_env_ops+=(set CAC_DIND_ALLOW_LINUX_PRIVILEGED "1")
      elif [[ "$mode" == "rootless" ]]; then
        dind_env_ops+=(del CAC_DIND_ALLOW_LINUX_PRIVILEGED)
      fi
      _dk_write_env_batch "${dind_env_ops[@]}" || return 1

      main_state="$(_dk_container_state)"
      net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
      if [[ "$main_state" == "running" || "$net_state" == "running" ]]; then
        _info "Applying DinD sidecar to running stack (recreating gateway, dind, and workstation)..."
        CAC_WORKSPACE_HOST="$ws_host" _dk_compose up -d --force-recreate || return 1
        _dk_wait_runtime_ready || { _err "Workstation with DinD did not become ready in time"; return 1; }
        _ok "Isolated DinD enabled (mode=${mode}, /workspace=$(_dk_dind_workspace_mode)). Verify with: cac docker check"
      else
        _ok "Isolated DinD enabled in ${_dk_env_file} (mode=${mode}, /workspace=$(_dk_dind_workspace_mode))."
        _info "Start the stack with: \033[1mcac docker start\033[0m"
      fi
      ;;

    off|disable)
      local purge_data=0 prev_mode="" main_state="" net_state="" ws_host="" dind_name="" proj_name=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --purge-data)
            purge_data=1
            shift
            ;;
          -h|--help)
            _dk_cmd_dind_usage
            return 0
            ;;
          *)
            _err "Unknown option for 'cac docker dind off': $1"
            _dk_cmd_dind_usage
            return 1
            ;;
        esac
      done

      prev_mode="$(_dk_dind_mode 2>/dev/null || echo "privileged")"
      dind_name="$(_dk_dind_container_name)"
      local _dk_pinned_compose_project=""
      _dk_preserve_existing_compose_project --best-effort --include-dind || return 1
      _dk_pinned_compose_project="$_dk_preserved_compose_project"
      proj_name="$_dk_pinned_compose_project"
      ws_host="$(_dk_workspace_host_current 2>/dev/null || _dk_workspace_host_abs)"
      main_state="$(_dk_container_state)"
      net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"

      # Always tear down `dind` BEFORE writing CAC_ENABLE_DIND=0 so Compose still sees the dind service.
      _info "Stopping and removing isolated DinD sidecar (${dind_name})..."
      CAC_WORKSPACE_HOST="$ws_host" _dk_dind_compose_with_files "$prev_mode" stop dind >/dev/null 2>&1 || true
      CAC_WORKSPACE_HOST="$ws_host" _dk_dind_compose_with_files "$prev_mode" rm -f dind >/dev/null 2>&1 || true
      _dk_host_docker rm -f "$dind_name" >/dev/null 2>&1 || true

      _dk_write_env_batch set CAC_ENABLE_DIND "0" del CAC_DIND_ALLOW_LINUX_PRIVILEGED

      if [[ "$main_state" == "running" || "$net_state" == "running" ]]; then
        _info "Recreating gateway and workstation without DinD sidecar..."
        CAC_WORKSPACE_HOST="$ws_host" _dk_compose up -d --force-recreate --remove-orphans || return 1
        _dk_wait_runtime_ready || { _err "Workstation did not become ready after disabling DinD"; return 1; }
      fi

      if [[ -z "$proj_name" ]]; then
        proj_name="$(_dk_normalize_compose_project_name "$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)")"
      fi
      if [[ -z "$proj_name" ]]; then
        proj_name="$(_dk_existing_compose_project --include-dind 2>/dev/null || true)"
      fi
      if [[ -z "$proj_name" ]]; then
        proj_name="$(_dk_compose config --format json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))' 2>/dev/null || true)"
      fi
      if [[ -z "$proj_name" ]]; then
        proj_name="$(_dk_default_compose_project)"
      fi
      if [[ -n "$proj_name" ]]; then
        _dk_host_docker volume rm "${proj_name}_cac_dind_sock" >/dev/null 2>&1 || true
        _dk_host_docker network rm "${proj_name}_cac_dind_lan" >/dev/null 2>&1 || true
        if [[ "$purge_data" == "1" ]]; then
          _ok "Isolated DinD sidecar disabled."
          if ! _dk_dind_purge_data_volumes "$proj_name"; then
            return 1
          fi
        else
          _ok "Isolated DinD disabled (workstation detached from DinD sidecar; DinD image cache volume preserved — use 'cac docker dind off --purge-data' to delete it)."
        fi
      else
        if [[ "$purge_data" == "1" ]]; then
          _ok "Isolated DinD sidecar disabled."
          _err "Could not determine Compose project name to purge DinD data volumes."
          return 1
        fi
        _ok "Isolated DinD disabled."
      fi
      ;;

    status)
      local enabled="disabled" mode ws_mode state health dind_img ws_img dind_name="" dind_meta=""
      _dk_dind_enabled && enabled="enabled"
      mode="$(_dk_dind_mode 2>/dev/null || echo "privileged")"
      ws_mode="$(_dk_dind_workspace_mode)"
      dind_name="$(_dk_dind_container_name)"
      dind_meta="$(_dk_host_docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$dind_name" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
      if [[ "$dind_meta" == *"|"* ]]; then
        state="${dind_meta%%|*}"
        health="${dind_meta#*|}"
      else
        state="$dind_meta"
        health=""
      fi
      state="${state:-not created}"
      dind_img="$(_dk_dind_image_ref 2>/dev/null || echo "")"
      if declare -F _dk_effective_workstation_image_ref >/dev/null 2>&1; then
        ws_img="$(_dk_effective_workstation_image_ref 2>/dev/null || echo "")"
      else
        ws_img="${_dk_image:-}"
      fi
      echo ""
      printf "\033[1mcac docker dind status\033[0m\n"
      echo ""
      printf "  Enabled:      %s\n" "$enabled"
      printf "  Mode:         %s\n" "$mode"
      printf "  Container:    %s (%s%s)\n" "$(_dk_dind_container_name)" "$state" "${health:+, $health}"
      printf "  Workspace:    /workspace (%s)\n" "$ws_mode"
      printf "  DinD image:   %s\n" "$dind_img"
      printf "  Workstation:  %s\n" "$ws_img"
      printf "  Socket:       unix:///run/cac-dind/docker.sock (isolated volume)\n"
      if [[ "$enabled" == "enabled" && "$mode" == "rootless" ]] && _dk_linux_apparmor_userns_restricted; then
        echo ""
        _warn "Host kernel has kernel.apparmor_restrict_unprivileged_userns = 1 (blocks rootless DinD)."
        _info "Fix: echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-cac-userns.conf && sudo sysctl -p /etc/sysctl.d/99-cac-userns.conf"
      fi
      echo ""
      ;;

    logs)
      _dk_dind_enabled || { _err "DinD is disabled. Enable it with: cac docker dind on"; return 1; }
      _dk_compose logs --tail=50 -f dind
      ;;

    prune)
      local prune_all=0 dind_name=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --all|-a) prune_all=1; shift ;;
          -h|--help) _dk_cmd_dind_usage; return 0 ;;
          *) _err "Unknown option for 'cac docker dind prune': $1"; return 1 ;;
        esac
      done
      _dk_dind_enabled || { _err "DinD is disabled."; return 1; }
      dind_name="$(_dk_dind_container_name)"
      [[ "$(_dk_dind_state)" == "running" ]] || { _err "DinD container '${dind_name}' is not running."; return 1; }
      if [[ "$prune_all" == "1" ]]; then
        _dk_host_docker exec -e DOCKER_HOST=unix:///run/cac-dind/docker.sock "$dind_name" docker system prune -af --volumes
      else
        _dk_host_docker exec -e DOCKER_HOST=unix:///run/cac-dind/docker.sock "$dind_name" docker system prune -f
      fi
      ;;

    *)
      _err "Unknown dind subcommand: $subcmd"
      _dk_cmd_dind_usage
      return 1
      ;;
  esac
}
