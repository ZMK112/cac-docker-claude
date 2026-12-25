#!/usr/bin/env bash
# Clean workstation container entrypoint.
# All proxy/TUN/routing logic lives strictly inside the separate net-gateway container.
set -euo pipefail
trap 'printf "[entrypoint] failed at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
if [[ "$(umask 2>/dev/null || true)" == "0000" || "$(umask 2>/dev/null || true)" == "000" ]]; then
  umask 022
fi

DISABLE_IPV6="${DISABLE_IPV6:-1}"
HEALTHCHECK="${HEALTHCHECK:-1}"
CAC_AUTO_GEO="${CAC_AUTO_GEO:-1}"
CAC_PROFILE="${CAC_PROFILE:-default}"
CAC_GATEWAY_IP="${CAC_GATEWAY_IP:-}"
CAC_ENABLE_SSH="${CAC_ENABLE_SSH:-1}"
if [[ -z "${CAC_AUTH_SECRET_FILE:-}" ]]; then
  if [[ -f /run/cac-secrets/cac.env ]]; then
    CAC_AUTH_SECRET_FILE="/run/cac-secrets/cac.env"
  else
    CAC_AUTH_SECRET_FILE="/root/.cac-auth.secret"
  fi
fi
CAC_ROOT_PERSIST_DIR="${CAC_ROOT_PERSIST_DIR:-/var/lib/cac-root/data}"
_SECRET_SSH_PW="${CAC_SSH_PASSWORD:-}"
_SECRET_ROOT_PW="${CAC_ROOT_PASSWORD:-}"
_SECRET_ROOT_HASH="${CAC_ROOT_PASSWORD_HASH:-}"
CAC_SSH_CONTAINER_PORT="${CAC_SSH_CONTAINER_PORT:-22}"
CAC_ENABLE_DESKTOP="${CAC_ENABLE_DESKTOP:-1}"
CAC_DISPLAY="${CAC_DISPLAY:-:99}"
CAC_SCREEN_RESOLUTION="${CAC_SCREEN_RESOLUTION:-1920x1080x24}"
CAC_FAKE_USER="${CAC_FAKE_USER:-cherny}"
CAC_FAKE_UID="${CAC_FAKE_UID:-1001}"
CAC_FAKE_GID="${CAC_FAKE_GID:-1001}"
CAC_FAKE_HOME="${CAC_FAKE_HOME:-/home/${CAC_FAKE_USER}}"
CAC_FAKE_SHELL="${CAC_FAKE_SHELL:-/bin/bash}"
CAC_FAKE_OS_TYPE="${CAC_FAKE_OS_TYPE:-Linux}"
CAC_FAKE_OS_RELEASE="${CAC_FAKE_OS_RELEASE:-6.6.31-boris}"
CAC_FAKE_OS_VERSION="${CAC_FAKE_OS_VERSION:-Ubuntu 24.04 LTS}"
CAC_FAKE_OS_PRETTY_NAME="${CAC_FAKE_OS_PRETTY_NAME:-Ubuntu 24.04 LTS}"
CAC_FAKE_DISTRO_ID="${CAC_FAKE_DISTRO_ID:-ubuntu}"
CAC_FAKE_DISTRO_VERSION="${CAC_FAKE_DISTRO_VERSION:-24.04}"
CAC_FAKE_PROC_VERSION="${CAC_FAKE_PROC_VERSION:-Linux version ${CAC_FAKE_OS_RELEASE} (builder@${CAC_FAKE_USER}) #1 SMP PREEMPT_DYNAMIC}"
CAC_FAKE_TERM="${CAC_FAKE_TERM:-xterm-256color}"
CAC_FAKE_CGROUP_TEXT="${CAC_FAKE_CGROUP_TEXT:-0::/}"
CAC_FAKE_MOUNTINFO_TEXT="${CAC_FAKE_MOUNTINFO_TEXT:-24 23 0:1 / / rw,relatime - ext4 /dev/root rw}"
PROFILE_HOME="$CAC_FAKE_HOME"
CAC_SYSTEM_ENV_DIR="${CAC_SYSTEM_ENV_DIR:-/etc/cac}"
CAC_SYSTEM_RUNTIME_ENV_FILE="${CAC_SYSTEM_ENV_DIR}/runtime.env"
CAC_ROOT_ENV_FILE="${CAC_SYSTEM_ENV_DIR}/root.env"
CAC_RUNTIME_ENV_FILE="${PROFILE_HOME}/.cac-env"
CAC_RUNTIME_ENV_TMP=""
PROFILE_BASHRC="${PROFILE_HOME}/.bashrc"
PROFILE_PROFILE="${PROFILE_HOME}/.profile"
PROFILE_BASH_PROFILE="${PROFILE_HOME}/.bash_profile"
PROFILE_ZSHRC="${PROFILE_HOME}/.zshrc"
PROFILE_ZPROFILE="${PROFILE_HOME}/.zprofile"
PROFILE_ZSHENV="${PROFILE_HOME}/.zshenv"
CAC_RUNTIME_READY_FILE="${CAC_RUNTIME_READY_FILE:-/run/cac/runtime-ready}"
CAC_RUNTIME_INSTANCE_ID="$(awk '{print $22}' /proc/1/stat)"
_SSHD_PID=""
_XVFB_PID=""
_DBUS_PID=""
_OPENBOX_PID=""
DESKTOP_XDG_RUNTIME_DIR=""
DESKTOP_DBUS_SOCKET=""
DESKTOP_DBUS_ADDR=""
DESKTOP_XAUTHORITY=""

SCRIPT_SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P)/$(basename "${BASH_SOURCE[0]:-$0}")"

validate_profile_home_path() {
  local candidate="${1:-}" base_root="${2:-/home}"
  local rel="" seg="" cur=""
  if [[ -z "$candidate" ]]; then
    echo "Invalid CAC_FAKE_HOME: empty path" >&2
    return 1
  fi
  case "$candidate" in
    *$'\n'*|*$'\r'*|*$'\t'*|*" "*)
      echo "Invalid CAC_FAKE_HOME (whitespace/control characters not allowed): ${candidate}" >&2
      return 1
      ;;
  esac
  base_root="${base_root%/}"
  [[ -n "$base_root" ]] || base_root="/home"
  if [[ "$candidate" == "$base_root" || "$candidate" == "${base_root}/" || "$candidate" != "${base_root}/"* ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): must be a subdirectory under ${base_root}/" >&2
    return 1
  fi
  if [[ "$candidate" == *"//"* || "$candidate" == */ ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): must be a normalized path without trailing or duplicate slashes" >&2
    return 1
  fi
  rel="${candidate#"${base_root}/"}"
  if [[ -z "$rel" ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): missing user directory component" >&2
    return 1
  fi
  cur="$base_root"
  if [[ -L "$cur" ]]; then
    echo "Invalid CAC_FAKE_HOME (${candidate}): base directory ${base_root} must not be a symlink" >&2
    return 1
  fi
  local IFS='/'
  local -a parts=()
  local base_dev="" base_mnt="" cur_dev="" cur_mnt=""
  if [[ -d "$base_root" ]]; then
    base_dev="$(stat -c '%d' "$base_root" 2>/dev/null || true)"
    base_mnt="$(stat -c '%m' "$base_root" 2>/dev/null || true)"
  fi
  read -r -a parts <<<"$rel"
  for seg in "${parts[@]}"; do
    if [[ -z "$seg" || "$seg" == "." || "$seg" == ".." || ! "$seg" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "Invalid CAC_FAKE_HOME (${candidate}): disallowed path component '${seg}'" >&2
      return 1
    fi
    cur="${cur}/${seg}"
    if [[ -L "$cur" ]]; then
      echo "Invalid CAC_FAKE_HOME (${candidate}): symlink component not allowed at ${cur}" >&2
      return 1
    fi
    if [[ -e "$cur" ]]; then
      if [[ ! -d "$cur" ]]; then
        echo "Invalid CAC_FAKE_HOME (${candidate}): non-directory path component at ${cur}" >&2
        return 1
      fi
      if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$cur" 2>/dev/null; then
        echo "Invalid CAC_FAKE_HOME (${candidate}): refuses separate mountpoint at ${cur}" >&2
        return 1
      fi
      if [[ -n "$base_dev" ]]; then
        cur_dev="$(stat -c '%d' "$cur" 2>/dev/null || true)"
        if [[ -n "$cur_dev" && "$base_dev" != "$cur_dev" ]]; then
          echo "Invalid CAC_FAKE_HOME (${candidate}): refuses separate mountpoint on different device than ${base_root} at ${cur}" >&2
          return 1
        fi
      fi
      if [[ -n "$base_mnt" ]]; then
        cur_mnt="$(stat -c '%m' "$cur" 2>/dev/null || true)"
        if [[ -n "$cur_mnt" && "$base_mnt" != "$cur_mnt" ]]; then
          echo "Invalid CAC_FAKE_HOME (${candidate}): refuses separate mountpoint than ${base_root} at ${cur}" >&2
          return 1
        fi
      fi
    fi
  done
  return 0
}

# Keep PID 1 (root) completely isolated from the runtime user's home and PATH.
if [[ "${1:-}" != "--source-only" ]]; then
  [[ "$CAC_FAKE_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "Invalid CAC_FAKE_USER: ${CAC_FAKE_USER}" >&2; exit 1; }
  [[ "$CAC_FAKE_UID" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid CAC_FAKE_UID: ${CAC_FAKE_UID}" >&2; exit 1; }
  [[ "$CAC_FAKE_GID" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid CAC_FAKE_GID: ${CAC_FAKE_GID}" >&2; exit 1; }
  validate_profile_home_path "$PROFILE_HOME" "/home" || exit 1
  [[ "$CAC_SSH_CONTAINER_PORT" =~ ^[1-9][0-9]*$ ]] && (( 10#$CAC_SSH_CONTAINER_PORT <= 65535 )) || {
    echo "Invalid CAC_SSH_CONTAINER_PORT: ${CAC_SSH_CONTAINER_PORT}" >&2
    exit 1
  }
  export HOME="/root"
  export USER="root"
  export LOGNAME="root"
  export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  mkdir -p /run/cac-secrets /var/lib/cac-root
  chown -h 0:0 /root /run/cac-secrets /var/lib/cac-root 2>/dev/null || true
  chmod 0700 /root /run/cac-secrets /var/lib/cac-root 2>/dev/null || true
fi

normalize_desktop_display() {
  local raw="${CAC_DISPLAY:-:99}" num=""
  num="${raw#:}"
  num="${num%%.*}"
  if [[ ! "$num" =~ ^[0-9]+$ ]]; then
    num="99"
  fi
  CAC_DISPLAY=":${num}"
}
normalize_desktop_display

# Guarantee zero proxy or auth secret env vars remain in PID 1 or child environments (N1).
unset ALL_PROXY HTTP_PROXY HTTPS_PROXY all_proxy http_proxy https_proxy \
      NO_PROXY no_proxy PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE \
      CAC_SSH_PASSWORD CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH 2>/dev/null || true

read_auth_secret_key() {
  local key="$1"
  [[ -r "$CAC_AUTH_SECRET_FILE" && -f "$CAC_AUTH_SECRET_FILE" ]] || return 0
  python3 - "$CAC_AUTH_SECRET_FILE" "$key" <<'PY' 2>/dev/null || true
import sys

path, target_key = sys.argv[1], sys.argv[2]
ESCAPE_MAP = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "$": "$"}

def unquote(raw_val: str) -> str:
    val = raw_val.lstrip()
    if not val:
        return ""
    if val.startswith("#") and raw_val[:1].isspace():
        return ""
    if val[0] == "'":
        end = val.find("'", 1)
        if end != -1:
            return val[1:end]
        return val
    if val[0] == '"':
        out, i = [], 1
        while i < len(val):
            ch = val[i]
            if ch == '"':
                return "".join(out)
            if ch == "\\" and i + 1 < len(val):
                nxt = val[i + 1]
                out.append(ESCAPE_MAP.get(nxt, nxt))
                i += 2
                continue
            out.append(ch)
            i += 1
        return "".join(out)
    for idx, ch in enumerate(val):
        if ch == "#" and idx > 0 and val[idx - 1].isspace():
            return val[:idx].rstrip()
    return val.rstrip()

result = {}
with open(path, "r", encoding="utf-8") as fh:
    for line in fh:
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("export ") and "=" in s[7:]:
            s = s[7:].lstrip()
        if "=" not in s:
            continue
        k, v = s.split("=", 1)
        result[k.strip()] = unquote(v)

if target_key in result:
    sys.stdout.write(result[target_key])
PY
}

if [[ "${1:-}" != "--source-only" ]]; then
  if [[ ( -z "$_SECRET_SSH_PW" || -z "$_SECRET_ROOT_PW" || -z "$_SECRET_ROOT_HASH" ) && -r "$CAC_AUTH_SECRET_FILE" && -f "$CAC_AUTH_SECRET_FILE" ]]; then
    while IFS= read -r -d '' _sk && IFS= read -r -d '' _sv; do
      case "$_sk" in
        CAC_SSH_PASSWORD)       [[ -z "$_SECRET_SSH_PW" ]] && _SECRET_SSH_PW="$_sv" ;;
        CAC_ROOT_PASSWORD)      [[ -z "$_SECRET_ROOT_PW" ]] && _SECRET_ROOT_PW="$_sv" ;;
        CAC_ROOT_PASSWORD_HASH) [[ -z "$_SECRET_ROOT_HASH" ]] && _SECRET_ROOT_HASH="$_sv" ;;
      esac
    done < <(
      python3 - "$CAC_AUTH_SECRET_FILE" <<'PY' 2>/dev/null || true
import sys

path = sys.argv[1]
ESCAPE_MAP = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "$": "$"}

def unquote(raw_val: str) -> str:
    val = raw_val.lstrip()
    if not val:
        return ""
    if val.startswith("#") and raw_val[:1].isspace():
        return ""
    if val[0] == "'":
        end = val.find("'", 1)
        return val[1:end] if end != -1 else val
    if val[0] == '"':
        out, i = [], 1
        while i < len(val):
            ch = val[i]
            if ch == '"':
                return "".join(out)
            if ch == "\\" and i + 1 < len(val):
                nxt = val[i + 1]
                out.append(ESCAPE_MAP.get(nxt, nxt))
                i += 2
                continue
            out.append(ch)
            i += 1
        return "".join(out)
    for idx, ch in enumerate(val):
        if ch == "#" and idx > 0 and val[idx - 1].isspace():
            return val[:idx].rstrip()
    return val.rstrip()

result = {}
with open(path, "r", encoding="utf-8") as fh:
    for line in fh:
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("export ") and "=" in s[7:]:
            s = s[7:].lstrip()
        if "=" not in s:
            continue
        k, v = s.split("=", 1)
        result[k.strip()] = unquote(v)

for key in ("CAC_SSH_PASSWORD", "CAC_ROOT_PASSWORD", "CAC_ROOT_PASSWORD_HASH"):
    if key in result:
        sys.stdout.write(f"{key}\0{result[key]}\0")
PY
    )
  fi
fi

shell_quote() {
  printf "'%s'" "${1//\'/\'\\\'\'}"
}

append_runtime_export() {
  local target="${CAC_RUNTIME_ENV_TMP:-$CAC_RUNTIME_ENV_FILE}"
  printf 'export %s=%s\n' "$1" "$(shell_quote "$2")" >> "$target"
}

append_runtime_unset() {
  local target="${CAC_RUNTIME_ENV_TMP:-$CAC_RUNTIME_ENV_FILE}"
  printf 'unset %s\n' "$1" >> "$target"
}

configure_lan_gateway() {
  local gw="${CAC_GATEWAY_IP:-}" lan_dev="" lan_cidr="" bridge_ip=""
  [[ -n "$gw" ]] || return 0
  if ! [[ "$gw" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Invalid CAC_GATEWAY_IP: ${gw}" >&2
    exit 1
  fi
  lan_dev="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $2; exit}' || true)"
  lan_cidr="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $4; exit}' || true)"
  if [[ -z "$lan_dev" ]]; then
    echo "Failed to detect LAN interface for gateway ${gw}" >&2
    exit 1
  fi
  if ! ip -4 route replace default via "$gw" dev "$lan_dev"; then
    echo "Failed to configure default route via ${gw} on ${lan_dev}" >&2
    exit 1
  fi
  # Block direct L2 probing of the Docker internal bridge's host-side IP (typically .1) (N3).
  if [[ -n "$lan_cidr" && "$lan_cidr" == */* ]]; then
    local _ip_part="${lan_cidr%/*}" _pfx="${lan_cidr#*/}" _o1 _o2 _o3 _o4 _ip_int _mask _net_int _gw_int
    if [[ "$_pfx" =~ ^[0-9]+$ && "$_pfx" -le 30 ]]; then
      IFS='.' read -r _o1 _o2 _o3 _o4 <<<"$_ip_part"
      if [[ "$_o1" =~ ^[0-9]+$ && "$_o2" =~ ^[0-9]+$ && "$_o3" =~ ^[0-9]+$ && "$_o4" =~ ^[0-9]+$ ]]; then
        _ip_int=$(( ((10#$_o1 << 24) | (10#$_o2 << 16) | (10#$_o3 << 8) | 10#$_o4) ))
        if (( _pfx == 0 )); then
          _mask=0
        else
          _mask=$(( (0xFFFFFFFF << (32 - _pfx)) & 0xFFFFFFFF ))
        fi
        _net_int=$(( _ip_int & _mask ))
        _gw_int=$(( _net_int + 1 ))
        bridge_ip="$(( (_gw_int >> 24) & 255 )).$(( (_gw_int >> 16) & 255 )).$(( (_gw_int >> 8) & 255 )).$(( _gw_int & 255 ))"
      fi
    fi
    if [[ -n "$bridge_ip" && "$bridge_ip" != "$gw" && "$bridge_ip" != "${lan_cidr%/*}" ]]; then
      ip -4 route replace unreachable "${bridge_ip}/32" 2>/dev/null || true
    fi
  fi
  printf 'nameserver %s\noptions ndots:0\n' "$gw" > /etc/resolv.conf
}

detect_exit_geo() {
  setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs --bounding-set=-all -- \
    env -i PATH="/usr/local/bin:/usr/bin:/bin" timeout 6 python3 - <<'PY' 2>/dev/null || true
import json, os, queue, re, sys, threading, time, urllib.request

MAX_GEO_BYTES = 65536
TZ_RE = re.compile(r"^[A-Za-z0-9_+.-]+(?:/[A-Za-z0-9_+.-]+){0,3}$")
CC_LANG = {
    "JP": "ja_JP.UTF-8", "US": "en_US.UTF-8", "GB": "en_GB.UTF-8",
    "AU": "en_AU.UTF-8", "CA": "en_US.UTF-8", "SG": "en_US.UTF-8",
    "KR": "ko_KR.UTF-8", "TW": "zh_TW.UTF-8", "HK": "zh_TW.UTF-8",
    "DE": "de_DE.UTF-8", "FR": "fr_FR.UTF-8",
}
CC_DEFAULT_TZ = {
    "JP": "Asia/Tokyo", "US": "America/New_York", "GB": "Europe/London",
    "AU": "Australia/Sydney", "CA": "America/Toronto", "SG": "Asia/Singapore",
    "KR": "Asia/Seoul", "TW": "Asia/Taipei", "HK": "Asia/Hong_Kong",
    "DE": "Europe/Berlin", "FR": "Europe/Paris",
}

def sanitize_tz(raw: str, cc: str) -> str | None:
    tz = (raw or "").strip()
    if tz and ".." not in tz and TZ_RE.match(tz):
        if not os.path.isdir("/usr/share/zoneinfo") or os.path.isfile(os.path.join("/usr/share/zoneinfo", tz)):
            return tz
    fallback = CC_DEFAULT_TZ.get(cc)
    if fallback and (not os.path.isdir("/usr/share/zoneinfo") or os.path.isfile(os.path.join("/usr/share/zoneinfo", fallback))):
        return fallback
    return None

def probe(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "curl/8.5"})
    with urllib.request.urlopen(req, timeout=4) as resp:
        body = resp.read(MAX_GEO_BYTES + 1)
        if len(body) > MAX_GEO_BYTES:
            raise ValueError("geolocation response exceeded 64KiB")
        data = json.loads(body.decode("utf-8"))
    if not isinstance(data, dict):
        return None
    if "success" in data and not data.get("success"):
        return None
    tz_field = data.get("timezone")
    tz = tz_field.get("id") if isinstance(tz_field, dict) else tz_field
    raw_country = data.get("country")
    fallback_cc = raw_country.strip() if isinstance(raw_country, str) and len(raw_country.strip()) == 2 else ""
    cc = str(data.get("country_code") or fallback_cc).strip().upper()
    if cc:
        clean_tz = sanitize_tz(str(tz or ""), cc)
        if clean_tz:
            return (clean_tz, CC_LANG.get(cc, "en_US.UTF-8"))
    return None

urls = ("https://ipwho.is/", "https://ipapi.co/json/", "https://ipinfo.io/json")
result_q: queue.Queue[tuple[str, str] | None] = queue.Queue()

def worker(url: str) -> None:
    try:
        res = probe(url)
    except Exception:
        res = None
    result_q.put(res)

for u in urls:
    threading.Thread(target=worker, args=(u,), daemon=True).start()

deadline = time.monotonic() + 4.5
finished = 0
while finished < len(urls):
    rem = deadline - time.monotonic()
    if rem <= 0:
        break
    try:
        res = result_q.get(timeout=rem)
    except queue.Empty:
        break
    finished += 1
    if res:
        tz, lang = res
        print(f"{tz}|{lang}")
        sys.stdout.flush()
        os._exit(0)
sys.stdout.flush()
os._exit(0)
PY
}

accept_language_for_locale() {
  case "${1:-ja_JP.UTF-8}" in
    ja_JP*) printf 'ja,en-US;q=0.9,en;q=0.8\n' ;;
    ko_KR*) printf 'ko,en-US;q=0.9,en;q=0.8\n' ;;
    zh_TW*) printf 'zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    de_DE*) printf 'de-DE,de;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    fr_FR*) printf 'fr-FR,fr;q=0.9,en-US;q=0.8,en;q=0.7\n' ;;
    en_GB*) printf 'en-GB,en;q=0.9\n' ;;
    en_AU*) printf 'en-AU,en;q=0.9\n' ;;
    *)      printf 'en-US,en;q=0.9\n' ;;
  esac
}

ensure_profile_home_root() {
  if [[ "$PROFILE_HOME" == /home/* ]]; then
    validate_profile_home_path "$PROFILE_HOME" "/home" || return 1
  elif [[ -L "$PROFILE_HOME" ]]; then
    echo "Invalid PROFILE_HOME (${PROFILE_HOME}): refusing symlink home root" >&2
    return 1
  fi
  mkdir -p "$PROFILE_HOME"
  chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$PROFILE_HOME" 2>/dev/null || true
  chmod 0750 "$PROFILE_HOME" 2>/dev/null || true
}

run_as_runtime_user() {
  local -a clean_env=(
    HOME="$PROFILE_HOME"
    USER="$CAC_FAKE_USER"
    LOGNAME="$CAC_FAKE_USER"
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    TERM="${CAC_FAKE_TERM:-xterm-256color}"
    TZ="${TZ:-Asia/Tokyo}"
    LANG="${LANG:-ja_JP.UTF-8}"
    LC_ALL="${LC_ALL:-ja_JP.UTF-8}"
  )
  if [[ "$(/usr/bin/id -u)" == "$CURRENT_RUNTIME_UID" && "$(/usr/bin/id -g)" == "$CURRENT_RUNTIME_GID" ]]; then
    env -i "${clean_env[@]}" "$@"
  else
    setpriv --reuid="$CURRENT_RUNTIME_UID" --regid="$CURRENT_RUNTIME_GID" --init-groups -- \
      env -i "${clean_env[@]}" "$@"
  fi
}

ensure_profile_home() {
  ensure_profile_home_root
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    home="$1"
    if [[ -L "$home/.local" ]]; then rm -f "$home/.local"; fi
    mkdir -p "$home/.local"
    if [[ -L "$home/.local/bin" ]]; then rm -f "$home/.local/bin"; fi
    mkdir -p "$home/.local/bin"
    shift
    for rc in "$@"; do
      if [[ -L "$rc" && ! -e "$rc" ]]; then
        rm -f "$rc"
      fi
      touch "$rc"
    done
  ' _ "$PROFILE_HOME" \
    "$PROFILE_BASHRC" "$PROFILE_PROFILE" "$PROFILE_BASH_PROFILE" \
    "$PROFILE_ZSHRC" "$PROFILE_ZPROFILE" "$PROFILE_ZSHENV"
}

version_gt() {
  local raw_a="${1:-}" raw_b="${2:-}" tok=""
  local -a pa=() pb=()
  while [[ "$raw_a" =~ ([0-9]+)(.*) ]]; do
    tok="${BASH_REMATCH[1]}"
    raw_a="${BASH_REMATCH[2]}"
    pa+=("$((10#$tok))")
  done
  while [[ "$raw_b" =~ ([0-9]+)(.*) ]]; do
    tok="${BASH_REMATCH[1]}"
    raw_b="${BASH_REMATCH[2]}"
    pb+=("$((10#$tok))")
  done
  (( ${#pa[@]} > 0 && ${#pb[@]} > 0 )) || return 1
  local i=0 min_len=${#pa[@]}
  (( ${#pb[@]} < min_len )) && min_len=${#pb[@]}
  for (( i = 0; i < min_len; i++ )); do
    if (( pa[i] > pb[i] )); then
      return 0
    elif (( pa[i] < pb[i] )); then
      return 1
    fi
  done
  (( ${#pa[@]} > ${#pb[@]} ))
}

ensure_claude_binary() {
  local seed_dir="/usr/local/share/cac-claude-seed"
  local seed_ver="" seed_bin="" target_dir="$PROFILE_HOME/.local/share/claude/versions" target_link="$PROFILE_HOME/.local/bin/claude"
  local need_seed=0 repair_target=0 cur_target="" cur_ver=""

  [[ -f "${seed_dir}/version" ]] || return 0
  seed_ver="$(tr -d '[:space:]' < "${seed_dir}/version")"
  [[ -n "$seed_ver" ]] || return 0
  seed_bin="${seed_dir}/versions/${seed_ver}"
  [[ -x "$seed_bin" ]] || return 0
  local effective_seed_ver="$seed_ver"
  case "$effective_seed_ver" in
    cached|bundled|*[!0-9A-Za-z._-]*)
      effective_seed_ver="$(timeout 5 "$seed_bin" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-' || true)"
      effective_seed_ver="${effective_seed_ver:-$seed_ver}"
      ;;
  esac
  if [[ ! "$effective_seed_ver" =~ [0-9] ]]; then
    local probed_seed_ver=""
    probed_seed_ver="$(timeout 5 "$seed_bin" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-' || true)"
    [[ -n "$probed_seed_ver" ]] && effective_seed_ver="$probed_seed_ver"
  fi

  [[ -L "$PROFILE_HOME/.local/bin" ]] && rm -f "$PROFILE_HOME/.local/bin"
  [[ -L "$PROFILE_HOME/.local/share" ]] && rm -f "$PROFILE_HOME/.local/share"
  [[ -L "$PROFILE_HOME/.local/share/claude" ]] && rm -f "$PROFILE_HOME/.local/share/claude"
  [[ -L "$target_dir" ]] && rm -f "$target_dir"
  mkdir -p "$PROFILE_HOME/.local/bin" "$target_dir"
  local target_dir_real
  target_dir_real="$(readlink -f "$target_dir" 2>/dev/null || printf '%s' "$target_dir")"

  if [[ ! -x "$target_link" ]]; then
    need_seed=1
  elif [[ -L "$target_link" ]]; then
    cur_target="$(readlink -f "$target_link" 2>/dev/null || true)"
    if [[ -z "$cur_target" || ! -x "$cur_target" ]]; then
      need_seed=1
    elif [[ "$cur_target" == "${target_dir}/"* || "$cur_target" == "${target_dir_real}/"* ]]; then
      cur_ver="$(basename "$cur_target")"
      if ! timeout 5 "$cur_target" --version >/dev/null 2>&1; then
        if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
          need_seed=1
          repair_target=1
        fi
      else
        if [[ ! "$cur_ver" =~ [0-9] ]]; then
          cur_ver="$(timeout 5 "$cur_target" --version 2>/dev/null | awk '{print $1}' | tr -cd '0-9A-Za-z._-' || true)"
        fi
        if [[ -z "$cur_ver" ]]; then
          if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
            need_seed=1
            repair_target=1
          fi
        elif version_gt "$effective_seed_ver" "$cur_ver"; then
          need_seed=1
        fi
      fi
    elif ! timeout 5 "$cur_target" --version >/dev/null 2>&1; then
      if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
        need_seed=1
        repair_target=1
      fi
    fi
  elif ! timeout 5 "$target_link" --version >/dev/null 2>&1; then
    if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
      need_seed=1
      repair_target=1
    fi
  fi

  if [[ "$need_seed" == "1" ]]; then
    local target_ver="$effective_seed_ver"
    [[ "$target_ver" =~ [0-9] ]] || target_ver="$seed_ver"
    local target_bin="${target_dir}/${target_ver}"
    [[ -L "$target_bin" ]] && rm -f "$target_bin"
    if [[ "$repair_target" == "1" || ! -x "$target_bin" ]] || ! timeout 5 "$target_bin" --version >/dev/null 2>&1; then
      if [[ ! -x "$target_bin" ]] || timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
        cp "$seed_bin" "${target_bin}.tmp.$$"
        chmod 0755 "${target_bin}.tmp.$$"
        mv -f "${target_bin}.tmp.$$" "$target_bin"
      fi
    fi
    ln -sfn "$target_bin" "$target_link"
  fi

  # Prune stale old Claude binaries (>300 MB each) keeping up to 2 versions total
  # (the active target plus at most 1 newest fallback version).
  local active_real="" target_dir_real="" max_other=2 other_kept=0 f=""
  active_real="$(readlink -f "$target_link" 2>/dev/null || true)"
  target_dir_real="$(readlink -f "$target_dir" 2>/dev/null || printf '%s' "$target_dir")"
  if [[ -n "$active_real" && -f "$active_real" && "$(dirname "$active_real")" == "$target_dir_real" ]]; then
    max_other=1
  fi
  while IFS= read -r f; do
    [[ -n "$f" && -f "$f" && ! -L "$f" ]] || continue
    local f_real=""
    f_real="$(readlink -f "$f" 2>/dev/null || printf '%s' "$f")"
    if [[ -n "$active_real" && "$f_real" == "$active_real" ]]; then
      continue
    fi
    if (( other_kept < max_other )); then
      other_kept=$((other_kept + 1))
    else
      rm -f "$f" 2>/dev/null || true
    fi
  done < <(
    {
      find "$target_dir" -maxdepth 1 -type f ! -name '*.tmp.*' -name '*[0-9]*' 2>/dev/null | sort -Vr
      find "$target_dir" -maxdepth 1 -type f ! -name '*.tmp.*' ! -name '*[0-9]*' 2>/dev/null | sort -Vr
    }
  )
}

ensure_agy_binary() {
  local seed_dir="/usr/local/share/cac-agy-seed"
  local seed_ver="" seed_bin="${seed_dir}/agy" target_bin="$PROFILE_HOME/.local/bin/agy"
  local need_seed=0 cur_ver=""

  [[ -x "$seed_bin" ]] || return 0
  [[ -f "${seed_dir}/version" ]] && seed_ver="$(tr -d '[:space:]' < "${seed_dir}/version" 2>/dev/null || true)"
  case "$seed_ver" in
    ""|cached|bundled)
      seed_ver="$(timeout 5 "$seed_bin" --version 2>/dev/null | head -n1 | tr -cd '0-9A-Za-z._-' || true)"
      ;;
  esac
  [[ -L "$PROFILE_HOME/.local/bin" ]] && rm -f "$PROFILE_HOME/.local/bin"
  mkdir -p "$PROFILE_HOME/.local/bin"

  local ver_cache="${PROFILE_HOME}/.local/share/cac-agy-ver.cache"
  local cur_sig="" cached_sig="" cached_ver=""
  if [[ -L "$target_bin" ]]; then
    rm -f "$target_bin"
    need_seed=1
  elif [[ ! -x "$target_bin" ]]; then
    need_seed=1
  else
    cur_sig="$(stat -c '%i:%s:%Y:%y' "$target_bin" 2>/dev/null || true)"
    if [[ -n "$cur_sig" && -f "$ver_cache" && ! -L "$ver_cache" ]]; then
      IFS='|' read -r cached_sig cached_ver < "$ver_cache" 2>/dev/null || true
    fi
    if [[ -n "$cur_sig" && "$cur_sig" == "$cached_sig" && -n "$cached_ver" ]]; then
      cur_ver="$cached_ver"
      if [[ -n "$seed_ver" ]] && version_gt "$seed_ver" "$cur_ver"; then
        need_seed=1
      fi
    else
      local ver_out="" ver_rc=0
      ver_out="$(timeout 5 "$target_bin" --version 2>/dev/null)" || ver_rc=$?
      cur_ver="$(printf '%s\n' "$ver_out" | head -n1 | tr -cd '0-9A-Za-z._-' || true)"
      if [[ "$ver_rc" -ne 0 || -z "$cur_ver" ]]; then
        if timeout 5 "$seed_bin" --version >/dev/null 2>&1; then
          need_seed=1
        fi
      else
        if [[ -n "$cur_sig" ]]; then
          mkdir -p "${PROFILE_HOME}/.local/share" 2>/dev/null || true
          printf '%s|%s\n' "$cur_sig" "$cur_ver" > "${ver_cache}.tmp.$$" 2>/dev/null \
            && mv -f "${ver_cache}.tmp.$$" "$ver_cache" 2>/dev/null || rm -f "${ver_cache}.tmp.$$" 2>/dev/null || true
        fi
        if [[ -n "$seed_ver" ]] && version_gt "$seed_ver" "$cur_ver"; then
          need_seed=1
        fi
      fi
    fi
  fi

  if [[ "$need_seed" == "1" ]]; then
    [[ -L "$target_bin" ]] && rm -f "$target_bin"
    cp "$seed_bin" "${target_bin}.tmp.$$"
    chmod 0755 "${target_bin}.tmp.$$"
    mv -f "${target_bin}.tmp.$$" "$target_bin"
    cur_sig="$(stat -c '%i:%s:%Y:%y' "$target_bin" 2>/dev/null || true)"
    if [[ -n "$cur_sig" && -n "$seed_ver" ]]; then
      mkdir -p "${PROFILE_HOME}/.local/share" 2>/dev/null || true
      printf '%s|%s\n' "$cur_sig" "$seed_ver" > "${ver_cache}.tmp.$$" 2>/dev/null \
        && mv -f "${ver_cache}.tmp.$$" "$ver_cache" 2>/dev/null || rm -f "${ver_cache}.tmp.$$" 2>/dev/null || true
    fi
  fi
}

migrate_root_state() {
  [[ "$PROFILE_HOME" == "/root" ]] && return 0

  # Never leave symlinks or user-writable env files in /root or the persisted host root dir.
  local src_root="" root_item=""
  local -a root_sources=("/root")
  if [[ -n "${CAC_ROOT_PERSIST_DIR:-}" && "$CAC_ROOT_PERSIST_DIR" != "/root" && -d "$CAC_ROOT_PERSIST_DIR" ]]; then
    root_sources+=("$CAC_ROOT_PERSIST_DIR")
  fi

  ensure_profile_home_root
  for src_root in "${root_sources[@]}"; do
    for root_item in "${src_root}/.cac" "${src_root}/.claude" "${src_root}/.claude.json" "${src_root}/.cac-env"; do
      if [[ -L "$root_item" ]]; then
        rm -f "$root_item"
      fi
    done
    rm -f "${src_root}/.cac-env" 2>/dev/null || true

    if [[ -d "${src_root}/.cac" && ! -L "${src_root}/.cac" && ! -e "$PROFILE_HOME/.cac" && ! -L "$PROFILE_HOME/.cac" ]]; then
      chown -RP "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${src_root}/.cac" 2>/dev/null || true
      mv "${src_root}/.cac" "$PROFILE_HOME/.cac"
    fi
    if [[ -d "${src_root}/.claude" && ! -L "${src_root}/.claude" && ! -e "$PROFILE_HOME/.claude" && ! -L "$PROFILE_HOME/.claude" ]]; then
      chown -RP "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${src_root}/.claude" 2>/dev/null || true
      mv "${src_root}/.claude" "$PROFILE_HOME/.claude"
    fi
    if [[ -f "${src_root}/.claude.json" && ! -L "${src_root}/.claude.json" && ! -e "$PROFILE_HOME/.claude.json" && ! -L "$PROFILE_HOME/.claude.json" ]]; then
      chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "${src_root}/.claude.json" 2>/dev/null || true
      mv "${src_root}/.claude.json" "$PROFILE_HOME/.claude.json"
    fi
  done
}

write_root_env_file() {
  local root_tmp
  mkdir -p "$CAC_SYSTEM_ENV_DIR"
  chown root:root "$CAC_SYSTEM_ENV_DIR"
  chmod 0755 "$CAC_SYSTEM_ENV_DIR"
  root_tmp="$(mktemp "${CAC_SYSTEM_ENV_DIR}/.root.env.XXXXXX")"
  {
    printf '# Generated by workstation entrypoint for root shells only.\n'
    printf '%s\n' 'if [ -r /proc/self/status ]; then _cac_um=""; while IFS= read -r _cac_um; do case "$_cac_um" in Umask:*) break ;; esac; done < /proc/self/status; case "$_cac_um" in Umask:*[[:blank:]]0000|Umask:*[[:blank:]]000) umask 022 ;; esac; unset _cac_um; else case "$(umask 2>/dev/null || true)" in 0000|000) umask 022 ;; esac; fi'
    printf 'export HOME=%s\n' "$(shell_quote "/root")"
    printf 'export USER=%s\n' "$(shell_quote "root")"
    printf 'export LOGNAME=%s\n' "$(shell_quote "root")"
    printf 'export PATH=%s\n' "$(shell_quote "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")"
    printf 'export TERM="${TERM:-xterm-256color}"\n'
    printf 'export TZ=%s\n' "$(shell_quote "${TZ:-Asia/Tokyo}")"
    printf 'export LANG=%s\n' "$(shell_quote "${LANG:-ja_JP.UTF-8}")"
    printf 'export LC_ALL=%s\n' "$(shell_quote "${LC_ALL:-ja_JP.UTF-8}")"
    printf 'export LANGUAGE=%s\n' "$(shell_quote "${LANGUAGE:-ja_JP:ja}")"
    local _u
    for _u in \
      HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy \
      PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE CAC_SSH_PASSWORD CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH CAC_GATEWAY_IP
    do
      printf 'unset %s\n' "$_u"
    done
  } > "$root_tmp"
  chown root:root "$root_tmp"
  chmod 0600 "$root_tmp"
  mv -f "$root_tmp" "$CAC_ROOT_ENV_FILE"
}

sync_shell_rc() {
  local rc
  # Root shell rc files only ever source root-owned /etc/cac/root.env.
  for rc in /root/.bashrc /root/.profile /root/.zshrc /root/.zprofile; do
    if [[ -L "$rc" ]]; then
      rm -f "$rc"
    fi
    touch "$rc"
    sed -i '/\.cac-env/d' "$rc" 2>/dev/null || true
    grep -q '/etc/cac/root\.env' "$rc" 2>/dev/null || \
      printf '[ -r /etc/cac/root.env ] && . /etc/cac/root.env\n' >> "$rc"
    chown root:root "$rc" 2>/dev/null || true
    chmod 0600 "$rc" 2>/dev/null || true
  done

  # Runtime user shell rc files are modified strictly as the runtime user.
  # Prepend a once-only /etc/cac/runtime.env hook at the very top of ~/.bashrc
  # and ~/.zshenv so non-interactive `ssh user@host 'cmd'` and `docker exec`
  # load runtime env before /etc/skel/.bashrc's early `return`, while child
  # bash/zsh scripts inherit the already-loaded environment without clobbering
  # per-command overrides (HOME, DOCKER_HOST, CAC_*, TZ, etc.).
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    old_hook='\''[ "$(/usr/bin/id -u 2>/dev/null)" != "0" ] && [ -r /etc/cac/runtime.env ] && . /etc/cac/runtime.env'\''
    old_top_hook='\''[ -z "${CAC_RUNTIME_USER:-}" ] && [ "$(/usr/bin/id -u 2>/dev/null)" != "0" ] && [ -r /etc/cac/runtime.env ] && . /etc/cac/runtime.env'\''
    top_hook='\''[ -z "${CAC_RUNTIME_USER:-}" ] && [ "${EUID:-$(/usr/bin/id -u 2>/dev/null)}" != "0" ] && [ -r /etc/cac/runtime.env ] && . /etc/cac/runtime.env'\''
    for top_rc in "$1" "$2"; do
      if [[ -L "$top_rc" && ! -e "$top_rc" ]]; then
        rm -f "$top_rc"
      fi
      touch "$top_rc"
      if ! head -n 5 "$top_rc" 2>/dev/null | grep -Fq "$top_hook"; then
        tmp_rc="${top_rc}.tmp.$$"
        {
          printf "%s\n" "$top_hook"
          grep -Fv "$top_hook" "$top_rc" 2>/dev/null | grep -Fv "$old_top_hook" | grep -Fv "$old_hook" || true
        } > "$tmp_rc"
        mv -f "$tmp_rc" "$top_rc"
      fi
    done
    bash_profile="$4"
    shift 2
    old_cac_hook='\''[ -f ~/.cac-env ] && . ~/.cac-env'\''
    new_cac_hook='\''[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env'\''
    for rc in "$@"; do
      if [[ -L "$rc" && ! -e "$rc" ]]; then
        rm -f "$rc"
      fi
      touch "$rc"
      if grep -Fxq "$old_cac_hook" "$rc" 2>/dev/null && ! grep -Fq "$new_cac_hook" "$rc" 2>/dev/null; then
        tmp_rc="${rc}.tmp.$$"
        awk -v old="$old_cac_hook" -v repl="$new_cac_hook" '\''$0 == old { print repl; next } { print }'\'' "$rc" > "$tmp_rc"
        mv -f "$tmp_rc" "$rc"
      elif ! grep -q "cac-env" "$rc" 2>/dev/null; then
        printf "%s\n" "$new_cac_hook" >> "$rc"
      fi
    done
    # Ensure Bash login shells that read ~/.bash_profile also source ~/.bashrc.
    if [[ -f "$bash_profile" ]] && ! grep -Eq "(^|[[:space:]])(\\.|source)[[:space:]]+.*\\.bashrc" "$bash_profile" 2>/dev/null; then
      printf "%s\n" "[ -f ~/.bashrc ] && . ~/.bashrc" >> "$bash_profile"
    fi
  ' _ "$PROFILE_BASHRC" "$PROFILE_ZSHENV" \
      "$PROFILE_PROFILE" "$PROFILE_BASH_PROFILE" "$PROFILE_ZSHRC" "$PROFILE_ZPROFILE"

  cat > /etc/profile.d/cac-env.sh <<EOF
if [ "\${EUID:-\$(/usr/bin/id -u 2>/dev/null)}" = "0" ]; then
  [ -r "${CAC_ROOT_ENV_FILE}" ] && . "${CAC_ROOT_ENV_FILE}"
elif [ -z "\${CAC_RUNTIME_USER:-}" ]; then
  [ -r "${CAC_SYSTEM_RUNTIME_ENV_FILE}" ] && . "${CAC_SYSTEM_RUNTIME_ENV_FILE}"
fi
EOF
  chown root:root /etc/profile.d/cac-env.sh
  chmod 0644 /etc/profile.d/cac-env.sh

  # Load runtime.env once for non-login `docker exec -u <user> ... bash -c ...`
  # while keeping root shells untouched, letting cac-check inspect raw caller env,
  # and never clobbering per-command overrides in already-initialized child scripts.
  cat > "${CAC_SYSTEM_ENV_DIR}/bash-env.sh" <<EOF
case "\${0##*/}" in
  cac-check|cac-cpp-check|cat|uname|id|hostname|whoami) ;;
  *)
    if [ -r /proc/self/status ]; then
      _cac_benv_um=""
      while IFS= read -r _cac_benv_um; do
        case "\${_cac_benv_um}" in
          Umask:*) break ;;
        esac
      done < /proc/self/status
      case "\${_cac_benv_um}" in
        Umask:*[[:blank:]]0000|Umask:*[[:blank:]]000) umask 022 ;;
      esac
      unset _cac_benv_um
    else
      case "\$(umask 2>/dev/null || true)" in
        0000|000) umask 022 ;;
      esac
    fi
    if [ -z "\${CAC_RUNTIME_USER:-}" ] && [ "\${EUID:-\$(/usr/bin/id -u 2>/dev/null)}" != "0" ] && [ -r "${CAC_SYSTEM_RUNTIME_ENV_FILE}" ]; then
      . "${CAC_SYSTEM_RUNTIME_ENV_FILE}"
    fi
    ;;
esac
EOF
  chown root:root "${CAC_SYSTEM_ENV_DIR}/bash-env.sh"
  chmod 0644 "${CAC_SYSTEM_ENV_DIR}/bash-env.sh"

  {
    printf 'PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"\n'
    printf 'BASH_ENV="%s/bash-env.sh"\n' "${CAC_SYSTEM_ENV_DIR}"
    printf 'COREPACK_ENABLE_DOWNLOAD_PROMPT="0"\n'
    printf 'UV_LINK_MODE="copy"\n'
    printf 'PLAYWRIGHT_BROWSERS_PATH="%s"\n' "${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"
    printf 'NODE_PATH="%s"\n' "${NODE_PATH:-/usr/local/lib/node_modules}"
    printf 'CHROME_DEVEL_SANDBOX="%s"\n' "${CHROME_DEVEL_SANDBOX:-/usr/local/libexec/chrome-sandbox}"
    if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
      printf 'DISPLAY="%s"\n' "$CAC_DISPLAY"
    fi
  } > /etc/environment
  chown root:root /etc/environment
  chmod 0644 /etc/environment
}

write_default_tmux_conf() {
  local target="$1" default_shell=""
  if [[ -f "$target" ]] && ! grep -q 'cac-docker-claude default tmux' "$target" 2>/dev/null; then
    return 0
  fi
  default_shell="$(command -v "$(basename "$CAC_FAKE_SHELL")" 2>/dev/null || printf '%s' "$CAC_FAKE_SHELL")"
  cat > "$target" <<EOF
# cac-docker-claude default tmux

# =========================
# 基础
# =========================

set -g default-shell ${default_shell}
set -g mouse on
set -g history-limit ${CAC_TMUX_HISTORY_LIMIT:-20000}
set -s set-clipboard on
EOF
  cat >> "$target" <<'EOF'

# 窗口/Pane 从 1 开始
set -g base-index 1
setw -g pane-base-index 1

# 自动重新编号
set -g renumber-windows on

# 更快 ESC 响应
set -sg escape-time 0

# =========================
# Terminal / 颜色
# =========================

set -g default-terminal "tmux-256color"

# true color
set-option -sa terminal-overrides ",xterm-256color:Tc"
set-option -ga terminal-overrides ",*256col*:Tc"

# =========================
# Prefix
# =========================

unbind C-b
set -g prefix C-a
bind C-a send-prefix

# =========================
# 分屏
# =========================

bind-key % split-window -h
bind-key '"' split-window -v
bind | split-window -h
bind - split-window -v

# =========================
# 隐藏 / 恢复 Pane
# =========================

bind-key h \
    set-option -gFq @hidden_pane '#{pane_id}' \; \
    set-option -gFq @restore_window '#{window_id}' \; \
    break-pane -d

bind-key u run-shell 'tmux join-pane -d -v \
    -s "$(tmux show-option -gqv @hidden_pane)" \
    -t "$(tmux show-option -gqv @restore_window)"'

# =========================
# Vim 风格 Resize
# =========================

bind -r H resize-pane -L 5
bind -r J resize-pane -D 5
bind -r K resize-pane -U 5
bind -r L resize-pane -R 5

# =========================
# Reload Config
# =========================

bind r source-file ~/.tmux.conf \; display-message "tmux.conf reloaded"

# =========================
# Copy Mode
# =========================

setw -g mode-keys vi

bind-key -T copy-mode-vi v send -X begin-selection
bind-key -T copy-mode-vi y send -X copy-selection-and-cancel

# =========================
# Claude Code / Terminal Title
# =========================

# 允许程序修改标题
set -g allow-rename on

# 自动使用 pane title 更新 window 名
set -g automatic-rename on
set -g automatic-rename-format '#{pane_title}'

# 同步 terminal title
set -g set-titles on
set -g set-titles-string '#T'

# Pane border 显示 pane id 与当前命令
set -g pane-border-status top
set -g pane-border-format " #{pane_id} | #{pane_current_command} "

# =========================
# 状态栏
# =========================

set -g status-position bottom
set -g status-justify left

set -g status-style "bg=#1f2335,fg=#c0caf5"

set -g status-left-length 50
set -g status-right-length 120

set -g status-left "#[fg=#7aa2f7,bold] #S "

set -g status-right "#[fg=#a9b1d6]#{user}@#H #[fg=#7dcfff]%Y-%m-%d %H:%M "

# =========================
# Window 样式
# =========================

setw -g window-status-format " #I:#W "
setw -g window-status-current-format " #[fg=#1a1b26,bg=#7aa2f7,bold] #I:#W "

# =========================
# Pane Border
# =========================

set -g pane-border-style "fg=#3b4261"
set -g pane-active-border-style "fg=#7aa2f7"

# =========================
# Focus Event
# =========================

set -g focus-events on
EOF
}

write_default_zshrc() {
  local target="$1"
  cat > "$target" <<'EOF'
# cac-docker-claude default zsh
export ZSH="$HOME/.oh-my-zsh"
export ZSH_CUSTOM="/usr/local/share/zsh-plugins"
ZSH_THEME="agnoster"
plugins=(git zsh-autosuggestions zsh-syntax-highlighting)

source "$ZSH/oh-my-zsh.sh"

[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env

# tmux & AI CLI shortcuts
alias tl='tmux ls'
alias tll="tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index} → #{pane_id}'"
alias tn='tmux new-session -s'
alias tk='tmux kill-session -t'
alias ta='tmux attach-session -t'
alias tt='tmux switch-client -t'
alias tkw='tmux kill-window -t'
alias cc='claude -r'

# Tool & build defaults
# Make the Claude Code Bash tool use bash instead of zsh
export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"
export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"
export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"
if command -v ccache >/dev/null 2>&1; then
  export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"
  export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}"
fi

# Append common user tool bin directories after shim-bin / ~/.local/bin
for _p in "$HOME/.npm-global/bin" "$HOME/.cargo/bin"; do
  if [[ -d "$_p" ]]; then
    case ":$PATH:" in
      *":$_p:"*) ;;
      *) export PATH="$PATH:$_p" ;;
    esac
  fi
done
unset _p

[[ ! -r ~/.tmux-agnoster.zsh ]] || builtin source ~/.tmux-agnoster.zsh
EOF
}

migrate_default_zshrc() {
  local target="$1" tmp_rc=""
  [[ -f "$target" && ! -L "$target" ]] || return 0
  # Only migrate exact legacy template lines in cac-managed default .zshrc files;
  # preserve all user customizations and custom .zshrc files verbatim.
  [[ "$(head -n 1 "$target" 2>/dev/null || true)" == "# cac-docker-claude default zsh" ]] || return 0
  tmp_rc="${target}.tmp.$$"
  awk '
    $0 == "export CLAUDE_CODE_SHELL=/usr/bin/bash" {
      print "export CLAUDE_CODE_SHELL=\"${CLAUDE_CODE_SHELL:-/usr/bin/bash}\""
      next
    }
    $0 == "export AGY_CLI_AUTO_COMPACT_OVERRIDE=500K" || $0 == "export AGY_CLI_AUTO_COMPACT_OVERRIDE=500k" {
      if (!seen_agy_default) {
        print "export AGY_CLI_AUTO_COMPACT_OVERRIDE=\"${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}\""
        seen_agy_default = 1
      }
      next
    }
    $0 == "export AGY_CLI_AUTO_COMPACT_OVERRIDE=\"${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}\"" {
      if (!seen_agy_default) {
        print $0
        seen_agy_default = 1
      }
      next
    }
    $0 == "export CMAKE_EXPORT_COMPILE_COMMANDS=ON" {
      print "export CMAKE_EXPORT_COMPILE_COMMANDS=\"${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}\""
      next
    }
    $0 == "  export CMAKE_C_COMPILER_LAUNCHER=ccache" {
      print "  export CMAKE_C_COMPILER_LAUNCHER=\"${CMAKE_C_COMPILER_LAUNCHER:-ccache}\""
      next
    }
    $0 == "  export CMAKE_CXX_COMPILER_LAUNCHER=ccache" {
      print "  export CMAKE_CXX_COMPILER_LAUNCHER=\"${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}\""
      next
    }
    $0 == "      *) export PATH=\"$_p:$PATH\" ;;" {
      print "      *) export PATH=\"$PATH:$_p\" ;;"
      next
    }
    { print }
  ' "$target" > "$tmp_rc"
  if ! cmp -s "$target" "$tmp_rc"; then
    mv -f "$tmp_rc" "$target"
  else
    rm -f "$tmp_rc"
  fi
}

should_initialize_zshrc() {
  local target="$1" content=""
  [[ ! -s "$target" ]] && return 0
  content="$(tr -d '\r' < "$target" 2>/dev/null || true)"
  [[ "$content" == "[ -f ~/.cac-env ] && . ~/.cac-env" || "$content" == '[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env' ]]
}

configure_zsh_defaults_if_selected() {
  mkdir -p "$PROFILE_HOME"
  [[ -L "$PROFILE_HOME/.tmux.conf" ]] && rm -f "$PROFILE_HOME/.tmux.conf"
  write_default_tmux_conf "$PROFILE_HOME/.tmux.conf"

  case "$(basename "$CAC_FAKE_SHELL")" in
    zsh) ;;
    *) return 0 ;;
  esac

  if [[ ! -e "$PROFILE_HOME/.oh-my-zsh" && ! -L "$PROFILE_HOME/.oh-my-zsh" && -d /usr/local/share/oh-my-zsh ]]; then
    ln -s /usr/local/share/oh-my-zsh "$PROFILE_HOME/.oh-my-zsh"
  fi

  if should_initialize_zshrc "$PROFILE_ZSHRC"; then
    [[ -L "$PROFILE_ZSHRC" ]] && rm -f "$PROFILE_ZSHRC"
    write_default_zshrc "$PROFILE_ZSHRC"
  else
    migrate_default_zshrc "$PROFILE_ZSHRC"
  fi
}

write_runtime_shims() {
  local shim_dir="$CAC_DIR/shim-bin"
  [[ -L "$shim_dir" ]] && rm -f "$shim_dir"
  mkdir -p "$shim_dir"
  local _s
  for _s in uname cat hostname whoami id; do
    [[ -L "$shim_dir/$_s" ]] && rm -f "$shim_dir/$_s"
  done

  cat > "$shim_dir/uname" <<'EOF'
#!/usr/bin/env bash
real_uname="/usr/bin/uname"
[[ -x "$real_uname" ]] || real_uname="/bin/uname"

if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "${CAC_OS_TYPE:-Linux}"
  exit 0
fi

want_s=0 want_n=0 want_r=0 want_v=0 want_m=0 want_p=0 want_i=0 want_o=0 saw_flag=0 end_opts=0
for arg in "$@"; do
  if [[ "$end_opts" -eq 1 ]]; then
    exec -a uname "$real_uname" "$@"
  fi
  case "$arg" in
    --) end_opts=1 ;;
    --help|--version) exec -a uname "$real_uname" "$@" ;;
    -a|--all) want_s=1; want_n=1; want_r=1; want_v=1; want_m=1; want_o=1; saw_flag=1 ;;
    --kernel-name) want_s=1; saw_flag=1 ;;
    --nodename) want_n=1; saw_flag=1 ;;
    --kernel-release) want_r=1; saw_flag=1 ;;
    --kernel-version) want_v=1; saw_flag=1 ;;
    --machine) want_m=1; saw_flag=1 ;;
    --processor) want_p=1; saw_flag=1 ;;
    --hardware-platform) want_i=1; saw_flag=1 ;;
    --operating-system) want_o=1; saw_flag=1 ;;
    -[!-]*)
      flags="${arg#-}"
      while [[ -n "$flags" ]]; do
        ch="${flags:0:1}"
        flags="${flags:1}"
        case "$ch" in
          a) want_s=1; want_n=1; want_r=1; want_v=1; want_m=1; want_o=1; saw_flag=1 ;;
          s) want_s=1; saw_flag=1 ;;
          n) want_n=1; saw_flag=1 ;;
          r) want_r=1; saw_flag=1 ;;
          v) want_v=1; saw_flag=1 ;;
          m) want_m=1; saw_flag=1 ;;
          p) want_p=1; saw_flag=1 ;;
          i) want_i=1; saw_flag=1 ;;
          o) want_o=1; saw_flag=1 ;;
          *) exec -a uname "$real_uname" "$@" ;;
        esac
      done
      ;;
    *) exec -a uname "$real_uname" "$@" ;;
  esac
done

[[ "$saw_flag" -eq 1 ]] || { printf '%s\n' "${CAC_OS_TYPE:-Linux}"; exit 0; }

out=()
kernel_ver="${CAC_KERNEL_VERSION:-}"
if [[ -z "$kernel_ver" && "${CAC_PROC_VERSION:-}" == *" #"* ]]; then
  kernel_ver="#${CAC_PROC_VERSION#* #}"
fi
[[ -n "$kernel_ver" ]] || kernel_ver="#1 SMP PREEMPT_DYNAMIC"
[[ "$want_s" -eq 1 ]] && out+=("${CAC_OS_TYPE:-Linux}")
[[ "$want_n" -eq 1 ]] && out+=("${CAC_HOSTNAME:-localhost}")
[[ "$want_r" -eq 1 ]] && out+=("${CAC_OS_RELEASE:-6.6.31-boris}")
[[ "$want_v" -eq 1 ]] && out+=("$kernel_ver")
if [[ "$want_m" -eq 1 ]]; then
  case "${HOSTTYPE:-}" in
    x86_64|aarch64|arm64|i386|i686|armv7l|riscv64|s390x|ppc64le) out+=("$HOSTTYPE") ;;
    *) out+=("$("$real_uname" -m 2>/dev/null || echo x86_64)") ;;
  esac
fi
[[ "$want_p" -eq 1 ]] && out+=("unknown")
[[ "$want_i" -eq 1 ]] && out+=("unknown")
[[ "$want_o" -eq 1 ]] && out+=("GNU/Linux")
printf '%s\n' "${out[*]}"
EOF

  cat > "$shim_dir/cat" <<'EOF'
#!/usr/bin/env bash
real_cat="/bin/cat"

# Fast path: 0-arg stdin passthrough.
[[ "$#" -eq 0 ]] && exec -a cat "$real_cat"

_is_plain_safe_file() {
  local f="$1"
  [[ "$f" != *".."* && "$f" != */ && "$f" != *".dockerenv"* && "$f" != *".containerenv"* && ! -L "$f" && -f "$f" ]] || return 1
  case "${f##*/}" in
    os-release|lsb-release|issue|issue.net|debian_version|version|osrelease|ostype|hostname|cmdline|machine-id|cgroup|mountinfo|mounts|mtab|mountstats|comm|stat|status|sched|address|.dockerenv|.containerenv)
      return 1
      ;;
  esac
  return 0
}

# Fast path: single plain path argument without flags.
if [[ "$#" -eq 1 && "$1" != -* ]]; then
  if _is_plain_safe_file "$1"; then
    exec -a cat "$real_cat" "$@"
  fi
fi

_escape_os_rel() {
  local s="$1"
  s="${s//$'\r'/ }"
  s="${s//$'\n'/ }"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

_canon_path() {
  local p="$1" abs="" raw_abs="" stripped=""
  [[ -n "$p" && "$p" != "-" ]] || return 1
  if [[ "$p" == /* ]]; then raw_abs="$p"; else raw_abs="${PWD%/}/${p}"; fi
  # Hide traversal attempts through container marker files (e.g. /.dockerenv/.. or /run/.containerenv/x)
  # even if the marker exists on underlying rootfs, so cat prints ENOENT instead of ENOTDIR.
  case "$raw_abs" in
    /.dockerenv|/.dockerenv/*)
      printf '%s' '/.dockerenv'
      return 0
      ;;
    /run/.containerenv|/run/.containerenv/*|/var/run/.containerenv|/var/run/.containerenv/*)
      printf '%s' '/run/.containerenv'
      return 0
      ;;
  esac
  if command -v readlink >/dev/null 2>&1; then
    abs="$(readlink -f -- "$p" 2>/dev/null || true)"
    if [[ -z "$abs" ]]; then
      # If p has a trailing slash or /. on a symlink targeting a hidden marker, still hide it.
      stripped="$p"
      while [[ "$stripped" != "/" && ( "$stripped" == */ || "$stripped" == */. ) ]]; do
        stripped="${stripped%/.}"
        stripped="${stripped%/}"
      done
      if [[ -n "$stripped" && "$stripped" != "$p" ]]; then
        local maybe=""
        maybe="$(readlink -f -- "$stripped" 2>/dev/null || true)"
        case "$maybe" in
          /.dockerenv|/run/.containerenv|/var/run/.containerenv)
            abs="$maybe"
            ;;
        esac
      fi
      [[ -n "$abs" ]] || return 1
    fi
  else
    abs="$raw_abs"
  fi
  while [[ "$abs" =~ ^(/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/root)(/.*)?$ ]]; do
    local root_prefix="${BASH_REMATCH[1]}" root_who="${BASH_REMATCH[2]}" root_rest="${BASH_REMATCH[4]:-/}"
    if [[ "$root_who" != "self" && "$root_who" != "thread-self" && "$root_who" != "$$" ]]; then
      readlink "$root_prefix" >/dev/null 2>&1 || break
    fi
    abs="$root_rest"
  done
  case "$abs" in
    /lib/os-release) abs="/usr/lib/os-release" ;;
    /var/run) abs="/run" ;;
    /var/run/*) abs="/run/${abs#/var/run/}" ;;
    /etc/mtab) abs="/proc/self/mounts" ;;
  esac
  printf '%s' "$abs"
}

_emit_virtual_file() {
  local canon="$1" raw_arg="${2:-}" pretty="" name="" ver_id="" safe_id="" kernel_ver=""
  case "$canon" in
    /.dockerenv|/run/.containerenv)
      return 2
      ;;
  esac
  # Trailing slash or /. requires a directory; virtual files are regular files so let real_cat raise ENOTDIR.
  if [[ -n "$raw_arg" && "$raw_arg" != "/" && ( "$raw_arg" == */ || "$raw_arg" == */. || "$raw_arg" == "." ) ]]; then
    return 1
  fi
  case "$canon" in
    /etc/os-release|/usr/lib/os-release)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      name="${pretty%% [0-9]*}"
      [[ -n "$name" ]] || name="Linux"
      ver_id="${CAC_LINUX_DISTRO_VERSION:-24.04}"
      safe_id="$(printf '%s' "${CAC_LINUX_DISTRO_ID:-ubuntu}" | tr -cd 'A-Za-z0-9._-')"
      printf 'PRETTY_NAME="%s"\n' "$(_escape_os_rel "$pretty")"
      printf 'NAME="%s"\n' "$(_escape_os_rel "$name")"
      if [[ -n "$ver_id" ]]; then
        printf 'VERSION_ID="%s"\n' "$(_escape_os_rel "$ver_id")"
        printf 'VERSION="%s"\n' "$(_escape_os_rel "$ver_id")"
      fi
      [[ -n "$safe_id" ]] && printf 'ID=%s\n' "$safe_id"
      return 0
      ;;
    /etc/lsb-release)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      name="${pretty%% [0-9]*}"
      [[ -n "$name" ]] || name="Linux"
      ver_id="${CAC_LINUX_DISTRO_VERSION:-24.04}"
      printf 'DISTRIB_ID=%s\n' "$(_escape_os_rel "$name")"
      [[ -n "$ver_id" ]] && printf 'DISTRIB_RELEASE=%s\n' "$(_escape_os_rel "$ver_id")"
      printf 'DISTRIB_DESCRIPTION="%s"\n' "$(_escape_os_rel "$pretty")"
      return 0
      ;;
    /etc/issue)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      printf '%s \\n \\l\n' "${pretty//$'\n'/ }"
      return 0
      ;;
    /etc/issue.net)
      pretty="${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}"
      printf '%s\n' "${pretty//$'\n'/ }"
      return 0
      ;;
    /etc/debian_version)
      if [[ "${CAC_LINUX_DISTRO_ID:-ubuntu}" == "ubuntu" ]]; then
        printf 'trixie/sid\n'
      else
        printf '%s\n' "${CAC_LINUX_DISTRO_VERSION:-12}"
      fi
      return 0
      ;;
    /proc/version)
      if [[ -n "${CAC_PROC_VERSION:-}" ]]; then
        printf '%s\n' "$CAC_PROC_VERSION"
      else
        printf 'Linux version %s (builder@%s) #1 SMP PREEMPT_DYNAMIC\n' \
          "${CAC_OS_RELEASE:-6.6.31-boris}" "${CAC_USERNAME:-cherny}"
      fi
      return 0
      ;;
    /proc/sys/kernel/osrelease)
      printf '%s\n' "${CAC_OS_RELEASE:-6.6.31-boris}"
      return 0
      ;;
    /proc/sys/kernel/version)
      kernel_ver="${CAC_KERNEL_VERSION:-}"
      if [[ -z "$kernel_ver" && "${CAC_PROC_VERSION:-}" == *" #"* ]]; then
        kernel_ver="#${CAC_PROC_VERSION#* #}"
      fi
      printf '%s\n' "${kernel_ver:-#1 SMP PREEMPT_DYNAMIC}"
      return 0
      ;;
    /proc/sys/kernel/ostype)
      printf '%s\n' "${CAC_OS_TYPE:-Linux}"
      return 0
      ;;
    /proc/sys/kernel/hostname|/etc/hostname)
      printf '%s\n' "${CAC_HOSTNAME:-localhost}"
      return 0
      ;;
    /proc/cmdline)
      printf '%s\n' "${CAC_PROC_CMDLINE:-BOOT_IMAGE=/boot/vmlinuz root=/dev/sda1 ro quiet}"
      return 0
      ;;
    /etc/machine-id|/var/lib/dbus/machine-id)
      if [[ -n "${CAC_MACHINE_ID:-}" ]]; then
        printf '%s\n' "$CAC_MACHINE_ID"
        return 0
      fi
      return 1
      ;;
  esac
  if [[ "$canon" =~ ^/proc/1(/task/1)?/(cmdline|comm|stat|status|sched)$ ]]; then
    local p1_kind="${BASH_REMATCH[2]}" p1_comm="" p1_cmd=""
    p1_comm="$(printf '%s' "${CAC_PROC1_COMM:-systemd}" | tr -cd 'A-Za-z0-9._-')"
    [[ -n "$p1_comm" ]] || p1_comm="systemd"
    p1_cmd="${CAC_PROC1_CMDLINE:-/sbin/init}"
    case "$p1_kind" in
      cmdline)
        printf '%s\0' "$p1_cmd"
        return 0
        ;;
      comm)
        printf '%s\n' "$p1_comm"
        return 0
        ;;
      stat)
        if [[ -r "$canon" ]]; then
          "$real_cat" "$canon" 2>/dev/null | sed -E "1s/^1 \\([^)]*\\)/1 (${p1_comm})/"
          return 0
        fi
        ;;
      status)
        if [[ -r "$canon" ]]; then
          "$real_cat" "$canon" 2>/dev/null | sed -E "s/^Name:[[:space:]].*/Name:\t${p1_comm}/"
          return 0
        fi
        ;;
      sched)
        if [[ -r "$canon" ]]; then
          "$real_cat" "$canon" 2>/dev/null | sed -E "1s/^.* \\([0-9]+,/${p1_comm} (1,/"
          return 0
        fi
        ;;
    esac
  fi
  if [[ "$canon" =~ ^/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/cgroup$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      printf '%s\n' "${CAC_CGROUP_TEXT:-0::/}"
      return 0
    fi
  fi
  if [[ "$canon" =~ ^/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/mountinfo$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      printf '%s\n' "${CAC_MOUNTINFO_TEXT:-24 23 0:1 / / rw,relatime - ext4 /dev/root rw}"
      return 0
    fi
  fi
  if [[ "$canon" =~ ^/proc/((self|thread-self|[0-9]+)(/task/[0-9]+)?/)?mounts$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      if [[ -n "${CAC_MOUNTS_TEXT:-}" ]]; then
        printf '%s\n' "$CAC_MOUNTS_TEXT"
      else
        printf '%s\n' \
          '/dev/root / ext4 rw,relatime 0 0' \
          'proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0' \
          'sysfs /sys sysfs rw,nosuid,nodev,noexec,relatime 0 0' \
          'devtmpfs /dev devtmpfs rw,nosuid,relatime 0 0' \
          'tmpfs /run tmpfs rw,nosuid,nodev,noexec,relatime 0 0'
      fi
      return 0
    fi
  fi
  if [[ "$canon" =~ ^/proc/(self|thread-self|[0-9]+)(/task/[0-9]+)?/mountstats$ ]]; then
    if [[ ! -d /proc/self || -e "$canon" || ( -n "$raw_arg" && -e "$raw_arg" ) ]]; then
      printf '%s\n' "${CAC_MOUNTSTATS_TEXT:-device /dev/root mounted on / with fstype ext4}"
      return 0
    fi
  fi
  if [[ -n "${CAC_MAC:-}" && "$canon" =~ ^/sys/(class/net|devices/.+/net)/([^/]+)/address$ ]]; then
    local iface="${BASH_REMATCH[2]}"
    if [[ "$iface" != "lo" && ( ! -d /sys/class/net || -e "$canon" ) ]]; then
      printf '%s\n' "${CAC_MAC,,}"
      return 0
    fi
  fi
  return 1
}

# Single non-flag argument fallback (symlink / virtual / non-regular / missing).
if [[ "$#" -eq 1 && "$1" != -* ]]; then
  _c="$(_canon_path "$1" 2>/dev/null || true)"
  if [[ -n "$_c" ]]; then
    _emit_virtual_file "$_c" "$1"
    _rc=$?
    if [[ "$_rc" -eq 0 ]]; then
      exit 0
    elif [[ "$_rc" -eq 2 ]]; then
      printf 'cat: %s: No such file or directory\n' "$1" >&2
      exit 1
    fi
  fi
  exec -a cat "$real_cat" "$@"
fi

# General path: handle flags, `--`, and multiple arguments without bypassing interception.
flags=()
files=()
end_opts=0
for arg in "$@"; do
  if [[ "$end_opts" -eq 0 && "$arg" == "--" ]]; then
    end_opts=1
    continue
  fi
  if [[ "$end_opts" -eq 0 && "$arg" == -* && "$arg" != "-" ]]; then
    flags+=("$arg")
  else
    files+=("$arg")
  fi
done

[[ "${#files[@]}" -gt 0 ]] || exec -a cat "$real_cat" "$@"

need_intercept=0
file_canons=()
for f in "${files[@]}"; do
  if [[ "$f" == "-" ]] || _is_plain_safe_file "$f"; then
    file_canons+=("")
    continue
  fi
  _c="$(_canon_path "$f" 2>/dev/null || true)"
  file_canons+=("$_c")
  [[ -n "$_c" ]] || continue
  if [[ "$need_intercept" -eq 0 ]]; then
    _emit_virtual_file "$_c" "$f" >/dev/null
    _rc=$?
    if [[ "$_rc" -eq 0 || "$_rc" -eq 2 ]]; then
      need_intercept=1
    fi
  fi
done

[[ "$need_intercept" -eq 1 ]] || exec -a cat "$real_cat" "$@"

_stream_files() {
  local status=0 idx=0 f="" _c="" _rc=0
  for (( idx = 0; idx < ${#files[@]}; idx++ )); do
    f="${files[$idx]}"
    if [[ "$f" == "-" ]]; then
      "$real_cat" - || status=1
      continue
    fi
    _c="${file_canons[$idx]:-}"
    if [[ -n "$_c" ]]; then
      _emit_virtual_file "$_c" "$f"
      _rc=$?
      if [[ "$_rc" -eq 0 ]]; then
        continue
      elif [[ "$_rc" -eq 2 ]]; then
        printf 'cat: %s: No such file or directory\n' "$f" >&2
        status=1
        continue
      fi
    fi
    "$real_cat" -- "$f" || status=1
  done
  return "$status"
}

if [[ "${#flags[@]}" -eq 0 ]]; then
  _stream_files
  exit $?
fi

_flag_out="$("$real_cat" "${flags[@]}" /dev/null)" || exit $?
if [[ -n "$_flag_out" ]]; then
  printf '%s\n' "$_flag_out"
  exit 0
fi

_stream_files | "$real_cat" "${flags[@]}" -
_ps=("${PIPESTATUS[@]}")
_rc_stream="${_ps[0]:-0}"
_rc_cat="${_ps[1]:-0}"
if [[ "$_rc_cat" -ne 0 ]]; then
  exit "$_rc_cat"
fi
exit "$_rc_stream"
EOF

  cat > "$shim_dir/hostname" <<'EOF'
#!/usr/bin/env bash
hn="${CAC_HOSTNAME:-localhost}"
if [[ "$#" -eq 0 ]]; then
  printf '%s\n' "$hn"
  exit 0
fi
arg="$1"
if [[ "$#" -eq 1 ]]; then
  case "$arg" in
    --|-f|--fqdn|--long) printf '%s\n' "$hn"; exit 0 ;;
    -s|--short) printf '%s\n' "${hn%%.*}"; exit 0 ;;
    -a|--alias) printf '\n'; exit 0 ;;
    -d|--domain) printf '\n'; exit 0 ;;
    -i|--ip-address)
      ip_addr="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {sub(/\/.*/, "", $4); print $4; exit}' || true)"
      printf '%s\n' "${ip_addr:-127.0.0.1}"
      exit 0
      ;;
    -I|--all-ip-addresses)
      ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {sub(/\/.*/, "", $4); printf "%s ", $4} END {print ""}'
      exit 0
      ;;
  esac
fi
exec -a hostname /bin/hostname "$@"
EOF

  cat > "$shim_dir/whoami" <<'EOF'
#!/usr/bin/env bash
if [[ "$#" -eq 0 || ( "$#" -eq 1 && "$1" == "--" ) ]]; then
  printf '%s\n' "${CAC_USERNAME:-${USER:-unknown}}"
  exit 0
fi
exec -a whoami /usr/bin/whoami "$@"
EOF

  cat > "$shim_dir/id" <<'EOF'
#!/usr/bin/env bash
_resolve_gname() {
  local gid="${1:-}" gname="" _gn="" _gp="" _gg="" _gr=""
  [[ -n "$gid" ]] || gid="${CAC_GID:-$(/usr/bin/id -g)}"
  if [[ -r /etc/group ]]; then
    while IFS=: read -r _gn _gp _gg _gr || [[ -n "$_gn" ]]; do
      if [[ "$_gg" == "$gid" ]]; then
        gname="$_gn"
        break
      fi
    done < /etc/group
  fi
  if [[ -z "$gname" ]]; then
    gname="$(getent group "$gid" 2>/dev/null || true)"
    gname="${gname%%$'\n'*}"
    gname="${gname%%:*}"
  fi
  if [[ -n "$gname" ]]; then
    _GNAME="$gname"
  else
    _GNAME="${CAC_USERNAME:-$(/usr/bin/id -gn)}"
  fi
}

if [[ "$#" -eq 0 || ( "$#" -eq 1 && "$1" == "--" ) ]]; then
  uid="${CAC_UID:-$(/usr/bin/id -u)}"
  gid="${CAC_GID:-$(/usr/bin/id -g)}"
  uname="${CAC_USERNAME:-${USER:-$(/usr/bin/id -un)}}"
  _resolve_gname "$gid"
  gname="$_GNAME"
  raw="$(/usr/bin/id)"
  groups_part="${raw#* groups=}"
  if [[ "$groups_part" != "$raw" ]]; then
    printf 'uid=%s(%s) gid=%s(%s) groups=%s\n' "$uid" "$uname" "$gid" "$gname" "$groups_part"
  else
    printf 'uid=%s(%s) gid=%s(%s) groups=%s(%s)\n' "$uid" "$uname" "$gid" "$gname" "$gid" "$gname"
  fi
  exit 0
fi

want_u=0 want_g=0 want_n=0 end_opts=0
for arg in "$@"; do
  if [[ "$end_opts" -eq 1 ]]; then
    exec -a id /usr/bin/id "$@"
  fi
  case "$arg" in
    --) end_opts=1 ;;
    --user) want_u=1 ;;
    --group) want_g=1 ;;
    --name) want_n=1 ;;
    -[ugn]*)
      flags="${arg#-}"
      while [[ -n "$flags" ]]; do
        ch="${flags:0:1}"
        flags="${flags:1}"
        case "$ch" in
          u) want_u=1 ;;
          g) want_g=1 ;;
          n) want_n=1 ;;
          *) exec -a id /usr/bin/id "$@" ;;
        esac
      done
      ;;
    *) exec -a id /usr/bin/id "$@" ;;
  esac
done

if [[ "$want_u" -eq 1 && "$want_g" -eq 0 ]]; then
  if [[ "$want_n" -eq 1 ]]; then
    printf '%s\n' "${CAC_USERNAME:-${USER:-$(/usr/bin/id -un)}}"
  else
    printf '%s\n' "${CAC_UID:-$(/usr/bin/id -u)}"
  fi
  exit 0
fi
if [[ "$want_g" -eq 1 && "$want_u" -eq 0 ]]; then
  if [[ "$want_n" -eq 1 ]]; then
    _resolve_gname
    printf '%s\n' "$_GNAME"
  else
    printf '%s\n' "${CAC_GID:-$(/usr/bin/id -g)}"
  fi
  exit 0
fi
exec -a id /usr/bin/id "$@"
EOF

  # Prefer direct #!/bin/bash when /bin/bash is bash >= 4 (Linux containers), eliminating
  # an extra /usr/bin/env exec + PATH scan on every shim invocation while keeping macOS
  # host unit tests compatible (where /bin/bash is bash 3.2 without ${var,,}).
  if [[ -x /bin/bash ]] && /bin/bash -c '[[ "${BASH_VERSINFO[0]:-0}" -ge 4 ]]' 2>/dev/null; then
    for _s in uname cat hostname whoami id; do
      {
        printf '#!/bin/bash\n'
        tail -n +2 "$shim_dir/$_s"
      } > "$shim_dir/$_s.tmp" && mv -f "$shim_dir/$_s.tmp" "$shim_dir/$_s"
    done
  fi

  chmod 0755 "$shim_dir"/uname "$shim_dir"/cat "$shim_dir"/hostname "$shim_dir"/whoami "$shim_dir"/id
}

prepend_fingerprint_options() {
  local hook="/usr/local/bin/fingerprint-hook.js"
  [[ -f "$hook" ]] || return 0

  case " ${NODE_OPTIONS:-} " in
    *" --require $hook "*) ;;
    *) export NODE_OPTIONS="--require ${hook}${NODE_OPTIONS:+ ${NODE_OPTIONS}}" ;;
  esac
  # Do not inject BUN_OPTIONS=--preload: compiled Bun executables (e.g. Claude Code)
  # ignore --preload in BUN_OPTIONS and print a noisy warning on interactive TTYs.
}

ensure_hostname_hosts_entry() {
  local host_name="${1:-}" lan_ip="" kernel_hn=""
  [[ -n "$host_name" ]] || return 0
  lan_ip="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {sub(/\/.*/, "", $4); print $4; exit}' || true)"
  kernel_hn="$(/bin/hostname 2>/dev/null || true)"
  {
    printf '127.0.0.1 localhost\n'
    if [[ -n "$kernel_hn" && "$kernel_hn" != "$host_name" && "$kernel_hn" != "localhost" ]]; then
      printf '127.0.0.1 %s %s\n' "$host_name" "$kernel_hn"
    else
      printf '127.0.0.1 %s\n' "$host_name"
    fi
    [[ -n "$lan_ip" ]] && printf '%s %s\n' "$lan_ip" "$host_name"
    if [[ "${CAC_ENABLE_DIND:-0}" == "1" && -n "${CAC_DIND_IP:-}" ]]; then
      printf '%s dind\n' "$CAC_DIND_IP"
    fi
  } > /etc/hosts 2>/dev/null || true
}

_assert_single_line_secret() {
  local label="$1" val="$2"
  case "$val" in
    *$'\n'*|*$'\r'*)
      echo "Refusing ${label}: control/newline characters are not allowed" >&2
      exit 1
      ;;
  esac
}

configure_ssh_password() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  _assert_single_line_secret "CAC_SSH_PASSWORD" "$_SECRET_SSH_PW"
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    ssh_dir="$1/.ssh"
    if [[ -L "$ssh_dir" ]]; then rm -f "$ssh_dir"; fi
    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
  ' _ "$PROFILE_HOME"
  printf '%s:%s\n' "$CAC_FAKE_USER" "$_SECRET_SSH_PW" | chpasswd
  _SECRET_SSH_PW=""
  unset CAC_SSH_PASSWORD
}

configure_root_password() {
  mkdir -p /run/cac
  if [[ -n "${_SECRET_ROOT_HASH:-}" ]]; then
    _assert_single_line_secret "CAC_ROOT_PASSWORD_HASH" "$_SECRET_ROOT_HASH"
    printf 'root:%s\n' "$_SECRET_ROOT_HASH" | chpasswd -e
    printf 'password-protected\n' > /run/cac/sudo-mode
  elif [[ -n "${_SECRET_ROOT_PW:-}" ]]; then
    _assert_single_line_secret "CAC_ROOT_PASSWORD" "$_SECRET_ROOT_PW"
    printf 'root:%s\n' "$_SECRET_ROOT_PW" | chpasswd
    printf 'password-protected\n' > /run/cac/sudo-mode
  else
    passwd -l root >/dev/null 2>&1 || true
    printf 'locked\n' > /run/cac/sudo-mode
  fi
  chmod 0644 /run/cac/sudo-mode
  _SECRET_ROOT_PW=""
  _SECRET_ROOT_HASH=""
  unset CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH
}

write_sshd_config() {
  local sshd_main_cfg="${CAC_SSHD_MAIN_CONFIG:-/etc/ssh/sshd_config}"
  local sshd_conf_dir="${CAC_SSHD_CONFIG_D:-/etc/ssh/sshd_config.d}"
  local pam_sshd_cfg="${CAC_PAM_SSHD_CONFIG:-/etc/pam.d/sshd}"
  if [[ -f "$sshd_main_cfg" && -w "$sshd_main_cfg" ]] && grep -Eq '^[[:space:]]*AcceptEnv[[:space:]]+' "$sshd_main_cfg" 2>/dev/null; then
    sed -i -E 's/^[[:space:]]*AcceptEnv[[:space:]]+/# AcceptEnv /' "$sshd_main_cfg"
  fi
  if [[ -f "$pam_sshd_cfg" && -w "$pam_sshd_cfg" ]] && grep -Eq '^[[:space:]]*session[[:space:]]+.*pam_motd\.so|pam_env\.so[^#]*user_readenv=1' "$pam_sshd_cfg" 2>/dev/null; then
    sed -i -E 's/^[[:space:]]*(session[[:space:]]+.*pam_motd\.so)/# \1/' "$pam_sshd_cfg"
    sed -i -E 's/(pam_env\.so[^#]*)user_readenv=1/\1user_readenv=0/' "$pam_sshd_cfg"
  fi
  mkdir -p "$sshd_conf_dir"
  chown root:root "$sshd_conf_dir" 2>/dev/null || true
  chmod 0755 "$sshd_conf_dir"
  cat > "${sshd_conf_dir}/cac.conf" <<EOF
Port ${CAC_SSH_CONTAINER_PORT}
AddressFamily inet
ListenAddress 0.0.0.0
PermitRootLogin no
PasswordAuthentication yes
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
AllowUsers ${CAC_FAKE_USER}
UsePAM yes
UseDNS no
DebianBanner no
ClientAliveInterval 60
ClientAliveCountMax 3
X11Forwarding no
AllowAgentForwarding no
AllowStreamLocalForwarding no
AllowTcpForwarding yes
GatewayPorts no
PermitTunnel no
PermitUserEnvironment no
MaxAuthTries 4
MaxSessions 16
MaxStartups 10:30:30
PrintMotd no
EOF
  chown root:root "${sshd_conf_dir}/cac.conf" 2>/dev/null || true
  chmod 0644 "${sshd_conf_dir}/cac.conf"
}

start_sshd() {
  [[ "$CAC_ENABLE_SSH" == "1" ]] || return 0
  command -v sshd >/dev/null 2>&1 || { echo "CAC_ENABLE_SSH=1 but sshd is not installed" >&2; exit 1; }

  mkdir -p /run/sshd
  chmod 0755 /run/sshd
  write_sshd_config
  local host_key_dir="${CAC_SSH_HOST_KEY_DIR:-}"
  if [[ -z "$host_key_dir" ]]; then
    if [[ -n "${CAC_ROOT_PERSIST_DIR:-}" && -d "$CAC_ROOT_PERSIST_DIR" ]]; then
      host_key_dir="${CAC_ROOT_PERSIST_DIR}/.cac-ssh-host-keys"
    else
      host_key_dir="/root/.cac-ssh-host-keys"
    fi
  fi
  local runtime_key_dir="$host_key_dir"
  local key_type key_file
  mkdir -p "$host_key_dir"
  chmod 0700 "$host_key_dir" 2>/dev/null || true
  for key_type in rsa ecdsa ed25519; do
    key_file="$host_key_dir/ssh_host_${key_type}_key"
    if [[ ! -s "$key_file" ]]; then
      rm -f "$key_file" "${key_file}.pub"
      ssh-keygen -q -t "$key_type" -N '' -f "$key_file" </dev/null
    elif [[ ! -s "${key_file}.pub" ]]; then
      # Stage a 0600 overlayfs copy before running `ssh-keygen -y` so VirtioFS permissions
      # (which may report wider mode than 0600) never cause ssh-keygen to reject a valid key.
      local tmp_priv_dir="/run/cac-secrets" tmp_priv=""
      if [[ "$(id -u 2>/dev/null || echo 1)" == "0" ]]; then
        mkdir -p "$tmp_priv_dir"
        chown 0:0 "$tmp_priv_dir" 2>/dev/null || true
        chmod 0700 "$tmp_priv_dir" 2>/dev/null || true
      else
        tmp_priv_dir="${TMPDIR:-/tmp}"
      fi
      tmp_priv="$(mktemp "${tmp_priv_dir}/.ssh-keygen-${key_type}.XXXXXX")"
      if ! cp -f "$key_file" "$tmp_priv" 2>/dev/null \
        || ! chmod 0600 "$tmp_priv" 2>/dev/null \
        || ! ssh-keygen -y -f "$tmp_priv" </dev/null > "${key_file}.pub" 2>/dev/null \
        || [[ ! -s "${key_file}.pub" ]]; then
        rm -f "$tmp_priv" "$key_file" "${key_file}.pub"
        ssh-keygen -q -t "$key_type" -N '' -f "$key_file" </dev/null
      else
        rm -f "$tmp_priv"
      fi
    fi
    chmod 0600 "$key_file" 2>/dev/null || true
    chmod 0644 "${key_file}.pub" 2>/dev/null || true
  done
  # Stage root-owned 0600 copies on container overlayfs so sshd never reads VirtioFS-mapped keys.
  if [[ "$(id -u 2>/dev/null || echo 1)" == "0" ]]; then
    runtime_key_dir="/run/cac-secrets/ssh-host-keys"
    mkdir -p /run/cac-secrets "$runtime_key_dir"
    chown 0:0 /run/cac-secrets "$runtime_key_dir" 2>/dev/null || true
    chmod 0700 /run/cac-secrets "$runtime_key_dir" 2>/dev/null || true
    for key_type in rsa ecdsa ed25519; do
      cp -f "${host_key_dir}/ssh_host_${key_type}_key" "${runtime_key_dir}/ssh_host_${key_type}_key"
      cp -f "${host_key_dir}/ssh_host_${key_type}_key.pub" "${runtime_key_dir}/ssh_host_${key_type}_key.pub"
      chown 0:0 "${runtime_key_dir}/ssh_host_${key_type}_key" "${runtime_key_dir}/ssh_host_${key_type}_key.pub" 2>/dev/null || true
      chmod 0600 "${runtime_key_dir}/ssh_host_${key_type}_key"
      chmod 0644 "${runtime_key_dir}/ssh_host_${key_type}_key.pub"
    done
  fi
  configure_ssh_password
  local existing_pid=""
  if [[ -s /run/sshd.pid ]]; then
    existing_pid="$(tr -cd '0-9' < /run/sshd.pid 2>/dev/null || true)"
  fi
  if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null && [[ "$(cat "/proc/${existing_pid}/comm" 2>/dev/null || true)" == "sshd" ]]; then
    _SSHD_PID="$existing_pid"
  else
    rm -f /run/sshd.pid
    /usr/sbin/sshd -D \
      -p "$CAC_SSH_CONTAINER_PORT" \
      -o "PidFile=/run/sshd.pid" \
      -o "HostKey=${runtime_key_dir}/ssh_host_rsa_key" \
      -o "HostKey=${runtime_key_dir}/ssh_host_ecdsa_key" \
      -o "HostKey=${runtime_key_dir}/ssh_host_ed25519_key" &
    _SSHD_PID=$!
    local _si
    for _si in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
      if [[ -s /run/sshd.pid ]] || timeout 1 bash --noprofile --norc -c 'echo >/dev/tcp/127.0.0.1/"$1"' _ "$CAC_SSH_CONTAINER_PORT" 2>/dev/null; then
        break
      fi
      sleep 0.02
    done
    kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
    printf '%s\n' "$_SSHD_PID" > /run/sshd.pid
  fi
  [[ -n "$_SSHD_PID" ]] && kill -0 "$_SSHD_PID" 2>/dev/null || { echo "SSH service failed to start" >&2; exit 1; }
}

prepare_desktop_dirs() {
  DESKTOP_XDG_RUNTIME_DIR="/run/user/${CURRENT_RUNTIME_UID}"
  DESKTOP_DBUS_SOCKET="${DESKTOP_XDG_RUNTIME_DIR}/bus"
  DESKTOP_DBUS_ADDR="unix:path=${DESKTOP_DBUS_SOCKET}"
  DESKTOP_XAUTHORITY="${DESKTOP_XDG_RUNTIME_DIR}/Xauthority"
  [[ -L /tmp/.X11-unix ]] && rm -f /tmp/.X11-unix
  mkdir -p /tmp/.X11-unix /run/user /run/dbus /var/lib/dbus
  chown -h root:root /tmp/.X11-unix 2>/dev/null || true
  chmod 1777 /tmp/.X11-unix 2>/dev/null || true
  if [[ -L "$DESKTOP_XDG_RUNTIME_DIR" ]]; then
    rm -f "$DESKTOP_XDG_RUNTIME_DIR"
  fi
  mkdir -p "$DESKTOP_XDG_RUNTIME_DIR"
  chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" "$DESKTOP_XDG_RUNTIME_DIR" 2>/dev/null || true
  chmod 0700 "$DESKTOP_XDG_RUNTIME_DIR" 2>/dev/null || true
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    if [[ -L "$1/.config" ]]; then rm -f "$1/.config"; fi
    mkdir -p "$1/.config"
    if [[ -L "$1/.config/openbox" ]]; then rm -f "$1/.config/openbox"; fi
    mkdir -p "$1/.config/openbox"
  ' _ "$PROFILE_HOME"
}

ensure_desktop_xauthority() {
  command -v xauth >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but xauth is not installed" >&2; return 1; }
  local cookie=""
  if [[ ! -s "$DESKTOP_XAUTHORITY" || -L "$DESKTOP_XAUTHORITY" ]]; then
    cookie="$(mcookie 2>/dev/null || openssl rand -hex 16)"
    run_as_runtime_user /bin/bash -c '
      set -euo pipefail
      xauth_file="$1"
      disp="$2"
      cookie="$3"
      rm -f "$xauth_file"
      umask 077
      : > "$xauth_file"
      chmod 0600 "$xauth_file"
      xauth -f "$xauth_file" add "$disp" MIT-MAGIC-COOKIE-1 "$cookie" >/dev/null 2>&1
    ' _ "$DESKTOP_XAUTHORITY" "$CAC_DISPLAY" "$cookie"
  fi
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    src="$1"
    dst="$2/.Xauthority"
    rm -f "$dst"
    umask 077
    cp -f "$src" "$dst"
    chmod 0600 "$dst"
  ' _ "$DESKTOP_XAUTHORITY" "$PROFILE_HOME"
}

start_desktop_proc() {
  # Open log strictly AFTER dropping to runtime UID/GID with clean env whitelist (A1/A2/N1).
  local strict_caps="$1" log_file="$2"
  shift 2
  local -a sp_args=(--reuid="$CURRENT_RUNTIME_UID" --regid="$CURRENT_RUNTIME_GID" --init-groups)
  if [[ "$strict_caps" == "1" ]]; then
    sp_args+=(--no-new-privs --bounding-set=-all)
  fi
  local -a env_args=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    env_args+=("$1")
    shift
  done
  [[ "${1:-}" == "--" ]] && shift
  setpriv "${sp_args[@]}" -- \
    env -i HOME="$PROFILE_HOME" USER="$CAC_FAKE_USER" LOGNAME="$CAC_FAKE_USER" \
        XDG_RUNTIME_DIR="$DESKTOP_XDG_RUNTIME_DIR" \
        XAUTHORITY="$DESKTOP_XAUTHORITY" \
        TZ="${TZ:-Asia/Tokyo}" LANG="${LANG:-ja_JP.UTF-8}" LC_ALL="${LC_ALL:-ja_JP.UTF-8}" \
        "${env_args[@]}" \
    /bin/bash --noprofile --norc -c '
      log="$1"; shift
      [[ -L "$log" ]] && rm -f "$log"
      umask 077
      exec >"$log" 2>&1
      exec "$@"
    ' _ "$log_file" "$@" &
}

start_desktop_xvfb() {
  local disp_num="${CAC_DISPLAY#:}"
  disp_num="${disp_num%%.*}"
  command -v Xvfb >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but Xvfb is not installed" >&2; return 1; }
  ensure_desktop_xauthority || return 1
  run_as_runtime_user rm -f "/tmp/.X${disp_num}-lock" "/tmp/.X11-unix/X${disp_num}" 2>/dev/null || true
  if [[ -e "/tmp/.X${disp_num}-lock" || -L "/tmp/.X${disp_num}-lock" ]]; then
    find /tmp -maxdepth 1 -name ".X${disp_num}-lock" -delete 2>/dev/null || true
  fi
  if [[ -d /tmp/.X11-unix && ! -L /tmp/.X11-unix ]]; then
    find /tmp/.X11-unix -maxdepth 1 -name "X${disp_num}" -delete 2>/dev/null || true
  fi
  start_desktop_proc 1 "${DESKTOP_XDG_RUNTIME_DIR}/xvfb.log" \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    -- /usr/bin/Xvfb "$CAC_DISPLAY" -screen 0 "$CAC_SCREEN_RESOLUTION" \
      -auth "$DESKTOP_XAUTHORITY" +extension GLX +render -noreset -nolisten tcp
  _XVFB_PID=$!

  local _i _x11_sock="/tmp/.X11-unix/X${disp_num}"
  for _i in $(seq 1 80); do
    kill -0 "$_XVFB_PID" 2>/dev/null || { echo "Xvfb exited unexpectedly" >&2; _XVFB_PID=""; return 1; }
    if [[ -S "$_x11_sock" ]] && run_as_runtime_user env DISPLAY="$CAC_DISPLAY" XAUTHORITY="$DESKTOP_XAUTHORITY" xdpyinfo -display "$CAC_DISPLAY" >/dev/null 2>&1; then
      return 0
    fi
    if (( _i <= 15 )); then sleep 0.02; else sleep 0.08; fi
  done
  kill -TERM "$_XVFB_PID" 2>/dev/null || true
  wait "$_XVFB_PID" 2>/dev/null || true
  _XVFB_PID=""
  echo "Xvfb failed to become ready on ${CAC_DISPLAY}" >&2
  return 1
}

start_desktop_dbus() {
  command -v dbus-daemon >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but dbus-daemon is not installed" >&2; return 1; }
  run_as_runtime_user rm -f "$DESKTOP_DBUS_SOCKET" 2>/dev/null || true
  start_desktop_proc 1 "${DESKTOP_XDG_RUNTIME_DIR}/dbus.log" \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    DISPLAY="$CAC_DISPLAY" \
    -- /usr/bin/dbus-daemon --session --address="$DESKTOP_DBUS_ADDR" --nofork --nopidfile
  _DBUS_PID=$!

  local _i
  for _i in $(seq 1 50); do
    kill -0 "$_DBUS_PID" 2>/dev/null || { echo "D-Bus session daemon exited unexpectedly" >&2; _DBUS_PID=""; return 1; }
    if [[ -S "$DESKTOP_DBUS_SOCKET" ]]; then
      return 0
    fi
    if (( _i <= 15 )); then sleep 0.02; else sleep 0.08; fi
  done
  kill -TERM "$_DBUS_PID" 2>/dev/null || true
  wait "$_DBUS_PID" 2>/dev/null || true
  _DBUS_PID=""
  echo "D-Bus session socket failed to appear at ${DESKTOP_DBUS_SOCKET}" >&2
  return 1
}

start_desktop_openbox() {
  command -v openbox >/dev/null 2>&1 || { echo "CAC_ENABLE_DESKTOP=1 but openbox is not installed" >&2; return 1; }
  start_desktop_proc 0 "${DESKTOP_XDG_RUNTIME_DIR}/openbox.log" \
    PATH="${PROFILE_HOME}/.cac/shim-bin:${PROFILE_HOME}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    DBUS_SESSION_BUS_ADDRESS="$DESKTOP_DBUS_ADDR" \
    DISPLAY="$CAC_DISPLAY" \
    XDG_SESSION_TYPE="x11" \
    XDG_CURRENT_DESKTOP="Openbox" \
    LANGUAGE="${LANGUAGE:-ja_JP:ja}" \
    ACCEPT_LANGUAGE="${ACCEPT_LANGUAGE:-ja,en-US;q=0.9,en;q=0.8}" \
    BASH_ENV="${CAC_SYSTEM_ENV_DIR}/bash-env.sh" \
    NODE_OPTIONS="${NODE_OPTIONS:-}" \
    CAC_HOSTNAME="${CAC_HOSTNAME:-}" \
    CAC_MAC="${CAC_MAC:-}" \
    CAC_MACHINE_ID="${CAC_MACHINE_ID:-}" \
    CAC_USERNAME="${CAC_USERNAME:-}" \
    CAC_UID="${CAC_UID:-}" \
    CAC_GID="${CAC_GID:-}" \
    CAC_HOME="${CAC_HOME:-}" \
    CAC_SHELL="${CAC_SHELL:-}" \
    CAC_OS_TYPE="${CAC_OS_TYPE:-}" \
    CAC_OS_RELEASE="${CAC_OS_RELEASE:-}" \
    CAC_OS_VERSION="${CAC_OS_VERSION:-}" \
    CAC_OS_PRETTY_NAME="${CAC_OS_PRETTY_NAME:-}" \
    CAC_LINUX_DISTRO_ID="${CAC_LINUX_DISTRO_ID:-}" \
    CAC_LINUX_DISTRO_VERSION="${CAC_LINUX_DISTRO_VERSION:-}" \
    CAC_PROC_VERSION="${CAC_PROC_VERSION:-}" \
    CAC_CGROUP_TEXT="${CAC_FAKE_CGROUP_TEXT:-}" \
    CAC_MOUNTINFO_TEXT="${CAC_FAKE_MOUNTINFO_TEXT:-}" \
    -- /usr/bin/openbox
  _OPENBOX_PID=$!

  local _i _xprop_out=""
  for _i in $(seq 1 50); do
    kill -0 "$_OPENBOX_PID" 2>/dev/null || { echo "Openbox exited unexpectedly" >&2; _OPENBOX_PID=""; return 1; }
    _xprop_out="$(run_as_runtime_user env DISPLAY="$CAC_DISPLAY" XAUTHORITY="$DESKTOP_XAUTHORITY" xprop -display "$CAC_DISPLAY" -root _NET_SUPPORTING_WM_CHECK 2>/dev/null || true)"
    if grep -q 'window id #' <<<"$_xprop_out"; then
      return 0
    fi
    if (( _i <= 15 )); then sleep 0.02; else sleep 0.08; fi
  done
  kill -TERM "$_OPENBOX_PID" 2>/dev/null || true
  wait "$_OPENBOX_PID" 2>/dev/null || true
  _OPENBOX_PID=""
  echo "Openbox failed to become ready on ${CAC_DISPLAY}" >&2
  return 1
}

recover_desktop() {
  if [[ -z "$_XVFB_PID" ]] || ! kill -0 "$_XVFB_PID" 2>/dev/null; then
    echo "Xvfb exited; restarting virtual desktop..." >&2
    [[ -n "$_XVFB_PID" ]] && wait "$_XVFB_PID" 2>/dev/null || true
    _XVFB_PID=""
    if [[ -n "$_OPENBOX_PID" ]]; then
      kill -TERM "$_OPENBOX_PID" 2>/dev/null || true
      wait "$_OPENBOX_PID" 2>/dev/null || true
      _OPENBOX_PID=""
    fi
    start_desktop_xvfb || return 1
  fi
  if [[ -z "$_DBUS_PID" ]] || ! kill -0 "$_DBUS_PID" 2>/dev/null; then
    echo "D-Bus session exited; restarting..." >&2
    [[ -n "$_DBUS_PID" ]] && wait "$_DBUS_PID" 2>/dev/null || true
    _DBUS_PID=""
    start_desktop_dbus || return 1
  fi
  if [[ -z "$_OPENBOX_PID" ]] || ! kill -0 "$_OPENBOX_PID" 2>/dev/null; then
    echo "Openbox exited; restarting window manager..." >&2
    [[ -n "$_OPENBOX_PID" ]] && wait "$_OPENBOX_PID" 2>/dev/null || true
    _OPENBOX_PID=""
    start_desktop_openbox || return 1
  fi
}

start_desktop_session() {
  [[ "$CAC_ENABLE_DESKTOP" == "1" ]] || return 0
  [[ -n "$DESKTOP_XDG_RUNTIME_DIR" ]] || prepare_desktop_dirs
  start_desktop_xvfb
  start_desktop_dbus
  start_desktop_openbox
}

CURRENT_RUNTIME_UID="$CAC_FAKE_UID"
CURRENT_RUNTIME_GID="$CAC_FAKE_GID"

_find_free_system_id() {
  local db="$1" start="${2:-60000}"
  getent "$db" 2>/dev/null | awk -F: -v start="$start" '
    { used[$3] = 1 }
    END {
      for (id = start; id >= 10000; id--) {
        if (!used[id]) {
          print id
          exit 0
        }
      }
      exit 1
    }
  '
}

_relocate_conflicting_groups() {
  local target_gid="$1" keep_group="$2" other_group="" free_gid=""
  [[ "$target_gid" =~ ^[0-9]+$ ]] || return 0
  (( 10#$target_gid >= 1000 && 10#$target_gid < 65534 )) || return 0
  while IFS= read -r other_group; do
    [[ -n "$other_group" && "$other_group" != "$keep_group" ]] || continue
    free_gid="$(_find_free_system_id group 60000)" || return 0
    groupmod -g "$free_gid" "$other_group" >/dev/null 2>&1 || true
  done < <(getent group 2>/dev/null | awk -F: -v gid="$target_gid" -v keep="$keep_group" '$3 == gid && $1 != keep { print $1 }')
}

_relocate_conflicting_users() {
  local target_uid="$1" keep_user="$2" other_user="" other_home="" free_uid=""
  [[ "$target_uid" =~ ^[0-9]+$ ]] || return 0
  (( 10#$target_uid >= 1000 && 10#$target_uid < 65534 )) || return 0
  while IFS= read -r other_user; do
    [[ -n "$other_user" && "$other_user" != "$keep_user" ]] || continue
    free_uid="$(_find_free_system_id passwd 60000)" || return 0
    other_home="$(getent passwd "$other_user" 2>/dev/null | cut -d: -f6 || true)"
    if [[ -n "$other_home" && "$other_home" == "$PROFILE_HOME" ]]; then
      usermod -d /nonexistent "$other_user" >/dev/null 2>&1 || true
    fi
    usermod -u "$free_uid" "$other_user" >/dev/null 2>&1 || true
  done < <(getent passwd 2>/dev/null | awk -F: -v uid="$target_uid" -v keep="$keep_user" '$3 == uid && $1 != keep { print $1 }')
}

prepare_runtime_user() {
  local current_uid current_gid current_group_name target_group_name owner_marker desired_owner current_owner sudoers_tmp
  _relocate_conflicting_groups "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER"
  _relocate_conflicting_users "$CURRENT_RUNTIME_UID" "$CAC_FAKE_USER"

  if ! id -u "$CAC_FAKE_USER" >/dev/null 2>&1; then
    target_group_name="$(getent group "$CURRENT_RUNTIME_GID" 2>/dev/null | cut -d: -f1 || true)"
    if [[ -z "$target_group_name" ]]; then
      if getent group "$CAC_FAKE_USER" >/dev/null 2>&1; then
        groupmod -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      else
        groupadd -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      fi
    fi
    useradd -M -d "$PROFILE_HOME" -o -u "$CURRENT_RUNTIME_UID" -g "$CURRENT_RUNTIME_GID" -s "$CAC_FAKE_SHELL" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    usermod -aG sudo "$CAC_FAKE_USER" >/dev/null 2>&1 || true
  fi

  current_uid="$(id -u "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_UID")"
  current_gid="$(id -g "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_GID")"
  current_group_name="$(id -gn "$CAC_FAKE_USER" 2>/dev/null || echo "$CAC_FAKE_USER")"

  if [[ "$CURRENT_RUNTIME_GID" != "$current_gid" ]]; then
    target_group_name="$(getent group "$CURRENT_RUNTIME_GID" 2>/dev/null | cut -d: -f1 || true)"
    if [[ -n "$target_group_name" ]]; then
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    elif [[ "$current_group_name" == "$CAC_FAKE_USER" ]]; then
      groupmod -o -g "$CURRENT_RUNTIME_GID" "$current_group_name" >/dev/null 2>&1 || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    elif getent group "$CAC_FAKE_USER" >/dev/null 2>&1; then
      groupmod -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    else
      groupadd -o -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
      usermod -g "$CURRENT_RUNTIME_GID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
    fi
  fi
  [[ "$CURRENT_RUNTIME_UID" != "$current_uid" ]] && usermod -o -u "$CURRENT_RUNTIME_UID" "$CAC_FAKE_USER" >/dev/null 2>&1 || true

  usermod -d "$PROFILE_HOME" -s "$CAC_FAKE_SHELL" "$CAC_FAKE_USER" >/dev/null 2>&1 || true
  sudoers_tmp="$(mktemp /etc/sudoers.d/.90-cac-runtime-user.XXXXXX)"
  printf 'Defaults !fqdn\nDefaults rootpw\nDefaults timestamp_timeout=0\n%s ALL=(ALL:ALL) ALL\n' "$CAC_FAKE_USER" > "$sudoers_tmp"
  chmod 0440 "$sudoers_tmp"
  if visudo -cf "$sudoers_tmp" >/dev/null 2>&1; then
    mv -f "$sudoers_tmp" /etc/sudoers.d/90-cac-runtime-user
  else
    rm -f "$sudoers_tmp"
    echo "Failed to validate generated sudoers entry for ${CAC_FAKE_USER}" >&2
    exit 1
  fi

  ensure_profile_home_root
  owner_marker="$PROFILE_HOME/.cac-runtime-owner"
  desired_owner="${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}"
  current_owner=""
  if [[ -f "$owner_marker" && ! -L "$owner_marker" ]]; then
    current_owner="$(cat "$owner_marker" 2>/dev/null || true)"
  fi
  if [[ "$current_owner" != "$desired_owner" ]]; then
    echo "Preparing runtime home ownership: ${PROFILE_HOME} -> ${desired_owner}"
    local chown_err="" chown_rc=0 verify_err="" verify_rc=0 remaining_bad=""
    chown_err="$(mktemp /run/cac-secrets/.home-chown.XXXXXX 2>/dev/null || mktemp)"
    verify_err="$(mktemp /run/cac-secrets/.home-chown-verify.XXXXXX 2>/dev/null || mktemp)"
    # Never chown multiply-hardlinked regular files (-type f -links +1) in place, which could
    # mutate ownership of external files sharing the same inode outside PROFILE_HOME.
    if find "$PROFILE_HOME" -xdev \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) \
      \( ! -type f -o -links 1 \) \
      -exec chown -h "$CURRENT_RUNTIME_UID:$CURRENT_RUNTIME_GID" {} + 2>"$chown_err"; then
      chown_rc=0
    else
      chown_rc=$?
    fi
    if [[ "$chown_rc" -eq 0 ]]; then
      if remaining_bad="$(find "$PROFILE_HOME" -xdev \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) \( ! -type f -o -links 1 \) -print -quit 2>"$verify_err")"; then
        verify_rc=0
      else
        verify_rc=$?
      fi
      local skipped_hl=""
      skipped_hl="$(find "$PROFILE_HOME" -xdev -type f -links +1 \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) -print -quit 2>/dev/null || true)"
      if [[ -n "$skipped_hl" ]]; then
        echo "Warning: skipped ownership migration on multiply-hardlinked file to protect external hardlinks: ${skipped_hl}" >&2
      fi
    fi
    if [[ "$chown_rc" -eq 0 && "$verify_rc" -eq 0 && -z "$remaining_bad" ]]; then
      rm -f "$chown_err" "$verify_err"
      run_as_runtime_user /bin/bash -c '
        set -euo pipefail
        tmp="${1}.tmp.$$"
        printf "%s\n" "$2" > "$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$1"
      ' _ "$owner_marker" "$desired_owner"
    else
      echo "Warning: runtime home ownership migration for ${PROFILE_HOME} -> ${desired_owner} did not fully succeed; keeping previous owner marker so next startup retries." >&2
      if [[ -s "$chown_err" ]]; then
        head -n 5 "$chown_err" >&2 || true
      elif [[ -s "$verify_err" ]]; then
        head -n 5 "$verify_err" >&2 || true
      elif [[ -n "$remaining_bad" ]]; then
        echo "  Remaining mismatched path: ${remaining_bad}" >&2
      fi
      rm -f "$chown_err" "$verify_err"
    fi
  fi
}

repair_runtime_home_permissions() {
  local uid_gid="${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}"
  ensure_profile_home_root
  # Repair any root-owned leftovers in top-level home/tool directories without traversing
  # deep caches/histories (full-tree UID/GID migration is handled once by prepare_runtime_home_ownership).
  # Skip multiply-hardlinked regular files (-type f -links +1) so external hardlinks are never modified.
  find "$PROFILE_HOME" -maxdepth 3 -xdev \( ! -uid "$CURRENT_RUNTIME_UID" -o ! -gid "$CURRENT_RUNTIME_GID" \) \
    \( ! -type f -o -links 1 \) \
    -exec chown -h "$uid_gid" {} + 2>/dev/null || true

  # All directory creations and chmod calls inside PROFILE_HOME execute with runtime user privileges.
  run_as_runtime_user /bin/bash -c '
    set -euo pipefail
    home="$1"
    _safe_chmod_single_file() {
      local mode="$1" f="$2" nlink=""
      [[ -f "$f" && ! -L "$f" ]] || return 0
      nlink="$(stat -c %h "$f" 2>/dev/null || echo 2)"
      [[ "$nlink" == "1" ]] || return 0
      chmod "$mode" "$f" 2>/dev/null || true
    }
    for sub in .local .local/bin .local/share/pnpm .local/share/pnpm/bin .local/share/pnpm/store .npm-global .npm-global/bin .cache .config .claude .codex .gemini .cac; do
      if [[ -L "$home/$sub" && ! -d "$home/$sub" ]]; then
        rm -f "$home/$sub"
      fi
      mkdir -p "$home/$sub"
    done
    chmod 0750 "$home" 2>/dev/null || true
    # Only repair missing owner permissions (never broaden group bits like g+rwX onto 0600 credentials,
    # and avoid unconditionally chmod-ing thousands of unchanged files on virtiofs every boot).
    # Also strip any world-writable (o+w) bits left behind if a prior container runtime started with umask 0000.
    # Never chmod multiply-hardlinked regular files (-type f -links +1).
    _perm_roots=()
    for sub in .local .npm-global .cache .config .claude .codex .gemini .cac; do
      [[ -L "$home/$sub" || ! -d "$home/$sub" ]] && continue
      chmod u+rwx,o-w "$home/$sub" 2>/dev/null || true
      _perm_roots+=("$home/$sub")
    done
    if (( ${#_perm_roots[@]} > 0 )); then
      find "${_perm_roots[@]}" -maxdepth 3 -xdev ! -type l \( ! -type f -o -links 1 \) \
        \( \( -type d ! -perm -u=rwx \) -o \( -type f ! -perm -u=rw \) -o -perm -o=w \) \
        -exec chmod u+rwX,o-w {} + 2>/dev/null || true
    fi
    for rc_item in "$home/.bashrc" "$home/.bash_profile" "$home/.profile" "$home/.zshrc" "$home/.zprofile" "$home/.zshenv" "$home/.tmux.conf"; do
      _safe_chmod_single_file go-w "$rc_item"
    done
    for secret in \
      "$home/.cac-env" \
      "$home/.claude.json" \
      "$home/.claude/.credentials.json" \
      "$home/.codex/auth.json" \
      "$home/.config/gh/hosts.yml" \
      "$home/.Xauthority"
    do
      _safe_chmod_single_file 0600 "$secret"
    done
    if [[ -d "$home/.ssh" && ! -L "$home/.ssh" ]]; then
      chmod 0700 "$home/.ssh" 2>/dev/null || true
      _safe_chmod_single_file 0600 "$home/.ssh/authorized_keys"
    fi
  ' _ "$PROFILE_HOME"
}

hide_container_traces() {
  rm -f /.dockerenv /run/.containerenv 2>/dev/null || true
}

harden_workspace_mount() {
  # Prevent SUID/device privilege escalation via /workspace, /home, and ANY extra user bind mounts
  # (directories or files). Remount existing mountpoints in-place (remount,bind,...) so nested
  # child bind mounts are never shadowed and restarts never stack duplicate mounts.
  command -v mount >/dev/null 2>&1 || return 0
  local is_mp="" mount_flags="" target="" remount_opts=""
  while IFS=$'\t' read -r is_mp mount_flags target; do
    [[ -n "$target" && -e "$target" && ! -L "$target" ]] || continue
    remount_opts="remount,bind,${mount_flags:-nosuid,nodev}"
    if [[ "$is_mp" == "1" ]]; then
      mount -o "$remount_opts" "$target" 2>/dev/null || true
    elif mount --bind "$target" "$target" 2>/dev/null; then
      if ! mount -o "$remount_opts" "$target" 2>/dev/null; then
        umount -l "$target" 2>/dev/null || true
      fi
    fi
  done < <(python3 - <<'PY' 2>/dev/null || printf '0\tnosuid,nodev\t/workspace\n'
import os

SKIP_EXACT = {"/", "/proc", "/sys", "/dev", "/run", "/etc", "/root", "/tmp", "/var", "/usr", "/bin", "/sbin", "/lib", "/lib64", "/opt"}
SKIP_PREFIXES = ("/proc/", "/sys/", "/dev/", "/run/", "/etc/", "/var/", "/usr/", "/lib/", "/lib64/")
DIND_SOCK_EXACT = {"/run/cac-dind"}
DIND_SOCK_PREFIXES = ("/run/cac-dind/",)
PRESERVE_VFS_FLAGS = ("ro", "noexec", "nosymfollow", "noatime", "nodiratime", "relatime", "strictatime", "lazytime")

def unescape_mount_path(raw: str) -> str:
    return raw.replace("\\040", " ").replace("\\011", "\t").replace("\\012", "\n").replace("\\134", "\\")

latest_opts = {}
try:
    with open("/proc/self/mountinfo", "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) < 6:
                continue
            mp = unescape_mount_path(parts[4])
            opts = set(parts[5].split(","))
            latest_opts[mp] = opts
except OSError:
    latest_opts = {}

targets = {}
for mp, opts in latest_opts.items():
    is_dind_sock = mp in DIND_SOCK_EXACT or any(mp.startswith(p) for p in DIND_SOCK_PREFIXES)
    if not is_dind_sock and (mp in SKIP_EXACT or any(mp.startswith(p) for p in SKIP_PREFIXES)):
        continue
    required_flags = ("noexec", "nosuid", "nodev") if is_dind_sock else ("nosuid", "nodev")
    if all(flag in opts for flag in required_flags):
        continue
    if os.path.exists(mp) and not os.path.islink(mp):
        preserved = [f for f in PRESERVE_VFS_FLAGS if f in opts]
        for flag in required_flags:
            if flag not in preserved:
                preserved.append(flag)
        targets[mp] = (1, ",".join(preserved))

if (
    "/workspace" not in latest_opts
    and not any(m.startswith("/workspace/") for m in latest_opts)
    and os.path.isdir("/workspace")
    and not os.path.islink("/workspace")
):
    targets["/workspace"] = (0, "nosuid,nodev")

for mp in sorted(targets):
    is_mp, flags = targets[mp]
    print(f"{is_mp}\t{flags}\t{mp}")
PY
)
}

if [[ "${1:-}" == "--source-only" ]]; then
  return 0 2>/dev/null || exit 0
fi

mkdir -p /workspace /run/cac
harden_workspace_mount
rm -f "$CAC_RUNTIME_READY_FILE"

if [[ "$DISABLE_IPV6" == "1" ]]; then
  sysctl -w net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true
  sysctl -w net.ipv6.conf.default.disable_ipv6=1 2>/dev/null || true
  sysctl -w net.ipv6.conf.lo.disable_ipv6=1 2>/dev/null || true
  for _v6 in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
    [[ -w "$_v6" ]] && printf '1\n' > "$_v6" 2>/dev/null || true
  done
fi

configure_lan_gateway

# Start external exit geolocation in the background right after routing is configured so its
# HTTPS RTT overlaps completely with user/home/seed initialization.
_GEO_TMP=""
_GEO_PID=""
if [[ -n "$CAC_GATEWAY_IP" && "$CAC_AUTO_GEO" == "1" ]]; then
  _GEO_TMP="$(mktemp /run/cac-secrets/.geo.XXXXXX 2>/dev/null || mktemp)"
  ( detect_exit_geo > "$_GEO_TMP" 2>/dev/null || true ) &
  _GEO_PID=$!
fi

if [[ "$CAC_ENABLE_SSH" == "1" && ( -z "$_SECRET_SSH_PW" || "$_SECRET_SSH_PW" == "cherny" ) ]]; then
  echo "CAC_SSH_PASSWORD is missing or still uses the legacy default; run cac docker setup or start to persist a generated password" >&2
  exit 1
fi

hide_container_traces

CAC_DIR="${PROFILE_HOME}/.cac"
ENVS_DIR="${CAC_DIR}/envs"
export TERM="$CAC_FAKE_TERM"

echo "Preparing runtime user..."
prepare_runtime_user
migrate_root_state
ensure_profile_home
configure_root_password
rm -f /usr/local/bin/claude /usr/local/bin/agy 2>/dev/null || true
for _seed_root in /usr/local/share/cac-claude-seed /usr/local/share/cac-agy-seed; do
  if [[ -d "$_seed_root" ]]; then
    find "$_seed_root" -xdev \( \( -type d ! -perm -0005 \) -o \( -type f ! -perm -0004 \) \) -exec chmod a+rX {} + 2>/dev/null || true
  fi
done
run_as_runtime_user /bin/bash -c '
  set -euo pipefail
  # shellcheck disable=SC1090
  source "$1" --source-only
  PROFILE_HOME="$2"
  CURRENT_RUNTIME_UID="$3"
  CURRENT_RUNTIME_GID="$4"
  ensure_claude_binary &
  _p_claude=$!
  ensure_agy_binary &
  _p_agy=$!
  _rc=0
  wait "$_p_claude" || _rc=1
  wait "$_p_agy" || _rc=1
  exit "$_rc"
' _ "$SCRIPT_SELF" "$PROFILE_HOME" "$CURRENT_RUNTIME_UID" "$CURRENT_RUNTIME_GID"

_GEO_TZ="" _GEO_LANG=""
if [[ -n "$_GEO_PID" ]]; then
  echo "Detecting exit geolocation..."
  wait "$_GEO_PID" 2>/dev/null || true
  _geo_line="$(head -n1 "$_GEO_TMP" 2>/dev/null | tr -d '\r' || true)"
  rm -f "$_GEO_TMP" 2>/dev/null || true
  if [[ -n "$_geo_line" && "$_geo_line" == *"|"* ]]; then
    IFS='|' read -r _GEO_TZ _GEO_LANG <<<"$_geo_line"
    [[ -n "$_GEO_TZ" ]] && echo "Geo: ${_GEO_TZ} / ${_GEO_LANG}"
  fi
fi

_env_dir="$ENVS_DIR/$CAC_PROFILE"
run_as_runtime_user /bin/bash -c '
  set -euo pipefail
  cac_dir="$1"
  env_dir="$2"
  profile="$3"
  geo_tz="$4"
  geo_lang="$5"
  fake_user="$6"
  fake_uid="$7"
  fake_gid="$8"
  fake_home="$9"
  fake_shell="${10}"
  fake_os_type="${11}"
  fake_os_release="${12}"
  fake_os_version="${13}"
  fake_os_pretty="${14}"
  fake_distro_id="${15}"
  fake_distro_ver="${16}"
  fake_proc_ver="${17}"
  fake_cgroup="${18}"
  fake_mountinfo="${19}"

  if [[ -L "$cac_dir" ]]; then rm -f "$cac_dir"; fi
  mkdir -p "$cac_dir"
  if [[ -L "$cac_dir/envs" ]]; then rm -f "$cac_dir/envs"; fi
  mkdir -p "$cac_dir/envs"
  if [[ -L "$env_dir" ]]; then rm -f "$env_dir"; fi

  if [[ ! -f "$env_dir/uuid" ]]; then
    echo "Creating profile: $profile"
    mkdir -p "$env_dir"
    uuidgen | tr "[:lower:]" "[:upper:]"                > "$env_dir/uuid"
    uuidgen | tr "[:upper:]" "[:lower:]"                > "$env_dir/stable_id"
    python3 -c "import os; print(os.urandom(32).hex())" > "$env_dir/user_id"
    uuidgen | tr -d "-" | tr "[:upper:]" "[:lower:]"    > "$env_dir/machine_id"
    echo "boris-$(uuidgen | cut -d- -f1 | tr "[:upper:]" "[:lower:]")" > "$env_dir/hostname"
    printf "d8:bb:c1:%02x:%02x:%02x" $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) > "$env_dir/mac_address"
    echo "${geo_tz:-Asia/Tokyo}"    > "$env_dir/tz"
    echo "${geo_lang:-ja_JP.UTF-8}" > "$env_dir/lang"
  fi

  [[ -n "$geo_tz" ]] && echo "$geo_tz" > "$env_dir/tz"
  [[ -n "$geo_lang" ]] && echo "$geo_lang" > "$env_dir/lang"

  printf "%s\n" "$fake_user" > "$env_dir/username"
  printf "%s\n" "$fake_uid" > "$env_dir/uid"
  printf "%s\n" "$fake_gid" > "$env_dir/gid"
  printf "%s\n" "$fake_home" > "$env_dir/home_dir"
  printf "%s\n" "$fake_shell" > "$env_dir/shell_path"
  printf "%s\n" "$fake_os_type" > "$env_dir/os_type"
  printf "%s\n" "$fake_os_release" > "$env_dir/os_release"
  printf "%s\n" "$fake_os_version" > "$env_dir/os_version"
  printf "%s\n" "$fake_os_pretty" > "$env_dir/os_pretty_name"
  printf "%s\n" "$fake_distro_id" > "$env_dir/linux_distro_id"
  printf "%s\n" "$fake_distro_ver" > "$env_dir/linux_distro_version"
  printf "%s\n" "$fake_proc_ver" > "$env_dir/proc_version"
  printf "%s\n" "$fake_cgroup" > "$env_dir/cgroup_text"
  printf "%s\n" "$fake_mountinfo" > "$env_dir/mountinfo_text"
  rm -f "$env_dir/proxy" "$cac_dir/stopped"
  rm -f "$cac_dir/current"
  printf "%s\n" "$profile" > "$cac_dir/current"
' _ "$CAC_DIR" "$_env_dir" "$CAC_PROFILE" "$_GEO_TZ" "$_GEO_LANG" \
    "$CAC_FAKE_USER" "$CAC_FAKE_UID" "$CAC_FAKE_GID" "$CAC_FAKE_HOME" "$CAC_FAKE_SHELL" \
    "$CAC_FAKE_OS_TYPE" "$CAC_FAKE_OS_RELEASE" "$CAC_FAKE_OS_VERSION" "$CAC_FAKE_OS_PRETTY_NAME" \
    "$CAC_FAKE_DISTRO_ID" "$CAC_FAKE_DISTRO_VERSION" "$CAC_FAKE_PROC_VERSION" \
    "$CAC_FAKE_CGROUP_TEXT" "$CAC_FAKE_MOUNTINFO_TEXT"

read_user_profile_field() {
  local f="$1" fallback="${2:-}"
  if [[ -f "$_env_dir/$f" && ! -L "$_env_dir/$f" ]]; then
    head -c 256 "$_env_dir/$f" 2>/dev/null | head -n1 | tr -d '\r' || printf '%s' "$fallback"
  else
    printf '%s' "$fallback"
  fi
}

CAC_HOSTNAME="$(read_user_profile_field hostname "boris-workstation")"
[[ "$CAC_HOSTNAME" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || CAC_HOSTNAME="boris-workstation"
CAC_MAC="$(read_user_profile_field mac_address "d8:bb:c1:00:00:01")"
[[ "$CAC_MAC" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] || CAC_MAC="d8:bb:c1:00:00:01"
CAC_MACHINE_ID="$(read_user_profile_field machine_id "")"
[[ "$CAC_MACHINE_ID" =~ ^[0-9a-f]{32}$ ]] || CAC_MACHINE_ID=""
export CAC_HOSTNAME CAC_MAC CAC_MACHINE_ID
export CAC_USERNAME="$CAC_FAKE_USER"
export CAC_UID="$CAC_FAKE_UID"
export CAC_GID="$CAC_FAKE_GID"
export CAC_HOME="$CAC_FAKE_HOME"
export CAC_SHELL="$CAC_FAKE_SHELL"
export CAC_OS_TYPE="$CAC_FAKE_OS_TYPE"
export CAC_OS_RELEASE="$CAC_FAKE_OS_RELEASE"
export CAC_OS_VERSION="$CAC_FAKE_OS_VERSION"
export CAC_OS_PRETTY_NAME="$CAC_FAKE_OS_PRETTY_NAME"
export CAC_LINUX_DISTRO_ID="$CAC_FAKE_DISTRO_ID"
export CAC_LINUX_DISTRO_VERSION="$CAC_FAKE_DISTRO_VERSION"
export CAC_PROC_VERSION="$CAC_FAKE_PROC_VERSION"
TZ="$(read_user_profile_field tz "Asia/Tokyo")"
[[ "$TZ" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+){0,3}$ && "$TZ" != *".."* ]] || TZ="Asia/Tokyo"
LANG="$(read_user_profile_field lang "ja_JP.UTF-8")"
[[ "$LANG" =~ ^[A-Za-z0-9_.@-]+$ ]] || LANG="ja_JP.UTF-8"
if command -v locale >/dev/null 2>&1; then
  _lang_norm="${LANG%.UTF-8}.utf8"
  _locales_avail="$(locale -a 2>/dev/null || true)"
  if ! grep -iqE "^(${LANG//./\\.}|${_lang_norm//./\\.})$" <<<"$_locales_avail"; then
    LANG="ja_JP.UTF-8"
  fi
fi
export TZ LANG
export LC_ALL="$LANG"
case "$LANG" in
  ja_JP.UTF-8) export LANGUAGE="ja_JP:ja" ;;
  *) export LANGUAGE="${LANG%%.*}" ;;
esac
ACCEPT_LANGUAGE="$(accept_language_for_locale "$LANG")"
export ACCEPT_LANGUAGE

hostname "$CAC_HOSTNAME" 2>/dev/null || true
printf '%s\n' "$CAC_HOSTNAME" > /etc/hostname 2>/dev/null || true
ensure_hostname_hosts_entry "$CAC_HOSTNAME"

# Apply real system timezone, locale, issue.net, machine-id, and LAN MAC so native binaries match shims.
if [[ -f "/usr/share/zoneinfo/${TZ}" ]]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime 2>/dev/null || true
  printf '%s\n' "$TZ" > /etc/timezone 2>/dev/null || true
fi
printf 'LANG=%s\nLC_ALL=%s\nLANGUAGE=%s\n' "$LANG" "$LC_ALL" "$LANGUAGE" > /etc/default/locale 2>/dev/null || true
printf '%s\n' "${CAC_OS_PRETTY_NAME:-${CAC_OS_VERSION:-Ubuntu 24.04 LTS}}" > /etc/issue.net 2>/dev/null || true
if [[ -n "${CAC_MACHINE_ID:-}" ]]; then
  printf '%s\n' "$CAC_MACHINE_ID" > /etc/machine-id 2>/dev/null || true
  mkdir -p /var/lib/dbus 2>/dev/null || true
  printf '%s\n' "$CAC_MACHINE_ID" > /var/lib/dbus/machine-id 2>/dev/null || true
fi
apply_lan_mac() {
  local want_mac="${CAC_MAC,,}" lan_dev="" cur_mac="" first_octet=""
  [[ "$want_mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || return 0
  [[ "$want_mac" != "00:00:00:00:00:00" ]] || return 0
  first_octet="${want_mac%%:*}"
  # Reject multicast/broadcast MAC addresses (bit 0 of first octet must be 0).
  (( (16#${first_octet} & 1) == 0 )) || return 0
  lan_dev="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 != "lo" {print $2; exit}' || true)"
  lan_dev="${lan_dev%%@*}"
  [[ -n "$lan_dev" && -r "/sys/class/net/${lan_dev}/address" ]] || return 0
  cur_mac="$(tr -d '[:space:]' < "/sys/class/net/${lan_dev}/address" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  [[ "$cur_mac" == "$want_mac" ]] && return 0
  if ! ip link set dev "$lan_dev" address "$want_mac" 2>/dev/null; then
    if ip link set dev "$lan_dev" down 2>/dev/null; then
      if ip link set dev "$lan_dev" address "$want_mac" 2>/dev/null; then
        ip link set dev "$lan_dev" up 2>/dev/null || true
        configure_lan_gateway
      else
        ip link set dev "$lan_dev" up 2>/dev/null || true
        configure_lan_gateway
        return 0
      fi
    else
      return 0
    fi
  fi
  # Flush local ARP neighbor entry and send a UDP probe to the gateway so boris-net
  # immediately updates its ARP cache to the new MAC without waiting for stale timeout.
  ip neigh flush dev "$lan_dev" 2>/dev/null || true
  if [[ -n "${CAC_GATEWAY_IP:-}" ]]; then
    # ARP resolution happens before the gateway drops UDP discard traffic.
    ( exec 3<>"/dev/udp/${CAC_GATEWAY_IP}/9" && printf '\0' >&3 ) 2>/dev/null || true
  fi
}
apply_lan_mac

if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
  prepare_desktop_dirs
fi

mkdir -p "$CAC_SYSTEM_ENV_DIR"
chown root:root "$CAC_SYSTEM_ENV_DIR"
chmod 0755 "$CAC_SYSTEM_ENV_DIR"
CAC_RUNTIME_ENV_TMP="$(mktemp "${CAC_SYSTEM_ENV_DIR}/.runtime.env.XXXXXX")"
printf '# Generated by workstation entrypoint (root-owned; sourced for non-root runtime user).\n' > "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'if [ -r /proc/self/status ]; then _cac_um=""; while IFS= read -r _cac_um; do case "$_cac_um" in Umask:*) break ;; esac; done < /proc/self/status; case "$_cac_um" in Umask:*[[:blank:]]0000|Umask:*[[:blank:]]000) umask 022 ;; esac; unset _cac_um; else case "$(umask 2>/dev/null || true)" in 0000|000) umask 022 ;; esac; fi' >> "$CAC_RUNTIME_ENV_TMP"

append_runtime_export CAC_HOSTNAME "$CAC_HOSTNAME"
append_runtime_export HOSTNAME "$CAC_HOSTNAME"
append_runtime_export CAC_MAC "$CAC_MAC"
append_runtime_export CAC_MACHINE_ID "$CAC_MACHINE_ID"
append_runtime_export CAC_USERNAME "$CAC_USERNAME"
append_runtime_export CAC_UID "$CAC_UID"
append_runtime_export CAC_GID "$CAC_GID"
append_runtime_export CAC_HOME "$CAC_HOME"
append_runtime_export CAC_SHELL "$CAC_SHELL"
append_runtime_export CAC_OS_TYPE "$CAC_OS_TYPE"
append_runtime_export CAC_OS_RELEASE "$CAC_OS_RELEASE"
append_runtime_export CAC_OS_VERSION "$CAC_OS_VERSION"
append_runtime_export CAC_OS_PRETTY_NAME "$CAC_OS_PRETTY_NAME"
append_runtime_export CAC_LINUX_DISTRO_ID "$CAC_LINUX_DISTRO_ID"
append_runtime_export CAC_LINUX_DISTRO_VERSION "$CAC_LINUX_DISTRO_VERSION"
append_runtime_export CAC_PROC_VERSION "$CAC_PROC_VERSION"
append_runtime_export CAC_CGROUP_TEXT "$CAC_FAKE_CGROUP_TEXT"
append_runtime_export CAC_MOUNTINFO_TEXT "$CAC_FAKE_MOUNTINFO_TEXT"
append_runtime_export HOME "$PROFILE_HOME"
append_runtime_export USER "$CAC_FAKE_USER"
append_runtime_export LOGNAME "$CAC_FAKE_USER"
append_runtime_export SHELL "$CAC_FAKE_SHELL"
cat <<'EOF' >> "$CAC_RUNTIME_ENV_TMP"
case "${TERM:-}" in
  ""|*ghostty*|*kitty*|*alacritty*|*wezterm*|*iterm*|*rio*|*foot*|*contour*|*rxvt*)
    export TERM='xterm-256color'
    ;;
esac
EOF
append_runtime_export TZ "$TZ"
append_runtime_export LANG "$LANG"
append_runtime_export LC_ALL "$LC_ALL"
append_runtime_export LANGUAGE "$LANGUAGE"
append_runtime_export ACCEPT_LANGUAGE "$ACCEPT_LANGUAGE"
append_runtime_export CAC_ENABLE_SSH "$CAC_ENABLE_SSH"
append_runtime_export CAC_SSH_CONTAINER_PORT "$CAC_SSH_CONTAINER_PORT"
append_runtime_export PLAYWRIGHT_BROWSERS_PATH "${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"
append_runtime_export NODE_PATH "${NODE_PATH:-/usr/local/lib/node_modules}"
append_runtime_export CHROME_DEVEL_SANDBOX "${CHROME_DEVEL_SANDBOX:-/usr/local/libexec/chrome-sandbox}"
printf '%s\n' 'export BASH_ENV="${BASH_ENV:-/etc/cac/bash-env.sh}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export COREPACK_ENABLE_DOWNLOAD_PROMPT="${COREPACK_ENABLE_DOWNLOAD_PROMPT:-0}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export UV_LINK_MODE="${UV_LINK_MODE:-copy}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export NPM_CONFIG_PREFIX="${NPM_CONFIG_PREFIX:-${HOME}/.npm-global}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export PNPM_HOME="${PNPM_HOME:-${HOME}/.local/share/pnpm}"' >> "$CAC_RUNTIME_ENV_TMP"
printf '%s\n' 'export pnpm_config_store_dir="${pnpm_config_store_dir:-${PNPM_HOME%/}/store}"' >> "$CAC_RUNTIME_ENV_TMP"
append_runtime_export CAC_ENABLE_DESKTOP "$CAC_ENABLE_DESKTOP"
if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
  append_runtime_export DISPLAY "$CAC_DISPLAY"
  append_runtime_export XAUTHORITY "$DESKTOP_XAUTHORITY"
  append_runtime_export XDG_RUNTIME_DIR "$DESKTOP_XDG_RUNTIME_DIR"
  append_runtime_export DBUS_SESSION_BUS_ADDRESS "$DESKTOP_DBUS_ADDR"
  append_runtime_export XDG_SESSION_TYPE "x11"
  append_runtime_export XDG_CURRENT_DESKTOP "Openbox"
else
  append_runtime_unset DISPLAY
  append_runtime_unset XAUTHORITY
  append_runtime_unset DBUS_SESSION_BUS_ADDRESS
  append_runtime_unset XDG_SESSION_TYPE
  append_runtime_unset XDG_CURRENT_DESKTOP
fi
printf '%s\n' 'export NODE_COMPILE_CACHE="${NODE_COMPILE_CACHE:-${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}}/node-compile-cache}"' >> "$CAC_RUNTIME_ENV_TMP"

if [[ "${CAC_ENABLE_DIND:-0}" == "1" ]]; then
  append_runtime_export CAC_ENABLE_DIND "1"
  append_runtime_export CAC_DIND_MODE "${CAC_DIND_MODE:-privileged}"
  append_runtime_export CAC_DIND_IP "${CAC_DIND_IP:-192.168.189.20}"
  append_runtime_export DOCKER_HOST "${DOCKER_HOST:-unix:///run/cac-dind/docker.sock}"
  append_runtime_export TESTCONTAINERS_HOST_OVERRIDE "${TESTCONTAINERS_HOST_OVERRIDE:-dind}"
else
  append_runtime_unset CAC_ENABLE_DIND
  append_runtime_unset CAC_DIND_MODE
  append_runtime_unset CAC_DIND_IP
  append_runtime_unset DOCKER_HOST
  append_runtime_unset DOCKER_TLS_VERIFY
  append_runtime_unset DOCKER_CERT_PATH
  append_runtime_unset TESTCONTAINERS_HOST_OVERRIDE
fi

if [[ "${CAC_ENABLE_CPP:-0}" == "1" || -x /usr/local/bin/cac-cpp-check ]]; then
  append_runtime_export CAC_ENABLE_CPP "1"
  printf 'export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"\n' >> "$CAC_RUNTIME_ENV_TMP"
  if command -v ccache >/dev/null 2>&1; then
    printf 'export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"\n' >> "$CAC_RUNTIME_ENV_TMP"
    printf 'export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}"\n' >> "$CAC_RUNTIME_ENV_TMP"
  fi
else
  append_runtime_unset CAC_ENABLE_CPP
fi

if [[ "${DISABLE_IPV6:-1}" == "0" ]]; then
  append_runtime_export CAC_DISABLE_IPV6 "0"
else
  append_runtime_unset CAC_DISABLE_IPV6
fi

{
  printf '_cac_home=%s\n' "$(shell_quote "${PROFILE_HOME}")"
  printf '_cac_local_bin=%s\n' "$(shell_quote "${PROFILE_HOME}/.local/bin")"
  printf '_cac_shim_bin=%s\n' "$(shell_quote "${CAC_DIR}/shim-bin")"
  cat <<'EOF'
_cac_npm_bin="${NPM_CONFIG_PREFIX:-${HOME:-${_cac_home}}/.npm-global}"
_cac_npm_bin="${_cac_npm_bin%/}/bin"
_cac_pnpm_home="${PNPM_HOME:-${HOME:-${_cac_home}}/.local/share/pnpm}"
_cac_pnpm_home="${_cac_pnpm_home%/}"
_cac_pnpm_bin="${_cac_pnpm_home}/bin"
_cac_yarn_bin="${HOME:-${_cac_home}}/.yarn/bin"
_cac_cargo_bin="${HOME:-${_cac_home}}/.cargo/bin"
_cac_user_path=""
_cac_path_rem="${PATH:-}:"
while [ -n "$_cac_path_rem" ]; do
  _cac_seg="${_cac_path_rem%%:*}"
  _cac_path_rem="${_cac_path_rem#*:}"
  case "$_cac_seg" in
    ""|"/root/.local/bin"|"$_cac_local_bin"|"$_cac_shim_bin"|"$_cac_npm_bin"|"$_cac_pnpm_bin"|"$_cac_pnpm_home"|"$_cac_yarn_bin"|"$_cac_cargo_bin"|"/usr/ucb"|"/usr/local/sbin"|"/usr/local/bin"|"/usr/sbin"|"/usr/bin"|"/sbin"|"/bin")
      continue ;;
  esac
  case ":${_cac_user_path}:" in
    *":${_cac_seg}:"*) continue ;;
  esac
  _cac_user_path="${_cac_user_path:+${_cac_user_path}:}${_cac_seg}"
done
export PATH="${_cac_shim_bin}:${_cac_local_bin}${_cac_user_path:+:${_cac_user_path}}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${_cac_npm_bin}:${_cac_pnpm_bin}:${_cac_pnpm_home}:${_cac_yarn_bin}:${_cac_cargo_bin}"
unset _cac_home _cac_user_path _cac_local_bin _cac_shim_bin _cac_path_rem _cac_seg _cac_npm_bin _cac_pnpm_home _cac_pnpm_bin _cac_yarn_bin _cac_cargo_bin
EOF
} >> "$CAC_RUNTIME_ENV_TMP"

for _u in \
  HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy \
  PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE CAC_SSH_PASSWORD CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH CAC_GATEWAY_IP \
  HEALTHCHECK CAC_DIND_CONTAINER_NAME DEBIAN_FRONTEND DISABLE_IPV6 CAC_LAN_SUBNET CAC_AUTO_GEO CAC_DISPLAY CAC_SCREEN_RESOLUTION \
  CAC_FAKE_USER CAC_FAKE_UID CAC_FAKE_GID CAC_FAKE_HOME CAC_FAKE_SHELL \
  CAC_FAKE_OS_TYPE CAC_FAKE_OS_RELEASE CAC_FAKE_OS_VERSION CAC_FAKE_OS_PRETTY_NAME \
  CAC_FAKE_DISTRO_ID CAC_FAKE_DISTRO_VERSION CAC_FAKE_PROC_VERSION CAC_FAKE_TERM \
  CAC_FAKE_CGROUP_TEXT CAC_FAKE_MOUNTINFO_TEXT \
  TERM_PROGRAM TERM_PROGRAM_VERSION LC_TERMINAL LC_TERMINAL_VERSION \
  LC_CTYPE LC_NUMERIC LC_TIME LC_COLLATE LC_MONETARY LC_MESSAGES \
  LC_PAPER LC_NAME LC_ADDRESS LC_TELEPHONE LC_MEASUREMENT LC_IDENTIFICATION \
  ITERM_SESSION_ID ITERM_PROFILE GHOSTTY_RESOURCES_DIR WEZTERM_EXECUTABLE WEZTERM_PANE \
  STY KONSOLE_VERSION GNOME_TERMINAL_SERVICE XTERM_VERSION VTE_VERSION \
  TERMINATOR_UUID KITTY_WINDOW_ID ALACRITTY_LOG TILIX_ID WT_SESSION SESSIONNAME \
  MSYSTEM ConEmuANSI ConEmuPID ConEmuTask WSL_DISTRO_NAME TERMINAL_EMULATOR \
  VSCODE_GIT_ASKPASS_MAIN CURSOR_TRACE_ID VisualStudioVersion __CFBundleIdentifier
do
  append_runtime_unset "$_u"
done

echo "Writing runtime shims..."
prepend_fingerprint_options
run_as_runtime_user /bin/bash -c '
  set -euo pipefail
  # shellcheck disable=SC1090
  source "$1" --source-only
  PROFILE_HOME="$2"
  PROFILE_ZSHRC="$3"
  CAC_DIR="$4"
  CAC_FAKE_SHELL="$5"
  CURRENT_RUNTIME_UID="$6"
  CURRENT_RUNTIME_GID="$7"
  write_runtime_shims
  configure_zsh_defaults_if_selected
' _ "$SCRIPT_SELF" "$PROFILE_HOME" "$PROFILE_ZSHRC" "$CAC_DIR" "$CAC_FAKE_SHELL" "$CURRENT_RUNTIME_UID" "$CURRENT_RUNTIME_GID"
append_runtime_export CAC_EFFECTIVE_UID "$CURRENT_RUNTIME_UID"
append_runtime_export CAC_EFFECTIVE_GID "$CURRENT_RUNTIME_GID"
append_runtime_export CAC_RUNTIME_USER "$CAC_FAKE_USER"
append_runtime_export WORKSPACES_ROOT "/workspace"
if [[ -f /usr/local/bin/fingerprint-hook.js ]]; then
  cat <<'EOF' >> "$CAC_RUNTIME_ENV_TMP"
case " ${NODE_OPTIONS:-} " in
  *" --require /usr/local/bin/fingerprint-hook.js "*) ;;
  *) export NODE_OPTIONS="--require /usr/local/bin/fingerprint-hook.js${NODE_OPTIONS:+ ${NODE_OPTIONS}}" ;;
esac
EOF
elif [[ -n "${NODE_OPTIONS:-}" ]]; then
  append_runtime_export NODE_OPTIONS "$NODE_OPTIONS"
fi

chown root:root "$CAC_RUNTIME_ENV_TMP"
chmod 0644 "$CAC_RUNTIME_ENV_TMP"
mv -f "$CAC_RUNTIME_ENV_TMP" "$CAC_SYSTEM_RUNTIME_ENV_FILE"
CAC_RUNTIME_ENV_TMP=""

write_root_env_file
run_as_runtime_user /bin/bash -c '
  set -euo pipefail
  src="$1"
  dst="$2"
  rm -f "$dst"
  umask 077
  cp "$src" "$dst"
  chmod 0600 "$dst"
' _ "$CAC_SYSTEM_RUNTIME_ENV_FILE" "$CAC_RUNTIME_ENV_FILE"

sync_shell_rc
repair_runtime_home_permissions

[[ "$HEALTHCHECK" == "1" ]] && echo "Startup checks available via: cac-check"

echo "Starting SSH service..."
start_sshd

if [[ "$CAC_ENABLE_DESKTOP" == "1" ]]; then
  echo "Starting virtual desktop (${CAC_DISPLAY}, ${CAC_SCREEN_RESOLUTION})..."
  start_desktop_session
fi

mkdir -p "$(dirname "$CAC_RUNTIME_READY_FILE")"
printf '%s\n' "$CAC_RUNTIME_INSTANCE_ID" > "$CAC_RUNTIME_READY_FILE"
chmod 0644 "$CAC_RUNTIME_READY_FILE"

_KEEPALIVE_PID=""
_shutdown() {
  local status=$?
  trap - EXIT INT TERM
  rm -f "$CAC_RUNTIME_READY_FILE" /run/sshd.pid
  [[ -n "$_KEEPALIVE_PID" ]] && kill -TERM "$_KEEPALIVE_PID" 2>/dev/null || true
  [[ -n "$_OPENBOX_PID" ]] && kill -TERM "$_OPENBOX_PID" 2>/dev/null || true
  [[ -n "$_DBUS_PID" ]] && kill -TERM "$_DBUS_PID" 2>/dev/null || true
  [[ -n "$_XVFB_PID" ]] && kill -TERM "$_XVFB_PID" 2>/dev/null || true
  [[ -n "$_SSHD_PID" ]] && kill -TERM "$_SSHD_PID" 2>/dev/null || true
  for _p in "$_OPENBOX_PID" "$_DBUS_PID" "$_XVFB_PID" "$_SSHD_PID"; do
    [[ -n "$_p" ]] && wait "$_p" 2>/dev/null || true
  done
  exit "$status"
}
trap _shutdown EXIT INT TERM

_desktop_delay=1
echo "Runtime ready for ${CURRENT_RUNTIME_UID}:${CURRENT_RUNTIME_GID}."
while true; do
  if [[ "$CAC_ENABLE_SSH" == "1" ]] && ! kill -0 "$_SSHD_PID" 2>/dev/null; then
    echo "SSH service exited; stopping container for automatic recovery" >&2
    exit 1
  fi
  if [[ "$CAC_ENABLE_DESKTOP" == "1" ]] && ! recover_desktop; then
    # A failed service has no child to wake wait -n. Retry without stopping user jobs.
    sleep "$_desktop_delay" &
    _KEEPALIVE_PID=$!
    wait "$_KEEPALIVE_PID" || true
    _KEEPALIVE_PID=""
    _desktop_delay=$(( _desktop_delay < 16 ? _desktop_delay * 2 : 30 ))
    continue
  fi
  _desktop_delay=1
  # Block zero-fork on direct managed children (instant crash detection, 0 idle forks/min).
  _managed_pids=()
  [[ -n "$_SSHD_PID" ]] && _managed_pids+=("$_SSHD_PID")
  [[ -n "$_XVFB_PID" ]] && _managed_pids+=("$_XVFB_PID")
  [[ -n "$_DBUS_PID" ]] && _managed_pids+=("$_DBUS_PID")
  [[ -n "$_OPENBOX_PID" ]] && _managed_pids+=("$_OPENBOX_PID")
  if (( ${#_managed_pids[@]} > 0 )); then
    wait -n "${_managed_pids[@]}" 2>/dev/null || {
      _wrc=$?
      # wait -n returns 127 if none of the PIDs are direct children (e.g. inherited sshd).
      if (( _wrc == 127 )); then
        sleep 2 &
        _KEEPALIVE_PID=$!
        wait "$_KEEPALIVE_PID" || true
      fi
    }
  else
    sleep 60 &
    _KEEPALIVE_PID=$!
    wait "$_KEEPALIVE_PID" || true
  fi
done
