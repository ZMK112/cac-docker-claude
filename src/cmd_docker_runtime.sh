# ── cac docker — runtime/build/env helpers ──────────────────────────
# shellcheck disable=SC2154  # globals are defined in cmd_docker_common.sh before concatenation

_dk_host_docker() {
  env -u DOCKER_HOST -u DOCKER_CONTEXT docker "$@"
}

_dk_container_state() {
  local container_name state
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  state="$(_dk_compose ps --format '{{.State}}' "$_dk_service" 2>/dev/null | head -n 1 || true)"
  if [[ -n "$state" && "$state" != "not created" ]]; then
    printf '%s\n' "$state"
    return 0
  fi
  state="$(_dk_host_docker inspect -f '{{.State.Status}}' "$container_name" 2>/dev/null || true)"
  printf '%s\n' "${state:-not created}"
}

_dk_default_image_ref() {
  printf '%s\n' "${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}"
}

_dk_is_legacy_default_image_ref() {
  local image="$1" default_ref
  default_ref="$(_dk_default_image_ref)"
  [[ -n "$image" && "$image" != "$default_ref" ]] || return 1
  case "$image" in
    ghcr.io/nmhjklnm/cac-docker:v1.4.4-zmk.*|ghcr.io/ZMK112/cac-docker:v1.4.4-zmk.*|ghcr.io/zmk112/cac-docker:v1.4.4-zmk.*|ghcr.io/zmk112/cac-docker-claude:v0.*|ghcr.io/ZMK112/claude-docker:v0.*|ghcr.io/zmk112/claude-docker:v0.*)
      return 0
      ;;
  esac
  return 1
}

_dk_is_pinned_image_ref() {
  local image="$1" tail tag
  [[ -n "$image" ]] || return 1
  [[ "$image" == *@sha256:* ]] && return 0
  tail="${image##*/}"
  [[ "$tail" == *:* ]] || return 1
  tag="${tail##*:}"
  [[ -n "$tag" && "$tag" != "latest" ]]
}

_dk_resolve_image_ref() {
  local image explicit
  explicit="${CAC_DOCKER_IMAGE:-}"
  image="${explicit:-$(_dk_read_env CAC_DOCKER_IMAGE)}"
  if [[ -n "$image" ]]; then
    if [[ -z "$explicit" ]] && _dk_is_legacy_default_image_ref "$image"; then
      _dk_default_image_ref
    else
      printf '%s\n' "$image"
    fi
  else
    _dk_default_image_ref
  fi
}

_dk_refresh_image_ref() {
  local raw_image
  raw_image="${CAC_DOCKER_IMAGE:-$(_dk_read_env CAC_DOCKER_IMAGE)}"
  _dk_image="$(_dk_resolve_image_ref)"
  if [[ -z "${CAC_DOCKER_IMAGE:-}" && -n "$raw_image" && "$raw_image" != "$_dk_image" ]] && _dk_is_legacy_default_image_ref "$raw_image"; then
    _warn "Migrating old default Docker image ref '$raw_image' to '$(_dk_default_image_ref)'"
    _dk_write_env CAC_DOCKER_IMAGE "$_dk_image"
  fi
}

_dk_assert_pinned_image_ref() {
  local image="$1"
  if ! _dk_is_pinned_image_ref "$image"; then
    _err "Docker image reference must be pinned to an exact tag or digest"
    _err "Rejecting mutable image ref: $image"
    _err "Use ${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG} or ${CAC_DOCKER_IMAGE_REPO}@sha256:<digest>"
    return 1
  fi
}

_dk_api_version_ge() {
  local left="$1" right="$2"
  python3 - "$left" "$right" <<'PY'
import sys

def norm(v: str):
    parts = [int(p or 0) for p in v.strip().split(".")]
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts[:3])

print("1" if norm(sys.argv[1]) >= norm(sys.argv[2]) else "0")
PY
}

_dk_image_docker_client_api() {
  local api
  api="$(
    _dk_host_docker run --rm --entrypoint /usr/local/bin/docker-real "$_dk_image" version --format '{{.Client.APIVersion}}' 2>/dev/null |
      head -n1 | tr -d '\r\n'
  )"
  [[ -n "$api" ]] && printf '%s\n' "$api"
}

_dk_assert_docker_cli_compat() {
  local host_min_api client_api
  _dk_assert_pinned_image_ref "$_dk_image" || return 1
  host_min_api="$(_dk_host_docker version --format '{{.Server.MinAPIVersion}}' 2>/dev/null | tr -d '\r\n')"
  client_api="$(_dk_image_docker_client_api || true)"

  [[ -n "$host_min_api" ]] || return 0
  [[ -n "$client_api" ]] || {
    _warn "Could not determine the bundled Docker CLI API version for $_dk_image"
    return 0
  }

  if [[ "$(_dk_api_version_ge "$client_api" "$host_min_api")" != "1" ]]; then
    _err "Bundled Docker CLI API $client_api is older than host Docker's minimum API $host_min_api"
    _err "Update cac or rebuild the Docker image with a newer Docker CLI before starting Docker mode"
    return 1
  fi
}

_dk_host_docker_socket() {
  local socket
  socket="$(
    _dk_host_docker context inspect 2>/dev/null |
      awk -F'"' '/"Host": "unix:\/\//{print $4; exit}'
  )"
  socket="${socket#unix://}"
  if [[ -n "$socket" ]]; then
    printf '%s\n' "$socket"
  else
    printf '%s\n' "/var/run/docker.sock"
  fi
}

_dk_workspace_host_abs() {
  if [[ -n "${CAC_WORKSPACE_HOST:-}" ]]; then
    python3 - "$CAC_WORKSPACE_HOST" <<'PY'
import os
import sys

path = os.path.realpath(sys.argv[1])
if not os.path.isdir(path):
    raise SystemExit(1)
print(path)
PY
    return
  fi
  pwd -P
}

_dk_workspace_host_current() {
  local container_name source
  container_name=$(_dk_read_env CAC_CONTAINER_NAME)
container_name="${container_name:-boris-main}"
  source=$(_dk_host_docker inspect -f '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$container_name" 2>/dev/null || true)
  if [[ -n "$source" ]]; then
    printf '%s\n' "$source"
  else
    _dk_workspace_host_abs
  fi
}

_dk_init() {
  local docker_dir
  docker_dir=$(_docker_dir)
  if [[ -z "$docker_dir" ]]; then
    _err "Cannot find docker/ directory. Run from the cac repo, or clone it first."
    _err "  git clone https://github.com/ZMK112/claude-docker.git && cd claude-docker"
    return 1
  fi
  _dk_env_file="${docker_dir}/.env"
  _dk_compose_base=(-f "${docker_dir}/docker-compose.yml")
  _dk_refresh_image_ref
  _dk_refresh_build_mode
  _dk_mounts_refresh_compose
}

_dk_can_build_local() {
  local docker_dir repo_root
  docker_dir=$(_docker_dir)
  repo_root="${docker_dir%/docker}"
  [[ -f "${docker_dir}/${_dk_build_file}" ]] &&
  [[ -f "${docker_dir}/Dockerfile" ]] &&
  [[ -d "${repo_root}/src" ]] &&
  [[ -f "${repo_root}/build.sh" ]]
}

_dk_default_build_local() {
  if _dk_can_build_local; then
    printf '%s\n' "1"
  else
    printf '%s\n' "0"
  fi
}

_dk_refresh_build_mode() {
  local raw_build
  [[ -z "${CAC_DOCKER_BUILD_LOCAL:-}" ]] || return 0
  [[ -f "$_dk_env_file" ]] || return 0
  _dk_can_build_local || return 0
  if _dk_has_env CAC_DOCKER_BUILD_LOCAL; then
    raw_build="$(_dk_read_env CAC_DOCKER_BUILD_LOCAL)"
    [[ -n "$raw_build" ]] && return 0
  fi
  _warn "Full local source is available; using local Docker image builds by default"
  _dk_write_env CAC_DOCKER_BUILD_LOCAL "1"
}

_dk_force_local_rebuild() {
  [[ "${CAC_DOCKER_REBUILD:-0}" == "1" ]]
}

_dk_wants_local_build() {
  local flag=""
  if [[ -n "${CAC_DOCKER_BUILD_LOCAL+x}" && -n "${CAC_DOCKER_BUILD_LOCAL}" ]]; then
    flag="$CAC_DOCKER_BUILD_LOCAL"
  elif [[ -f "$_dk_env_file" ]] && _dk_has_env CAC_DOCKER_BUILD_LOCAL; then
    flag="$(_dk_read_env CAC_DOCKER_BUILD_LOCAL)"
  else
    flag="$(_dk_default_build_local)"
  fi
  [[ "$flag" == "1" || "$flag" == "true" ]] || _dk_force_local_rebuild
}

_dk_should_build_local() {
  _dk_can_build_local && _dk_wants_local_build
}

_dk_guess_build_proxy_url() {
  local mode="$1" raw="$2" scheme="" rest="" auth="" host="" port="" compact_user="" compact_pass=""
  [[ -n "$raw" ]] || return 0
  raw="$(_dk_canonicalize_proxy_uri "$raw" 2>/dev/null || printf '%s\n' "$raw")"

  case "$raw" in
    *://*)
      case "$raw" in
        socks5://*|socks5h://*|http://*|https://*)
          printf '%s\n' "$(_dk_normalize_proxy_uri "$mode" "$raw")"
          return 0
          ;;
        *)
          return 0
          ;;
      esac
      ;;
    *)
      IFS=: read -r host port compact_user compact_pass <<<"$raw"
      [[ -n "$host" && -n "$port" ]] || return 0
      auth=""
      if [[ -n "$compact_user" ]]; then
        auth="${compact_user}:${compact_pass}@"
      fi
      if [[ "$mode" == "local" && ( "$host" == "127.0.0.1" || "$host" == "localhost" ) ]]; then
        host="host.docker.internal"
      fi
      printf 'socks5h://%s%s:%s\n' "$auth" "$host" "$port"
      return 0
      ;;
  esac
}

_dk_build_proxy_hint() {
  local mode="$1" proxy_uri="$2" suggestion=""
  suggestion="$(_dk_guess_build_proxy_url "$mode" "$proxy_uri")"

  _warn "Docker image builds use the host/build network by default."
  _warn "Runtime \033[1mPROXY_URI\033[0m only affects the protected container after it starts; it does not automatically proxy image-build downloads."
  _warn "If the build failed while downloading external assets such as \033[1mclaude.ai/install.sh\033[0m, set \033[1mBUILD_PROXY\033[0m in \033[1m$_dk_env_file\033[0m and retry."

  if [[ -n "$suggestion" ]]; then
    _info "Suggested setting:"
    printf '  BUILD_PROXY=%s\n' "$suggestion"
  else
    _info "Suggested setting:"
    printf '  BUILD_PROXY=socks5h://host.docker.internal:7890\n'
    _info "Use a standard HTTP/SOCKS proxy URL for BUILD_PROXY. Share links such as \033[1mss://\033[0m or \033[1mvmess://\033[0m cannot be passed to curl directly."
  fi

  _info "Then retry with: \033[1mcac docker create\033[0m"
}

_dk_build_runtime_image_locally() {
  local mode proxy_uri
  mode="$(_dk_get_mode)"
  proxy_uri="${PROXY_URI:-$(_dk_read_env PROXY_URI)}"
  if _dk_force_local_rebuild; then
    _info "Rebuilding local images..."
    if ! _dk_compose build; then
      _dk_build_proxy_hint "$mode" "$proxy_uri"
      return 1
    fi
  elif _dk_host_docker image inspect "$_dk_image" >/dev/null 2>&1; then
    _info "Local image already present, refreshing docker-proxy..."
    if ! _dk_compose build docker-proxy; then
      _dk_build_proxy_hint "$mode" "$proxy_uri"
      return 1
    fi
  else
    _info "Building local images..."
    if ! _dk_compose build; then
      _dk_build_proxy_hint "$mode" "$proxy_uri"
      return 1
    fi
  fi
}

_dk_prepare_pinned_runtime_image() {
  _info "Building docker-proxy image..."
  _dk_compose build docker-proxy

  if _dk_host_docker image inspect "$_dk_image" >/dev/null 2>&1; then
    _info "Pinned image already present: \033[1m$_dk_image\033[0m"
    return 0
  fi

  _info "Pulling pinned image: \033[1m$_dk_image\033[0m"
  if _dk_host_docker pull "$_dk_image"; then
    return 0
  fi

  if _dk_can_build_local; then
    _warn "Pinned image pull failed; falling back to an exact local source build for \033[1m$_dk_image\033[0m"
    CAC_DOCKER_BUILD_LOCAL=1 _dk_build_runtime_image_locally
    return $?
  fi

  _err "Pinned image pull failed and no local source build fallback is available"
  return 1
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
      *)
        _warn "Please answer y or n" >&2
        ;;
    esac
  done
}

_dk_proxy_parse_tsv() {
  local uri="$1" docker_dir
  docker_dir="$(_docker_dir)"
  python3 - "$docker_dir" "$uri" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.argv[2])
print("\t".join([
    proxy.type,
    proxy.server,
    str(proxy.port),
    proxy.username,
    proxy.password,
]))
PY
}

_dk_canonicalize_proxy_uri() {
  local raw="$1" docker_dir
  case "$raw" in
    socks://*)
      docker_dir="$(_docker_dir)"
      python3 - "$docker_dir" "$raw" <<'PY'
import sys
from urllib.parse import quote

sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.argv[2])
auth = ""
if proxy.username:
    auth = quote(proxy.username, safe="")
    if proxy.password:
        auth += f":{quote(proxy.password, safe='')}"
    auth += "@"
host = f"[{proxy.server}]" if ":" in proxy.server and not proxy.server.startswith("[") else proxy.server
print(f"socks5://{auth}{host}:{proxy.port}")
PY
      return 0
      ;;
  esac

  printf '%s\n' "$raw"
}

_dk_proxy_uri_for_host_probe() {
  local mode="$1" raw="$2" probe_uri="" docker_dir=""
  probe_uri="$(_dk_canonicalize_proxy_uri "$raw")" || return 1
  if [[ "$mode" == "local" ]]; then
    probe_uri="${probe_uri//host.docker.internal/127.0.0.1}"
  fi
  if [[ "$probe_uri" != *"://"* ]]; then
    docker_dir="$(_docker_dir)"
    probe_uri="$(python3 - "$docker_dir" "$probe_uri" <<'PY'
import sys
from urllib.parse import quote

sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.argv[2])
auth = ""
if proxy.username:
    auth = quote(proxy.username, safe="")
    if proxy.password:
        auth += f":{quote(proxy.password, safe='')}"
    auth += "@"
host = f"[{proxy.server}]" if ":" in proxy.server and not proxy.server.startswith("[") else proxy.server
print(f"socks5h://{auth}{host}:{proxy.port}")
PY
)" || return 1
  fi
  printf '%s\n' "$probe_uri"
}

_dk_tcp_probe() {
  local host="$1" port="$2"
  python3 - "$host" "$port" <<'PY'
import socket
import sys

try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5):
        pass
except OSError:
    raise SystemExit(1)
PY
}

_dk_proxy_http_probe() {
  local proxy_url="$1" url
  for url in \
    "https://api.ipify.org" \
    "https://www.google.com/generate_204"
  do
    if curl --proxy "$proxy_url" --connect-timeout 8 --max-time 15 -fsS -o /dev/null "$url" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

_dk_probe_proxy_uri() {
  local raw="$1" mode="$2" probe_uri="" info="" proxy_type="" server="" port="" _user="" _pass=""
  probe_uri="$(_dk_proxy_uri_for_host_probe "$mode" "$raw")" || {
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

  if ! _dk_tcp_probe "$server" "$port"; then
    _warn "Proxy probe failed: cannot reach \033[1m${server}:${port}\033[0m from the host"
    return 1
  fi

  case "$proxy_type" in
    http|socks5)
      if _dk_proxy_http_probe "$probe_uri"; then
        _ok "Proxy probe passed: outbound requests succeed through \033[1m${server}:${port}\033[0m"
      else
        _warn "Proxy endpoint \033[1m${server}:${port}\033[0m is reachable, but outbound verification through it failed"
        _info "Fix or verify the proxy first, then rerun \033[1mcac docker setup\033[0m or validate with \033[1mcac docker check\033[0m after a manual restart"
        return 1
      fi
      return 0
      ;;
    shadowsocks|vmess|vless|trojan)
      _ok "Proxy probe reached the upstream endpoint: \033[1m${server}:${port}\033[0m"
      _info "Share-link probe is basic reachability only; run \033[1mcac docker check\033[0m after restart for end-to-end validation"
      return 0
      ;;
    *)
      _warn "Proxy probe failed: unsupported parsed proxy type \033[1m${proxy_type}\033[0m"
      return 1
      ;;
  esac
}

_dk_guess_child_proxy_url() {
  local mode="$1" raw="$2" host="" port="" scheme="" rest="" tail="" auth="" compact_user="" compact_pass=""
  [[ -z "$raw" ]] && return 0

  case "$raw" in
    *://*)
      case "$raw" in
        socks5://*|socks5h://*|http://*|https://*)
          scheme="${raw%%://*}"
          rest="${raw#*://}"
          if [[ "$rest" == *"@"* ]]; then
            auth="${rest%%@*}@"
            rest="${rest#*@}"
          fi
          host="${rest%%:*}"
          tail="${rest#*:}"
          port="${tail%%/*}"
          ;;
        *)
          return 0
          ;;
      esac
      ;;
    *)
      scheme="socks5h"
      IFS=: read -r host port compact_user compact_pass <<<"$raw"
      if [[ -n "$compact_user" ]]; then
        auth="${compact_user}:${compact_pass}@"
      fi
      ;;
  esac

  [[ -n "$host" && -n "$port" ]] || return 0
  if [[ "$mode" == "local" ]] && [[ "$host" == "127.0.0.1" || "$host" == "localhost" ]]; then
    host="host.docker.internal"
  fi
  printf '%s://%s%s:%s\n' "$scheme" "$auth" "$host" "$port"
}

_dk_normalize_proxy_uri() {
  local mode="$1" raw="$2" scheme="" rest="" auth="" target=""
  raw="$(_dk_canonicalize_proxy_uri "$raw" 2>/dev/null || printf '%s\n' "$raw")"
  [[ "$mode" == "local" ]] || { printf '%s\n' "$raw"; return 0; }
  [[ -n "$raw" ]] || return 0

  case "$raw" in
    127.0.0.1:*|localhost:*)
      printf 'host.docker.internal:%s\n' "${raw#*:}"
      return 0
      ;;
    *://*)
      scheme="${raw%%://*}"
      rest="${raw#*://}"
      if [[ "$rest" == *"@"* ]]; then
        auth="${rest%%@*}@"
        target="${rest#*@}"
      else
        target="$rest"
      fi
      case "$target" in
        127.0.0.1:*|localhost:*)
          printf '%s://%shost.docker.internal:%s\n' "$scheme" "$auth" "${target#*:}"
          return 0
          ;;
      esac
      ;;
  esac

  printf '%s\n' "$raw"
}

_dk_default_child_no_proxy() {
  printf '%s\n' "localhost,127.0.0.1,::1,host.docker.internal"
}

_dk_detect_mode() {
  if _dk_host_docker info 2>/dev/null | grep -qi "docker desktop\|operating system:.*docker desktop\|platform.*desktop"; then
    echo "local"
  elif [[ "$(uname -s)" == "Darwin" ]] || [[ "$(uname -s)" == MINGW* ]] || [[ "$(uname -s)" == CYGWIN* ]]; then
    echo "local"
  else
    echo "remote"
  fi
}

_dk_get_mode() {
  local mode
  mode=$(_dk_read_env DEPLOY_MODE)
  echo "${mode:-$(_dk_detect_mode)}"
}

_dk_compose_files() {
  local docker_dir mode mounts_file
  _dk_compose_files_result=()
  docker_dir=$(_docker_dir)
  mode=$(_dk_get_mode)
  _dk_compose_files_result+=("${_dk_compose_base[@]}")
  if _dk_should_build_local; then
    _dk_compose_files_result+=("-f" "${docker_dir}/${_dk_build_file}")
  fi
  if [[ "$mode" == "local" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.local.yml")
  else
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.macvlan.yml")
  fi
  mounts_file="$(_dk_mounts_compose_file)"
  if [[ -f "$mounts_file" ]]; then
    _dk_compose_files_result+=("-f" "$mounts_file")
  fi
}

_dk_compose() {
  local workspace_host docker_socket
  local -a files=()
  _dk_compose_files
  files=("${_dk_compose_files_result[@]}")
  workspace_host=$(_dk_workspace_host_abs) || return 1
  docker_socket="$(_dk_host_docker_socket)"
  env -u DOCKER_HOST -u DOCKER_CONTEXT \
    BUILDKIT_PROGRESS="${BUILDKIT_PROGRESS:-plain}" \
    COMPOSE_PROGRESS="${COMPOSE_PROGRESS:-plain}" \
    CAC_WORKSPACE_HOST="$workspace_host" \
    CAC_HOST_DOCKER_SOCKET="$docker_socket" \
    docker compose "${files[@]}" "$@"
}

_dk_wait_runtime_ready() {
  local state="" docker_api_rc="" runtime_rc="" runtime_user="" runtime_home="" phase="" detail="" last_detail=""
  runtime_user="$(_dk_runtime_user_name)"
  runtime_home="${CAC_FAKE_HOME:-$(_dk_read_env CAC_FAKE_HOME)}"
  runtime_home="${runtime_home:-/home/${runtime_user}}"
  for _ in $(seq 1 90); do
    state=$(_dk_compose ps --format '{{.State}}' "$_dk_service" 2>/dev/null || echo "")
    if [[ "$state" != "running" ]]; then
      phase="state"
      detail="${state:-starting}"
    else
      docker_api_rc="$(
        _dk_compose exec -T "$_dk_service" sh -lc "timeout 3 docker-real version >/dev/null 2>&1; printf '%s' \$?" 2>/dev/null |
          tr -d '\r\n'
      )"
      if [[ "$docker_api_rc" != "0" ]]; then
        phase="docker-api"
        detail="waiting"
      else
        runtime_rc="$(
          _dk_compose exec -T -u "$runtime_user" -e CAC_RUNTIME_HOME="$runtime_home" "$_dk_service" sh -lc 'test "$(id -u)" != "0" && test -f /run/cac/runtime-ready && test "$(cat /run/cac/runtime-ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)" && test -f "$CAC_RUNTIME_HOME/.cac-env" && test -d "$CAC_RUNTIME_HOME/.cac/shim-bin"; printf "%s" $?' 2>/dev/null |
            tr -d '\r\n'
        )"
        if [[ "$runtime_rc" == "0" ]]; then
          return 0
        fi
        phase="runtime"
        detail="${runtime_rc:-waiting}"
      fi
    fi

    if [[ "$detail" != "$last_detail" ]]; then
      case "$phase" in
        state)
          _info "Waiting for main container state: \033[1m${detail}\033[0m"
          ;;
        docker-api)
          _info "Container running; waiting for in-container Docker API..."
          ;;
        runtime)
          _info "Docker API ready; waiting for runtime user environment..."
          ;;
      esac
      last_detail="$detail"
    fi
    sleep 1
  done
  return 1
}

_dk_abort_startup() {
  _warn "Startup readiness timed out; stopping the Docker stack to avoid a half-started state"
  _dk_compose down >/dev/null 2>&1 || true
  _dk_shim_down >/dev/null 2>&1 || true
}

_dk_detect_network_values() {
  local iface gw addr subnet container_ip shim_ip planner docker_dir

  iface=$(ip route show default 2>/dev/null | awk '/default/{print $5; exit}')
  gw=$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')

  if [[ -z "$iface" || -z "$gw" ]]; then
    _err "Cannot detect default network interface"
    return 1
  fi

  addr=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet /{print $2; exit}') || addr=""
  [[ -z "$addr" ]] && { echo "error: cannot get address for $iface" >&2; return 1; }
  docker_dir="$(_docker_dir)"
  planner="${docker_dir}/lib/network.py"
  [[ -f "$planner" ]] || { _err "Cannot find network planner: $planner"; return 1; }
  IFS=$'\t' read -r subnet container_ip shim_ip < <(python3 "$planner" "$addr" "$gw") || return 1
  [[ -n "$subnet" && -n "$container_ip" && -n "$shim_ip" ]] || return 1

  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$iface" "$subnet" "$gw" "$container_ip" "$shim_ip" "${addr%/*}"
}

_dk_detect_network() {
  local iface subnet gw container_ip shim_ip host_ip
  IFS=$'\t' read -r iface subnet gw container_ip shim_ip host_ip < <(_dk_detect_network_values) || return 1

  _dk_write_env HOST_INTERFACE "$iface"
  _dk_write_env MACVLAN_SUBNET "$subnet"
  _dk_write_env MACVLAN_GATEWAY "$gw"
  _dk_write_env MACVLAN_IP "$container_ip"
  _dk_write_env SHIM_IP "$shim_ip"

  printf "  Interface:  \033[1m%s\033[0m\n" "$iface"
  printf "  Host IP:    %s\n" "$host_ip"
  printf "  Gateway:    %s\n" "$gw"
  printf "  Container:  \033[1m%s\033[0m\n" "$container_ip"
}

_dk_shim_up() {
  [[ "$(_dk_get_mode)" != "remote" ]] && return 0
  _dk_load_env
  local parent="${HOST_INTERFACE:-}" cip="${MACVLAN_IP:-}" sip="${SHIM_IP:-}"
  [[ -z "$parent" || -z "$cip" || -z "$sip" ]] && return 0
  ip link show "$_dk_shim_if" &>/dev/null && return 0

  ip link add "$_dk_shim_if" link "$parent" type macvlan mode bridge
  ip addr add "${sip}/32" dev "$_dk_shim_if"
  ip link set "$_dk_shim_if" up
  ip route add "${cip}/32" dev "$_dk_shim_if" 2>/dev/null || true
}

_dk_shim_down() {
  ip link show "$_dk_shim_if" &>/dev/null && ip link del "$_dk_shim_if" 2>/dev/null || true
}
