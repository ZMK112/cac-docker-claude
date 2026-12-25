# shellcheck shell=bash
# shellcheck disable=SC2154
# Stage 30: virtual desktop display normalization, Xvfb/D-Bus/Openbox startup, and crash recovery.

normalize_desktop_display() {
  local raw="${CAC_DISPLAY:-:99}" num=""
  num="${raw#:}"
  num="${num%%.*}"
  if [[ ! "$num" =~ ^[0-9]+$ ]]; then
    num="99"
  fi
  CAC_DISPLAY=":${num}"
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
