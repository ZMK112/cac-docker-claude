#!/usr/bin/env bash
set -euo pipefail

if [[ -r /run/cac/docker-wrapper.env ]]; then
  # shellcheck disable=SC1091
  . /run/cac/docker-wrapper.env
fi

REAL_DOCKER_BIN="${CAC_REAL_DOCKER_BIN:-/usr/local/bin/docker-real}"
SHARED_ROOT="${CAC_SHARED_WORKSPACE:-/workspace}"
HOST_ROOT="${CAC_SHARED_WORKSPACE_HOST:-}"
PARENT_CONTAINER="${CAC_PARENT_CONTAINER_NAME:-boris-main}"
DEFAULT_NETWORK="${CAC_CHILD_CONTAINER_NETWORK_MODE:-bridge}"
CHILD_PROXY_URL="${CAC_CHILD_CONTAINER_PROXY_URL:-}"
CHILD_HTTP_PROXY_URL="${CAC_CHILD_CONTAINER_HTTP_PROXY_URL:-${CHILD_PROXY_URL}}"
CHILD_ALL_PROXY_URL="${CAC_CHILD_CONTAINER_ALL_PROXY_URL:-${CHILD_PROXY_URL}}"
CHILD_NO_PROXY="${CAC_CHILD_CONTAINER_NO_PROXY:-localhost,127.0.0.1,::1,host.docker.internal}"
ADD_HOST_GATEWAY="${CAC_CHILD_CONTAINER_ADD_HOST_GATEWAY:-1}"

if [[ ! -x "$REAL_DOCKER_BIN" ]]; then
  echo "docker wrapper: real docker binary not found at ${REAL_DOCKER_BIN}" >&2
  exit 127
fi

global_flag_takes_value() {
  case "$1" in
    -H|--host|-c|--context|--config|-l|--log-level|--tlscacert|--tlscert|--tlskey)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

run_flag_is_boolean() {
  case "$1" in
    -d|--detach|-i|--interactive|-t|--tty|-P|--publish-all|-q|--quiet|-h|--help|\
    --rm|--init|--privileged|--read-only|--oom-kill-disable|--no-healthcheck|\
    --disable-content-trust|--sig-proxy)
      return 0
      ;;
    -[ditPq]*)
      [[ "$1" =~ ^-[ditPq]+$ ]]
      return $?
      ;;
    *)
      return 1
      ;;
  esac
}

raw_args=("$@")
argc="${#raw_args[@]}"

# Identify effective subcommand while skipping global Docker flags and their values.
subcmd=""
action_idx=-1
i=0
while (( i < argc )); do
  arg="${raw_args[$i]}"
  if [[ "$arg" == "--" ]]; then
    break
  fi
  if [[ "$arg" == -* ]]; then
    if [[ "$arg" != *=* ]] && global_flag_takes_value "$arg"; then
      i=$((i + 2))
    else
      i=$((i + 1))
    fi
    continue
  fi
  if [[ "$arg" == "container" ]]; then
    j=$((i + 1))
    while (( j < argc )); do
      next="${raw_args[$j]}"
      if [[ "$next" == -* ]]; then
        j=$((j + 1))
        continue
      fi
      subcmd="$next"
      action_idx=$j
      break
    done
    break
  fi
  subcmd="$arg"
  action_idx=$i
  break
done

inject_run_defaults=0
if [[ "$subcmd" == "run" || "$subcmd" == "create" ]] && (( action_idx >= 0 )); then
  inject_run_defaults=1
fi

# Find the index of the image positional argument for run/create so container args aren't rewritten.
image_idx=$argc
has_network_flag=0
has_add_host_flag=0
if (( inject_run_defaults == 1 )); then
  i=$((action_idx + 1))
  while (( i < argc )); do
    arg="${raw_args[$i]}"
    if [[ "$arg" == "--" ]]; then
      image_idx=$i
      break
    fi
    if [[ "$arg" != -* ]]; then
      image_idx=$i
      break
    fi
    case "$arg" in
      --network|--net|--network=*|--net=*)
        has_network_flag=1
        ;;
      --add-host|--add-host=*)
        has_add_host_flag=1
        ;;
    esac
    if [[ "$arg" == *=* ]] || run_flag_is_boolean "$arg"; then
      i=$((i + 1))
    else
      i=$((i + 2))
    fi
  done
fi

_WARNED_OUTSIDE_FILE=""
_cleanup_wrapper() {
  [[ -n "$_WARNED_OUTSIDE_FILE" ]] && rm -f "$_WARNED_OUTSIDE_FILE" 2>/dev/null || true
}
trap _cleanup_wrapper EXIT

mark_outside_workspace_warning() {
  if [[ -z "$_WARNED_OUTSIDE_FILE" ]]; then
    return 0
  fi
  if [[ ! -s "$_WARNED_OUTSIDE_FILE" ]]; then
    printf '1\n' > "$_WARNED_OUTSIDE_FILE"
    cat >&2 <<EOF
docker wrapper: bind mounts outside ${SHARED_ROOT} are not remapped.
Put projects under ${SHARED_ROOT} if child containers need host-visible bind mounts.
EOF
  fi
}

is_bind_source() {
  local src="$1"
  [[ "$src" == /* || "$src" == . || "$src" == .. || "$src" == ./* || "$src" == ../* || "$src" == ~* || "$src" == */* ]]
}

resolve_path() {
  local path="$1"
  python3 - "$PWD" "$path" <<'PY'
import os
import sys

cwd, raw = sys.argv[1], sys.argv[2]
print(os.path.abspath(os.path.expanduser(raw) if raw.startswith("~") else os.path.join(cwd, raw)))
PY
}

map_host_path() {
  local src="$1" resolved=""

  if [[ -z "$HOST_ROOT" ]]; then
    printf '%s' "$src"
    return 0
  fi

  if [[ "$src" == "$SHARED_ROOT" || "$src" == "$SHARED_ROOT/"* ]]; then
    printf '%s%s' "$HOST_ROOT" "${src#$SHARED_ROOT}"
    return 0
  fi

  if is_bind_source "$src"; then
    resolved="$(resolve_path "$src")"
    if [[ "$resolved" == "$SHARED_ROOT" || "$resolved" == "$SHARED_ROOT/"* ]]; then
      printf '%s%s' "$HOST_ROOT" "${resolved#$SHARED_ROOT}"
      return 0
    fi
  fi

  if [[ "$src" == /* || "$src" == . || "$src" == .. || "$src" == ./* || "$src" == ../* || "$src" == ~* ]]; then
    mark_outside_workspace_warning
  fi
  printf '%s' "$src"
}

rewrite_volume_spec() {
  local spec="$1" src="" rest="" mapped=""

  [[ "$spec" == *:* ]] || { printf '%s' "$spec"; return 0; }

  src="${spec%%:*}"
  rest="${spec#*:}"
  if ! is_bind_source "$src"; then
    printf '%s' "$spec"
    return 0
  fi

  mapped="$(map_host_path "$src")"
  printf '%s:%s' "$mapped" "$rest"
}

rewrite_mount_spec() {
  local spec="$1" IFS=, parts=() out=() part="" key="" value=""
  local is_bind=0

  read -r -a parts <<< "$spec"
  for part in "${parts[@]}"; do
    key="${part%%=*}"
    value="${part#*=}"
    if [[ "$key" == "type" && "$value" == "bind" ]]; then
      is_bind=1
    fi
  done

  if [[ "$is_bind" -eq 0 ]]; then
    printf '%s' "$spec"
    return 0
  fi

  for part in "${parts[@]}"; do
    key="${part%%=*}"
    value="${part#*=}"
    case "$key" in
      src|source)
        out+=("${key}=$(map_host_path "$value")")
        ;;
      *)
        out+=("$part")
        ;;
    esac
  done

  local joined=""
  for part in "${out[@]}"; do
    if [[ -n "$joined" ]]; then
      joined+=","
    fi
    joined+="$part"
  done
  printf '%s' "$joined"
}

if (( inject_run_defaults == 0 )); then
  exec "$REAL_DOCKER_BIN" "$@"
fi

_WARNED_OUTSIDE_FILE="$(mktemp "${TMPDIR:-/tmp}/cac-docker-wrapper-warn.XXXXXX")"
args=()
expect_value=""
for (( i = 0; i < argc; i++ )); do
  arg="${raw_args[$i]}"

  if (( i > action_idx && i < image_idx )); then
    if [[ -n "$expect_value" ]]; then
      case "$expect_value" in
        volume)
          args+=("$(rewrite_volume_spec "$arg")")
          ;;
        mount)
          args+=("$(rewrite_mount_spec "$arg")")
          ;;
        *)
          args+=("$arg")
          ;;
      esac
      expect_value=""
      continue
    fi

    case "$arg" in
      -v|--volume)
        args+=("$arg")
        expect_value="volume"
        continue
        ;;
      --mount)
        args+=("$arg")
        expect_value="mount"
        continue
        ;;
      --volume=*|-v=*)
        args+=("${arg%%=*}=$(rewrite_volume_spec "${arg#*=}")")
        continue
        ;;
      --mount=*)
        args+=("--mount=$(rewrite_mount_spec "${arg#*=}")")
        continue
        ;;
    esac
  fi

  args+=("$arg")

  if (( i == action_idx )); then
    if [[ "$has_network_flag" -eq 0 && -n "$DEFAULT_NETWORK" ]]; then
      args+=("--network=${DEFAULT_NETWORK}")
    fi
    if [[ "$ADD_HOST_GATEWAY" == "1" && "$has_add_host_flag" -eq 0 ]]; then
      args+=("--add-host=host.docker.internal:host-gateway")
    fi
    args+=("--label=com.studio.managed=true" "--label=com.studio.parent=${PARENT_CONTAINER}")
    if [[ -n "$CHILD_ALL_PROXY_URL" || -n "$CHILD_HTTP_PROXY_URL" ]]; then
      args+=(
        "--env=ALL_PROXY=${CHILD_ALL_PROXY_URL}"
        "--env=all_proxy=${CHILD_ALL_PROXY_URL}"
        "--env=HTTP_PROXY=${CHILD_HTTP_PROXY_URL}"
        "--env=http_proxy=${CHILD_HTTP_PROXY_URL}"
        "--env=HTTPS_PROXY=${CHILD_HTTP_PROXY_URL}"
        "--env=https_proxy=${CHILD_HTTP_PROXY_URL}"
        "--env=NO_PROXY=${CHILD_NO_PROXY}"
        "--env=no_proxy=${CHILD_NO_PROXY}"
      )
    fi
  fi
done

_cleanup_wrapper
exec "$REAL_DOCKER_BIN" "${args[@]}"
