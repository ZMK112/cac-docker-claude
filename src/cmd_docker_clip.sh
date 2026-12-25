# ── cac clip — local Docker & remote SSH image & file clipboard sync ──────────
# shellcheck disable=SC2154  # globals are defined in cmd_docker_common.sh before sourcing

if ! declare -F _dk_kv_cache_ensure >/dev/null 2>&1; then
  _dk_clip_env_helper="${BASH_SOURCE[0]%/*}/cmd_docker_env.sh"
  if [[ -f "$_dk_clip_env_helper" ]]; then
    # shellcheck disable=SC1090
    source "$_dk_clip_env_helper"
  fi
  unset _dk_clip_env_helper
fi

_dk_clip_base_dir() {
  printf '%s\n' "${CAC_DIR:-$HOME/.cac}"
}

_dk_clip_bin_path() {
  printf '%s/bin/cac-clip\n' "$(_dk_clip_base_dir)"
}

_dk_clip_conf_file() {
  printf '%s/clip.env\n' "$(_dk_clip_base_dir)"
}

_dk_clip_pid_file() {
  printf '%s/clip.pid\n' "$(_dk_clip_base_dir)"
}

_dk_clip_log_file() {
  printf '%s/clip.log\n' "$(_dk_clip_base_dir)"
}

_dk_clip_sock_file() {
  printf '%s/clip.sock\n' "$(_dk_clip_base_dir)"
}

_dk_clip_hotkey_file() {
  printf '%s/clip.hotkey\n' "$(_dk_clip_base_dir)"
}

_dk_clip_target_file() {
  printf '%s/clip.target\n' "$(_dk_clip_base_dir)"
}

_dk_clip_dotenv_tool_cache_key=""
_dk_clip_dotenv_tool_cache_val=""
# shellcheck disable=SC2034  # managed via indirect names in _dk_kv_cache_*
_dk_clip_conf_cache_file=""
# shellcheck disable=SC2034
_dk_clip_conf_cache_sig=""
# shellcheck disable=SC2034
_dk_clip_conf_cache_keys=""

_dk_clip_conf_cache_clear() {
  _dk_kv_cache_clear "_dk_clip_conf_cache" "_DK_CLIP_CONF"
}

_dk_clip_dotenv_tool_into() {
  local _out_var="$1" base="" candidate="" script_dir="" cache_key=""
  printf -v "$_out_var" '%s' ""
  base="$(_dk_clip_base_dir)"
  cache_key="${CAC_ROOT:-}|${base}"
  if [[ -n "$_dk_clip_dotenv_tool_cache_val" && "$cache_key" == "$_dk_clip_dotenv_tool_cache_key" && -f "$_dk_clip_dotenv_tool_cache_val" ]]; then
    printf -v "$_out_var" '%s' "$_dk_clip_dotenv_tool_cache_val"
    return 0
  fi
  if [[ -n "${CAC_ROOT:-}" && -f "${CAC_ROOT}/docker/lib/dotenv.py" ]]; then
    _dk_clip_dotenv_tool_cache_key="$cache_key"
    _dk_clip_dotenv_tool_cache_val="${CAC_ROOT}/docker/lib/dotenv.py"
    printf -v "$_out_var" '%s' "$_dk_clip_dotenv_tool_cache_val"
    return 0
  fi
  if declare -F _dk_script_dir_into >/dev/null 2>&1; then
    _dk_script_dir_into script_dir 2>/dev/null || script_dir=""
  else
    script_dir="$(_dk_script_dir 2>/dev/null || true)"
  fi
  for candidate in \
    "${script_dir:+${script_dir}/docker/lib/dotenv.py}" \
    "${script_dir:+${script_dir}/../docker/lib/dotenv.py}" \
    "${base}/source/docker/lib/dotenv.py" \
    "${base}/docker/lib/dotenv.py"
  do
    if [[ -n "$candidate" && -f "$candidate" ]]; then
      _dk_clip_dotenv_tool_cache_key="$cache_key"
      _dk_clip_dotenv_tool_cache_val="$candidate"
      printf -v "$_out_var" '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

_dk_clip_dotenv_tool() {
  local _tool=""
  _dk_clip_dotenv_tool_into _tool || return 1
  printf '%s\n' "$_tool"
}

_dk_clip_conf_cache_ensure() {
  local conf="${1:-$(_dk_clip_conf_file)}"
  _dk_kv_cache_ensure "_dk_clip_conf_cache" "_DK_CLIP_CONF" "$conf" "_dk_clip_dotenv_tool_into" 1
}

_dk_clip_conf_get_into() {
  local key="$1" _out_var="$2" conf=""
  printf -v "$_out_var" '%s' ""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  conf="$(_dk_clip_conf_file)"
  [[ -f "$conf" ]] || return 0
  _dk_clip_conf_cache_ensure "$conf" || return 0
  _dk_kv_cache_get_into "_DK_CLIP_CONF" "$key" "$_out_var" || true
}

_dk_clip_conf_get() {
  local key="$1" val=""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  local conf=""
  conf="$(_dk_clip_conf_file)"
  [[ -f "$conf" ]] || return 0
  _dk_clip_conf_cache_ensure "$conf" || return 0
  if _dk_kv_cache_get_into "_DK_CLIP_CONF" "$key" val; then
    printf '%s\n' "$val"
  fi
}

_dk_clip_conf_set() {
  local key="$1" val="$2" base="" conf="" tool=""
  base="$(_dk_clip_base_dir)"
  conf="$(_dk_clip_conf_file)"
  _dk_clip_dotenv_tool_into tool || {
    _err "Cannot find dotenv helper to save ${conf}"
    return 1
  }
  mkdir -p "$base"
  printf '%s' "$val" | python3 "$tool" "$conf" set --value-stdin --mode 0600 -- "$key" || return 1
  _dk_clip_conf_cache_clear
}

_dk_clip_conf_batch() {
  local base="" conf="" tool="" op="" j=0 n=$#
  local -a arg_list=("$@")
  (( n > 0 )) || return 0
  base="$(_dk_clip_base_dir)"
  conf="$(_dk_clip_conf_file)"
  _dk_clip_dotenv_tool_into tool || {
    _err "Cannot find dotenv helper to save ${conf}"
    return 1
  }
  mkdir -p "$base"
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
  } | python3 "$tool" "$conf" set-batch --mode 0600 --nul || return 1
  _dk_clip_conf_cache_clear
}

_dk_clip_conf_delete() {
  local conf="" tool=""
  conf="$(_dk_clip_conf_file)"
  [[ -f "$conf" ]] || return 0
  _dk_clip_dotenv_tool_into tool || return 1
  python3 "$tool" "$conf" delete --mode 0600 -- "$@" || return 1
  _dk_clip_conf_cache_clear
}

_dk_clip_running_hotkey() {
  local hk_file=""
  hk_file="$(_dk_clip_hotkey_file)"
  if [[ -s "$hk_file" ]]; then
    tr -d '[:space:]' < "$hk_file"
  else
    _dk_clip_effective_hotkey
  fi
}

_dk_clip_running_target() {
  local tf=""
  tf="$(_dk_clip_target_file)"
  [[ -s "$tf" ]] || return 0
  head -n1 "$tf" 2>/dev/null | tr -d '\r\n'
}

_dk_clip_running_target_display() {
  local raw=""
  raw="$(_dk_clip_running_target)"
  [[ -n "$raw" ]] || return 0
  printf '%s\n' "${raw%%|*}"
}

_dk_clip_source_dir() {
  local base candidate="" docker_dir=""
  base="$(_dk_clip_base_dir)"
  for candidate in \
    "${CAC_CLIP_SOURCE_DIR:-}" \
    "${CAC_ROOT:-}/cac-clip" \
    "${base}/source/cac-clip" \
    "$HOME/.cac/source/cac-clip"
  do
    if [[ -n "$candidate" && -f "${candidate}/go.mod" ]]; then
      (cd "$candidate" && pwd -P)
      return 0
    fi
  done
  docker_dir="$(_docker_dir 2>/dev/null || true)"
  if [[ -n "$docker_dir" && -f "${docker_dir%/docker}/cac-clip/go.mod" ]]; then
    (cd "${docker_dir%/docker}/cac-clip" && pwd -P)
    return 0
  fi
  return 1
}

_dk_clip_host_artifact_name() {
  _cac_host_clip_artifact_name
}

_dk_clip_install_binary_atomic() {
  local src_bin="$1" dst_bin="$2" tmp_bin=""
  [[ -f "$src_bin" ]] || return 1
  mkdir -p "$(dirname "$dst_bin")" || return 1
  tmp_bin="${dst_bin}.tmp.$$"
  if cp "$src_bin" "$tmp_bin" && chmod 0755 "$tmp_bin" && env -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$tmp_bin" version --short >/dev/null 2>&1 && mv -f "$tmp_bin" "$dst_bin"; then
    return 0
  fi
  rm -f "$tmp_bin"
  return 1
}

_dk_clip_default_hotkey() {
  local host_os
  host_os="$(_cac_host_os 2>/dev/null || printf 'linux')"
  if [[ "$host_os" == "macos" ]]; then
    printf 'ctrl+opt+v\n'
  else
    printf 'ctrl+alt+v\n'
  fi
}

_dk_clip_default_compress_threshold() {
  printf '1MB\n'
}

_dk_clip_default_remote_dir() {
  printf '/tmp/cac-clip/files\n'
}

_dk_clip_default_max_file_bytes() {
  printf '50MB\n'
}

_dk_clip_validate_remote_dir() {
  local raw="${1:-}"
  python3 - "$raw" <<'PY'
import posixpath, sys

s = sys.argv[1].strip()
if not s or len(s) > 512 or not s.startswith("/"):
    raise SystemExit(1)
if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in s):
    raise SystemExit(1)
if any(seg == ".." for seg in s.split("/")):
    raise SystemExit(1)
clean = posixpath.normpath(s)
if clean == "/" or not clean.startswith("/"):
    raise SystemExit(1)
raise SystemExit(0)
PY
}

_dk_clip_validate_max_file_bytes() {
  local raw="${1:-}"
  python3 - "$raw" <<'PY'
import math, sys

MAX_HARD_FILE_BYTES = 128 * 1024 * 1024
s = sys.argv[1].strip()
if not s:
    raise SystemExit(1)
lower = s.lower()
if lower in ("0", "off", "none", "false", "disabled"):
    raise SystemExit(1)

num_end = 0
while num_end < len(lower) and (lower[num_end].isdigit() or lower[num_end] == "."):
    num_end += 1
if num_end == 0:
    raise SystemExit(1)
num_str = lower[:num_end]
unit = lower[num_end:].strip()
mults = {
    "": 1.0,
    "b": 1.0,
    "k": 1024.0,
    "kb": 1024.0,
    "kib": 1024.0,
    "m": 1024.0 * 1024.0,
    "mb": 1024.0 * 1024.0,
    "mib": 1024.0 * 1024.0,
}
if unit not in mults:
    raise SystemExit(1)
try:
    val = float(num_str)
except ValueError:
    raise SystemExit(1)
if math.isnan(val) or math.isinf(val) or val <= 0:
    raise SystemExit(1)
bytes_val = int(math.floor(val * mults[unit] + 0.5))
if bytes_val <= 0 or bytes_val > MAX_HARD_FILE_BYTES:
    raise SystemExit(1)
raise SystemExit(0)
PY
}

# Matches Go ParseByteSize in cac-clip/compress.go (including 128 MiB MaxHardRawInputBytes cap
# and trimming only leading/trailing whitespace, never internal spaces such as "1 2MB").
_dk_clip_validate_compress_threshold() {
  local raw="${1:-}"
  python3 - "$raw" <<'PY'
import math, sys

MAX_HARD_RAW_INPUT_BYTES = 128 * 1024 * 1024
s = sys.argv[1].strip()
if not s:
    raise SystemExit(1)
lower = s.lower()
if lower in ("0", "off", "none", "false", "disabled"):
    raise SystemExit(0)

num_end = 0
while num_end < len(lower) and (lower[num_end].isdigit() or lower[num_end] == "."):
    num_end += 1
if num_end == 0:
    raise SystemExit(1)
num_str = lower[:num_end]
unit = lower[num_end:].strip()

mults = {
    "": 1.0,
    "b": 1.0,
    "k": 1024.0,
    "kb": 1024.0,
    "kib": 1024.0,
    "m": 1024.0 * 1024.0,
    "mb": 1024.0 * 1024.0,
    "mib": 1024.0 * 1024.0,
}
if unit not in mults:
    raise SystemExit(1)
try:
    val = float(num_str)
except ValueError:
    raise SystemExit(1)
if math.isnan(val) or math.isinf(val) or val < 0:
    raise SystemExit(1)
bytes_val = int(math.floor(val * mults[unit] + 0.5))
if bytes_val > MAX_HARD_RAW_INPUT_BYTES:
    raise SystemExit(1)
raise SystemExit(0)
PY
}

# Validate the effective threshold before persisting config or stopping any running daemon.
# Prefers `cac-clip validate` when the binary supports it, falling back to the exact local parser
# for older prebuilt binaries (<= v0.2.22).
_dk_clip_validate_effective_compress_threshold() {
  local bin_path="$1" spec="$2" quiet="${3:-0}" err_out="" rc=0
  if ! _dk_clip_validate_compress_threshold "$spec"; then
    [[ "$quiet" != "1" ]] && _err "Invalid compress threshold '${spec}' (use e.g. 1MB, 512KB, up to 128MiB, or 0/off to disable)"
    return 1
  fi
  if [[ -n "$bin_path" && -x "$bin_path" ]]; then
    err_out="$(env -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_COMPRESS_THRESHOLD "$bin_path" validate --compress-threshold "$spec" 2>&1 >/dev/null)" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      case "$err_out" in
        *"unknown subcommand"*)
          return 0
          ;;
        *)
          [[ "$quiet" != "1" ]] && _err "Invalid compress threshold '${spec}': ${err_out}"
          return 1
          ;;
      esac
    fi
  fi
  return 0
}

# Matches Go ParseHotkeyWithOptions in cac-clip/hotkey.go so invalid or conflicting hotkeys
# are rejected BEFORE persisting config or stopping any currently running clipboard daemon.
_dk_clip_validate_hotkey() {
  local raw="${1:-}" allow_paste="${2:-0}" host_os=""
  host_os="$(_cac_host_os 2>/dev/null || echo linux)"
  python3 - "$raw" "$allow_paste" "$host_os" <<'PY'
import sys

spec, allow_paste_raw, host_os = sys.argv[1:4]
allow_paste = allow_paste_raw == "1"
default_hk = "ctrl+opt+v" if host_os == "macos" else "ctrl+alt+v"

supported_named = {
    "space": "space",
    "ins": "insert",
    "insert": "insert",
    "home": "home",
    "end": "end",
    "pgup": "pageup",
    "pageup": "pageup",
    "page_up": "pageup",
    "pgdn": "pagedown",
    "pagedown": "pagedown",
    "page_down": "pagedown",
    "grave": "`",
    "backtick": "`",
    "minus": "-",
    "equal": "=",
    "equals": "=",
    "comma": ",",
    "period": ".",
    "dot": ".",
    "slash": "/",
    "backslash": "\\",
    "semicolon": ";",
    "quote": "'",
}

def is_fkey(tok: str) -> bool:
    if not tok.startswith("f") or not (2 <= len(tok) <= 3):
        return False
    if not tok[1:].isdigit():
        return False
    n = int(tok[1:])
    return 1 <= n <= 12

def norm_key(tok: str):
    if tok in supported_named:
        return supported_named[tok]
    if len(tok) == 1:
        ch = tok[0]
        if ("a" <= ch <= "z") or ("0" <= ch <= "9") or ch in "`-=[]\\;',./":
            return tok
    if is_fkey(tok):
        return tok
    return None

trimmed = spec.strip().lower()
if not trimmed:
    print("empty hotkey specification")
    raise SystemExit(1)

if "+" in trimmed:
    raw_tokens = trimmed.split("+")
elif trimmed.endswith("--"):
    raw_tokens = trimmed[:-2].split("-") + ["-"]
else:
    raw_tokens = trimmed.split("-")
tokens = [p.strip() for p in raw_tokens if p.strip()]
if not tokens:
    print("empty hotkey specification")
    raise SystemExit(1)

ctrl = alt = shift = super_k = False
key = ""
for tok in tokens:
    if tok in ("ctrl", "control", "ctl"):
        ctrl = True
    elif tok in ("alt", "opt", "option"):
        alt = True
    elif tok == "shift":
        shift = True
    elif tok in ("cmd", "command", "super", "win", "meta"):
        super_k = True
    else:
        if key:
            print(f"hotkey {spec!r} specifies multiple keys ({key!r} and {tok!r})")
            raise SystemExit(1)
        nk = norm_key(tok)
        if nk is None:
            print(f"unsupported key {tok!r} in hotkey {spec!r}")
            raise SystemExit(1)
        key = nk

if not key:
    print(f"hotkey {spec!r} has no trigger key")
    raise SystemExit(1)
if not (ctrl or alt or shift or super_k) and not is_fkey(key):
    print(f"hotkey {spec!r} must include at least one modifier (ctrl/alt/opt/shift/cmd) or use a function key f1-f12")
    raise SystemExit(1)

if not allow_paste:
    mods = (ctrl, alt, shift, super_k)
    if key == "v" and mods in ((True, False, False, False), (False, False, False, True), (True, False, True, False)):
        print(f"hotkey {spec!r} conflicts with paste; use {default_hk} or pass --allow-paste-override")
        raise SystemExit(1)
    if key == "c" and mods in ((True, False, False, False), (False, False, False, True), (True, False, True, False)):
        print(f"hotkey {spec!r} conflicts with copy/interrupt shortcuts; use {default_hk} or pass --allow-paste-override")
        raise SystemExit(1)
PY
}

_dk_clip_read_docker_env_optional() {
  local key="$1"
  if [[ -n "${_dk_env_file:-}" && -f "${_dk_env_file}" ]]; then
    _dk_read_env "$key" 2>/dev/null || true
    return 0
  fi
  local ddir="" tool=""
  ddir="$(_docker_dir 2>/dev/null || true)"
  if [[ -n "$ddir" && -f "${ddir}/.env" ]]; then
    tool="$(_dk_clip_dotenv_tool 2>/dev/null || true)"
    if [[ -n "$tool" ]]; then
      python3 "$tool" "${ddir}/.env" get "$key" 2>/dev/null || true
    fi
  fi
  return 0
}

_dk_clip_caller_env() {
  local key="$1"
  [[ -n "${!key:-}" ]] || return 0
  if declare -F _dk_env_is_loaded >/dev/null 2>&1 && _dk_env_is_loaded "$key"; then
    return 0
  fi
  printf '%s\n' "${!key}"
}

_dk_clip_effective_hotkey() {
  local hk="" no_hk=""
  no_hk="$(_dk_clip_caller_env CAC_CLIP_NO_HOTKEY)"
  [[ -n "$no_hk" ]] || no_hk="$(_dk_clip_conf_get CAC_CLIP_NO_HOTKEY)"
  [[ -n "$no_hk" ]] || no_hk="$(_dk_clip_read_docker_env_optional CAC_CLIP_NO_HOTKEY)"
  if [[ "$no_hk" == "1" || "$no_hk" == "true" ]]; then
    printf 'disabled\n'
    return 0
  fi
  hk="$(_dk_clip_caller_env CAC_CLIP_HOTKEY)"
  [[ -n "$hk" ]] || hk="$(_dk_clip_conf_get CAC_CLIP_HOTKEY)"
  [[ -n "$hk" ]] || hk="$(_dk_clip_read_docker_env_optional CAC_CLIP_HOTKEY)"
  [[ -n "$hk" ]] && { printf '%s\n' "$hk"; return 0; }
  _dk_clip_default_hotkey
}

_dk_clip_effective_compress_threshold() {
  local ct=""
  ct="$(_dk_clip_caller_env CAC_CLIP_COMPRESS_THRESHOLD)"
  [[ -n "$ct" ]] || ct="$(_dk_clip_conf_get CAC_CLIP_COMPRESS_THRESHOLD)"
  [[ -n "$ct" ]] || ct="$(_dk_clip_read_docker_env_optional CAC_CLIP_COMPRESS_THRESHOLD)"
  [[ -n "$ct" ]] && { printf '%s\n' "$ct"; return 0; }
  _dk_clip_default_compress_threshold
}

_dk_clip_running_compress_threshold() {
  local tf="" line2=""
  tf="$(_dk_clip_target_file)"
  if [[ -s "$tf" ]]; then
    line2="$(sed -n '2p' "$tf" 2>/dev/null | tr -d '\r\n')"
    if [[ -n "$line2" ]]; then
      printf '%s\n' "$line2"
      return 0
    fi
  fi
  _dk_clip_effective_compress_threshold
}

_dk_clip_effective_remote_dir() {
  local rd=""
  rd="$(_dk_clip_caller_env CAC_CLIP_REMOTE_DIR)"
  [[ -n "$rd" ]] || rd="$(_dk_clip_conf_get CAC_CLIP_REMOTE_DIR)"
  [[ -n "$rd" ]] || rd="$(_dk_clip_read_docker_env_optional CAC_CLIP_REMOTE_DIR)"
  [[ -n "$rd" ]] && { printf '%s\n' "$rd"; return 0; }
  _dk_clip_default_remote_dir
}

_dk_clip_running_remote_dir() {
  local tf="" line3=""
  tf="$(_dk_clip_target_file)"
  if [[ -s "$tf" ]]; then
    line3="$(sed -n '3p' "$tf" 2>/dev/null | tr -d '\r\n')"
    if [[ -n "$line3" ]]; then
      printf '%s\n' "$line3"
      return 0
    fi
  fi
  _dk_clip_effective_remote_dir
}

_dk_clip_effective_max_file_bytes() {
  local mfb=""
  mfb="$(_dk_clip_caller_env CAC_CLIP_MAX_FILE_BYTES)"
  [[ -n "$mfb" ]] || mfb="$(_dk_clip_conf_get CAC_CLIP_MAX_FILE_BYTES)"
  [[ -n "$mfb" ]] || mfb="$(_dk_clip_read_docker_env_optional CAC_CLIP_MAX_FILE_BYTES)"
  [[ -n "$mfb" ]] && { printf '%s\n' "$mfb"; return 0; }
  _dk_clip_default_max_file_bytes
}

_dk_clip_running_max_file_bytes() {
  local tf="" line4=""
  tf="$(_dk_clip_target_file)"
  if [[ -s "$tf" ]]; then
    line4="$(sed -n '4p' "$tf" 2>/dev/null | tr -d '\r\n')"
    if [[ -n "$line4" ]]; then
      printf '%s\n' "$line4"
      return 0
    fi
  fi
  _dk_clip_effective_max_file_bytes
}

_dk_clip_autostart_mode() {
  local mode=""
  mode="${CAC_CLIP_AUTOSTART:-$(_dk_clip_read_docker_env_optional CAC_CLIP_AUTOSTART)}"
  printf '%s\n' "${mode:-auto}"
}

_dk_clip_host_has_desktop() {
  [[ "${CAC_CLIP_ASSUME_HEADLESS:-0}" == "1" ]] && return 1
  local host_os
  host_os="$(_cac_host_os 2>/dev/null || printf 'unknown')"
  case "$host_os" in
    macos) return 0 ;;
    linux) [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]] ;;
    *) return 1 ;;
  esac
}

_dk_clip_pid_is_cac_clip() {
  local pid="$1" cmdline=""
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if command -v ps >/dev/null 2>&1; then
    cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    if [[ -n "$cmdline" && "$cmdline" != *"cac-clip"* ]]; then
      return 1
    fi
  fi
  return 0
}

_dk_clip_read_pid() {
  local pid_file pid=""
  pid_file="$(_dk_clip_pid_file)"
  [[ -f "$pid_file" ]] || return 1
  pid="$(tr -d '[:space:]' < "$pid_file" 2>/dev/null || true)"
  if _dk_clip_pid_is_cac_clip "$pid"; then
    printf '%s\n' "$pid"
    return 0
  fi
  rm -f "$pid_file" "$(_dk_clip_target_file)" "$(_dk_clip_hotkey_file)"
  return 1
}

_dk_clip_prebuilt_path() {
  local base art="" clip_src="" candidate=""
  base="$(_dk_clip_base_dir)"
  art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 1
  clip_src="$(_dk_clip_source_dir 2>/dev/null || true)"
  for candidate in \
    "${CAC_ROOT:-}/dist/clip/${art}" \
    "${base}/source/dist/clip/${art}" \
    "${clip_src:+${clip_src}/dist/${art}}"
  do
    if [[ -n "$candidate" && -s "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

_dk_clip_parse_release_asset_urls() {
  local release_json="$1" art="$2" prefer_browser="${3:-0}"
  python3 - "$release_json" "$art" "$prefer_browser" <<'PY' 2>/dev/null
import json, sys

path, want, prefer_browser = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

assets = data.get("assets") or []

def pick_url(asset):
    if not asset:
        return ""
    if prefer_browser:
        return str(asset.get("browser_download_url") or asset.get("url") or "")
    return str(asset.get("url") or asset.get("browser_download_url") or "")

bin_asset = next((a for a in assets if a.get("name") == want), None)
if not bin_asset:
    raise SystemExit(1)
sha_asset = next((a for a in assets if a.get("name") == want + ".sha256"), None)
sig_asset = next((a for a in assets if a.get("name") == want + ".sig"), None)

print(pick_url(bin_asset))
print(pick_url(sha_asset))
print(pick_url(sig_asset))
PY
}

_dk_clip_verify_and_install_downloaded() {
  local dl_dir="$1" art="$2" bin_path="$3" has_sig="$4" verify_pubkey="$5"
  local bin_dl="${dl_dir}/${art}" sha_dl="${dl_dir}/${art}.sha256" sig_dl="${dl_dir}/${art}.sig"

  [[ -s "$bin_dl" && -s "$sha_dl" ]] || return 1
  _verify_sha256_file "$dl_dir" "${art}.sha256" "$art" || return 2

  if [[ -n "$verify_pubkey" ]]; then
    [[ "$has_sig" == "1" && -s "$sig_dl" ]] || return 2
    _verify_ssh_signature "$bin_dl" "$sig_dl" "$verify_pubkey" || return 2
  fi

  _dk_clip_install_binary_atomic "$bin_dl" "$bin_path" || return 2
}

_dk_clip_download_from_lan_https() {
  local bin_path="$1" art="$2" verify_pubkey="$3"
  local base_url="${CAC_LAN_HTTPS_URL:-}" ca_bundle="${CAC_HTTPS_CA_BUNDLE:-}" auth_header=""
  [[ -n "$base_url" && "$base_url" == https://* ]] || return 1
  declare -F _secure_https_download >/dev/null 2>&1 || return 1
  [[ -n "${GITEA_TOKEN:-}" ]] && auth_header="Authorization: token ${GITEA_TOKEN}"

  local dl_dir="" rel_json="" info_file="" api_url="" tag="v${CAC_VERSION#v}"
  dl_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-clip-lan.XXXXXX")" || return 1
  rel_json="${dl_dir}/release.json"
  info_file="${dl_dir}/urls.txt"

  api_url="$(python3 - "$base_url" "$tag" <<'PY' 2>/dev/null || true
import sys
from urllib.parse import quote, urlsplit
p = urlsplit(sys.argv[1].rstrip("/"))
if p.scheme.lower() != "https" or not p.netloc:
    raise SystemExit(1)
path = p.path.strip("/")
if path.endswith(".git"):
    path = path[:-4]
print(f"https://{p.netloc}/api/v1/repos/{path}/releases/tags/{quote(sys.argv[2], safe='')}")
PY
)"
  if [[ -z "$api_url" ]] || ! _secure_https_download "$api_url" "$rel_json" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
    rm -rf "$dl_dir"
    return 1
  fi

  if ! _dk_clip_parse_release_asset_urls "$rel_json" "$art" "1" > "$info_file"; then
    rm -rf "$dl_dir"
    return 1
  fi

  local bin_url sha_url sig_url has_sig=0
  bin_url="$(sed -n '1p' "$info_file")"
  sha_url="$(sed -n '2p' "$info_file")"
  sig_url="$(sed -n '3p' "$info_file")"
  if [[ -z "$bin_url" || -z "$sha_url" ]]; then
    rm -rf "$dl_dir"
    return 1
  fi

  if ! _secure_https_download "$bin_url" "${dl_dir}/${art}" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null \
    || ! _secure_https_download "$sha_url" "${dl_dir}/${art}.sha256" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
    rm -rf "$dl_dir"
    return 1
  fi
  if [[ -n "$verify_pubkey" ]]; then
    if [[ -z "$sig_url" ]] || ! _secure_https_download "$sig_url" "${dl_dir}/${art}.sig" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
      rm -rf "$dl_dir"
      return 1
    fi
    has_sig=1
  fi

  local verify_rc=0
  if _dk_clip_verify_and_install_downloaded "$dl_dir" "$art" "$bin_path" "$has_sig" "$verify_pubkey"; then
    rm -rf "$dl_dir"
    return 0
  else
    verify_rc=$?
  fi
  rm -rf "$dl_dir"
  if [[ "$verify_rc" -eq 2 ]]; then
    return 2
  fi
  return 1
}

_dk_clip_download_release_binary() {
  local bin_path="$1" quiet="${2:-0}" art="" repo="" dl_dir="" release_json="" info_file=""
  local verify_pubkey="${CAC_VERIFY_PUBKEY:-}" tag="v${CAC_VERSION#v}" endpoint=""
  art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 1

  if [[ "${CAC_UPDATE_SOURCE:-}" == "lan" || -n "${CAC_LAN_HTTPS_URL:-}" ]]; then
    local lan_rc=0
    if _dk_clip_download_from_lan_https "$bin_path" "$art" "$verify_pubkey"; then
      return 0
    else
      lan_rc=$?
    fi
    # Fail closed on LAN checksum/signature/binary verification failure (rc=2) or explicit LAN-only mode.
    if [[ "$lan_rc" -eq 2 || "${CAC_UPDATE_SOURCE:-}" == "lan" ]]; then
      return 1
    fi
  fi

  declare -F _self_curl_github >/dev/null 2>&1 || return 1
  repo="${CAC_STABLE_REPO:-${CAC_RELEASE_REPO:-ZMK112/cac-docker-claude}}"
  dl_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-clip-rel.XXXXXX")" || return 1
  release_json="${dl_dir}/release.json"
  info_file="${dl_dir}/urls.txt"

  [[ "$quiet" != "1" ]] && _info "Downloading verified clipboard helper (\033[1m${art}\033[0m)..."

  for endpoint in \
    "https://api.github.com/repos/${repo}/releases/tags/${tag}" \
    "https://api.github.com/repos/${repo}/releases/latest"
  do
    rm -f "$release_json" "$info_file" "${dl_dir}/${art}" "${dl_dir}/${art}.sha256" "${dl_dir}/${art}.sig"
    if ! _self_curl_github "$endpoint" "$release_json" "application/vnd.github+json" >/dev/null 2>&1; then
      continue
    fi
    if ! _dk_clip_parse_release_asset_urls "$release_json" "$art" "0" > "$info_file"; then
      continue
    fi
    local bin_url sha_url sig_url has_sig=0
    bin_url="$(sed -n '1p' "$info_file")"
    sha_url="$(sed -n '2p' "$info_file")"
    sig_url="$(sed -n '3p' "$info_file")"
    [[ -n "$bin_url" && -n "$sha_url" ]] || continue

    _self_curl_github "$bin_url" "${dl_dir}/${art}" "application/octet-stream" >/dev/null 2>&1 || continue
    _self_curl_github "$sha_url" "${dl_dir}/${art}.sha256" "application/octet-stream" >/dev/null 2>&1 || continue
    if [[ -n "$verify_pubkey" ]]; then
      [[ -n "$sig_url" ]] || continue
      _self_curl_github "$sig_url" "${dl_dir}/${art}.sig" "application/octet-stream" >/dev/null 2>&1 || continue
      has_sig=1
    fi

    local verify_rc=0
    if _dk_clip_verify_and_install_downloaded "$dl_dir" "$art" "$bin_path" "$has_sig" "$verify_pubkey"; then
      rm -rf "$dl_dir"
      return 0
    else
      verify_rc=$?
      # Fail closed on checksum/signature/binary verification failure rather than falling through to releases/latest.
      if [[ "$verify_rc" -eq 2 ]]; then
        rm -rf "$dl_dir"
        return 1
      fi
    fi
  done

  rm -rf "$dl_dir"
  return 1
}

_dk_clip_ensure_binary() {
  local quiet="${1:-0}" bin_path="" prebuilt="" prebuilt_ver="" cur_ver="" clip_src="" tmp_bin=""
  local abs_bin_dir="" raw_os="" raw_arch="" build_os="" build_arch="" build_cgo=""
  bin_path="$(_dk_clip_bin_path)"
  mkdir -p "$(dirname "$bin_path")"

  if prebuilt="$(_dk_clip_prebuilt_path 2>/dev/null)"; then
    prebuilt_ver="$("$prebuilt" version --short 2>/dev/null || true)"
    # Only install a prebuilt artifact if it validates and matches CAC_VERSION (prevents stale
    # binaries left in excluded dist/ directories from downgrading ~/.cac/bin/cac-clip).
    if [[ -n "$prebuilt_ver" && ( -z "${CAC_VERSION:-}" || "$prebuilt_ver" == "${CAC_VERSION:-}" ) ]]; then
      if [[ ! -x "$bin_path" ]] || ! cmp -s "$prebuilt" "$bin_path"; then
        if ! _dk_clip_install_binary_atomic "$prebuilt" "$bin_path"; then
          [[ "$quiet" != "1" ]] && _err "Prebuilt cac-clip binary failed validation: ${prebuilt}"
          return 1
        fi
      fi
      return 0
    fi
  fi

  if [[ -x "$bin_path" ]]; then
    cur_ver="$("$bin_path" version --short 2>/dev/null || true)"
    if [[ -n "$cur_ver" && "$cur_ver" == "${CAC_VERSION:-}" ]]; then
      return 0
    fi
  fi

  if clip_src="$(_dk_clip_source_dir 2>/dev/null)" && command -v go >/dev/null 2>&1; then
    [[ "$quiet" != "1" ]] && _info "Building clipboard helper (\033[1mcac-clip\033[0m)..."
    abs_bin_dir="$(cd "$(dirname "$bin_path")" && pwd -P)"
    tmp_bin="${abs_bin_dir}/.$(basename "$bin_path").tmp.$$"
    raw_os="$(uname -s)"
    raw_arch="$(uname -m)"
    case "$raw_os" in
      Darwin) build_os="darwin"; build_cgo="1" ;;
      Linux)  build_os="linux";  build_cgo="0" ;;
      *)      build_os="";       build_cgo="${CGO_ENABLED:-0}" ;;
    esac
    case "$raw_arch" in
      x86_64|amd64)
        if [[ "$build_os" == "darwin" && "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
          build_arch="arm64"
        else
          build_arch="amd64"
        fi
        ;;
      arm64|aarch64) build_arch="arm64" ;;
      *) build_arch="" ;;
    esac
    if (
      cd "$clip_src"
      if [[ -n "$build_os" && -n "$build_arch" ]]; then
        CGO_ENABLED="$build_cgo" GOOS="$build_os" GOARCH="$build_arch" \
          go build -trimpath -ldflags "-s -w -X main.Version=${CAC_VERSION:-dev}" -o "$tmp_bin" .
      else
        go build -trimpath -ldflags "-s -w -X main.Version=${CAC_VERSION:-dev}" -o "$tmp_bin" .
      fi
    ) >/dev/null 2>&1; then
      chmod 0755 "$tmp_bin"
      if "$tmp_bin" version --short >/dev/null 2>&1; then
        mv -f "$tmp_bin" "$bin_path"
        return 0
      fi
    fi
    rm -f "$tmp_bin"
  fi

  if [[ "${CAC_CLIP_DOWNLOAD:-1}" == "1" ]] && _dk_clip_download_release_binary "$bin_path" "$quiet"; then
    return 0
  fi

  if [[ -x "$bin_path" ]] && "$bin_path" version --short >/dev/null 2>&1; then
    return 0
  fi

  [[ "$quiet" != "1" ]] && _err "cac-clip binary is unavailable; ensure GitHub/LAN release access (gh auth / GH_TOKEN) or install Go 1.22+ and run 'cac clip build'"
  return 1
}

_dk_clip_stop() {
  local quiet=0 pid="" pid_file="" sock_file="" hk_file="" target_file=""
  [[ "${1:-}" == "--quiet" ]] && quiet=1
  pid_file="$(_dk_clip_pid_file)"
  sock_file="$(_dk_clip_sock_file)"
  hk_file="$(_dk_clip_hotkey_file)"
  target_file="$(_dk_clip_target_file)"

  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      _dk_clip_pid_is_cac_clip "$pid" || break
      sleep 0.1
    done
    if _dk_clip_pid_is_cac_clip "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$pid_file" "$sock_file" "$hk_file" "$target_file"
    [[ "$quiet" != "1" ]] && _ok "Stopped clipboard sync (pid ${pid})"
    return 0
  fi

  rm -f "$pid_file" "$sock_file" "$hk_file" "$target_file"
  [[ "$quiet" != "1" ]] && _info "Clipboard sync is not running."
  return 0
}

# Reset per-invocation parsed option variables.
_dk_clip_reset_parsed_opts() {
  _clip_opt_mode=""
  _clip_opt_has_docker=0
  _clip_opt_ssh=""
  _clip_opt_user=""
  _clip_opt_port=""
  _clip_opt_identity=""
  _clip_opt_ssh_config=""
  _clip_opt_known_hosts=""
  _clip_opt_host_key_mode=""
  _clip_opt_ssh_cmd=""
  _clip_opt_password_stdin=0
  _clip_opt_docker=""
  _clip_opt_docker_user=""
  _clip_opt_display=""
  _clip_opt_hotkey=""
  _clip_opt_no_hotkey=""
  _clip_opt_allow_paste=""
  _clip_opt_compress_threshold=""
  _clip_opt_remote_dir=""
  _clip_opt_max_file_bytes=""
  _clip_opt_no_save=0
  _clip_opt_no_check=0
  _clip_opt_quiet=0
  _clip_opt_files=()
  _clip_opt_stdin=0
  _clip_opt_quiet_no_image=0
  _clip_opt_force=0
}

# Parse shared clip flags for connect / start / restart / push / check.
# $1: subcommand name ("connect", "start", "push", "check")
_dk_clip_parse_opts() {
  local subcmd="$1" allow_positional=0
  shift
  _dk_clip_reset_parsed_opts
  case "$subcmd" in
    connect|start|check) allow_positional=1 ;;
  esac

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ssh)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--ssh requires <[user@]host[:port]>"; return 1; }
        _clip_opt_mode="ssh"
        _clip_opt_ssh="$1"
        shift
        ;;
      --ssh=*)
        _clip_opt_ssh="${1#--ssh=}"
        [[ -n "$_clip_opt_ssh" && "$_clip_opt_ssh" != -* ]] || { _err "--ssh requires <[user@]host[:port]>"; return 1; }
        _clip_opt_mode="ssh"
        shift
        ;;
      --local)
        _clip_opt_mode="docker"
        _clip_opt_has_docker=1
        shift
        ;;
      --docker)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--docker requires a container name"; return 1; }
        _clip_opt_mode="docker"
        _clip_opt_has_docker=1
        _clip_opt_docker="$1"
        shift
        ;;
      --docker=*)
        _clip_opt_docker="${1#--docker=}"
        [[ -n "$_clip_opt_docker" && "$_clip_opt_docker" != -* ]] || { _err "--docker requires a container name"; return 1; }
        _clip_opt_mode="docker"
        _clip_opt_has_docker=1
        shift
        ;;
      --docker-user)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--docker-user requires a username"; return 1; }
        _clip_opt_docker_user="$1"
        shift
        ;;
      --docker-user=*)
        _clip_opt_docker_user="${1#--docker-user=}"
        [[ -n "$_clip_opt_docker_user" && "$_clip_opt_docker_user" != -* ]] || { _err "--docker-user requires a username"; return 1; }
        shift
        ;;
      -l|--user)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--user requires an SSH username"; return 1; }
        _clip_opt_user="$1"
        shift
        ;;
      --user=*)
        _clip_opt_user="${1#--user=}"
        [[ -n "$_clip_opt_user" && "$_clip_opt_user" != -* ]] || { _err "--user requires an SSH username"; return 1; }
        shift
        ;;
      -p|--port)
        shift
        [[ "${1:-}" =~ ^[0-9]+$ ]] && (( 10#${1} >= 1 && 10#${1} <= 65535 )) || { _err "--port requires an integer between 1 and 65535"; return 1; }
        _clip_opt_port="$1"
        shift
        ;;
      --port=*)
        _clip_opt_port="${1#--port=}"
        [[ "$_clip_opt_port" =~ ^[0-9]+$ ]] && (( 10#${_clip_opt_port} >= 1 && 10#${_clip_opt_port} <= 65535 )) || { _err "--port requires an integer between 1 and 65535"; return 1; }
        shift
        ;;
      -i|--identity)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--identity requires a key file path"; return 1; }
        _clip_opt_identity="$1"
        shift
        ;;
      --identity=*)
        _clip_opt_identity="${1#--identity=}"
        [[ -n "$_clip_opt_identity" && "$_clip_opt_identity" != -* ]] || { _err "--identity requires a key file path"; return 1; }
        shift
        ;;
      --ssh-config)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--ssh-config requires a file path"; return 1; }
        _clip_opt_ssh_config="$1"
        shift
        ;;
      --ssh-config=*)
        _clip_opt_ssh_config="${1#--ssh-config=}"
        [[ -n "$_clip_opt_ssh_config" && "$_clip_opt_ssh_config" != -* ]] || { _err "--ssh-config requires a file path"; return 1; }
        shift
        ;;
      --known-hosts)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--known-hosts requires a file path"; return 1; }
        _clip_opt_known_hosts="$1"
        shift
        ;;
      --known-hosts=*)
        _clip_opt_known_hosts="${1#--known-hosts=}"
        [[ -n "$_clip_opt_known_hosts" && "$_clip_opt_known_hosts" != -* ]] || { _err "--known-hosts requires a file path"; return 1; }
        shift
        ;;
      --host-key-mode)
        shift
        case "${1:-}" in
          accept-new|strict|ignore) _clip_opt_host_key_mode="$1" ;;
          *) _err "--host-key-mode must be accept-new, strict, or ignore"; return 1 ;;
        esac
        shift
        ;;
      --host-key-mode=*)
        _clip_opt_host_key_mode="${1#--host-key-mode=}"
        case "$_clip_opt_host_key_mode" in
          accept-new|strict|ignore) ;;
          *) _err "--host-key-mode must be accept-new, strict, or ignore"; return 1 ;;
        esac
        shift
        ;;
      --insecure-ignore-host-key)
        _clip_opt_host_key_mode="ignore"
        shift
        ;;
      --ssh-cmd)
        _clip_opt_ssh_cmd="1"
        shift
        ;;
      --no-ssh-cmd)
        _clip_opt_ssh_cmd="0"
        shift
        ;;
      --password-stdin)
        _clip_opt_password_stdin=1
        shift
        ;;
      --display)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--display requires an X11 display (e.g. :99)"; return 1; }
        _clip_opt_display="$1"
        shift
        ;;
      --display=*)
        _clip_opt_display="${1#--display=}"
        [[ -n "$_clip_opt_display" && "$_clip_opt_display" != -* ]] || { _err "--display requires an X11 display (e.g. :99)"; return 1; }
        shift
        ;;
      --hotkey)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--hotkey requires a key combination (or 'none')"; return 1; }
        _clip_opt_hotkey="$1"
        case "$_clip_opt_hotkey" in
          none|NONE|off|OFF|disabled|DISABLED) _clip_opt_no_hotkey="1" ;;
          *) _clip_opt_no_hotkey="0" ;;
        esac
        shift
        ;;
      --hotkey=*)
        _clip_opt_hotkey="${1#--hotkey=}"
        [[ -n "$_clip_opt_hotkey" && "$_clip_opt_hotkey" != -* ]] || { _err "--hotkey requires a key combination (or 'none')"; return 1; }
        case "$_clip_opt_hotkey" in
          none|NONE|off|OFF|disabled|DISABLED) _clip_opt_no_hotkey="1" ;;
          *) _clip_opt_no_hotkey="0" ;;
        esac
        shift
        ;;
      --no-hotkey)
        _clip_opt_no_hotkey="1"
        shift
        ;;
      --allow-paste-override)
        _clip_opt_allow_paste="1"
        shift
        ;;
      --compress-threshold)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--compress-threshold requires a size (e.g. 1MB, 512KB, or 0)"; return 1; }
        _dk_clip_validate_compress_threshold "$1" || { _err "Invalid --compress-threshold '$1' (use e.g. 1MB, 512KB, or 0 to disable)"; return 1; }
        _clip_opt_compress_threshold="$1"
        shift
        ;;
      --compress-threshold=*)
        _clip_opt_compress_threshold="${1#--compress-threshold=}"
        _dk_clip_validate_compress_threshold "$_clip_opt_compress_threshold" || { _err "Invalid --compress-threshold '$_clip_opt_compress_threshold' (use e.g. 1MB, 512KB, or 0 to disable)"; return 1; }
        shift
        ;;
      --remote-dir)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--remote-dir requires an absolute Unix path (e.g. /tmp/cac-clip/files)"; return 1; }
        _dk_clip_validate_remote_dir "$1" || { _err "Invalid --remote-dir '$1' (must be an absolute Unix path without '..' and not '/')"; return 1; }
        _clip_opt_remote_dir="$1"
        shift
        ;;
      --remote-dir=*)
        _clip_opt_remote_dir="${1#--remote-dir=}"
        _dk_clip_validate_remote_dir "$_clip_opt_remote_dir" || { _err "Invalid --remote-dir '$_clip_opt_remote_dir' (must be an absolute Unix path without '..' and not '/')"; return 1; }
        shift
        ;;
      --max-file-bytes)
        shift
        [[ -n "${1:-}" && "${1:-}" != -* ]] || { _err "--max-file-bytes requires a size (e.g. 50MB, 10MB, up to 128MiB)"; return 1; }
        _dk_clip_validate_max_file_bytes "$1" || { _err "Invalid --max-file-bytes '$1' (use e.g. 50MB, 10MB, up to 128MiB)"; return 1; }
        _clip_opt_max_file_bytes="$1"
        shift
        ;;
      --max-file-bytes=*)
        _clip_opt_max_file_bytes="${1#--max-file-bytes=}"
        _dk_clip_validate_max_file_bytes "$_clip_opt_max_file_bytes" || { _err "Invalid --max-file-bytes '$_clip_opt_max_file_bytes' (use e.g. 50MB, 10MB, up to 128MiB)"; return 1; }
        shift
        ;;
      --no-save)
        _clip_opt_no_save=1
        shift
        ;;
      --no-check)
        if [[ "$subcmd" != "connect" ]]; then
          _err "Unknown option for cac clip ${subcmd}: $1"
          return 1
        fi
        _clip_opt_no_check=1
        shift
        ;;
      --quiet)
        _clip_opt_quiet=1
        shift
        ;;
      --file)
        if [[ "$subcmd" != "push" ]]; then
          _err "Unknown option for cac clip ${subcmd}: $1"
          return 1
        fi
        shift
        [[ -n "${1:-}" ]] || { _err "--file requires a file path"; return 1; }
        _clip_opt_files+=("$1")
        shift
        ;;
      --file=*)
        if [[ "$subcmd" != "push" ]]; then
          _err "Unknown option for cac clip ${subcmd}: $1"
          return 1
        fi
        local _fval="${1#--file=}"
        [[ -n "$_fval" ]] || { _err "--file requires a file path"; return 1; }
        _clip_opt_files+=("$_fval")
        shift
        ;;
      --stdin)
        if [[ "$subcmd" != "push" ]]; then
          _err "Unknown option for cac clip ${subcmd}: $1"
          return 1
        fi
        _clip_opt_stdin=1
        shift
        ;;
      --quiet-no-image)
        if [[ "$subcmd" != "push" ]]; then
          _err "Unknown option for cac clip ${subcmd}: $1"
          return 1
        fi
        _clip_opt_quiet_no_image=1
        shift
        ;;
      -f|--force)
        if [[ "$subcmd" != "push" ]]; then
          _err "Unknown option for cac clip ${subcmd}: $1"
          return 1
        fi
        _clip_opt_force=1
        shift
        ;;
      -*)
        _err "Unknown option for cac clip ${subcmd}: $1"
        return 1
        ;;
      *)
        if [[ "$allow_positional" -eq 1 && -z "$_clip_opt_ssh" && "$_clip_opt_mode" != "docker" ]]; then
          _clip_opt_mode="ssh"
          _clip_opt_ssh="$1"
          shift
        else
          _err "Unexpected argument for cac clip ${subcmd}: $1"
          return 1
        fi
        ;;
    esac
  done

  if [[ "$_clip_opt_has_docker" -eq 1 && -n "$_clip_opt_ssh" ]]; then
    _err "Specify either --ssh or --local/--docker, not both"
    return 1
  fi
  if [[ ${#_clip_opt_files[@]} -gt 0 && "$_clip_opt_stdin" -eq 1 ]]; then
    _err "Specify either --file or --stdin, not both"
    return 1
  fi
  return 0
}

# Probe whether a local Docker workstation container is configured/running without requiring Docker.
# Sets _clip_local_docker_has_env, _clip_local_docker_state, _clip_local_container, _clip_local_user.
_dk_clip_probe_local_docker() {
  _clip_local_docker_has_env=0
  _clip_local_docker_state="unavailable"
  _clip_local_container="boris-main"
  _clip_local_user="cherny"

  local ddir=""
  ddir="$(_docker_dir 2>/dev/null || true)"
  if [[ -n "$ddir" && -f "${ddir}/.env" ]]; then
    _clip_local_docker_has_env=1
  fi

  if declare -F _dk_init_readonly >/dev/null 2>&1; then
    _dk_init_readonly >/dev/null 2>&1 || return 1
  elif declare -F _dk_init >/dev/null 2>&1; then
    _dk_init >/dev/null 2>&1 || return 1
  else
    return 1
  fi
  if [[ -n "${_dk_env_file:-}" && -f "${_dk_env_file}" ]]; then
    _clip_local_docker_has_env=1
  fi
  _dk_load_env >/dev/null 2>&1 || true

  _clip_local_container="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)}"
  _clip_local_container="${_clip_local_container:-boris-main}"
  _clip_local_user="$(_dk_runtime_user_name 2>/dev/null || printf 'cherny')"
  _clip_local_docker_state="$(_dk_container_state 2>/dev/null || printf 'not created')"
  [[ "$_clip_local_docker_state" == "running" ]]
}

# Resolve effective clipboard mode and connection parameters from CLI opts, env, saved clip.env, or local Docker.
# Sets:
#   _clip_eff_mode ("ssh" or "docker")
#   _clip_eff_ssh, _clip_eff_user, _clip_eff_port, _clip_eff_identity, _clip_eff_ssh_config,
#   _clip_eff_known_hosts, _clip_eff_host_key_mode, _clip_eff_ssh_cmd, _clip_eff_display,
#   _clip_eff_hotkey, _clip_eff_no_hotkey, _clip_eff_allow_paste,
#   _clip_eff_container, _clip_eff_docker_user, _clip_eff_target_key, _clip_eff_should_save_ssh
_dk_clip_resolve_effective_config() {
  local quiet="${1:-0}" require_running_local="${2:-1}"
  local saved_mode="" saved_ssh="" switching_ssh_target=0

  _dk_clip_conf_cache_ensure "$(_dk_clip_conf_file)" >/dev/null 2>&1 || true
  _dk_clip_conf_get_into CAC_CLIP_MODE saved_mode
  _dk_clip_conf_get_into CAC_CLIP_SSH saved_ssh

  _clip_eff_mode=""
  _clip_eff_should_save_ssh=0
  _clip_eff_switching_ssh_target=0

  if [[ "$_clip_opt_mode" == "docker" ]]; then
    _clip_eff_mode="docker"
  elif [[ "$_clip_opt_mode" == "ssh" || -n "$_clip_opt_ssh" ]]; then
    _clip_eff_mode="ssh"
    [[ "$_clip_opt_no_save" -eq 0 ]] && _clip_eff_should_save_ssh=1
  elif [[ -n "${CAC_CLIP_SSH:-}" ]]; then
    _clip_eff_mode="ssh"
  elif [[ "$saved_mode" == "ssh" && -n "$saved_ssh" ]]; then
    _clip_eff_mode="ssh"
  elif [[ "$saved_mode" == "docker" ]]; then
    _clip_eff_mode="docker"
  elif [[ -n "$saved_ssh" ]]; then
    _clip_eff_mode="ssh"
  fi

  if [[ "$_clip_eff_mode" == "ssh" ]]; then
    _clip_eff_ssh="${_clip_opt_ssh:-${CAC_CLIP_SSH:-$saved_ssh}}"
    if [[ -z "$_clip_eff_ssh" ]]; then
      [[ "$quiet" != "1" ]] && _err "Missing SSH target. Pass --ssh <[user@]host[:port]> (e.g. cac clip start --ssh cherny@<host-ip>:2222)"
      return 1
    fi
    if [[ -n "$_clip_opt_ssh" && -n "$saved_ssh" && "$_clip_opt_ssh" != "$saved_ssh" ]]; then
      switching_ssh_target=1
      _clip_eff_switching_ssh_target=1
    fi

    if [[ "$switching_ssh_target" -eq 1 ]]; then
      _clip_eff_user="${_clip_opt_user:-${CAC_CLIP_SSH_USER:-}}"
      _clip_eff_port="${_clip_opt_port:-${CAC_CLIP_SSH_PORT:-}}"
      _clip_eff_identity="${_clip_opt_identity:-${CAC_CLIP_SSH_IDENTITY:-}}"
      _clip_eff_ssh_config="${_clip_opt_ssh_config:-${CAC_CLIP_SSH_CONFIG:-}}"
      _clip_eff_known_hosts="${_clip_opt_known_hosts:-${CAC_CLIP_KNOWN_HOSTS:-}}"
      _clip_eff_host_key_mode="${_clip_opt_host_key_mode:-${CAC_CLIP_HOST_KEY_MODE:-}}"
      _clip_eff_ssh_cmd="${_clip_opt_ssh_cmd:-${CAC_CLIP_SSH_CMD:-0}}"
      _clip_eff_display="${_clip_opt_display:-${CAC_CLIP_DISPLAY:-}}"
      _clip_eff_remote_dir="${_clip_opt_remote_dir:-${CAC_CLIP_REMOTE_DIR:-$(_dk_clip_default_remote_dir)}}"
    else
      _clip_eff_user="${_clip_opt_user:-${CAC_CLIP_SSH_USER:-$(_dk_clip_conf_get CAC_CLIP_SSH_USER)}}"
      _clip_eff_port="${_clip_opt_port:-${CAC_CLIP_SSH_PORT:-$(_dk_clip_conf_get CAC_CLIP_SSH_PORT)}}"
      _clip_eff_identity="${_clip_opt_identity:-${CAC_CLIP_SSH_IDENTITY:-$(_dk_clip_conf_get CAC_CLIP_SSH_IDENTITY)}}"
      _clip_eff_ssh_config="${_clip_opt_ssh_config:-${CAC_CLIP_SSH_CONFIG:-$(_dk_clip_conf_get CAC_CLIP_SSH_CONFIG)}}"
      _clip_eff_known_hosts="${_clip_opt_known_hosts:-${CAC_CLIP_KNOWN_HOSTS:-$(_dk_clip_conf_get CAC_CLIP_KNOWN_HOSTS)}}"
      _clip_eff_host_key_mode="${_clip_opt_host_key_mode:-${CAC_CLIP_HOST_KEY_MODE:-$(_dk_clip_conf_get CAC_CLIP_HOST_KEY_MODE)}}"
      _clip_eff_ssh_cmd="${_clip_opt_ssh_cmd:-${CAC_CLIP_SSH_CMD:-$(_dk_clip_conf_get CAC_CLIP_SSH_CMD)}}"
      _clip_eff_display="${_clip_opt_display:-${CAC_CLIP_DISPLAY:-$(_dk_clip_conf_get CAC_CLIP_DISPLAY)}}"
      _clip_eff_remote_dir="${_clip_opt_remote_dir:-$(_dk_clip_effective_remote_dir)}"
    fi
    _clip_eff_ssh_cmd="${_clip_eff_ssh_cmd:-0}"
    _clip_eff_no_hotkey="${_clip_opt_no_hotkey:-${CAC_CLIP_NO_HOTKEY:-$(_dk_clip_conf_get CAC_CLIP_NO_HOTKEY)}}"
    _clip_eff_no_hotkey="${_clip_eff_no_hotkey:-0}"
    _clip_eff_hotkey="${_clip_opt_hotkey:-${CAC_CLIP_HOTKEY:-$(_dk_clip_conf_get CAC_CLIP_HOTKEY)}}"
    [[ -n "$_clip_eff_hotkey" ]] || _clip_eff_hotkey="$(_dk_clip_default_hotkey)"
    _clip_eff_allow_paste="${_clip_opt_allow_paste:-${CAC_CLIP_ALLOW_PASTE_OVERRIDE:-$(_dk_clip_conf_get CAC_CLIP_ALLOW_PASTE_OVERRIDE)}}"
    _clip_eff_allow_paste="${_clip_eff_allow_paste:-0}"
    _clip_eff_compress_threshold="${_clip_opt_compress_threshold:-$(_dk_clip_effective_compress_threshold)}"
    _clip_eff_max_file_bytes="${_clip_opt_max_file_bytes:-$(_dk_clip_effective_max_file_bytes)}"
    _clip_eff_container=""
    _clip_eff_docker_user=""
    _clip_eff_target_key="ssh:${_clip_eff_ssh}|u=${_clip_eff_user}|p=${_clip_eff_port}|i=${_clip_eff_identity}|c=${_clip_eff_ssh_config}|k=${_clip_eff_known_hosts}|m=${_clip_eff_host_key_mode}|cmd=${_clip_eff_ssh_cmd}|d=${_clip_eff_display}"
    return 0
  fi

  # Otherwise check local Docker container availability.
  local local_running=0
  if _dk_clip_probe_local_docker; then
    local_running=1
  fi

  if [[ "$_clip_eff_mode" == "docker" || "$local_running" -eq 1 || ( -n "$_clip_opt_docker" && "$require_running_local" -eq 0 ) ]]; then
    _clip_eff_mode="docker"
    if [[ "$require_running_local" -eq 1 && -z "$_clip_opt_docker" && "$local_running" -ne 1 ]]; then
      if [[ "$quiet" != "1" ]]; then
        if ! command -v docker >/dev/null 2>&1; then
          _err "Local Docker is not installed on this machine."
          _info "For remote SSH clipboard sync (no local Docker required), run:"
          printf '  cac clip start --ssh cherny@<host-ip>:2222\n' >&2
        else
          _err "Main container is not running (state: ${_clip_local_docker_state}); start it first with: cac docker start"
        fi
      fi
      return 1
    fi
    _clip_eff_container="${_clip_opt_docker:-${_clip_local_container:-boris-main}}"
    _clip_eff_docker_user="${_clip_opt_docker_user:-${_clip_local_user:-cherny}}"
    local caller_display="" caller_no_hk="" saved_no_hk="" env_no_hk="" caller_allow_paste="" saved_allow_paste="" env_allow_paste=""
    caller_display="$(_dk_clip_caller_env CAC_CLIP_DISPLAY)"
    _clip_eff_display="${_clip_opt_display:-${caller_display:-$(_dk_clip_read_docker_env_optional CAC_CLIP_DISPLAY)}}"
    caller_no_hk="$(_dk_clip_caller_env CAC_CLIP_NO_HOTKEY)"
    saved_no_hk="$(_dk_clip_conf_get CAC_CLIP_NO_HOTKEY)"
    env_no_hk="$(_dk_clip_read_docker_env_optional CAC_CLIP_NO_HOTKEY)"
    _clip_eff_no_hotkey="${_clip_opt_no_hotkey:-${caller_no_hk:-${saved_no_hk:-${env_no_hk:-0}}}}"
    _clip_eff_hotkey="${_clip_opt_hotkey:-$(_dk_clip_effective_hotkey)}"
    if [[ "$_clip_eff_no_hotkey" != "1" && "$_clip_eff_hotkey" == "disabled" ]]; then
      _clip_eff_hotkey="$(_dk_clip_default_hotkey)"
    fi
    caller_allow_paste="$(_dk_clip_caller_env CAC_CLIP_ALLOW_PASTE_OVERRIDE)"
    saved_allow_paste="$(_dk_clip_conf_get CAC_CLIP_ALLOW_PASTE_OVERRIDE)"
    env_allow_paste="$(_dk_clip_read_docker_env_optional CAC_CLIP_ALLOW_PASTE_OVERRIDE)"
    _clip_eff_allow_paste="${_clip_opt_allow_paste:-${caller_allow_paste:-${saved_allow_paste:-${env_allow_paste:-0}}}}"
    _clip_eff_compress_threshold="${_clip_opt_compress_threshold:-$(_dk_clip_effective_compress_threshold)}"
    _clip_eff_remote_dir="${_clip_opt_remote_dir:-$(_dk_clip_effective_remote_dir)}"
    _clip_eff_max_file_bytes="${_clip_opt_max_file_bytes:-$(_dk_clip_effective_max_file_bytes)}"
    _clip_eff_target_key="docker:${_clip_eff_container}|u=${_clip_eff_docker_user}|d=${_clip_eff_display}"
    return 0
  fi

  if [[ "$quiet" != "1" ]]; then
    if [[ "$_clip_local_docker_has_env" -eq 1 && "$_clip_local_docker_state" != "unavailable" ]]; then
      _err "Main container is not running (state: ${_clip_local_docker_state}), and no remote SSH target is configured."
      _info "Start local container: \033[1mcac docker start\033[0m"
      _info "Or sync to a remote host: \033[1mcac clip start --ssh cherny@<host-ip>:2222\033[0m"
    else
      _err "No remote SSH target configured yet (and no local cac container is running)."
      _info "Configure & start background hotkey sync:"
      printf '  cac clip start --ssh cherny@<host-ip>:2222\n' >&2
      _info "Or push clipboard image once via command:"
      printf '  cac clip push --ssh cherny@<host-ip>:2222\n' >&2
    fi
  fi
  return 1
}

_dk_clip_build_target_args() {
  _clip_target_args=()
  if [[ "$_clip_eff_mode" == "ssh" ]]; then
    _clip_target_args+=(--ssh "$_clip_eff_ssh")
    [[ -n "$_clip_eff_user" ]] && _clip_target_args+=(--user "$_clip_eff_user")
    [[ -n "$_clip_eff_port" ]] && _clip_target_args+=(--port "$_clip_eff_port")
    [[ -n "$_clip_eff_identity" ]] && _clip_target_args+=(--identity "$_clip_eff_identity")
    [[ -n "$_clip_eff_ssh_config" ]] && _clip_target_args+=(--ssh-config "$_clip_eff_ssh_config")
    [[ -n "$_clip_eff_known_hosts" ]] && _clip_target_args+=(--known-hosts "$_clip_eff_known_hosts")
    [[ -n "$_clip_eff_host_key_mode" ]] && _clip_target_args+=(--host-key-mode "$_clip_eff_host_key_mode")
    [[ "$_clip_eff_ssh_cmd" == "1" ]] && _clip_target_args+=(--ssh-cmd)
    [[ -n "$_clip_eff_display" ]] && _clip_target_args+=(--display "$_clip_eff_display")
  else
    _clip_target_args+=(--docker "$_clip_eff_container" --docker-user "$_clip_eff_docker_user" --clean-docker-env)
    [[ -n "$_clip_eff_display" ]] && _clip_target_args+=(--display "$_clip_eff_display")
  fi
  return 0
}

_dk_clip_persist_ssh_config() {
  local -a batch_ops=(
    set CAC_CLIP_MODE "ssh"
    set CAC_CLIP_SSH "$_clip_eff_ssh"
  )
  local pair key val default_rd=""
  for pair in \
    "CAC_CLIP_SSH_USER:${_clip_eff_user}" \
    "CAC_CLIP_SSH_PORT:${_clip_eff_port}" \
    "CAC_CLIP_SSH_IDENTITY:${_clip_eff_identity}" \
    "CAC_CLIP_SSH_CONFIG:${_clip_eff_ssh_config}" \
    "CAC_CLIP_KNOWN_HOSTS:${_clip_eff_known_hosts}" \
    "CAC_CLIP_HOST_KEY_MODE:${_clip_eff_host_key_mode}" \
    "CAC_CLIP_DISPLAY:${_clip_eff_display}"
  do
    key="${pair%%:*}"
    val="${pair#*:}"
    if [[ -n "$val" ]]; then
      batch_ops+=(set "$key" "$val")
    else
      batch_ops+=(del "$key")
    fi
  done

  if [[ "$_clip_eff_ssh_cmd" == "1" ]]; then
    batch_ops+=(set CAC_CLIP_SSH_CMD "1")
  else
    batch_ops+=(del CAC_CLIP_SSH_CMD)
  fi

  if [[ -n "$_clip_opt_hotkey" ]]; then
    batch_ops+=(set CAC_CLIP_HOTKEY "$_clip_opt_hotkey")
  fi
  if [[ -n "$_clip_opt_no_hotkey" ]]; then
    if [[ "$_clip_opt_no_hotkey" == "1" ]]; then
      batch_ops+=(set CAC_CLIP_NO_HOTKEY "1")
    else
      batch_ops+=(del CAC_CLIP_NO_HOTKEY)
    fi
  fi
  if [[ "$_clip_opt_allow_paste" == "1" ]]; then
    batch_ops+=(set CAC_CLIP_ALLOW_PASTE_OVERRIDE "1")
  fi
  if [[ -n "$_clip_opt_compress_threshold" ]]; then
    batch_ops+=(set CAC_CLIP_COMPRESS_THRESHOLD "$_clip_opt_compress_threshold")
  fi
  if [[ -n "$_clip_opt_remote_dir" ]]; then
    default_rd="$(_dk_clip_default_remote_dir)"
    if [[ "$_clip_opt_remote_dir" != "$default_rd" ]]; then
      batch_ops+=(set CAC_CLIP_REMOTE_DIR "$_clip_opt_remote_dir")
    else
      batch_ops+=(del CAC_CLIP_REMOTE_DIR)
    fi
  elif [[ "${_clip_eff_switching_ssh_target:-0}" == "1" ]]; then
    default_rd="$(_dk_clip_default_remote_dir)"
    if [[ -n "${CAC_CLIP_REMOTE_DIR:-}" && "$CAC_CLIP_REMOTE_DIR" != "$default_rd" ]]; then
      batch_ops+=(set CAC_CLIP_REMOTE_DIR "$CAC_CLIP_REMOTE_DIR")
    else
      batch_ops+=(del CAC_CLIP_REMOTE_DIR)
    fi
  fi
  if [[ -n "$_clip_opt_max_file_bytes" ]]; then
    batch_ops+=(set CAC_CLIP_MAX_FILE_BYTES "$_clip_opt_max_file_bytes")
  fi
  _dk_clip_conf_batch "${batch_ops[@]}"
}

_dk_clip_is_auth_prompt_error() {
  local msg="$1"
  case "$msg" in
    *"no SSH password provided"*|*"unable to authenticate"*|*"interactive SSH prompt unsupported"*|*"Permission denied"*)
      return 0
      ;;
  esac
  return 1
}

_dk_clip_start() {
  _dk_clip_parse_opts "start" "$@" || return 1
  local quiet="$_clip_opt_quiet"
  local bin_path="" pid_file="" log_file="" sock_file="" hk_file="" target_file="" pid=""

  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config "$quiet" 1 || return 1
  _dk_clip_validate_effective_compress_threshold "" "$_clip_eff_compress_threshold" "$quiet" || return 1
  if ! _dk_clip_validate_remote_dir "$_clip_eff_remote_dir"; then
    [[ "$quiet" != "1" ]] && _err "Invalid remote directory '${_clip_eff_remote_dir}' (must be an absolute Unix path without '..' and not '/')"
    return 1
  fi
  if ! _dk_clip_validate_max_file_bytes "$_clip_eff_max_file_bytes"; then
    [[ "$quiet" != "1" ]] && _err "Invalid max file bytes '${_clip_eff_max_file_bytes}' (use e.g. 50MB, 10MB, up to 128MiB)"
    return 1
  fi
  if [[ "$_clip_eff_no_hotkey" != "1" ]]; then
    local hk_err=""
    if ! hk_err="$(_dk_clip_validate_hotkey "$_clip_eff_hotkey" "$_clip_eff_allow_paste")"; then
      [[ "$quiet" != "1" ]] && _err "Invalid hotkey '${_clip_eff_hotkey}': ${hk_err}"
      return 1
    fi
  fi
  _dk_clip_ensure_binary "$quiet" || return 1

  bin_path="$(_dk_clip_bin_path)"
  _dk_clip_validate_effective_compress_threshold "$bin_path" "$_clip_eff_compress_threshold" "$quiet" || return 1
  pid_file="$(_dk_clip_pid_file)"
  log_file="$(_dk_clip_log_file)"
  sock_file="$(_dk_clip_sock_file)"
  hk_file="$(_dk_clip_hotkey_file)"
  target_file="$(_dk_clip_target_file)"
  _dk_clip_build_target_args

  local has_pw=0 ssh_pw="" probe_err_file="" probe_err="" check_ok=0
  if [[ "$_clip_eff_mode" == "ssh" ]]; then
    if [[ "$_clip_opt_password_stdin" -eq 1 ]]; then
      IFS= read -r ssh_pw || true
      ssh_pw="${ssh_pw%$'\r'}"
      has_pw=1
    elif [[ -n "${CAC_CLIP_SSH_PASSWORD:-}" ]]; then
      ssh_pw="$CAC_CLIP_SSH_PASSWORD"
      has_pw=1
    fi

    probe_err_file="$(mktemp "${TMPDIR:-/tmp}/cac-clip-probe.XXXXXX")" || return 1
    if [[ "$has_pw" -eq 1 ]]; then
      if printf '%s\n' "$ssh_pw" | env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" check "${_clip_target_args[@]}" --password-stdin >/dev/null 2>"$probe_err_file"; then
        check_ok=1
      fi
    else
      if env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" check "${_clip_target_args[@]}" </dev/null >/dev/null 2>"$probe_err_file"; then
        check_ok=1
      else
        probe_err="$(cat "$probe_err_file" 2>/dev/null || true)"
        if _dk_clip_is_auth_prompt_error "$probe_err"; then
          if [[ "$_clip_eff_ssh_cmd" == "1" ]]; then
            rm -f "$probe_err_file"
            [[ "$quiet" != "1" ]] && {
              _err "Background --ssh-cmd mode requires non-interactive SSH key, ssh-agent, or ControlMaster auth."
              _info "Omit --ssh-cmd (or pass --no-ssh-cmd) to use built-in persistent SSH password auth."
            }
            return 1
          fi
          if [[ "$quiet" != "1" && -t 0 ]]; then
            printf '%s SSH password: ' "$_clip_eff_ssh" >&2
            IFS= read -r -s ssh_pw || true
            printf '\n' >&2
            if [[ -z "$ssh_pw" ]]; then
              rm -f "$probe_err_file"
              _err "Empty SSH password; aborted."
              return 1
            fi
            has_pw=1
            if printf '%s\n' "$ssh_pw" | env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" check "${_clip_target_args[@]}" --password-stdin >/dev/null 2>"$probe_err_file"; then
              check_ok=1
            fi
          fi
        fi
      fi
    fi

    if [[ "$check_ok" -ne 1 ]]; then
      probe_err="$(cat "$probe_err_file" 2>/dev/null || true)"
      rm -f "$probe_err_file"
      ssh_pw=""
      unset ssh_pw
      if [[ "$quiet" != "1" ]]; then
        _err "Failed to connect to remote SSH clipboard target (${_clip_eff_ssh})."
        [[ -n "$probe_err" ]] && printf '%s\n' "$probe_err" >&2
      fi
      return 1
    fi
    rm -f "$probe_err_file"

    if [[ "$_clip_eff_should_save_ssh" -eq 1 ]]; then
      _dk_clip_persist_ssh_config || {
        ssh_pw=""
        unset ssh_pw
        return 1
      }
    elif [[ "$_clip_opt_no_save" -eq 0 ]]; then
      if [[ -n "$_clip_opt_hotkey" ]]; then
        _dk_clip_conf_set CAC_CLIP_HOTKEY "$_clip_opt_hotkey" || { ssh_pw=""; unset ssh_pw; return 1; }
      fi
      if [[ -n "$_clip_opt_no_hotkey" ]]; then
        if [[ "$_clip_opt_no_hotkey" == "1" ]]; then
          _dk_clip_conf_set CAC_CLIP_NO_HOTKEY "1" || { ssh_pw=""; unset ssh_pw; return 1; }
        else
          _dk_clip_conf_delete CAC_CLIP_NO_HOTKEY || { ssh_pw=""; unset ssh_pw; return 1; }
        fi
      fi
      if [[ "$_clip_opt_allow_paste" == "1" ]]; then
        _dk_clip_conf_set CAC_CLIP_ALLOW_PASTE_OVERRIDE "1" || { ssh_pw=""; unset ssh_pw; return 1; }
      fi
      if [[ -n "$_clip_opt_compress_threshold" ]]; then
        _dk_clip_conf_set CAC_CLIP_COMPRESS_THRESHOLD "$_clip_opt_compress_threshold" || { ssh_pw=""; unset ssh_pw; return 1; }
      fi
      if [[ -n "$_clip_opt_remote_dir" ]]; then
        _dk_clip_conf_set CAC_CLIP_REMOTE_DIR "$_clip_opt_remote_dir" || { ssh_pw=""; unset ssh_pw; return 1; }
      fi
      if [[ -n "$_clip_opt_max_file_bytes" ]]; then
        _dk_clip_conf_set CAC_CLIP_MAX_FILE_BYTES "$_clip_opt_max_file_bytes" || { ssh_pw=""; unset ssh_pw; return 1; }
      fi
    fi
  elif [[ "$_clip_eff_mode" == "docker" && "$_clip_opt_no_save" -eq 0 ]]; then
    if [[ "$_clip_opt_mode" == "docker" && -n "$(_dk_clip_conf_get CAC_CLIP_MODE)" ]]; then
      _dk_clip_conf_set CAC_CLIP_MODE "docker" || true
    fi
    if [[ -n "$_clip_opt_hotkey" ]]; then
      _dk_clip_conf_set CAC_CLIP_HOTKEY "$_clip_opt_hotkey" || return 1
    fi
    if [[ -n "$_clip_opt_no_hotkey" ]]; then
      _dk_clip_conf_set CAC_CLIP_NO_HOTKEY "$_clip_opt_no_hotkey" || return 1
    fi
    if [[ -n "$_clip_opt_allow_paste" ]]; then
      _dk_clip_conf_set CAC_CLIP_ALLOW_PASTE_OVERRIDE "$_clip_opt_allow_paste" || return 1
    fi
    if [[ -n "$_clip_opt_compress_threshold" ]]; then
      _dk_clip_conf_set CAC_CLIP_COMPRESS_THRESHOLD "$_clip_opt_compress_threshold" || return 1
    fi
    if [[ -n "$_clip_opt_remote_dir" ]]; then
      _dk_clip_conf_set CAC_CLIP_REMOTE_DIR "$_clip_opt_remote_dir" || return 1
    fi
    if [[ -n "$_clip_opt_max_file_bytes" ]]; then
      _dk_clip_conf_set CAC_CLIP_MAX_FILE_BYTES "$_clip_opt_max_file_bytes" || return 1
    fi
  fi

  local -a daemon_args=("${_clip_target_args[@]}" --socket "$sock_file" --compress-threshold "$_clip_eff_compress_threshold" --remote-dir "$_clip_eff_remote_dir" --max-file-bytes "$_clip_eff_max_file_bytes")
  local hk_label="$_clip_eff_hotkey"
  if [[ "$_clip_eff_no_hotkey" == "1" ]]; then
    daemon_args+=(--no-hotkey)
    hk_label="disabled"
  else
    daemon_args+=(--hotkey "$_clip_eff_hotkey")
  fi
  [[ "$_clip_eff_allow_paste" == "1" ]] && daemon_args+=(--allow-paste-override)

  _dk_clip_stop --quiet || true
  mkdir -p "$(dirname "$pid_file")"
  : > "$log_file"
  chmod 600 "$log_file" 2>/dev/null || true

  if [[ "$has_pw" -eq 1 ]]; then
    printf '%s\n' "$ssh_pw" | nohup env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" daemon "${daemon_args[@]}" --password-stdin >>"$log_file" 2>&1 &
    pid=$!
    ssh_pw=""
    unset ssh_pw
  else
    nohup env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" daemon "${daemon_args[@]}" >>"$log_file" 2>&1 </dev/null &
    pid=$!
  fi

  local ready=0
  for _ in $(seq 1 50); do
    if ! kill -0 "$pid" 2>/dev/null; then
      ready=0
      break
    fi
    if [[ -S "$sock_file" ]] && grep -q 'connected target=' "$log_file" 2>/dev/null; then
      ready=1
      break
    fi
    sleep 0.1
  done

  if _dk_clip_pid_is_cac_clip "$pid" && [[ "$ready" -eq 1 || -S "$sock_file" ]]; then
    printf '%s\n' "$pid" > "$pid_file"
    if grep -q 'hotkey=disabled' "$log_file" 2>/dev/null; then
      hk_label="disabled"
    fi
    printf '%s\n' "$hk_label" > "$hk_file"
    printf '%s\n%s\n%s\n%s\n' "$_clip_eff_target_key" "$_clip_eff_compress_threshold" "$_clip_eff_remote_dir" "$_clip_eff_max_file_bytes" > "$target_file"
    if [[ "$quiet" != "1" ]]; then
      if [[ "$hk_label" == "disabled" ]]; then
        _ok "Clipboard sync running (pid ${pid}, target: \033[1m${_clip_eff_target_key%%|*}\033[0m, command mode: \033[1mcac clip push\033[0m)"
      else
        _ok "Clipboard sync running (pid ${pid}, target: \033[1m${_clip_eff_target_key%%|*}\033[0m, hotkey: \033[1m${hk_label}\033[0m, image+file)"
      fi
    fi
    return 0
  fi

  if _dk_clip_pid_is_cac_clip "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  rm -f "$pid_file" "$sock_file" "$hk_file" "$target_file"
  if [[ "$quiet" != "1" ]]; then
    _err "Clipboard sync failed to stay running."
    [[ -s "$log_file" ]] && tail -n 10 "$log_file" >&2 || true
  fi
  return 1
}

_dk_clip_autostart_if_supported() {
  local desktop_enabled="" mode="" pid="" hotkey="" log_file="" saved_mode=""
  desktop_enabled="${CAC_ENABLE_DESKTOP:-$(_dk_read_env CAC_ENABLE_DESKTOP)}"
  desktop_enabled="${desktop_enabled:-1}"
  [[ "$desktop_enabled" == "1" ]] || return 0

  # Do not clobber an explicit remote-SSH client configuration on the same user account.
  _dk_clip_conf_cache_ensure "$(_dk_clip_conf_file)" >/dev/null 2>&1 || true
  _dk_clip_conf_get_into CAC_CLIP_MODE saved_mode
  if [[ "$saved_mode" == "ssh" ]]; then
    return 0
  fi

  mode="$(_dk_clip_autostart_mode)"
  case "$mode" in
    0|false|False|FALSE|off|OFF|disabled)
      return 0
      ;;
    auto|"")
      _dk_clip_host_has_desktop || return 0
      ;;
    1|true|True|TRUE|on|ON|always)
      ;;
    *)
      _warn "Unknown CAC_CLIP_AUTOSTART value '${mode}'; skipping clipboard autostart"
      return 0
      ;;
  esac

  hotkey="$(_dk_clip_effective_hotkey)"
  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    _ok "Clipboard sync: running (pid ${pid}, hotkey: $(_dk_clip_running_hotkey), image+file)"
    return 0
  fi

  log_file="$(_dk_clip_log_file)"
  if _dk_clip_start --local --no-save --quiet; then
    pid="$(_dk_clip_read_pid 2>/dev/null || true)"
    _ok "Clipboard sync: running (pid ${pid:-?}, hotkey: $(_dk_clip_running_hotkey), image+file)"
  else
    _warn "Host clipboard hotkey sync skipped/unavailable (see ${log_file} or run: cac clip status)"
  fi
  return 0
}

_dk_clip_remote_command_hint() {
  local ssh_port runtime_user connect_host
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_clip_read_docker_env_optional CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"
  runtime_user="${CAC_FAKE_USER:-$(_dk_clip_read_docker_env_optional CAC_FAKE_USER)}"
  runtime_user="${runtime_user:-cherny}"
  if declare -F _dk_ssh_connect_host >/dev/null 2>&1 && [[ -n "${_dk_env_file:-}" && -f "${_dk_env_file}" ]]; then
    connect_host="$(_dk_ssh_connect_host)"
  else
    connect_host="<host-ip>"
  fi
  printf 'cac clip start --ssh %s@%s:%s  (Windows: cac-clip.exe --ssh %s@%s:%s)\n' \
    "$runtime_user" "$connect_host" "$ssh_port" "$runtime_user" "$connect_host" "$ssh_port"
}

_dk_clip_cmd_connect() {
  _dk_clip_parse_opts "connect" "$@" || return 1
  if [[ -z "$_clip_opt_ssh" && -z "${CAC_CLIP_SSH:-}" ]]; then
    _err "Usage: cac clip connect <[user@]host[:port]> [--port <p>] [--identity <key>] [--hotkey <combo>]"
    return 1
  fi
  _clip_opt_mode="ssh"
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config 0 0 || return 1

  if [[ "$_clip_opt_no_check" -eq 0 ]]; then
    _dk_clip_ensure_binary 0 || return 1
    local bin_path
    bin_path="$(_dk_clip_bin_path)"
    _dk_clip_build_target_args
    local -a check_args=("${_clip_target_args[@]}")
    [[ "$_clip_opt_password_stdin" -eq 1 ]] && check_args+=(--password-stdin)
    _info "Checking remote SSH clipboard target (\033[1m${_clip_eff_ssh}\033[0m)..."
    env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" check "${check_args[@]}" || return 1
  fi

  _dk_clip_persist_ssh_config || return 1
  if _dk_clip_read_pid >/dev/null 2>&1; then
    local prev_target=""
    prev_target="$(_dk_clip_running_target 2>/dev/null || true)"
    if [[ -n "$prev_target" && "$prev_target" != "$_clip_eff_target_key" ]]; then
      _dk_clip_stop --quiet || true
      _warn "Stopped previous clipboard sync daemon (was connected to ${prev_target%%|*})"
    fi
  fi
  _ok "Saved remote clipboard target: \033[1m${_clip_eff_ssh}\033[0m ($(_dk_clip_conf_file))"
  _info "Start background hotkey sync: \033[1mcac clip start\033[0m"
  _info "Or push image once via CLI:   \033[1mcac clip push\033[0m"
}

_dk_clip_cmd_disconnect() {
  _dk_clip_stop --quiet || true
  _dk_clip_conf_delete \
    CAC_CLIP_MODE \
    CAC_CLIP_SSH \
    CAC_CLIP_SSH_USER \
    CAC_CLIP_SSH_PORT \
    CAC_CLIP_SSH_IDENTITY \
    CAC_CLIP_SSH_CONFIG \
    CAC_CLIP_KNOWN_HOSTS \
    CAC_CLIP_HOST_KEY_MODE \
    CAC_CLIP_SSH_CMD \
    CAC_CLIP_DISPLAY \
    CAC_CLIP_REMOTE_DIR \
    CAC_CLIP_MAX_FILE_BYTES || return 1
  _ok "Cleared remote SSH clipboard target (defaulted back to local Docker mode when available)"
}

_dk_clip_cmd_check() {
  _dk_clip_parse_opts "check" "$@" || return 1
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config 0 1 || return 1
  _dk_clip_ensure_binary 0 || return 1

  local bin_path
  bin_path="$(_dk_clip_bin_path)"
  _dk_clip_build_target_args
  local -a check_args=("${_clip_target_args[@]}")
  [[ "$_clip_opt_password_stdin" -eq 1 ]] && check_args+=(--password-stdin)
  env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" check "${check_args[@]}"
}

_dk_clip_cmd_status() {
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1

  local bin_path pid="" mode hotkey compress_th="" compress_lower="" remote_dir="" sock_file log_file conf_file desktop_status
  local saved_mode="" saved_ssh="" active_target="" mode_summary=""
  bin_path="$(_dk_clip_bin_path)"
  conf_file="$(_dk_clip_conf_file)"
  _dk_clip_conf_cache_ensure "$conf_file" >/dev/null 2>&1 || true
  mode="$(_dk_clip_autostart_mode)"
  hotkey="$(_dk_clip_effective_hotkey)"
  compress_th="$(_dk_clip_effective_compress_threshold)"
  remote_dir="$(_dk_clip_effective_remote_dir)"
  sock_file="$(_dk_clip_sock_file)"
  log_file="$(_dk_clip_log_file)"
  saved_mode="$(_dk_clip_conf_get CAC_CLIP_MODE)"
  saved_ssh="${CAC_CLIP_SSH:-$(_dk_clip_conf_get CAC_CLIP_SSH)}"

  if pid="$(_dk_clip_read_pid 2>/dev/null)"; then
    hotkey="$(_dk_clip_running_hotkey)"
    compress_th="$(_dk_clip_running_compress_threshold)"
    remote_dir="$(_dk_clip_running_remote_dir)"
    active_target="$(_dk_clip_running_target_display)"
  fi

  local local_running=0
  if _dk_clip_probe_local_docker; then
    local_running=1
  fi

  if [[ "$saved_mode" == "ssh" || ( "$saved_mode" != "docker" && -n "$saved_ssh" ) ]]; then
    mode_summary="remote-ssh (${saved_ssh:-unconfigured})"
  elif [[ "$local_running" -eq 1 ]]; then
    mode_summary="local-docker (container: ${_clip_local_container})"
  elif [[ "$_clip_local_docker_has_env" -eq 1 ]]; then
    mode_summary="local-docker (container ${_clip_local_docker_state})"
  else
    mode_summary="unconfigured (pass --ssh <user@host:port> for remote mode)"
  fi

  if _dk_clip_host_has_desktop; then
    desktop_status="detected"
  else
    desktop_status="headless (hotkey disabled; use 'cac clip push')"
  fi

  echo ""
  printf "\033[1mcac clip status\033[0m\n"
  echo ""
  printf "  Mode:       %s\n" "$mode_summary"
  [[ -f "$conf_file" ]] && printf "  Config:     %s\n" "$conf_file"
  [[ "$saved_mode" != "ssh" && "$_clip_local_docker_has_env" -eq 1 ]] && printf "  Autostart:  %s (host GUI: %s)\n" "$mode" "$desktop_status"
  printf "  Hotkey:     %s (image+file -> remote Xvfb)\n" "$hotkey"
  printf "  Remote dir: %s (synced files)\n" "$remote_dir"
  compress_lower="$(printf '%s' "$compress_th" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "$compress_lower" in
    0|off|none|false|disabled)
      printf "  Compress:   disabled\n"
      ;;
    *)
      printf "  Compress:   auto above %s (PNG)\n" "$compress_th"
      ;;
  esac
  if [[ -x "$bin_path" ]]; then
    printf "  Binary:     %s (%s)\n" "$bin_path" "$("$bin_path" version --short 2>/dev/null || echo installed)"
  else
    printf "  Binary:     \033[33mnot built/installed yet\033[0m (%s)\n" "$bin_path"
  fi
  if [[ -n "$pid" ]]; then
    printf "  Daemon:     \033[32mrunning\033[0m (pid %s%s, socket: %s)\n" "$pid" "${active_target:+, target: $active_target}" "$sock_file"
  else
    printf "  Daemon:     \033[33mstopped\033[0m\n"
  fi
  printf "  Log:        %s\n" "$log_file"
  if [[ "$saved_mode" != "ssh" && "$_clip_local_docker_has_env" -eq 1 ]]; then
    local ssh_enabled
    ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_clip_read_docker_env_optional CAC_ENABLE_SSH)}"
    ssh_enabled="${ssh_enabled:-1}"
    if [[ "$ssh_enabled" != "0" ]]; then
      printf "  Remote use: %s\n" "$(_dk_clip_remote_command_hint)"
    fi
  fi
  echo ""
}

_dk_clip_cmd_push() {
  _dk_clip_parse_opts "push" "$@" || return 1
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_clip_resolve_effective_config 0 1 || return 1
  _dk_clip_validate_effective_compress_threshold "" "$_clip_eff_compress_threshold" 0 || return 1
  if ! _dk_clip_validate_remote_dir "$_clip_eff_remote_dir"; then
    _err "Invalid remote directory '${_clip_eff_remote_dir}' (must be an absolute Unix path without '..' and not '/')"
    return 1
  fi
  if ! _dk_clip_validate_max_file_bytes "$_clip_eff_max_file_bytes"; then
    _err "Invalid max file bytes '${_clip_eff_max_file_bytes}' (use e.g. 50MB, 10MB, up to 128MiB)"
    return 1
  fi
  _dk_clip_ensure_binary 0 || return 1

  local bin_path sock_file active_target="" rc=0
  bin_path="$(_dk_clip_bin_path)"
  _dk_clip_validate_effective_compress_threshold "$bin_path" "$_clip_eff_compress_threshold" 0 || return 1
  sock_file="$(_dk_clip_sock_file)"

  local -a push_extra=() socket_extra=()
  local _fitem=""
  for _fitem in ${_clip_opt_files[@]+"${_clip_opt_files[@]}"}; do
    push_extra+=(--file "$_fitem")
  done
  [[ "$_clip_opt_stdin" -eq 1 ]] && push_extra+=(--stdin)
  [[ "$_clip_opt_quiet_no_image" -eq 1 ]] && push_extra+=(--quiet-no-image)
  [[ "$_clip_opt_force" -eq 1 ]] && push_extra+=(--force)

  if [[ "$_clip_opt_password_stdin" -eq 0 && -S "$sock_file" ]] && _dk_clip_read_pid >/dev/null 2>&1; then
    active_target="$(_dk_clip_running_target)"
    if [[ -n "$active_target" && "$active_target" == "$_clip_eff_target_key" ]]; then
      local running_ct="" running_rd="" running_mfb=""
      running_ct="$(_dk_clip_running_compress_threshold)"
      running_rd="$(_dk_clip_running_remote_dir)"
      running_mfb="$(_dk_clip_running_max_file_bytes)"
      if [[ -n "$_clip_opt_compress_threshold" || "$_clip_eff_compress_threshold" != "$running_ct" ]]; then
        socket_extra+=(--compress-threshold "$_clip_eff_compress_threshold")
      fi
      if [[ -n "$_clip_opt_remote_dir" || "$_clip_eff_remote_dir" != "$running_rd" ]]; then
        socket_extra+=(--remote-dir "$_clip_eff_remote_dir")
      fi
      if [[ -n "$_clip_opt_max_file_bytes" || "$_clip_eff_max_file_bytes" != "$running_mfb" ]]; then
        socket_extra+=(--max-file-bytes "$_clip_eff_max_file_bytes")
      fi
      if env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" push --socket "$sock_file" ${push_extra[@]+"${push_extra[@]}"} ${socket_extra[@]+"${socket_extra[@]}"}; then
        if [[ "$_clip_eff_should_save_ssh" -eq 1 ]]; then
          _dk_clip_persist_ssh_config || true
        fi
        return 0
      else
        rc=$?
        return "$rc"
      fi
    fi
  fi

  _dk_clip_build_target_args
  [[ "$_clip_opt_password_stdin" -eq 1 ]] && _clip_target_args+=(--password-stdin)
  if env -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES "$bin_path" push "${_clip_target_args[@]}" --compress-threshold "$_clip_eff_compress_threshold" --remote-dir "$_clip_eff_remote_dir" --max-file-bytes "$_clip_eff_max_file_bytes" ${push_extra[@]+"${push_extra[@]}"}; then
    if [[ "$_clip_eff_should_save_ssh" -eq 1 ]]; then
      _dk_clip_persist_ssh_config || true
    fi
    return 0
  else
    rc=$?
    return "$rc"
  fi
}

_dk_clip_cmd_build() {
  local clip_src="" build_all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) build_all=1; shift ;;
      *) _err "Usage: cac clip build [--all]"; return 1 ;;
    esac
  done
  clip_src="$(_dk_clip_source_dir)" || {
    _err "Cannot find cac-clip/ source tree"
    return 1
  }
  command -v go >/dev/null 2>&1 || {
    _err "Go toolchain is required to build cac-clip"
    return 1
  }
  if [[ "$build_all" -eq 1 ]]; then
    bash "${clip_src}/scripts/build.sh"
  else
    bash "${clip_src}/scripts/build.sh" --host-only
    local art="" bin_path="" tmp_bin=""
    art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
    bin_path="$(_dk_clip_bin_path)"
    if [[ -n "$art" && -f "${clip_src}/dist/${art}" ]]; then
      _dk_clip_install_binary_atomic "${clip_src}/dist/${art}" "$bin_path" || {
        _err "Built cac-clip binary failed validation: ${clip_src}/dist/${art}"
        return 1
      }
      _ok "Installed host binary: ${bin_path}"
    fi
  fi
}

_dk_cmd_clip() {
  local subcmd="${1:-status}"
  shift 2>/dev/null || true

  case "$subcmd" in
    status)
      _dk_clip_cmd_status
      ;;
    connect|set-remote)
      _dk_clip_cmd_connect "$@"
      ;;
    disconnect|unset-remote|reset)
      _dk_clip_cmd_disconnect
      ;;
    check)
      _dk_clip_cmd_check "$@"
      ;;
    start)
      _dk_clip_start "$@"
      ;;
    stop)
      _dk_clip_stop
      ;;
    restart)
      _dk_clip_start "$@"
      ;;
    push|sync)
      _dk_clip_cmd_push "$@"
      ;;
    build)
      _dk_clip_cmd_build "$@"
      ;;
    logs)
      local log_file
      log_file="$(_dk_clip_log_file)"
      if [[ -f "$log_file" ]]; then
        tail -n 50 "$log_file"
      else
        _info "No clipboard log file yet (${log_file})"
      fi
      ;;
    help|-h|--help)
      cat <<'EOF'
Usage: cac clip <subcommand> [options]

Works in TWO modes (no local Docker required on remote macOS/Linux clients):
  1. Remote SSH Client Mode (macOS / Linux client -> remote cac docker):
       cac clip start --ssh cherny@<host-ip>:2222   # remembers target & starts background hotkey sync
       cac clip push                                # or push current clipboard image once via command
  2. Local Docker Host Mode (auto-started on `cac docker start` when host has GUI):
       cac clip status / start / stop / push

Subcommands:
  status                         Show mode (remote-ssh / local-docker), hotkey, binary, and daemon state
  connect <user@host[:port]>     Verify and save remote SSH target in ~/.cac/clip.env
  disconnect                     Stop daemon and clear saved remote SSH target
  check [--ssh <target>]         Verify SSH/Docker connectivity and remote container X11 clipboard
  start [--ssh <target>]         Start background hotkey sync (prompts once for SSH password if needed)
  stop                           Stop background clipboard sync daemon
  restart [options]              Restart background clipboard sync daemon
  push [--ssh <t>] [--file <p>...] Push current clipboard image/files (or local file(s)) once (--force skips dedup)
  build [--all]                  Build cac-clip from local Go source (or all platforms with --all)
  logs                           Show ~/.cac/clip.log

Common SSH & Hotkey Options:
  --ssh <[user@]host[:port]>     Remote SSH target or ~/.ssh/config alias (saved unless --no-save)
  -p, --port <port>              SSH port override
  -l, --user <user>              SSH user override (default: cherny or ~/.ssh/config)
  -i, --identity <key>           SSH private key path
  --ssh-config <path>            Custom SSH config file
  --known-hosts <path>           Custom SSH known_hosts file
  --host-key-mode <mode>         accept-new (default), strict, or ignore
  --ssh-cmd                      Use native system 'ssh -T' (key/agent/ControlMaster)
  --hotkey <combo>               Custom hotkey (default: ctrl+opt+v on macOS, ctrl+alt+v on Linux)
  --no-hotkey                    Run persistent background SSH session without grabbing a global hotkey
  --remote-dir <path>            Remote Unix directory for synced files (default: /tmp/cac-clip/files)
  --max-file-bytes <size>        Max per-file upload size (default: 50MB; up to 128MiB)
  --compress-threshold <size>    Auto-compress PNGs larger than threshold (default: 1MB; 0 to disable)
  --local                        Target local Docker container instead of saved remote SSH target
  --no-save                      Do not persist --ssh options to ~/.cac/clip.env

Windows Remote Client (standalone executable):
  cac-clip-windows-amd64.exe --ssh cherny@<host-ip>:2222
EOF
      ;;
    *)
      _err "Unknown clip subcommand: $subcmd"
      _info "Use: cac clip help"
      return 1
      ;;
  esac
}
