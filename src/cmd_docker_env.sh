# ── cac docker — safe Compose environment storage ───────────────────
# shellcheck disable=SC2154  # _dk_env_file is initialized by cmd_docker_common/runtime setup

_dk_loaded_env_keys=" "
_dk_env_tool_cache_key=""
_dk_env_tool_cache_val=""
_dk_env_stat_flavor=""
_dk_env_cache_file=""
_dk_env_cache_sig=""
_dk_env_cache_keys=""

_dk_env_file_sig_into() {
  local _out_var="$1" target="$2" sig=""
  printf -v "$_out_var" '%s' ""
  [[ -f "$target" ]] || return 1
  if [[ -z "$_dk_env_stat_flavor" ]]; then
    if stat -L -c '%d:%i:%s:%Y:%Z:%y' "$target" >/dev/null 2>&1; then
      _dk_env_stat_flavor="gnu"
    elif stat -L -f '%d:%i:%z:%.9Fm:%.9Fc' "$target" >/dev/null 2>&1; then
      _dk_env_stat_flavor="bsd"
    else
      _dk_env_stat_flavor="py"
    fi
  fi
  case "$_dk_env_stat_flavor" in
    gnu) sig="$(stat -L -c '%d:%i:%s:%Y:%Z:%y' "$target" 2>/dev/null || true)" ;;
    bsd) sig="$(stat -L -f '%d:%i:%z:%.9Fm:%.9Fc' "$target" 2>/dev/null || true)" ;;
    py)
      sig="$(python3 -c 'import os,sys; s=os.stat(sys.argv[1]); print(f"{s.st_dev}:{s.st_ino}:{s.st_size}:{s.st_mtime_ns}:{s.st_ctime_ns}")' "$target" 2>/dev/null || true)"
      ;;
    *) sig="" ;;
  esac
  [[ -n "$sig" ]] || return 1
  printf -v "$_out_var" '%s' "$sig"
}

_dk_env_file_sig() {
  local _sig=""
  _dk_env_file_sig_into _sig "$1" || return 1
  printf '%s\n' "$_sig"
}

_dk_kv_cache_clear() {
  local meta_prefix="$1" item_prefix="$2" keys_var="${1}_keys" k=""
  for k in ${!keys_var:-}; do
    [[ -n "$k" ]] || continue
    unset "${item_prefix}_HAS_${k}" "${item_prefix}_VAL_${k}" 2>/dev/null || true
  done
  printf -v "${meta_prefix}_file" '%s' ""
  printf -v "${meta_prefix}_sig" '%s' ""
  printf -v "${meta_prefix}_keys" '%s' ""
}

_dk_kv_cache_ensure() {
  local meta_prefix="$1" item_prefix="$2" file="$3" tool_fn="$4" quiet="${5:-0}"
  local file_var="${meta_prefix}_file" sig_var="${meta_prefix}_sig" keys_var="${meta_prefix}_keys"
  local file_sig="" tool="" parsed="" key="" value="" new_keys="" rc=0
  [[ -n "$file" && -f "$file" ]] || {
    _dk_kv_cache_clear "$meta_prefix" "$item_prefix"
    return 1
  }
  _dk_env_file_sig_into file_sig "$file" 2>/dev/null || file_sig=""
  if [[ -n "$file_sig" && "$file" == "${!file_var:-}" && "$file_sig" == "${!sig_var:-}" ]]; then
    return 0
  fi
  "$tool_fn" tool || return 1
  [[ -n "$tool" && -f "$tool" ]] || return 1
  parsed="$(umask 077 && mktemp)" || return 1
  if [[ "$quiet" == "1" ]]; then
    python3 "$tool" "$file" export0 > "$parsed" 2>/dev/null || rc=$?
  else
    python3 "$tool" "$file" export0 > "$parsed" || rc=$?
  fi
  if [[ "$rc" -ne 0 ]]; then
    rm -f "$parsed"
    _dk_kv_cache_clear "$meta_prefix" "$item_prefix"
    return 1
  fi
  _dk_kv_cache_clear "$meta_prefix" "$item_prefix"
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    printf -v "${item_prefix}_HAS_${key}" '%s' "1"
    printf -v "${item_prefix}_VAL_${key}" '%s' "$value"
    new_keys="${new_keys}${key} "
  done < "$parsed"
  rm -f "$parsed"
  printf -v "$file_var" '%s' "$file"
  printf -v "$sig_var" '%s' "$file_sig"
  printf -v "$keys_var" '%s' "$new_keys"
  return 0
}

_dk_kv_cache_has() {
  local item_prefix="$1" key="$2" has_var=""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  has_var="${item_prefix}_HAS_${key}"
  [[ "${!has_var:-}" == "1" ]]
}

_dk_kv_cache_get_into() {
  local item_prefix="$1" key="$2" _out_var="$3" has_var="" val_var=""
  printf -v "$_out_var" '%s' ""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  has_var="${item_prefix}_HAS_${key}"
  [[ "${!has_var:-}" == "1" ]] || return 1
  val_var="${item_prefix}_VAL_${key}"
  printf -v "$_out_var" '%s' "${!val_var-}"
  return 0
}

_dk_env_cache_clear() {
  _dk_kv_cache_clear "_dk_env_cache" "_DK_ENV_CACHE"
}

_dk_env_cache_ensure() {
  local file="${1:-$_dk_env_file}"
  _dk_kv_cache_ensure "_dk_env_cache" "_DK_ENV_CACHE" "$file" "_dk_env_tool_into" 0
}

_dk_env_tool_into() {
  local _out_var="$1"
  local cache_key="${_dk_env_file:-}|${CAC_DOCKER_DIR:-}|${CAC_ROOT:-}" candidate="" docker_dir=""
  printf -v "$_out_var" '%s' ""
  if [[ -n "$_dk_env_tool_cache_val" && "$cache_key" == "$_dk_env_tool_cache_key" && -f "$_dk_env_tool_cache_val" ]]; then
    printf -v "$_out_var" '%s' "$_dk_env_tool_cache_val"
    return 0
  fi
  candidate="${_dk_env_file%/*}/lib/dotenv.py"
  if [[ -n "$_dk_env_file" && -f "$candidate" ]]; then
    _dk_env_tool_cache_key="$cache_key"
    _dk_env_tool_cache_val="$candidate"
    printf -v "$_out_var" '%s' "$candidate"
    return 0
  fi
  if [[ -n "${CAC_ROOT:-}" && -f "${CAC_ROOT}/docker/lib/dotenv.py" ]]; then
    _dk_env_tool_cache_key="$cache_key"
    _dk_env_tool_cache_val="${CAC_ROOT}/docker/lib/dotenv.py"
    printf -v "$_out_var" '%s' "$_dk_env_tool_cache_val"
    return 0
  fi
  if declare -F _docker_dir >/dev/null 2>&1; then
    docker_dir="$(_docker_dir 2>/dev/null || true)"
  fi
  if [[ -n "$docker_dir" && -f "${docker_dir}/lib/dotenv.py" ]]; then
    _dk_env_tool_cache_key="$cache_key"
    _dk_env_tool_cache_val="${docker_dir}/lib/dotenv.py"
    printf -v "$_out_var" '%s' "$_dk_env_tool_cache_val"
    return 0
  fi
  _err "Cannot find Docker environment parser: ${_dk_env_file%/*}/lib/dotenv.py"
  return 1
}

_dk_env_tool() {
  local _t=""
  _dk_env_tool_into _t || return 1
  printf '%s\n' "$_t"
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
    PROXY_URI|CAC_SINGBOX_CONFIG_B64|CAC_SSH_PASSWORD|CAC_ROOT_PASSWORD|CAC_ROOT_PASSWORD_HASH)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Secret sync reads .env directly. Keep credentials and oversized payloads
# out of unrelated child processes and avoid Linux MAX_ARG_STRLEN failures.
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
  local key="" val_var="" value=""
  [[ -f "$_dk_env_file" ]] || {
    _dk_env_cache_clear
    _dk_env_reset_loaded
    unset DOCKER_HOST DOCKER_CONTEXT 2>/dev/null || true
    return 0
  }
  _dk_env_cache_ensure "$_dk_env_file" || return 1
  # Only prune keys previously loaded by CAC, after a successful parse.
  for key in $_dk_loaded_env_keys; do
    if ! _dk_kv_cache_has "_DK_ENV_CACHE" "$key"; then
      unset "$key" 2>/dev/null || true
      _dk_env_unmark_loaded "$key"
    fi
  done
  for key in $_dk_env_cache_keys; do
    [[ -n "$key" ]] || continue
    _dk_env_key_allowed "$key" || continue
    # Preserve explicit caller-supplied CLI environment overrides.
    if [[ -n "${!key+x}" ]] && ! _dk_env_is_loaded "$key"; then
      continue
    fi
    val_var="_DK_ENV_CACHE_VAL_${key}"
    value="${!val_var-}"
    _dk_env_assign_shell_var "$key" "$value"
  done
  unset DOCKER_HOST DOCKER_CONTEXT 2>/dev/null || true
}

_dk_has_env() {
  local key="${1:-}"
  [[ -f "$_dk_env_file" && "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  _dk_env_cache_ensure "$_dk_env_file" || return 1
  _dk_kv_cache_has "_DK_ENV_CACHE" "$key"
}

_dk_read_env_into() {
  local key="${1:-}" _out_var="$2"
  printf -v "$_out_var" '%s' ""
  [[ -f "$_dk_env_file" && "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  _dk_env_cache_ensure "$_dk_env_file" || return 0
  _dk_kv_cache_get_into "_DK_ENV_CACHE" "$key" "$_out_var" || true
}

_dk_read_env() {
  local key="${1:-}" val=""
  [[ -f "$_dk_env_file" && "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  _dk_env_cache_ensure "$_dk_env_file" || return 0
  if _dk_kv_cache_get_into "_DK_ENV_CACHE" "$key" val; then
    printf '%s\n' "$val"
  fi
}

_dk_write_env() {
  local key="$1" value="$2" tool=""
  _dk_env_tool_into tool || return 1
  printf '%s' "$value" | python3 "$tool" "$_dk_env_file" set --value-stdin --mode 0600 -- "$key" || return 1
  _dk_env_cache_clear
  declare -F _dk_ro_cache_reset >/dev/null 2>&1 && _dk_ro_cache_reset
  _dk_env_assign_shell_var "$key" "$value"
}

# Atomic multi-key write/delete via a single `dotenv.py set-batch --mode 0600 --nul` invocation.
# Usage: _dk_write_env_batch [set KEY VALUE | del KEY]...
_dk_write_env_batch() {
  local tool="" op="" key="" val="" i=0 j=0 k=0 n=$#
  local -a arg_list=("$@")
  (( n > 0 )) || return 0
  _dk_env_tool_into tool || return 1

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
  _dk_env_cache_clear
  declare -F _dk_ro_cache_reset >/dev/null 2>&1 && _dk_ro_cache_reset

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
  local tool="" key=""
  if [[ -f "$_dk_env_file" ]]; then
    _dk_env_tool_into tool || return 1
    python3 "$tool" "$_dk_env_file" delete --mode 0600 -- "$@" || return 1
  fi
  _dk_env_cache_clear
  declare -F _dk_ro_cache_reset >/dev/null 2>&1 && _dk_ro_cache_reset
  for key in "$@"; do
    unset "$key" 2>/dev/null || true
    _dk_env_unmark_loaded "$key"
  done
}
