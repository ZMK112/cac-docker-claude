# ── cac docker — safe Compose environment storage ───────────────────
# shellcheck disable=SC2154  # _dk_env_file is initialized by cmd_docker_common/runtime setup

_dk_loaded_env_keys=" "

_dk_env_tool() {
  local candidate=""
  for candidate in \
    "${_dk_env_file%/*}/lib/dotenv.py" \
    "$(declare -F _docker_dir >/dev/null 2>&1 && printf '%s/lib/dotenv.py' "$(_docker_dir)" || true)" \
    "${CAC_ROOT:+${CAC_ROOT}/docker/lib/dotenv.py}"
  do
    if [[ -n "$candidate" && -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  _err "Cannot find Docker environment parser: ${_dk_env_file%/*}/lib/dotenv.py"
  return 1
}

_dk_env_mark_loaded() {
  local key="$1"
  case "$_dk_loaded_env_keys" in
    *" ${key} "*) ;;
    *) _dk_loaded_env_keys="${_dk_loaded_env_keys}${key} " ;;
  esac
}

_dk_env_unmark_loaded() {
  local key="$1"
  _dk_loaded_env_keys="${_dk_loaded_env_keys// ${key} / }"
}

_dk_env_is_loaded() {
  case "$_dk_loaded_env_keys" in
    *" ${1} "*) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_env_reset_loaded() {
  local key=""
  for key in $_dk_loaded_env_keys; do
    [[ -n "$key" ]] || continue
    unset "$key" 2>/dev/null || true
  done
  _dk_loaded_env_keys=" "
}

_dk_env_key_allowed() {
  case "${1:-}" in
    CAC_*|PROXY_URI|BUILD_PROXY|DNS_SERVER|TUN_*|SINGBOX_*|DISABLE_IPV6|HEALTHCHECK)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

_dk_env_key_no_export() {
  case "${1:-}" in
    CAC_SINGBOX_CONFIG_B64)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Assign a shell variable from .env without exporting large payloads (e.g. CAC_SINGBOX_CONFIG_B64)
# to child process environments, avoiding Linux MAX_ARG_STRLEN (128 KiB) E2BIG failures.
_dk_env_assign_shell_var() {
  local key="$1" value="$2"
  if _dk_env_key_no_export "$key" || (( ${#value} > 65536 )); then
    export -n "${key?}" 2>/dev/null || true
    printf -v "$key" '%s' "$value"
  else
    printf -v "$key" '%s' "$value"
    export "${key?}"
  fi
  _dk_env_mark_loaded "$key"
}

_dk_load_env() {
  local tool parsed key value
  [[ -f "$_dk_env_file" ]] || {
    unset DOCKER_HOST DOCKER_CONTEXT 2>/dev/null || true
    return 0
  }
  tool="$(_dk_env_tool)" || return 1
  parsed="$(umask 077 && mktemp)" || return 1
  if ! python3 "$tool" "$_dk_env_file" export0 > "$parsed"; then
    rm -f "$parsed"
    return 1
  fi
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    _dk_env_key_allowed "$key" || continue
    # Preserve explicit caller-supplied CLI environment overrides.
    if [[ -n "${!key+x}" ]] && ! _dk_env_is_loaded "$key"; then
      continue
    fi
    _dk_env_assign_shell_var "$key" "$value"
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
  [[ -f "$_dk_env_file" ]] || return 0
  tool="$(_dk_env_tool)" || return 1
  python3 "$tool" "$_dk_env_file" get "$1"
}

_dk_write_env() {
  local key="$1" value="$2" tool
  tool="$(_dk_env_tool)" || return 1
  printf '%s' "$value" | python3 "$tool" "$_dk_env_file" set --value-stdin --mode 0600 -- "$key" || return 1
  _dk_env_assign_shell_var "$key" "$value"
}

# Atomic multi-key write/delete via a single `dotenv.py set-batch --mode 0600 --nul` invocation.
# Usage: _dk_write_env_batch [set KEY VALUE | del KEY]...
_dk_write_env_batch() {
  local tool="" op="" key="" val="" i=0 j=0 k=0 n=$#
  local -a arg_list=("$@")
  (( n > 0 )) || return 0
  tool="$(_dk_env_tool)" || return 1

  while (( i < n )); do
    op="${arg_list[i]}"
    i=$((i + 1))
    case "$op" in
      set)
        if (( i + 1 >= n )); then
          _err "_dk_write_env_batch: 'set' requires KEY and VALUE"
          return 1
        fi
        i=$((i + 2))
        ;;
      del)
        if (( i >= n )); then
          _err "_dk_write_env_batch: 'del' requires KEY"
          return 1
        fi
        i=$((i + 1))
        ;;
      *)
        _err "_dk_write_env_batch: unknown operation: $op"
        return 1
        ;;
    esac
  done

  {
    while (( j < n )); do
      op="${arg_list[j]}"
      j=$((j + 1))
      if [[ "$op" == "set" ]]; then
        printf 'S\0%s\0%s\0' "${arg_list[j]}" "${arg_list[j + 1]}"
        j=$((j + 2))
      else
        printf 'D\0%s\0' "${arg_list[j]}"
        j=$((j + 1))
      fi
    done
  } | python3 "$tool" "$_dk_env_file" set-batch --mode 0600 --nul || return 1

  # Commit in-shell variable updates only after the atomic file replacement succeeded.
  while (( k < n )); do
    op="${arg_list[k]}"
    k=$((k + 1))
    if [[ "$op" == "set" ]]; then
      key="${arg_list[k]}"
      val="${arg_list[k + 1]}"
      k=$((k + 2))
      _dk_env_assign_shell_var "$key" "$val"
    else
      key="${arg_list[k]}"
      k=$((k + 1))
      unset "$key" 2>/dev/null || true
      _dk_env_unmark_loaded "$key"
    fi
  done
}

_dk_delete_env_keys() {
  local tool key
  if [[ -f "$_dk_env_file" ]]; then
    tool="$(_dk_env_tool)" || return 1
    python3 "$tool" "$_dk_env_file" delete --mode 0600 -- "$@" || return 1
  fi
  for key in "$@"; do
    unset "$key" 2>/dev/null || true
    _dk_env_unmark_loaded "$key"
  done
}
