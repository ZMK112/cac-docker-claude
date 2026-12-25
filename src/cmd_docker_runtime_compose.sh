# ── cac docker runtime — workspace, prompts, proxy probes & Compose context ──
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

_dk_workspace_host_abs() {
  if [[ -n "${CAC_WORKSPACE_HOST:-}" ]]; then
    python3 - "$CAC_WORKSPACE_HOST" <<'PY'
import os, sys
path = os.path.realpath(sys.argv[1])
if not os.path.isdir(path):
    raise SystemExit(1)
print(path)
PY
    return
  fi
  local cwd=""
  cwd="$(pwd -P 2>/dev/null)" || return 1
  [[ -n "$cwd" && -d "$cwd" ]] || return 1
  printf '%s\n' "$cwd"
}

_dk_workspace_host_mounted() {
  local container_name source
  container_name=$(_dk_read_env CAC_CONTAINER_NAME)
  container_name="${container_name:-boris-main}"
  source=$(_dk_host_docker inspect -f '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$container_name" 2>/dev/null || true)
  [[ -n "$source" ]] || return 1
  printf '%s\n' "$source"
}

_dk_workspace_host_current() {
  local source
  source="$(_dk_workspace_host_mounted 2>/dev/null || true)"
  if [[ -n "$source" ]]; then
    printf '%s\n' "$source"
  else
    _dk_workspace_host_abs
  fi
}

_dk_prompt_value() {
  local label="$1" default="${2:-}" required="${3:-0}" input=""
  while true; do
    if [[ -n "$default" ]]; then
      read -r -p "  ${label} [${default}]: " input || return 1
    else
      read -r -p "  ${label}: " input || return 1
    fi
    input="${input:-$default}"
    if [[ "$required" == "1" && -z "$input" ]]; then
      _warn "${label} is required" >&2
      continue
    fi
    printf '%s\n' "$input"
    return 0
  done
}

_dk_prompt_yes_no() {
  local label="$1" default="${2:-N}" input=""
  while true; do
    read -r -p "  ${label} [${default}]: " input || return 1
    input="${input:-$default}"
    case "$input" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO) return 1 ;;
      *) _warn "Please answer y or n" >&2 ;;
    esac
  done
}

_dk_prompt_secret() {
  local label="$1" confirm="${2:-0}" first="" second=""
  while true; do
    if [[ -t 0 ]]; then
      read -r -s -p "  ${label}: " first || return 1
      printf '\n' >&2
    else
      read -r first || return 1
    fi
    if [[ -z "$first" || "$confirm" != "1" ]]; then
      printf '%s\n' "$first"
      return 0
    fi
    if [[ -t 0 ]]; then
      read -r -s -p "  Confirm ${label}: " second || return 1
      printf '\n' >&2
    else
      read -r second || return 1
    fi
    if [[ "$first" == "$second" ]]; then
      printf '%s\n' "$first"
      return 0
    fi
    _warn "Passwords did not match; please try again." >&2
  done
}

_dk_proxy_parse_tsv() {
  local uri="$1" docker_dir
  docker_dir="$(_docker_dir)"
  python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.stdin.read().strip())
print("\t".join([proxy.type, proxy.server, str(proxy.port), proxy.username, proxy.password]))
' "$docker_dir" <<<"$uri"
}

_dk_validate_proxy_uri_for_singbox() {
  local uri="$1" allow_unverified_hy2_pin="${2:-0}" raw_display="${3:-$1}" docker_dir="" py_err="" py_rc=0 line=""
  docker_dir="$(_docker_dir)"
  [[ -f "${docker_dir}/lib/protocols.py" ]] || return 0
  py_err="$(CAC_ALLOW_UNVERIFIED_HY2_PIN="$allow_unverified_hy2_pin" python3 -c '
import os, sys
sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

try:
    proxy = parse(sys.stdin.read().strip())
except Exception:
    raise SystemExit(2)

if os.path.isfile(os.path.join(sys.argv[1], "lib", "singbox.py")):
    from lib.singbox import build_outbound
    try:
        build_outbound(proxy)
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(3)
' "$docker_dir" <<<"$uri" 2>&1 >/dev/null)" || py_rc=$?
  if [[ "$py_rc" -eq 0 ]]; then
    if [[ -n "$py_err" ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] && _warn "${line#Warning: }"
      done <<<"$py_err"
    fi
    return 0
  fi
  if [[ "$py_rc" -eq 3 && -n "$py_err" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && _err "$line"
    done <<<"$py_err"
    return 1
  fi
  _err "Unsupported or invalid proxy URI: $(_dk_mask_proxy_display "$raw_display")"
  return 1
}

_dk_format_socks5_uri() {
  local scheme="$1" raw="$2" docker_dir=""
  docker_dir="$(_docker_dir)"
  python3 -c '
import sys
from urllib.parse import quote
sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.stdin.read().strip())
auth = ""
if proxy.username:
    auth = quote(proxy.username, safe="")
    if proxy.password:
        auth += ":" + quote(proxy.password, safe="")
    auth += "@"
host = f"[{proxy.server}]" if ":" in proxy.server and not proxy.server.startswith("[") else proxy.server
print(f"{sys.argv[2]}://{auth}{host}:{proxy.port}")
' "$docker_dir" "$scheme" <<<"$raw"
}

_dk_canonicalize_proxy_uri() {
  local raw="$1"
  case "$raw" in
    socks://*)
      _dk_format_socks5_uri "socks5" "$raw"
      return $?
      ;;
  esac
  printf '%s\n' "$raw"
}

_dk_proxy_uri_for_host_probe() {
  local raw="$1" probe_uri=""
  probe_uri="$(_dk_canonicalize_proxy_uri "$raw")" || return 1
  probe_uri="${probe_uri//host.docker.internal/127.0.0.1}"
  if [[ "$probe_uri" != *"://"* ]]; then
    probe_uri="$(_dk_format_socks5_uri "socks5h" "$probe_uri")" || return 1
  fi
  printf '%s\n' "$probe_uri"
}

_dk_tcp_probe() {
  python3 - "$1" "$2" <<'PY'
import socket, sys
try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5):
        pass
except OSError:
    raise SystemExit(1)
PY
}

_dk_udp_endpoint_resolvable() {
  python3 - "$1" "$2" <<'PY'
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
try:
    infos = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_DGRAM)
    if not infos:
        raise SystemExit(1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect(infos[0][4])
    finally:
        sock.close()
except OSError:
    raise SystemExit(1)
PY
}

_dk_proxy_http_probe() {
  local proxy_url="$1" url escaped_proxy=""
  escaped_proxy="${proxy_url//\\/\\\\}"
  escaped_proxy="${escaped_proxy//\"/\\\"}"
  for url in "https://api.ipify.org" "https://www.google.com/generate_204"; do
    if printf 'proxy = "%s"\n' "$escaped_proxy" | curl -K - --connect-timeout 8 --max-time 15 -fsS -o /dev/null "$url" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

_dk_probe_proxy_uri() {
  local raw="$1" probe_uri="" info="" proxy_type="" server="" port="" _user="" _pass=""
  probe_uri="$(_dk_proxy_uri_for_host_probe "$raw")" || {
    _warn "Proxy probe failed: could not normalize the proxy URI"
    return 1
  }

  info="$(_dk_proxy_parse_tsv "$probe_uri" 2>/dev/null)" || {
    _warn "Proxy probe failed: unsupported or invalid proxy format"
    return 1
  }
  IFS=$'\t' read -r proxy_type server port _user _pass <<<"$info"
  if [[ -z "$proxy_type" || -z "$server" || -z "$port" ]]; then
    _warn "Proxy probe failed: incomplete proxy endpoint information"
    return 1
  fi

  if [[ "$proxy_type" == "hysteria2" ]]; then
    if ! _dk_udp_endpoint_resolvable "$server" "$port"; then
      _warn "Proxy probe failed: cannot resolve or route to UDP/QUIC endpoint \033[1m${server}:${port}\033[0m from the host"
      return 1
    fi
    _ok "Proxy probe resolved Hysteria2 UDP/QUIC endpoint: \033[1m${server}:${port}\033[0m"
    _info "QUIC handshake is verified inside the gateway; run \033[1mcac docker check\033[0m after start for end-to-end validation"
    return 0
  fi

  if ! _dk_tcp_probe "$server" "$port"; then
    _warn "Proxy probe failed: cannot reach \033[1m${server}:${port}\033[0m from the host"
    return 1
  fi

  case "$proxy_type" in
    http|socks5)
      if _dk_proxy_http_probe "$probe_uri"; then
        _ok "Proxy probe passed: outbound requests succeed through \033[1m${server}:${port}\033[0m"
        return 0
      fi
      _warn "Proxy endpoint \033[1m${server}:${port}\033[0m is reachable, but outbound verification through it failed"
      _info "Fix or verify the proxy first, then rerun \033[1mcac docker setup\033[0m or validate with \033[1mcac docker check\033[0m"
      return 1
      ;;
    shadowsocks|vmess|vless|trojan)
      _ok "Proxy probe reached the upstream endpoint: \033[1m${server}:${port}\033[0m"
      _info "Share-link probe is basic reachability only; run \033[1mcac docker check\033[0m after start for end-to-end validation"
      return 0
      ;;
    *)
      _warn "Proxy probe failed: unsupported parsed proxy type \033[1m${proxy_type}\033[0m"
      return 1
      ;;
  esac
}

_dk_normalize_proxy_uri() {
  local raw="$1" scheme="" rest="" authority="" suffix="" auth="" target=""
  raw="$(_dk_canonicalize_proxy_uri "$raw" 2>/dev/null || printf '%s\n' "$raw")"
  [[ -n "$raw" ]] || return 0

  case "$raw" in
    127.0.0.1:*|localhost:*)
      printf 'host.docker.internal:%s\n' "${raw#*:}"
      return 0
      ;;
    *://*)
      scheme="${raw%%://*}"
      rest="${raw#*://}"
      authority="${rest%%[/?#]*}"
      suffix="${rest#"$authority"}"
      if [[ "$authority" == *"@"* ]]; then
        auth="${authority%@*}@"
        target="${authority##*@}"
      else
        target="$authority"
      fi
      case "$target" in
        127.0.0.1:*|localhost:*)
          printf '%s://%shost.docker.internal:%s%s\n' "$scheme" "$auth" "${target#*:}" "$suffix"
          return 0
          ;;
      esac
      ;;
  esac

  printf '%s\n' "$raw"
}

_dk_net_tuning_enabled() {
  local val=""
  if [[ -n "${CAC_NET_TUNING+x}" ]]; then
    val="$CAC_NET_TUNING"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    val="$(_dk_read_env CAC_NET_TUNING 2>/dev/null || true)"
  fi
  case "${val:-1}" in
    0|false|False|FALSE|off|OFF) return 1 ;;
    1|true|True|TRUE|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_probe_docker_daemon_bbr() {
  if [[ -n "${_dk_docker_kernel_bbr_cached+x}" ]]; then
    return "$_dk_docker_kernel_bbr_cached"
  fi
  command -v docker >/dev/null 2>&1 || return 1
  local net_name="" avail="" probe_img=""
  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  avail="$(_dk_host_docker exec "$net_name" cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
  if [[ -z "$avail" ]]; then
    for probe_img in "$(_dk_resolved_net_image_ref 2>/dev/null || true)" "$(_dk_resolved_base_image_ref 2>/dev/null || true)"; do
      [[ -n "$probe_img" ]] || continue
      if _dk_host_docker image inspect "$probe_img" >/dev/null 2>&1; then
        avail="$(_dk_host_docker run --rm --entrypoint cat "$probe_img" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
        [[ -n "$avail" ]] && break
      fi
    done
  fi
  # Never cache an inconclusive probe (e.g. before net/base images exist during initial local build).
  [[ -n "$avail" ]] || return 1
  if grep -qw bbr <<<"$avail"; then
    _dk_docker_kernel_bbr_cached=0
  else
    _dk_docker_kernel_bbr_cached=1
  fi
  return "$_dk_docker_kernel_bbr_cached"
}

_dk_net_tuning_bbr_enabled() {
  local val="" avail_file="${CAC_HOST_TCP_CC_FILE:-/proc/sys/net/ipv4/tcp_available_congestion_control}"
  if [[ -n "${CAC_NET_TUNING_BBR+x}" ]]; then
    val="$CAC_NET_TUNING_BBR"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    val="$(_dk_read_env CAC_NET_TUNING_BBR 2>/dev/null || true)"
  fi
  case "${val:-auto}" in
    0|false|False|FALSE|off|OFF) return 1 ;;
    1|true|True|TRUE|on|ON) return 0 ;;
    auto|"")
      if [[ -n "${CAC_HOST_TCP_CC_FILE+x}" ]]; then
        [[ -r "$avail_file" ]] && grep -qw bbr "$avail_file" 2>/dev/null
      elif [[ -r "$avail_file" ]]; then
        grep -qw bbr "$avail_file" 2>/dev/null
      else
        _dk_probe_docker_daemon_bbr
      fi
      ;;
    *) return 1 ;;
  esac
}

_dk_ssh_enabled() {
  local val=""
  if [[ -n "${CAC_ENABLE_SSH+x}" && -n "${CAC_ENABLE_SSH}" ]]; then
    val="$CAC_ENABLE_SSH"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    val="$(_dk_read_env CAC_ENABLE_SSH 2>/dev/null || true)"
  fi
  [[ "${val:-1}" != "0" ]]
}

_dk_host_ipv6_disabled() {
  local host_os="" proc_dir="${CAC_HOST_IPV6_PROC_DIR:-/proc/sys/net/ipv6}"
  host_os="$(_cac_host_os 2>/dev/null || echo macos)"
  [[ "$host_os" == "linux" && ! -d "$proc_dir" ]]
}

_dk_compose_version_short_into() {
  local _out_var="$1" raw=""
  printf -v "$_out_var" '%s' ""
  if [[ -n "${CAC_COMPOSE_VERSION_OVERRIDE:-}" ]]; then
    printf -v "$_out_var" '%s' "$CAC_COMPOSE_VERSION_OVERRIDE"
    return 0
  fi
  if [[ -n "$_dk_ro_compose_ver_val" ]] && _dk_fn_has_marker _dk_host_docker "env -u DOCKER_HOST"; then
    printf -v "$_out_var" '%s' "$_dk_ro_compose_ver_val"
    return 0
  fi
  raw="$(_dk_host_docker compose version --short 2>/dev/null | head -n 1 || true)"
  raw="${raw%$'\r'}"
  if [[ ! "$raw" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    raw="$(_dk_host_docker compose version 2>/dev/null | head -n 1 || true)"
    raw="${raw%$'\r'}"
    if [[ "$raw" =~ v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
      raw="${BASH_REMATCH[1]}"
    fi
  fi
  if [[ -n "$raw" ]] && _dk_fn_has_marker _dk_host_docker "env -u DOCKER_HOST"; then
    _dk_ro_compose_ver_val="$raw"
  fi
  printf -v "$_out_var" '%s' "$raw"
}

_dk_compose_version_short() {
  local _ver=""
  _dk_compose_version_short_into _ver
  printf '%s\n' "$_ver"
}

_dk_compose_assert_yaml_tags_supported() {
  local arg="" need_tags=0 ver="" major=0 minor=0 patch=0 reason_text="" i=0
  local -a reasons=()
  for arg in "$@"; do
    case "$arg" in
      */docker-compose.no-ipv6-sysctls.yml|docker-compose.no-ipv6-sysctls.yml)
        need_tags=1
        reasons+=("Linux ipv6.disable=1 host compatibility")
        ;;
      */docker-compose.dind.no-ipv6-sysctls.yml|docker-compose.dind.no-ipv6-sysctls.yml)
        need_tags=1
        ;;
      */docker-compose.no-ssh.yml|docker-compose.no-ssh.yml)
        need_tags=1
        reasons+=("CAC_ENABLE_SSH=0")
        ;;
    esac
  done
  [[ "$need_tags" -eq 1 ]] || return 0
  _dk_compose_version_short_into ver
  ver="${ver%$'\r'}"
  if [[ "$ver" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    major=$((10#${BASH_REMATCH[1]}))
    minor=$((10#${BASH_REMATCH[2]}))
    patch=$((10#${BASH_REMATCH[3]}))
    if (( major < 2 || (major == 2 && (minor < 24 || (minor == 24 && patch < 4))) )); then
      if (( ${#reasons[@]} > 0 )); then
        reason_text="${reasons[0]}"
        for (( i = 1; i < ${#reasons[@]}; i++ )); do
          reason_text+=", ${reasons[$i]}"
        done
      else
        reason_text="Compose override YAML tags (!override/!reset)"
      fi
      _err "Docker Compose v2.24.4+ is required for ${reason_text} (detected: ${ver})"
      _info "Upgrade Docker Compose (e.g., docker-compose-plugin >= 2.24.4) and retry."
      return 1
    fi
  fi
  return 0
}

_dk_compose_files() {
  local docker_dir mounts_file build_local=0 cpp_on=0 dind_on=0 dind_mode="" ipv6_disabled=0
  _dk_compose_files_result=()
  docker_dir=$(_docker_dir)
  _dk_compose_files_result+=("${_dk_compose_base[@]}")
  if _dk_host_ipv6_disabled; then
    ipv6_disabled=1
    if [[ ! -f "${docker_dir}/docker-compose.no-ipv6-sysctls.yml" ]]; then
      _err "Host kernel has IPv6 disabled, but required Compose override is missing: ${docker_dir}/docker-compose.no-ipv6-sysctls.yml"
      _info "Restore docker/docker-compose.no-ipv6-sysctls.yml (or re-run 'cac update' / install.sh) before continuing."
      return 1
    fi
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.no-ipv6-sysctls.yml")
  fi
  if ! _dk_ssh_enabled; then
    if [[ ! -f "${docker_dir}/docker-compose.no-ssh.yml" ]]; then
      _err "SSH is disabled (CAC_ENABLE_SSH=0), but required Compose override is missing: ${docker_dir}/docker-compose.no-ssh.yml"
      _info "Restore docker/docker-compose.no-ssh.yml (or re-run 'cac update' / install.sh) before continuing."
      return 1
    fi
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.no-ssh.yml")
  fi
  if _dk_should_build_local; then
    build_local=1
    _dk_compose_files_result+=("-f" "${docker_dir}/${_dk_build_file}")
  fi
  if _dk_net_tuning_enabled && [[ -f "${docker_dir}/docker-compose.net-tuning.yml" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.net-tuning.yml")
    if _dk_net_tuning_bbr_enabled && [[ -f "${docker_dir}/docker-compose.net-tuning-bbr.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.net-tuning-bbr.yml")
    fi
  fi
  if [[ "${_dk_suppress_cpp_compose:-0}" != "1" ]]; then
    if [[ "${_dk_force_cpp_compose:-0}" == "1" ]]; then
      cpp_on=1
    elif declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
      cpp_on=1
    fi
  fi
  if [[ "$cpp_on" -eq 1 && -f "${docker_dir}/docker-compose.cpp.yml" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.cpp.yml")
    if [[ "$build_local" -eq 1 && -f "${docker_dir}/docker-compose.cpp.build.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.cpp.build.yml")
    fi
  fi
  if [[ "$build_local" -eq 1 && -n "${CAC_SEED_CACHE_DIR:-}" && -d "${CAC_SEED_CACHE_DIR}" && -f "${docker_dir}/docker-compose.seed-cache.yml" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.seed-cache.yml")
  fi
  if [[ "${_dk_suppress_dind_compose:-0}" != "1" ]]; then
    if [[ "${_dk_force_dind_compose:-0}" == "1" ]]; then
      dind_on=1
    elif declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
      dind_on=1
    fi
  fi
  if [[ "$dind_on" -eq 1 && -f "${docker_dir}/docker-compose.dind.yml" ]]; then
    dind_mode="${_dk_force_dind_mode:-}"
    if [[ -z "$dind_mode" ]] && declare -F _dk_dind_mode >/dev/null 2>&1; then
      dind_mode="$(_dk_dind_mode)" || return 1
    fi
    dind_mode="${dind_mode:-privileged}"
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind.yml")
    if [[ "$ipv6_disabled" -eq 1 ]]; then
      if [[ ! -f "${docker_dir}/docker-compose.dind.no-ipv6-sysctls.yml" ]]; then
        _err "Host kernel has IPv6 disabled with DinD enabled, but required Compose override is missing: ${docker_dir}/docker-compose.dind.no-ipv6-sysctls.yml"
        _info "Restore docker/docker-compose.dind.no-ipv6-sysctls.yml (or re-run 'cac update' / install.sh) before continuing."
        return 1
      fi
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind.no-ipv6-sysctls.yml")
    fi
    if [[ -f "${docker_dir}/docker-compose.dind-${dind_mode}.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind-${dind_mode}.yml")
    fi
    if [[ "$build_local" -eq 1 && -f "${docker_dir}/docker-compose.dind.build.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind.build.yml")
    fi
  fi
  mounts_file="$(_dk_mounts_compose_file)"
  if [[ -f "$mounts_file" ]]; then
    _dk_compose_files_result+=("-f" "$mounts_file")
  fi
}

_dk_normalize_compose_project_name() {
  local raw="${1:-}" norm=""
  norm="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
  while [[ -n "$norm" && "${norm:0:1}" != [a-z0-9] ]]; do
    norm="${norm:1}"
  done
  printf '%s\n' "$norm"
}

_dk_default_compose_project() {
  local base=""
  base="$(_dk_normalize_compose_project_name "$(basename "$(_docker_dir)")")"
  printf '%s\n' "${base:-docker}"
}

_dk_caller_compose_project_owns_dind_volume() {
  local proj="$1" vol_suffix="" vol_out=""
  [[ -n "$proj" && "$proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || return 1
  for vol_suffix in cac_dind_data cac_dind_rootless_data cac_dind_rootless_meta; do
    vol_out="$(_dk_host_docker volume inspect -f '{{.Name}}|{{index .Labels "com.docker.compose.project"}}|{{index .Labels "com.docker.compose.volume"}}' "${proj}_${vol_suffix}" 2>/dev/null || true)"
    vol_out="${vol_out//$'\r'/}"
    vol_out="${vol_out%%$'\n'*}"
    if [[ "$vol_out" == "${proj}_${vol_suffix}|${proj}|${vol_suffix}" ]]; then
      return 0
    fi
  done
  return 1
}

_dk_existing_compose_project() {
  local include_dind=0 extra_dir=""
  local -a owned_dirs=() owned_dirs_real=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --include-dind)
        include_dind=1
        shift
        ;;
      --extra-dir)
        extra_dir="${2:-}"
        if [[ -n "$extra_dir" ]]; then
          owned_dirs+=("$extra_dir")
          owned_dirs_real+=("$(cd -P "$extra_dir" 2>/dev/null && pwd || printf '%s' "$extra_dir")")
        fi
        shift 2
        ;;
      *)
        shift
        ;;
    esac
  done

  local docker_dir="" docker_dir_real="" net_name="" main_name="" dind_name=""
  local entry="" cname="" raw="" proj="" svc="" workdir="" cfg_files=""
  local workdir_real="" cfg_item="" cfg_dir="" cfg_dir_real="" owned=0 od="" odr=""
  local found_proj="" found_cname=""
  local -a candidates=()

  docker_dir="$(_docker_dir)"
  docker_dir_real="$(cd -P "$docker_dir" 2>/dev/null && pwd || printf '%s' "$docker_dir")"
  owned_dirs=("$docker_dir" ${owned_dirs[@]+"${owned_dirs[@]}"})
  owned_dirs_real=("$docker_dir_real" ${owned_dirs_real[@]+"${owned_dirs_real[@]}"})

  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  main_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)}"
  main_name="${main_name:-boris-main}"
  candidates+=("${net_name}:${_dk_net_service}" "${main_name}:${_dk_service}")

  if [[ "$include_dind" -eq 1 || "${_dk_force_dind_compose:-0}" == "1" ]] ||
     { [[ "${_dk_suppress_dind_compose:-0}" != "1" ]] && declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; }; then
    if declare -F _dk_dind_container_name >/dev/null 2>&1; then
      dind_name="$(_dk_dind_container_name 2>/dev/null || true)"
    else
      dind_name="${CAC_DIND_CONTAINER_NAME:-$(_dk_read_env CAC_DIND_CONTAINER_NAME 2>/dev/null || true)}"
      dind_name="${dind_name:-boris-dind}"
    fi
    [[ -n "$dind_name" ]] && candidates+=("${dind_name}:dind")
  fi

  local -a inspect_names=()
  for entry in "${candidates[@]}"; do
    cname="${entry%%:*}"
    [[ -n "$cname" ]] && inspect_names+=("$cname")
  done
  local raw_lines=""
  if (( ${#inspect_names[@]} > 0 )); then
    raw_lines="$(_dk_host_docker inspect -f '{{.Name}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{index .Config.Labels "com.docker.compose.project.config_files"}}' "${inspect_names[@]}" 2>/dev/null || true)"
  fi

  local inspected_name=""
  while IFS= read -r raw; do
    raw="${raw//$'\r'/}"
    [[ "$raw" == *"|"* ]] || continue
    IFS='|' read -r inspected_name proj svc workdir cfg_files <<<"$raw"
    inspected_name="${inspected_name#/}"
    [[ -n "$inspected_name" && -n "$proj" && "$proj" != "<no value>" && "$proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || continue
    cname=""
    for entry in "${candidates[@]}"; do
      if [[ "${entry%%:*}" == "$inspected_name" && "${entry#*:}" == "$svc" ]]; then
        cname="${entry%%:*}"
        break
      fi
    done
    [[ -n "$cname" ]] || continue

    owned=0
    if [[ -n "$workdir" && "$workdir" != "<no value>" ]]; then
      workdir_real="$(cd -P "$workdir" 2>/dev/null && pwd || printf '%s' "$workdir")"
      for od in "${owned_dirs[@]}"; do
        [[ "$workdir" == "$od" ]] && { owned=1; break; }
      done
      if [[ "$owned" -eq 0 ]]; then
        for odr in "${owned_dirs_real[@]}"; do
          [[ "$workdir_real" == "$odr" ]] && { owned=1; break; }
        done
      fi
    fi
    if [[ "$owned" -eq 0 && -n "$cfg_files" && "$cfg_files" != "<no value>" ]]; then
      while IFS= read -r cfg_item; do
        [[ -n "$cfg_item" ]] || continue
        cfg_dir="$(dirname "$cfg_item")"
        cfg_dir_real="$(cd -P "$cfg_dir" 2>/dev/null && pwd || printf '%s' "$cfg_dir")"
        for od in "${owned_dirs[@]}"; do
          [[ "$cfg_dir" == "$od" ]] && { owned=1; break 2; }
        done
        for odr in "${owned_dirs_real[@]}"; do
          [[ "$cfg_dir_real" == "$odr" ]] && { owned=1; break 2; }
        done
      done < <(printf '%s\n' "$cfg_files" | tr ',' '\n')
    fi
    [[ "$owned" -eq 1 ]] || continue

    if [[ -n "$found_proj" && "$proj" != "$found_proj" ]]; then
      _err "Conflicting Compose project labels across stack containers (${found_cname}=${found_proj}, ${cname}=${proj}); resolve the conflict or set COMPOSE_PROJECT_NAME (or CAC_COMPOSE_PROJECT_NAME) in docker/.env"
      return 1
    fi
    found_proj="$proj"
    found_cname="$cname"
  done <<<"$raw_lines"

  [[ -n "$found_proj" ]] && printf '%s\n' "$found_proj"
  return 0
}

# shellcheck disable=SC2120
_dk_resolve_compose_project() {
  local include_dind_flag="" existing_proj="" explicit_proj="" saved_proj="" caller_proj="" default_proj=""
  [[ "${1:-}" == "--include-dind" ]] && include_dind_flag="--include-dind"

  if [[ -n "${_dk_pinned_compose_project:-}" ]]; then
    printf '%s\n' "$_dk_pinned_compose_project"
    return 0
  fi

  explicit_proj="${CAC_COMPOSE_PROJECT_NAME:-$(_dk_read_env CAC_COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  if [[ -n "$explicit_proj" ]]; then
    if [[ ! "$explicit_proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
      _err "Invalid CAC_COMPOSE_PROJECT_NAME: ${explicit_proj}"
      return 1
    fi
    printf '%s\n' "$explicit_proj"
    return 0
  fi

  # Honor explicit COMPOSE_PROJECT_NAME saved in docker/.env (including as manual conflict resolution)
  # before inspecting container labels; returning empty lets Docker Compose read it from docker/.env.
  saved_proj="$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)"
  if [[ -n "$saved_proj" ]]; then
    return 0
  fi

  existing_proj="$(_dk_existing_compose_project ${include_dind_flag:+"$include_dind_flag"})" || return 1
  if [[ -n "$existing_proj" ]]; then
    printf '%s\n' "$existing_proj"
    return 0
  fi

  caller_proj="${COMPOSE_PROJECT_NAME:-}"
  if [[ -n "$caller_proj" ]]; then
    default_proj="$(_dk_default_compose_project)"
    if [[ "$caller_proj" != "$default_proj" ]] && _dk_caller_compose_project_owns_dind_volume "$caller_proj"; then
      printf '%s\n' "$caller_proj"
      return 0
    fi
  fi

  return 0
}

_dk_persist_compose_project_if_needed() {
  local proj="$1" best_effort="${2:-0}" explicit_proj="" saved_proj="" default_proj=""
  [[ -n "$proj" ]] || return 0
  explicit_proj="${CAC_COMPOSE_PROJECT_NAME:-$(_dk_read_env CAC_COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  if [[ -n "$explicit_proj" ]]; then
    return 0
  fi
  saved_proj="$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)"
  default_proj="$(_dk_default_compose_project)"
  if [[ -n "$saved_proj" || "$proj" == "$default_proj" ]]; then
    return 0
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" && -w "$_dk_env_file" ]] &&
     _dk_write_env COMPOSE_PROJECT_NAME "$proj" >/dev/null 2>&1; then
    _info "Preserved Compose project name '${proj}' in docker/.env"
    return 0
  fi
  if [[ "$best_effort" -eq 1 ]]; then
    _warn "Existing stack uses non-default Compose project '${proj}', but docker/.env could not be updated; set COMPOSE_PROJECT_NAME=${proj} in docker/.env before running 'cac docker start' to retain project-scoped volumes"
    return 0
  fi
  _err "Existing stack uses non-default Compose project '${proj}', but docker/.env could not be updated"
  _info "Set COMPOSE_PROJECT_NAME=${proj} in docker/.env and retry."
  return 1
}

_dk_preserve_existing_compose_project() {
  local best_effort=0 include_dind_flag="" explicit_proj="" discovered_proj="" saved_proj="" caller_proj="" default_proj=""
  _dk_preserved_compose_project=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --best-effort) best_effort=1; shift ;;
      --include-dind) include_dind_flag="--include-dind"; shift ;;
      *) shift ;;
    esac
  done

  if [[ -n "${_dk_pinned_compose_project:-}" ]]; then
    _dk_preserved_compose_project="$_dk_pinned_compose_project"
    return 0
  fi

  explicit_proj="${CAC_COMPOSE_PROJECT_NAME:-$(_dk_read_env CAC_COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  if [[ -n "$explicit_proj" ]]; then
    if [[ ! "$explicit_proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
      _err "Invalid CAC_COMPOSE_PROJECT_NAME: ${explicit_proj}"
      return 1
    fi
    _dk_preserved_compose_project="$explicit_proj"
    return 0
  fi

  saved_proj="$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)"
  if [[ -n "$saved_proj" ]]; then
    return 0
  fi

  discovered_proj="$(_dk_existing_compose_project ${include_dind_flag:+"$include_dind_flag"})" || return 1
  default_proj="$(_dk_default_compose_project)"

  if [[ -z "$discovered_proj" ]]; then
    caller_proj="${COMPOSE_PROJECT_NAME:-}"
    if [[ -n "$caller_proj" && "$caller_proj" != "$default_proj" ]] && _dk_caller_compose_project_owns_dind_volume "$caller_proj"; then
      discovered_proj="$caller_proj"
    fi
  fi

  if [[ -z "$discovered_proj" ]]; then
    return 0
  fi

  _dk_persist_compose_project_if_needed "$discovered_proj" "$best_effort" || return 1
  _dk_preserved_compose_project="$discovered_proj"
  return 0
}

# Resolve static Compose invocation arguments once for a bounded polling loop.
# Callers declare local _dk_compose_prepared=1 and the _dk_prepared_* variables so
# cached state is strictly scoped to that wait call and never leaks to later commands.
_dk_compose_prepare_context() {
  _dk_compose_files || return 1
  _dk_prepared_compose_files=("${_dk_compose_files_result[@]}")
  _dk_compose_assert_yaml_tags_supported "${_dk_prepared_compose_files[@]}" || return 1
  _dk_prepared_workspace_host="$(_dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
  _dk_docker_platform_into _dk_prepared_platform || return 1
  _dk_prepared_uid="$(_dk_runtime_uid)"
  _dk_prepared_gid="$(_dk_runtime_gid)"
  _dk_prepared_dind_mode="privileged"
  _dk_prepared_dind_ws_mode="rw"
  if declare -F _dk_dind_mode >/dev/null 2>&1; then
    _dk_prepared_dind_mode="${_dk_force_dind_mode:-$(_dk_dind_mode 2>/dev/null || echo privileged)}"
  fi
  if declare -F _dk_dind_workspace_mode >/dev/null 2>&1; then
    _dk_prepared_dind_ws_mode="$(_dk_dind_workspace_mode)"
  fi
  _dk_prepared_base_image="$(_dk_resolved_base_image_ref)"
  _dk_prepared_net_image="$(_dk_resolved_net_image_ref)"
  _dk_prepared_cpp_image="$(_dk_resolved_cpp_image_ref)"
  _dk_prepared_dind_image="$(_dk_resolved_dind_image_ref privileged)"
  _dk_prepared_dind_rootless_image="$(_dk_resolved_dind_image_ref rootless)"
  _dk_prepared_image_version="${CAC_IMAGE_VERSION:-$(_dk_effective_image_tag)}"
  _dk_prepared_ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND 2>/dev/null || true)}"
  _dk_prepared_compose_project="$(_dk_resolve_compose_project)" || return 1
}

_dk_compose() {
  local workspace_host platform data_dir_abs subcmd="${1:-}" dind_mode="privileged" dind_ws_mode="rw"
  local runtime_uid runtime_gid ssh_bind_raw="" existing_proj=""
  local resolved_base_img="" resolved_net_img="" resolved_cpp_img="" resolved_dind_img="" resolved_dind_rl_img="" resolved_image_ver=""
  local -a files=() compose_extra_env=() compose_unset_env=()
  if [[ "${_dk_compose_prepared:-0}" == "1" ]]; then
    files=("${_dk_prepared_compose_files[@]}")
    workspace_host="$_dk_prepared_workspace_host"
    platform="$_dk_prepared_platform"
    runtime_uid="$_dk_prepared_uid"
    runtime_gid="$_dk_prepared_gid"
    dind_mode="$_dk_prepared_dind_mode"
    dind_ws_mode="$_dk_prepared_dind_ws_mode"
    resolved_base_img="${_dk_prepared_base_image:-$(_dk_resolved_base_image_ref)}"
    resolved_net_img="${_dk_prepared_net_image:-$(_dk_resolved_net_image_ref)}"
    resolved_cpp_img="${_dk_prepared_cpp_image:-$(_dk_resolved_cpp_image_ref)}"
    resolved_dind_img="${_dk_prepared_dind_image:-$(_dk_resolved_dind_image_ref privileged)}"
    resolved_dind_rl_img="${_dk_prepared_dind_rootless_image:-$(_dk_resolved_dind_image_ref rootless)}"
    resolved_image_ver="${_dk_prepared_image_version:-v${CAC_VERSION:-dev}}"
    ssh_bind_raw="${_dk_prepared_ssh_bind:-}"
    existing_proj="${_dk_prepared_compose_project:-}"
  else
    case "$subcmd" in
      up|create|run|restart)
        _dk_mounts_refresh_compose || return 1
        _dk_sync_secret_files || return 1
        ;;
    esac
    _dk_compose_files || return 1
    files=("${_dk_compose_files_result[@]}")
    _dk_compose_assert_yaml_tags_supported "${files[@]}" || return 1
    case "$subcmd" in
      stop|down|logs|ps|images|rm|config|build)
        workspace_host="$(_dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
        ;;
      *)
        if [[ "${_dk_net_only_compose:-0}" == "1" ]]; then
          workspace_host="$(_dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
        else
          workspace_host=$(_dk_workspace_host_abs) || return 1
        fi
        ;;
    esac
    _dk_docker_platform_into platform || return 1
    runtime_uid="$(_dk_runtime_uid)"
    runtime_gid="$(_dk_runtime_gid)"
    if declare -F _dk_dind_mode >/dev/null 2>&1; then
      dind_mode="${_dk_force_dind_mode:-$(_dk_dind_mode 2>/dev/null || echo privileged)}"
    fi
    if declare -F _dk_dind_workspace_mode >/dev/null 2>&1; then
      dind_ws_mode="$(_dk_dind_workspace_mode)"
    fi
    resolved_base_img="$(_dk_resolved_base_image_ref)"
    resolved_net_img="$(_dk_resolved_net_image_ref)"
    resolved_cpp_img="$(_dk_resolved_cpp_image_ref)"
    resolved_dind_img="$(_dk_resolved_dind_image_ref privileged)"
    resolved_dind_rl_img="$(_dk_resolved_dind_image_ref rootless)"
    resolved_image_ver="${CAC_IMAGE_VERSION:-$(_dk_effective_image_tag)}"
    ssh_bind_raw="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND 2>/dev/null || true)}"
    existing_proj="$(_dk_resolve_compose_project)" || return 1
  fi
  case "$subcmd" in
    up|create|run)
      data_dir_abs="$(_dk_data_dir_abs)" || return 1
      _dk_assert_safe_data_dir_path "$data_dir_abs" || return 1
      if [[ "${_dk_net_only_compose:-0}" != "1" ]]; then
        _dk_assert_safe_host_mount_path "$workspace_host" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
      fi
      if [[ "${_dk_suppress_dind_compose:-0}" != "1" ]] && declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
        _dk_dind_assert_mode_allowed "$dind_mode" || return 1
        if [[ "${_dk_skip_dind_host_preflight:-0}" != "1" ]] && declare -F _dk_dind_preflight_rootless_host >/dev/null 2>&1; then
          _dk_dind_preflight_rootless_host "$dind_mode" || return 1
        fi
        [[ "${_dk_net_only_compose:-0}" != "1" ]] && _dk_dind_warn_sensitive_workspace "$workspace_host"
      fi
      mkdir -p "${data_dir_abs}/root" "${data_dir_abs}/home" 2>/dev/null || true
      ;;
  esac
  if [[ "$subcmd" == up && -n "${_dk_restore_main:-}" ]]; then
    resolved_base_img="$_dk_restore_main"
    resolved_cpp_img="$_dk_restore_main"
    resolved_net_img="$_dk_restore_net"
    if [[ "$_dk_restore_dind" != - ]]; then
      resolved_dind_img="$_dk_restore_dind"
      resolved_dind_rl_img="$_dk_restore_dind"
    fi
  fi
  if [[ "$ssh_bind_raw" == "localhost" ]]; then
    compose_extra_env+=(CAC_HOST_SSH_BIND=127.0.0.1)
  fi
  compose_unset_env=(
    -u DOCKER_HOST -u DOCKER_CONTEXT
    -u COMPOSE_ENV_FILES -u COMPOSE_DISABLE_ENV_FILE
    -u COMPOSE_FILE -u COMPOSE_PROFILES -u COMPOSE_PATH_SEPARATOR -u COMPOSE_IGNORE_ORPHANS
    -u PROXY_URI -u CAC_SINGBOX_CONFIG_B64
    -u CAC_SSH_PASSWORD -u CAC_ROOT_PASSWORD -u CAC_ROOT_PASSWORD_HASH
  )
  if [[ -n "$existing_proj" ]]; then
    compose_extra_env+=(COMPOSE_PROJECT_NAME="$existing_proj")
  else
    compose_unset_env+=(-u COMPOSE_PROJECT_NAME)
  fi
  env "${compose_unset_env[@]}" \
    BUILDKIT_PROGRESS="${BUILDKIT_PROGRESS:-plain}" \
    COMPOSE_PROGRESS="${COMPOSE_PROGRESS:-plain}" \
    CAC_DOCKER_PLATFORM="$platform" \
    DOCKER_DEFAULT_PLATFORM="$platform" \
    CAC_IMAGE_VERSION="$resolved_image_ver" \
    CAC_DOCKER_IMAGE="$resolved_base_img" \
    CAC_NET_IMAGE="$resolved_net_img" \
    CAC_CPP_IMAGE="$resolved_cpp_img" \
    CAC_DIND_IMAGE="$resolved_dind_img" \
    CAC_DIND_ROOTLESS_IMAGE="$resolved_dind_rl_img" \
    CAC_WORKSPACE_HOST="$workspace_host" \
    CAC_FAKE_UID="$runtime_uid" \
    CAC_FAKE_GID="$runtime_gid" \
    CAC_DIND_MODE="$dind_mode" \
    CAC_DIND_WORKSPACE_MODE="$dind_ws_mode" \
    ${compose_extra_env[@]+"${compose_extra_env[@]}"} \
    docker compose "${files[@]}" "$@"
}
