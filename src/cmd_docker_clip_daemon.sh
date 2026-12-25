# ── cac clip — host daemon lifecycle, option validation & SSH config ──────────────────────────
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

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

_dk_clip_validate_target_os() {
  case "${1:-}" in
    ""|auto|linux|macos) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_clip_effective_target_os() {
  local tos=""
  tos="$(_dk_clip_caller_env CAC_CLIP_TARGET_OS)"
  [[ -n "$tos" ]] || tos="$(_dk_clip_conf_get CAC_CLIP_TARGET_OS)"
  printf '%s\n' "${tos:-auto}"
}

_dk_clip_running_target_os() {
  local tf="" line5=""
  tf="$(_dk_clip_target_file)"
  if [[ -s "$tf" ]]; then
    line5="$(sed -n '5p' "$tf" 2>/dev/null | tr -d '\r\n')"
    if [[ -n "$line5" ]]; then
      printf '%s\n' "$line5"
      return 0
    fi
  fi
  _dk_clip_effective_target_os
}

_dk_clip_effective_no_text() {
  local nt=""
  nt="$(_dk_clip_caller_env CAC_CLIP_NO_TEXT)"
  [[ -n "$nt" ]] || nt="$(_dk_clip_conf_get CAC_CLIP_NO_TEXT)"
  case "$nt" in
    1|true|TRUE|True) printf '1\n' ;;
    *) printf '0\n' ;;
  esac
}

_dk_clip_running_no_text() {
  local tf="" line6=""
  tf="$(_dk_clip_target_file)"
  if [[ -s "$tf" ]]; then
    line6="$(sed -n '6p' "$tf" 2>/dev/null | tr -d '\r\n')"
    if [[ -n "$line6" ]]; then
      printf '%s\n' "$line6"
      return 0
    fi
  fi
  _dk_clip_effective_no_text
}

_dk_clip_parse_check_target_os() {
  local out="${1:-}"
  if [[ "$out" == *"target_os=macos"* ]]; then
    printf 'macos\n'
  elif [[ "$out" == *"display="* ]]; then
    printf 'linux\n'
  fi
}

_dk_clip_print_target_summary() {
  local acct="${_clip_eff_user:-<from-target/ssh-config>}"
  local port="${_clip_eff_port:-<from-target/ssh-config>}"
  _info "Target summary: ssh=${_clip_eff_ssh}, user=${acct}, port=${port}, target-os=${_clip_eff_target_os}"
}

_dk_clip_notice_macos_text_policy() {
  if [[ "$_clip_eff_no_text" == "1" ]]; then
    _info "Remote macOS target: plain-text pushing is disabled (--no-text); screenshots and Finder files remain enabled."
  else
    _info "Remote macOS target supports plain text (up to 1MB), screenshots, and Finder files. Saving enables hotkey text push (use --no-text to disable)."
  fi
}

_dk_clip_refresh_ssh_target_key() {
  _clip_eff_target_key="ssh:${_clip_eff_ssh}|u=${_clip_eff_user}|p=${_clip_eff_port}|i=${_clip_eff_identity}|c=${_clip_eff_ssh_config}|k=${_clip_eff_known_hosts}|m=${_clip_eff_host_key_mode}|cmd=${_clip_eff_ssh_cmd}|d=${_clip_eff_display}|os=${_clip_eff_target_os}|notext=${_clip_eff_no_text}"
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
    err_out="$(env -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" validate --compress-threshold "$spec" 2>&1 >/dev/null)" || rc=$?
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
  _clip_opt_target_os=""
  _clip_opt_no_text=""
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
      --target-os)
        shift
        case "${1:-}" in
          auto|linux|macos) _clip_opt_target_os="$1" ;;
          *) _err "--target-os must be auto, linux, or macos"; return 1 ;;
        esac
        shift
        ;;
      --target-os=*)
        _clip_opt_target_os="${1#--target-os=}"
        case "$_clip_opt_target_os" in
          auto|linux|macos) ;;
          *) _err "--target-os must be auto, linux, or macos"; return 1 ;;
        esac
        shift
        ;;
      --no-text)
        _clip_opt_no_text="1"
        shift
        ;;
      --allow-text)
        _clip_opt_no_text="0"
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
  if [[ "$_clip_opt_has_docker" -eq 1 && "$_clip_opt_target_os" == "macos" ]]; then
    _err "--target-os macos cannot be used with --local/--docker (Docker targets are always Linux)"
    return 1
  fi
  if [[ "$_clip_opt_target_os" == "macos" && -n "$_clip_opt_remote_dir" ]]; then
    _err "--remote-dir is only supported for Linux targets; macOS receives files into ~/Library/Application Support/cac-clip/inbox/"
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
      _clip_eff_target_os="${_clip_opt_target_os:-${CAC_CLIP_TARGET_OS:-auto}}"
      _clip_eff_no_text="${_clip_opt_no_text:-${CAC_CLIP_NO_TEXT:-0}}"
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
      _clip_eff_target_os="${_clip_opt_target_os:-$(_dk_clip_effective_target_os)}"
      _clip_eff_no_text="${_clip_opt_no_text:-$(_dk_clip_effective_no_text)}"
    fi
    _clip_eff_target_os="${_clip_eff_target_os:-auto}"
    if ! _dk_clip_validate_target_os "$_clip_eff_target_os"; then
      [[ "$quiet" != "1" ]] && _err "Invalid CAC_CLIP_TARGET_OS '${_clip_eff_target_os}' (expected auto, linux, or macos)"
      return 1
    fi
    case "$_clip_eff_no_text" in
      1|true|TRUE|True) _clip_eff_no_text="1" ;;
      *) _clip_eff_no_text="0" ;;
    esac
    if [[ "$_clip_eff_target_os" == "macos" && -n "$_clip_opt_remote_dir" ]]; then
      [[ "$quiet" != "1" ]] && _err "--remote-dir is only supported for Linux targets; macOS receives files into ~/Library/Application Support/cac-clip/inbox/"
      return 1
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
    _dk_clip_refresh_ssh_target_key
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
    _clip_eff_target_os="linux"
    _clip_eff_no_text="0"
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
    if [[ "$_clip_eff_target_os" == "linux" || "$_clip_eff_target_os" == "macos" ]]; then
      _clip_target_args+=(--target-os "$_clip_eff_target_os")
    fi
    [[ "$_clip_eff_no_text" == "1" ]] && _clip_target_args+=(--no-text)
    if [[ "$_clip_eff_target_os" != "macos" && -n "$_clip_eff_display" ]]; then
      _clip_target_args+=(--display "$_clip_eff_display")
    fi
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

  if [[ "$_clip_eff_target_os" == "macos" || "$_clip_eff_target_os" == "linux" ]]; then
    batch_ops+=(set CAC_CLIP_TARGET_OS "$_clip_eff_target_os")
  else
    batch_ops+=(del CAC_CLIP_TARGET_OS)
  fi
  if [[ "$_clip_eff_no_text" == "1" ]]; then
    batch_ops+=(set CAC_CLIP_NO_TEXT "1")
  else
    batch_ops+=(del CAC_CLIP_NO_TEXT)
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
  if [[ "$_clip_eff_target_os" == "macos" ]]; then
    batch_ops+=(del CAC_CLIP_REMOTE_DIR del CAC_CLIP_DISPLAY)
  elif [[ -n "$_clip_opt_remote_dir" ]]; then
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
  if [[ "$_clip_eff_target_os" != "macos" ]]; then
    if ! _dk_clip_validate_remote_dir "$_clip_eff_remote_dir"; then
      [[ "$quiet" != "1" ]] && _err "Invalid remote directory '${_clip_eff_remote_dir}' (must be an absolute Unix path without '..' and not '/')"
      return 1
    fi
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

  local has_pw=0 ssh_pw="" probe_err_file="" probe_out_file="" probe_err="" probe_out="" detected_os="" check_ok=0
  if [[ "$_clip_eff_mode" == "ssh" ]]; then
    if [[ "$quiet" != "1" && ( "$_clip_eff_switching_ssh_target" -eq 1 || "$_clip_eff_target_os" == "macos" ) ]]; then
      _dk_clip_print_target_summary
    fi
    if [[ "$_clip_opt_password_stdin" -eq 1 ]]; then
      IFS= read -r ssh_pw || true
      ssh_pw="${ssh_pw%$'\r'}"
      has_pw=1
    elif [[ -n "${CAC_CLIP_SSH_PASSWORD:-}" ]]; then
      ssh_pw="$CAC_CLIP_SSH_PASSWORD"
      has_pw=1
    fi

    probe_err_file="$(mktemp "${TMPDIR:-/tmp}/cac-clip-probe.XXXXXX")" || return 1
    probe_out_file="$(mktemp "${TMPDIR:-/tmp}/cac-clip-probe-out.XXXXXX")" || { rm -f "$probe_err_file"; return 1; }
    if [[ "$has_pw" -eq 1 ]]; then
      if printf '%s\n' "$ssh_pw" | env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" check "${_clip_target_args[@]}" --password-stdin >"$probe_out_file" 2>"$probe_err_file"; then
        check_ok=1
      fi
    else
      if env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" check "${_clip_target_args[@]}" </dev/null >"$probe_out_file" 2>"$probe_err_file"; then
        check_ok=1
      else
        probe_err="$(cat "$probe_err_file" 2>/dev/null || true)"
        if _dk_clip_is_auth_prompt_error "$probe_err"; then
          if [[ "$_clip_eff_ssh_cmd" == "1" ]]; then
            rm -f "$probe_err_file" "$probe_out_file"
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
              rm -f "$probe_err_file" "$probe_out_file"
              _err "Empty SSH password; aborted."
              return 1
            fi
            has_pw=1
            if printf '%s\n' "$ssh_pw" | env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" check "${_clip_target_args[@]}" --password-stdin >"$probe_out_file" 2>"$probe_err_file"; then
              check_ok=1
            fi
          fi
        fi
      fi
    fi

    if [[ "$check_ok" -ne 1 ]]; then
      probe_err="$(cat "$probe_err_file" 2>/dev/null || true)"
      rm -f "$probe_err_file" "$probe_out_file"
      ssh_pw=""
      unset ssh_pw
      if [[ "$quiet" != "1" ]]; then
        _err "Failed to connect to remote SSH clipboard target (${_clip_eff_ssh})."
        [[ -n "$probe_err" ]] && printf '%s\n' "$probe_err" >&2
      fi
      return 1
    fi
    probe_out="$(cat "$probe_out_file" 2>/dev/null || true)"
    rm -f "$probe_err_file" "$probe_out_file"

    detected_os="$(_dk_clip_parse_check_target_os "$probe_out")"
    if [[ "$detected_os" == "macos" ]]; then
      if [[ "$quiet" != "1" ]]; then
        _dk_clip_notice_macos_text_policy
      fi
      # Promote auto -> macos when persisting (or when explicitly requested) so daemon enables text after save.
      if [[ "$_clip_opt_no_save" -eq 0 || "$_clip_opt_target_os" == "macos" ]]; then
        _clip_eff_target_os="macos"
        _dk_clip_refresh_ssh_target_key
        _dk_clip_build_target_args
      fi
    fi

    if [[ "$_clip_eff_should_save_ssh" -eq 1 ]]; then
      _dk_clip_persist_ssh_config || {
        ssh_pw=""
        unset ssh_pw
        return 1
      }
    elif [[ "$_clip_opt_no_save" -eq 0 ]]; then
      if [[ -n "$_clip_opt_target_os" || "$detected_os" == "macos" ]]; then
        if [[ "$_clip_eff_target_os" == "macos" || "$_clip_eff_target_os" == "linux" ]]; then
          _dk_clip_conf_set CAC_CLIP_TARGET_OS "$_clip_eff_target_os" || { ssh_pw=""; unset ssh_pw; return 1; }
        else
          _dk_clip_conf_delete CAC_CLIP_TARGET_OS || { ssh_pw=""; unset ssh_pw; return 1; }
        fi
      fi
      if [[ -n "$_clip_opt_no_text" ]]; then
        if [[ "$_clip_opt_no_text" == "1" ]]; then
          _dk_clip_conf_set CAC_CLIP_NO_TEXT "1" || { ssh_pw=""; unset ssh_pw; return 1; }
        else
          _dk_clip_conf_delete CAC_CLIP_NO_TEXT || { ssh_pw=""; unset ssh_pw; return 1; }
        fi
      fi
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
      if [[ -n "$_clip_opt_remote_dir" && "$_clip_eff_target_os" != "macos" ]]; then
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

  local -a daemon_args=("${_clip_target_args[@]}" --socket "$sock_file" --compress-threshold "$_clip_eff_compress_threshold")
  if [[ "$_clip_eff_target_os" != "macos" ]]; then
    daemon_args+=(--remote-dir "$_clip_eff_remote_dir")
  fi
  daemon_args+=(--max-file-bytes "$_clip_eff_max_file_bytes")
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
    printf '%s\n' "$ssh_pw" | nohup env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" daemon "${daemon_args[@]}" --password-stdin >>"$log_file" 2>&1 &
    pid=$!
    ssh_pw=""
    unset ssh_pw
  else
    nohup env -u CAC_CLIP_SSH_PASSWORD -u CAC_CLIP_SSH -u CAC_CLIP_DOCKER -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$bin_path" daemon "${daemon_args[@]}" >>"$log_file" 2>&1 </dev/null &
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
    printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$_clip_eff_target_key" "$_clip_eff_compress_threshold" "$_clip_eff_remote_dir" "$_clip_eff_max_file_bytes" "$_clip_eff_target_os" "$_clip_eff_no_text" > "$target_file"
    if [[ "$quiet" != "1" ]]; then
      local mode_label="image+file"
      if [[ "$_clip_eff_target_os" == "macos" ]]; then
        if [[ "$_clip_eff_no_text" == "1" ]]; then
          mode_label="macos image+file (text disabled)"
        else
          mode_label="macos text+image+file"
        fi
      fi
      if [[ "$hk_label" == "disabled" ]]; then
        _ok "Clipboard sync running (pid ${pid}, target: \033[1m${_clip_eff_target_key%%|*}\033[0m, command mode: \033[1mcac clip push\033[0m, ${mode_label})"
      else
        _ok "Clipboard sync running (pid ${pid}, target: \033[1m${_clip_eff_target_key%%|*}\033[0m, hotkey: \033[1m${hk_label}\033[0m, ${mode_label})"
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
  local desktop_enabled="" mode="" pid="" log_file="" saved_mode=""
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
