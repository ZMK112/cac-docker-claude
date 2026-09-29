# ── cac docker — safe Compose environment storage ───────────────────
# shellcheck disable=SC2154  # _dk_env_file is initialized by cmd_docker_common/runtime setup

_dk_env_tool() {
  local tool="${_dk_env_file%/*}/lib/dotenv.py"
  [[ -f "$tool" ]] || {
    _err "Cannot find Docker environment parser: $tool"
    return 1
  }
  printf '%s\n' "$tool"
}

_dk_load_env() {
  local tool parsed key value
  [[ -f "$_dk_env_file" ]] || {
    unset DOCKER_HOST DOCKER_CONTEXT 2>/dev/null || true
    return 0
  }
  tool="$(_dk_env_tool)" || return 1
  parsed="$(mktemp)"
  if ! python3 "$tool" "$_dk_env_file" export0 > "$parsed"; then
    rm -f "$parsed"
    return 1
  fi
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    printf -v "$key" '%s' "$value"
    export "${key?}"
  done < "$parsed"
  rm -f "$parsed"
  unset DOCKER_HOST DOCKER_CONTEXT 2>/dev/null || true
}

_dk_read_env() {
  local tool
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" get "$1"
}

_dk_write_env() {
  local tool
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" set "$1" "$2"
}

_dk_delete_env_keys() {
  [[ -f "$_dk_env_file" ]] || return 0
  local tool
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" delete "$@"
}
