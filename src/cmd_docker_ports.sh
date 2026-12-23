# ── cac docker — port forwarding helpers ────────────────────────────
# shellcheck disable=SC2154  # globals are defined in cmd_docker_common.sh before sourcing

_dk_validate_port() {
  local port="${1:-}"
  [[ "$port" =~ ^[1-9][0-9]*$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 ))
}

_dk_port_select_wan_net() {
  local net_name="$1" lan_net="$2" net_cand="" is_internal=""
  while IFS= read -r net_cand; do
    [[ -n "$net_cand" && "$net_cand" != "$lan_net" ]] || continue
    # Skip internal-only networks (such as cac_dind_lan) so host port publishing uses cac_wan.
    is_internal="$(_dk_host_docker network inspect -f '{{.Internal}}' "$net_cand" 2>/dev/null || echo true)"
    if [[ "$is_internal" == "false" ]]; then
      printf '%s\n' "$net_cand"
      return 0
    fi
  done < <(_dk_host_docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$net_name" 2>/dev/null || true)
}

_dk_port_kill_legacy_pid() {
  local pid="${1:-}" cmd=""
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
  cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
  case "$cmd" in
    *python*|*socat*|*ssh*)
      kill "$pid" 2>/dev/null || true
      ;;
  esac
}

_dk_port_forward() {
  local port="$1"
  if ! _dk_validate_port "$port"; then
    _err "Invalid port number: $port (expected 1-65535)"
    return 1
  fi

  mkdir -p "$_dk_port_dir"
  local pidfile="${_dk_port_dir}/${port}.pid"
  if [[ -f "$pidfile" ]]; then
    local existing
    existing=$(cat "$pidfile" 2>/dev/null || true)
    case "$existing" in
      container:*)
        if [[ "$(_dk_host_docker inspect -f '{{.State.Running}}' "${existing#container:}" 2>/dev/null || echo false)" == "true" ]]; then
          _warn "Port $port already forwarded (container ${existing#container:})"
          return 0
        fi
        rm -f "$pidfile"
        ;;
      pid:*)
        if kill -0 "${existing#pid:}" 2>/dev/null; then
          _warn "Port $port already forwarded (pid ${existing#pid:})"
          return 0
        fi
        rm -f "$pidfile"
        ;;
      *)
        rm -f "$pidfile"
        ;;
    esac
  fi

  local target_name net_name helper_name lan_net wan_net helper_image target_ip
  target_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  target_name="${target_name:-boris-main}"
  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME)}"
  net_name="${net_name:-boris-net}"
  target_ip="${CAC_MAIN_IP:-$(_dk_read_env CAC_MAIN_IP)}"
  target_ip="${target_ip:-192.168.188.10}"
  helper_name="${target_name}-port-${port}"
  lan_net="$(_dk_host_docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$target_name" 2>/dev/null | head -n1 || true)"
  [[ -n "$lan_net" ]] || { _err "Cannot determine container LAN network (is ${target_name} running?)"; return 1; }
  wan_net="$(_dk_port_select_wan_net "$net_name" "$lan_net" || true)"
  if [[ -z "$wan_net" ]]; then
    _err "Cannot determine gateway WAN network (is ${net_name} running? Start stack first with: cac docker start)"
    return 1
  fi
  # Prefer the lightweight python3-slim gateway image over the multi-GB workstation image.
  helper_image="$(_dk_host_docker inspect -f '{{.Config.Image}}' "$net_name" 2>/dev/null || true)"
  if [[ -z "$helper_image" ]]; then
    helper_image="$(_dk_host_docker inspect -f '{{.Config.Image}}' "$target_name" 2>/dev/null || printf '%s' "${_dk_net_image:-$_dk_image}")"
  fi
  local helper_listen_port=18080

  _dk_host_docker rm -f "$helper_name" >/dev/null 2>&1 || true
  if ! _dk_host_docker create --rm \
    --name "$helper_name" \
    --network "$wan_net" \
    --cap-drop ALL \
    --security-opt no-new-privileges:true \
    --read-only \
    --memory 64m \
    --pids-limit 128 \
    -p "127.0.0.1:${port}:${helper_listen_port}" \
    --entrypoint /bin/sh \
    "$helper_image" \
    -c '
host="$1"
target_port="$2"
listen_port="$3"
if command -v socat >/dev/null 2>&1; then
  exec socat -b 65536 "TCP4-LISTEN:${listen_port},reuseaddr,fork,max-children=32,nodelay,keepalive" "TCP4:${host}:${target_port},nodelay,keepalive"
fi
exec python3 -c '\''
import signal, socket, sys, threading
host, target_port, listen_port = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
sem = threading.Semaphore(32)
idle_timeout = 300
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", listen_port))
s.listen(32)
def _stop(_sig, _frame):
    try:
        s.close()
    except OSError:
        pass
    raise SystemExit(0)
signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGINT, _stop)
def fwd(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass
def handle(c):
    try:
        c.settimeout(idle_timeout)
        try:
            r = socket.create_connection((host, target_port), timeout=5)
            r.settimeout(idle_timeout)
        except OSError:
            c.close()
            return
        t1 = threading.Thread(target=fwd, args=(c, r), daemon=True)
        t2 = threading.Thread(target=fwd, args=(r, c), daemon=True)
        t1.start(); t2.start()
        t1.join(); t2.join()
        for sock in (c, r):
            try:
                sock.close()
            except OSError:
                pass
    finally:
        sem.release()
while True:
    c, _ = s.accept()
    if not sem.acquire(blocking=False):
        c.close()
        continue
    threading.Thread(target=handle, args=(c,), daemon=True).start()
'\'' "$host" "$target_port" "$listen_port"
' \
    _ "$target_ip" "$port" "$helper_listen_port" >/dev/null; then
    _err "Failed to create helper container for port $port"
    return 1
  fi
  if [[ -n "$wan_net" && "$wan_net" != "$lan_net" ]]; then
    if ! _dk_host_docker network connect "$lan_net" "$helper_name" >/dev/null; then
      _dk_host_docker rm -f "$helper_name" >/dev/null 2>&1 || true
      _err "Failed to attach port forwarder to isolated LAN network"
      return 1
    fi
  fi
  if ! _dk_host_docker start "$helper_name" >/dev/null; then
    _dk_host_docker rm -f "$helper_name" >/dev/null 2>&1 || true
    _err "Failed to start helper container for port $port"
    return 1
  fi

  echo "container:$helper_name" > "$pidfile"
  sleep 0.5
  if [[ "$(_dk_host_docker inspect -f '{{.State.Running}}' "$helper_name" 2>/dev/null || echo false)" == "true" ]]; then
    _ok "localhost:${port} → ${target_name}:${port} (container $helper_name)"
    return 0
  fi
  _dk_host_docker rm -f "$helper_name" >/dev/null 2>&1 || true
  rm -f "$pidfile"
  _err "Failed to forward port $port"
  return 1
}

_dk_port_stop() {
  local port="$1"
  if ! _dk_validate_port "$port"; then
    _err "Invalid port number: $port (expected 1-65535)"
    return 1
  fi
  local pidfile="${_dk_port_dir}/${port}.pid"
  if [[ -f "$pidfile" ]]; then
    local target
    target=$(cat "$pidfile" 2>/dev/null || true)
    case "$target" in
      container:*) _dk_host_docker rm -f "${target#container:}" >/dev/null 2>&1 || true ;;
      pid:*)       _dk_port_kill_legacy_pid "${target#pid:}" ;;
    esac
    rm -f "$pidfile"
    _ok "Stopped forwarding port $port"
  else
    _warn "Port $port is not being forwarded"
  fi
}

_dk_port_list() {
  mkdir -p "$_dk_port_dir"
  local found=0 pidfile port target
  for pidfile in "$_dk_port_dir"/*.pid; do
    [[ -f "$pidfile" ]] || continue
    port=$(basename "$pidfile" .pid)
    target=$(cat "$pidfile" 2>/dev/null || true)
    case "$target" in
      container:*)
        if [[ "$(_dk_host_docker inspect -f '{{.State.Running}}' "${target#container:}" 2>/dev/null || echo false)" == "true" ]]; then
          printf "  \033[32m●\033[0m localhost:%-6s (container %s)\n" "$port" "${target#container:}"
          found=1
        else
          rm -f "$pidfile"
        fi
        ;;
      pid:*)
        if kill -0 "${target#pid:}" 2>/dev/null; then
          printf "  \033[32m●\033[0m localhost:%-6s (pid %s)\n" "$port" "${target#pid:}"
          found=1
        else
          rm -f "$pidfile"
        fi
        ;;
      *)
        rm -f "$pidfile"
        ;;
    esac
  done
  if [[ "$found" -eq 0 ]]; then
    _info "No ports forwarded. Use: cac docker port <port>"
  fi
  return 0
}

_dk_port_stop_all() {
  mkdir -p "$_dk_port_dir"
  local pidfile target
  for pidfile in "$_dk_port_dir"/*.pid; do
    [[ -f "$pidfile" ]] || continue
    target=$(cat "$pidfile" 2>/dev/null || true)
    case "$target" in
      container:*) _dk_host_docker rm -f "${target#container:}" >/dev/null 2>&1 || true ;;
      pid:*)       _dk_port_kill_legacy_pid "${target#pid:}" ;;
    esac
    rm -f "$pidfile"
  done
}
