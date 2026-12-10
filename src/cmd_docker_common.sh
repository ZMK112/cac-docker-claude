# ── cac docker — common defs and helper functions ───────────────────

_info()  { printf '\033[36m▸\033[0m %b\n' "$*"; }
_ok()    { printf '\033[32m✓\033[0m %b\n' "$*"; }
_warn()  { printf '\033[33m!\033[0m %b\n' "$*"; }
_err()   { printf '\033[31m✗\033[0m %b\n' "$*" >&2; }

_dk_script_dir() {
  local ref target
  ref="${BASH_SOURCE[0]:-$0}"
  [[ "$ref" == /* ]] || ref="$(pwd)/$ref"
  while [[ -L "$ref" ]]; do
    target="$(readlink "$ref")" || break
    [[ "$target" == /* ]] || target="$(cd "$(dirname "$ref")" && pwd -P)/$target"
    ref="$target"
  done
  (cd "$(dirname "$ref")" && pwd -P)
}

_docker_dir() {
  if [[ -n "${CAC_DOCKER_DIR:-}" && -d "$CAC_DOCKER_DIR" && -f "$CAC_DOCKER_DIR/docker-compose.yml" ]]; then
    (cd "$CAC_DOCKER_DIR" && pwd -P)
    return 0
  fi

  local script_dir
  script_dir="$(_dk_script_dir)"

  local -a candidates=()
  [[ -n "${CAC_ROOT:-}" ]] && candidates+=("${CAC_ROOT}/docker")
  candidates+=("$script_dir/docker")
  if [[ "$(basename "$script_dir")" == "src" ]]; then
    candidates+=("$script_dir/../docker")
  fi
  candidates+=("$HOME/.cac/docker")

  local d
  for d in "${candidates[@]}"; do
    if [[ -d "$d" && -f "$d/docker-compose.yml" ]]; then
      (cd "$d" && pwd -P)
      return 0
    fi
  done

  echo ""
}

# shellcheck disable=SC2034  # shared across sourced cmd_docker_*.sh modules
_dk_env_file=""
# shellcheck disable=SC2034
_dk_compose_base=()
# shellcheck disable=SC2034
_dk_service="cac"
# shellcheck disable=SC2034
_dk_net_service="net"
# shellcheck disable=SC2034
_dk_port_dir="${CAC_DIR:-$HOME/.cac}/docker-ports"
# shellcheck disable=SC2034
_dk_image="${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}"
# shellcheck disable=SC2034
_dk_net_image="${CAC_NET_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}"
# shellcheck disable=SC2034
_dk_build_file="docker-compose.build.yml"

_dk_host_port_available() {
  local bind_addr="$1" port="$2"
  python3 - "$bind_addr" "$port" <<'PY'
import socket, sys
host = sys.argv[1] or "0.0.0.0"
port = int(sys.argv[2])
probes = [host]
if host in ("0.0.0.0", ""):
    probes.append("127.0.0.1")
for probe_host in probes:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind((probe_host, port))
    except OSError:
        print("0")
        raise SystemExit(0)
    finally:
        s.close()
print("1")
PY
}

_dk_next_free_host_port() {
  local bind_addr="$1" start_port="$2"
  shift 2
  local -a reserved=("$@")
  local port="$start_port" limit=$((start_port + 100)) skip reserved_port
  while [[ "$port" -le "$limit" ]]; do
    skip=0
    for reserved_port in "${reserved[@]:-}"; do
      if [[ -n "$reserved_port" && "$port" == "$reserved_port" ]]; then
        skip=1
        break
      fi
    done
    if [[ "$skip" -eq 0 ]] && [[ "$(_dk_host_port_available "$bind_addr" "$port")" == "1" ]]; then
      printf '%s\n' "$port"
      return 0
    fi
    port=$((port + 1))
  done
  return 1
}

_dk_random_secret() {
  python3 - <<'PY'
import secrets
print(secrets.token_urlsafe(18))
PY
}

_dk_prepare_ssh_password_env() {
  local ssh_enabled ssh_password
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  [[ "$ssh_enabled" == "1" ]] || return 0

  ssh_password="${CAC_SSH_PASSWORD:-$(_dk_read_env CAC_SSH_PASSWORD)}"
  if [[ -z "$ssh_password" || "$ssh_password" == "cherny" ]]; then
    ssh_password="$(_dk_random_secret)"
    _dk_write_env CAC_SSH_PASSWORD "$ssh_password"
    export CAC_SSH_PASSWORD="$ssh_password"
    _info "Replaced the missing or legacy SSH password and saved it in Docker .env."
  fi
}

_dk_data_dir_raw() {
  local raw
  raw="${CAC_DATA:-$(_dk_read_env CAC_DATA)}"
  printf '%s\n' "${raw:-./data}"
}

_dk_mounts_state_file() {
  printf '%s/mounts.json\n' "$(_docker_dir)"
}

_dk_mounts_compose_file() {
  printf '%s/docker-compose.mounts.yml\n' "$(_docker_dir)"
}

_dk_mount_host_abs() {
  python3 - "$1" <<'PY'
import os, sys
path = os.path.realpath(sys.argv[1])
if not os.path.isdir(path):
    raise SystemExit(1)
print(path)
PY
}

_dk_validate_host_mount_path() {
  local path="$1" allow_env="${2:-CAC_ALLOW_UNSAFE_WORKSPACE}"
  if [[ "${!allow_env:-0}" == "1" ]]; then
    return 0
  fi
  python3 - "$path" "${HOME:-}" <<'PY'
import os, sys

raw_path, home_env = sys.argv[1:3]
target = os.path.realpath(raw_path)
home = os.path.realpath(home_env) if home_env else ""

blocked = {}
for base, desc in (
    ("/", "host filesystem root '/'"),
    ("/Users", "host /Users directory"),
    ("/home", "host /home directory"),
    ("/etc", "host /etc"),
    ("/proc", "host /proc"),
    ("/sys", "host /sys"),
    ("/dev", "host /dev"),
    ("/run", "host /run"),
    ("/var/run", "host /var/run"),
):
    blocked[base] = desc
    blocked[os.path.realpath(base)] = desc

sensitive_home_subs = (".ssh", ".aws", ".gnupg", ".kube", ".docker", ".cac")
if home:
    blocked[home] = f"host home directory ({home})"
    for sub in sensitive_home_subs:
        sub_abs = os.path.realpath(os.path.join(home, sub))
        blocked[sub_abs] = f"host sensitive directory (~/{sub})"

if target in blocked:
    print(blocked[target])
    raise SystemExit(1)

for sys_dir in ("/etc", "/proc", "/sys", "/dev"):
    for prefix in {sys_dir, os.path.realpath(sys_dir)}:
        if target.startswith(prefix.rstrip("/") + "/"):
            print(f"path under {sys_dir}")
            raise SystemExit(1)

if home:
    for sub in sensitive_home_subs:
        sub_abs = os.path.realpath(os.path.join(home, sub))
        if target.startswith(sub_abs.rstrip("/") + "/"):
            print(f"path inside sensitive directory (~/{sub})")
            raise SystemExit(1)
PY
}

_dk_assert_safe_host_mount_path() {
  local path="$1" kind="${2:-/workspace}" allow_env="${3:-CAC_ALLOW_UNSAFE_WORKSPACE}" reason=""
  if reason="$(_dk_validate_host_mount_path "$path" "$allow_env")"; then
    return 0
  fi
  _err "Refusing to mount ${reason} as ${kind}: ${path}"
  if [[ "$kind" == "/workspace" ]]; then
    _info "Run from a project directory instead (or pass CAC_WORKSPACE_HOST=/path/to/project)."
    _info "Override only if intentional: ${allow_env}=1 cac docker start"
  else
    _info "Choose a project or data subdirectory instead, or override with: ${allow_env}=1"
  fi
  return 1
}

_dk_mount_default_target() {
  python3 - "$1" <<'PY'
import os, re, sys
name = os.path.basename(os.path.normpath(sys.argv[1])) or "root"
name = re.sub(r"[^A-Za-z0-9._-]+", "-", name).strip("-") or "root"
print(f"/mnt/{name}")
PY
}

_dk_mount_target_normalize() {
  python3 - "$1" <<'PY'
import posixpath, sys
raw = sys.argv[1].strip()
if not raw or not raw.startswith("/"):
    raise SystemExit(1)
print(posixpath.normpath(raw))
PY
}

_dk_mount_target_reserved() {
  case "$1" in
    /|/root|/root/*|/home|/home/*|/workspace|/workspace/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*|/etc|/etc/*|/usr|/usr/*|/var|/var/*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

_dk_mounts_list_tsv() {
  local state_file
  state_file="$(_dk_mounts_state_file)"
  python3 - "$state_file" <<'PY'
import json, os, sys
path = sys.argv[1]
if not os.path.exists(path):
    raise SystemExit(0)
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)
if not isinstance(data, list):
    raise SystemExit("mounts.json must contain a list")
for item in sorted(data, key=lambda x: x["container_path"]):
    print(f'{item["host_path"]}\t{item["container_path"]}\t{item.get("mode", "rw")}')
PY
}

_dk_mounts_get_host_for_target() {
  local target="$1" state_file
  state_file="$(_dk_mounts_state_file)"
  python3 - "$state_file" "$target" <<'PY'
import json, os, sys
path, target = sys.argv[1:3]
if not os.path.exists(path):
    raise SystemExit(0)
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)
for item in data:
    if item.get("container_path") == target:
        print(item.get("host_path", ""))
        raise SystemExit(0)
PY
}

_dk_mounts_upsert() {
  local host_path="$1" target_path="$2" state_file
  state_file="$(_dk_mounts_state_file)"
  python3 - "$state_file" "$host_path" "$target_path" <<'PY'
import json, os, sys
path, host_path, target_path = sys.argv[1:4]
data = []
if os.path.exists(path):
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
updated = False
for item in data:
    if item.get("container_path") == target_path:
        item["host_path"] = host_path
        item["mode"] = "rw"
        updated = True
        break
if not updated:
    data.append({"host_path": host_path, "container_path": target_path, "mode": "rw"})
data = sorted(data, key=lambda x: x["container_path"])
with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY
}

_dk_mounts_remove() {
  local target_path="$1" state_file
  state_file="$(_dk_mounts_state_file)"
  python3 - "$state_file" "$target_path" <<'PY'
import json, os, sys
path, target_path = sys.argv[1:3]
if not os.path.exists(path):
    raise SystemExit(1)
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)
new_data = [item for item in data if item.get("container_path") != target_path]
if len(new_data) == len(data):
    raise SystemExit(1)
if new_data:
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(sorted(new_data, key=lambda x: x["container_path"]), fh, indent=2)
        fh.write("\n")
else:
    os.remove(path)
PY
}

_dk_mounts_refresh_compose() {
  local state_file compose_file
  state_file="$(_dk_mounts_state_file)"
  compose_file="$(_dk_mounts_compose_file)"
  python3 - "$state_file" "$compose_file" <<'PY'
import json, os, sys
state_path, compose_path = sys.argv[1:3]
items = []
if os.path.exists(state_path):
    with open(state_path, "r", encoding="utf-8") as fh:
        items = json.load(fh)
    if not isinstance(items, list):
        raise SystemExit("mounts.json must contain a list")

if not items:
    if os.path.exists(compose_path):
        os.remove(compose_path)
    raise SystemExit(0)

with open(compose_path, "w", encoding="utf-8") as fh:
    fh.write("# Generated by `cac docker mount`; do not edit by hand.\n")
    fh.write("services:\n")
    fh.write("  cac:\n")
    fh.write("    volumes:\n")
    for item in sorted(items, key=lambda x: x["container_path"]):
        src_escaped = item["host_path"].replace("$", "$$")
        dst_escaped = item["container_path"].replace("$", "$$")
        fh.write("      - type: bind\n")
        fh.write(f"        source: {json.dumps(src_escaped)}\n")
        fh.write(f"        target: {json.dumps(dst_escaped)}\n")
        fh.write("        read_only: false\n")
PY
}

# shellcheck disable=SC2120  # intentionally supports defaulting to current CAC_DATA
_dk_data_dir_abs() {
  local raw="${1:-$(_dk_data_dir_raw)}" docker_dir
  docker_dir="$(_docker_dir)"
  python3 - "$docker_dir" "$raw" <<'PY'
import os, sys
base, raw = sys.argv[1:3]
print(os.path.realpath(raw if os.path.isabs(raw) else os.path.join(base, raw)))
PY
}

_dk_yaml_file_abs() {
  python3 - "$1" <<'PY'
import os, sys
path = os.path.realpath(os.path.expanduser(sys.argv[1]))
if not os.path.isfile(path) or not path.lower().endswith((".yaml", ".yml")):
    raise SystemExit(1)
print(path)
PY
}

_dk_chain_converter_script() {
  printf '%s/lib/mihomo.py\n' "$(_docker_dir)"
}

_dk_file_b64() {
  python3 - "$1" <<'PY'
import base64, sys
with open(sys.argv[1], "rb") as fh:
    print(base64.b64encode(fh.read()).decode("ascii"))
PY
}

_dk_runtime_user_name() {
  local user
  user="${CAC_FAKE_USER:-$(_dk_read_env CAC_FAKE_USER)}"
  printf '%s\n' "${user:-cherny}"
}

_dk_claude_state_detected() {
  local data_dir="${1:-$(_dk_data_dir_abs)}" runtime_user="${2:-$(_dk_runtime_user_name)}"
  [[ -d "${data_dir}/home/${runtime_user}/.cac" ]] && return 0
  [[ -d "${data_dir}/home/${runtime_user}/.claude" ]] && return 0
  [[ -f "${data_dir}/home/${runtime_user}/.claude.json" ]] && return 0
  [[ -d "${data_dir}/root/.cac" ]] && return 0
  [[ -d "${data_dir}/root/.claude" ]] && return 0
  [[ -f "${data_dir}/root/.claude.json" ]] && return 0
  return 1
}

_dk_claude_state_summary() {
  local data_dir="${1:-$(_dk_data_dir_abs)}" runtime_user="${2:-$(_dk_runtime_user_name)}"
  if _dk_claude_state_detected "$data_dir" "$runtime_user"; then
    printf '%s\n' "detected — rebuild/recreate preserves Claude login, credentials, memory, and session history under ${data_dir}"
  else
    printf '%s\n' "not detected yet — future Claude login/session data will be stored under ${data_dir}"
  fi
}

_dk_prepare_host_ports() {
  local current_state="${1:-}" ssh_bind ssh_port next_port
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"

  if [[ "$current_state" != "running" ]] && [[ "$(_dk_host_port_available "$ssh_bind" "$ssh_port")" != "1" ]]; then
    next_port="$(_dk_next_free_host_port "$ssh_bind" "$ssh_port")" || {
      _err "No free SSH port found starting from ${ssh_port}"
      return 1
    }
    _warn "SSH port ${ssh_bind}:${ssh_port} is occupied, switching to ${next_port}"
    _dk_write_env CAC_HOST_SSH_PORT "$next_port"
    _dk_load_env
  fi
}

_dk_mask_proxy_display() {
  local proxy="${1:-}"
  [[ -n "$proxy" ]] || return 0
  if [[ "$proxy" == *"://"*"@"* ]]; then
    printf '%s\n' "$proxy" | sed 's|://[^@]*@|://***@|'
    return 0
  fi
  if [[ "$proxy" == *:*:*:* ]]; then
    local host="" port=""
    IFS=: read -r host port _ _ <<< "$proxy"
    printf '%s:%s:***\n' "$host" "$port"
    return 0
  fi
  printf '%s\n' "$proxy"
}

_dk_is_localhost_bind() {
  case "${1:-}" in
    127.0.0.1|localhost) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_ssh_connect_host() {
  local ssh_bind
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  if _dk_is_localhost_bind "$ssh_bind"; then
    printf '127.0.0.1\n'
  else
    printf '<host-ip>\n'
  fi
}

_dk_warn_ssh_exposure() {
  local ssh_enabled ssh_bind ssh_password
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  ssh_password="${CAC_SSH_PASSWORD:-$(_dk_read_env CAC_SSH_PASSWORD)}"

  if [[ "$ssh_enabled" != "0" ]] && ! _dk_is_localhost_bind "$ssh_bind" && [[ "$ssh_password" == "cherny" ]]; then
    _warn "SSH is LAN-reachable with the legacy default password."
    _warn "Change CAC_SSH_PASSWORD or restrict SSH with: CAC_HOST_SSH_BIND=127.0.0.1"
  fi
}
