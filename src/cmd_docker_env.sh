# ── cac docker — safe Compose environment storage ───────────────────
# shellcheck disable=SC2154  # _dk_env_file is initialized by cmd_docker_common/runtime setup

_dk_loaded_env_keys=" "

_dk_env_tool() {
  local tool="${_dk_env_file%/*}/lib/dotenv.py"
  [[ -f "$tool" ]] || {
    _err "Cannot find Docker environment parser: $tool"
    return 1
  }
  printf '%s\n' "$tool"
}

_dk_env_mark_loaded() {
  local key="$1"
  case "$_dk_loaded_env_keys" in
    *" ${key} "*) ;;
    *) _dk_loaded_env_keys="${_dk_loaded_env_keys}${key} " ;;
  esac
}

_dk_env_is_loaded() {
  case "$_dk_loaded_env_keys" in
    *" ${1} "*) return 0 ;;
    *) return 1 ;;
  esac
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
    # Preserve explicit caller-supplied CLI environment overrides.
    if [[ -n "${!key+x}" ]] && ! _dk_env_is_loaded "$key"; then
      continue
    fi
    printf -v "$key" '%s' "$value"
    export "${key?}"
    _dk_env_mark_loaded "$key"
  done < "$parsed"
  rm -f "$parsed"
  unset DOCKER_HOST DOCKER_CONTEXT 2>/dev/null || true
}

_dk_has_env() {
  local tool
  [[ -f "$_dk_env_file" ]] || return 1
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" has "$1"
}

_dk_read_env() {
  local tool
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" get "$1"
}

_dk_write_env() {
  local key="$1" value="$2" tool
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" set -- "$key" "$value" || return 1
  printf -v "$key" '%s' "$value"
  export "${key?}"
  _dk_env_mark_loaded "$key"
}

_dk_delete_env_keys() {
  local tool key
  if [[ -f "$_dk_env_file" ]]; then
    tool="$(_dk_env_tool)" || return 1
    python3 "$tool" "$_dk_env_file" delete "$@" || return 1
  fi
  for key in "$@"; do
    unset "$key" 2>/dev/null || true
  done
}
