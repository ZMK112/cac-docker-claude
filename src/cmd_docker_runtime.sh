# ── cac docker — core runtime host wrapper, shared state & initialization ──
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

_dk_host_docker() {
  env -u DOCKER_HOST -u DOCKER_CONTEXT docker "$@"
}

_dk_container_state() {
  local container_name state
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_service" 2>/dev/null | head -n 1 || true)"
  if [[ -n "$state" && "$state" != "not created" ]]; then
    printf '%s\n' "$state"
    return 0
  fi
  state="$(_dk_host_docker inspect -f '{{.State.Status}}' "$container_name" 2>/dev/null || true)"
  printf '%s\n' "${state:-not created}"
}

_dk_init_readonly() {
  local docker_dir=""
  _dk_ro_cache_reset
  docker_dir=$(_docker_dir)
  if [[ -z "$docker_dir" ]]; then
    _err "Cannot find docker/ directory. Run from the cac repo, or install it first."
    return 1
  fi
  _dk_env_file="${docker_dir}/.env"
  if [[ -f "$_dk_env_file" ]] && declare -F _dk_env_cache_ensure >/dev/null 2>&1; then
    _dk_env_cache_ensure "$_dk_env_file" >/dev/null 2>&1 || true
  fi
  _dk_assert_supported_platform || return 1
  _dk_compose_base=(-f "${docker_dir}/docker-compose.yml")
  _dk_resolve_effective_images_readonly
}

_dk_refresh_legacy_tun_address() {
  [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" && -w "$_dk_env_file" ]] || return 0
  if _dk_caller_set_env_var TUN_ADDRESS; then
    return 0
  fi
  if [[ "$(_dk_read_env TUN_ADDRESS 2>/dev/null || true)" == "172.19.0.1/30" ]]; then
    _warn "Migrating legacy default TUN_ADDRESS (172.19.0.1/30 -> 198.18.0.1/30) in Docker .env"
    _dk_write_env TUN_ADDRESS "198.18.0.1/30" || return 1
  fi
}

_dk_init() {
  _dk_init_readonly || return 1
  _dk_refresh_image_ref || return 1
  _dk_refresh_legacy_tun_address || return 1
  _dk_refresh_build_mode
  _dk_mounts_refresh_compose || return 1
  _dk_sync_secret_files || return 1
}

_dk_runtime_dir="${BASH_SOURCE[0]%/*}"
for _dk_rt_sub in \
  "cmd_docker_runtime_images.sh:_dk_resolve_effective_images_readonly" \
  "cmd_docker_runtime_compose.sh:_dk_compose" \
  "cmd_docker_runtime_ready.sh:_dk_wait_runtime_ready"
do
  _dk_rt_file="${_dk_rt_sub%%:*}"
  _dk_rt_fn="${_dk_rt_sub#*:}"
  if ! declare -F "$_dk_rt_fn" >/dev/null 2>&1 && [[ -f "${_dk_runtime_dir}/${_dk_rt_file}" ]]; then
    # shellcheck disable=SC1090
    source "${_dk_runtime_dir}/${_dk_rt_file}"
  fi
done
unset _dk_runtime_dir _dk_rt_sub _dk_rt_file _dk_rt_fn
