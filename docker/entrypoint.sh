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
# Shared across docker/entrypoint.d/*.sh modules.
# shellcheck disable=SC2034
CAC_ROOT_ENV_FILE="${CAC_SYSTEM_ENV_DIR}/root.env"
CAC_RUNTIME_ENV_FILE="${PROFILE_HOME}/.cac-env"
CAC_RUNTIME_ENV_TMP=""
# shellcheck disable=SC2034
PROFILE_BASHRC="${PROFILE_HOME}/.bashrc"
# shellcheck disable=SC2034
PROFILE_PROFILE="${PROFILE_HOME}/.profile"
# shellcheck disable=SC2034
PROFILE_BASH_PROFILE="${PROFILE_HOME}/.bash_profile"
PROFILE_ZSHRC="${PROFILE_HOME}/.zshrc"
# shellcheck disable=SC2034
PROFILE_ZPROFILE="${PROFILE_HOME}/.zprofile"
# shellcheck disable=SC2034
PROFILE_ZSHENV="${PROFILE_HOME}/.zshenv"
CAC_RUNTIME_READY_FILE="${CAC_RUNTIME_READY_FILE:-/run/cac/runtime-ready}"
CAC_RUNTIME_INSTANCE_ID="$(awk '{print $22}' /proc/1/stat)"
_SSHD_PID=""
_XVFB_PID=""
_DBUS_PID=""
_OPENBOX_PID=""
DESKTOP_XDG_RUNTIME_DIR=""
# shellcheck disable=SC2034
DESKTOP_DBUS_SOCKET=""
DESKTOP_DBUS_ADDR=""
DESKTOP_XAUTHORITY=""

CURRENT_RUNTIME_UID="$CAC_FAKE_UID"
CURRENT_RUNTIME_GID="$CAC_FAKE_GID"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P)"
SCRIPT_SELF="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]:-$0}")"

for _cac_ep_mod in 10_user_init.sh 20_runtime_env.sh 30_desktop_supervise.sh; do
  _cac_ep_mod_path="${SCRIPT_DIR}/entrypoint.d/${_cac_ep_mod}"
  if [[ ! -r "$_cac_ep_mod_path" ]]; then
    echo "Missing entrypoint module: ${_cac_ep_mod_path}" >&2
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$_cac_ep_mod_path"
done
unset _cac_ep_mod _cac_ep_mod_path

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

normalize_desktop_display

# Guarantee zero proxy or auth secret env vars remain in PID 1 or child environments (N1).
unset ALL_PROXY HTTP_PROXY HTTPS_PROXY all_proxy http_proxy https_proxy \
      NO_PROXY no_proxy PROXY_URI CAC_SINGBOX_CONFIG_B64 SINGBOX_ENABLE \
      CAC_SSH_PASSWORD CAC_ROOT_PASSWORD CAC_ROOT_PASSWORD_HASH 2>/dev/null || true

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
