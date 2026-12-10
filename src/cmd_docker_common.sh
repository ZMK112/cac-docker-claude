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

_dk_validate_data_dir_path() {
  local path="$1" allow_env="${2:-CAC_ALLOW_UNSAFE_DATA_DIR}" docker_dir=""
  if [[ "${!allow_env:-0}" == "1" ]]; then
    return 0
  fi
  docker_dir="$(_docker_dir)"
  python3 - "$path" "${HOME:-}" "$docker_dir" <<'PY'
import os, sys

raw_path, home_env, docker_dir_raw = sys.argv[1:4]
target = os.path.realpath(raw_path)
home = os.path.realpath(home_env) if home_env else ""
docker_dir = os.path.realpath(docker_dir_raw) if docker_dir_raw else ""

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

secrets_dir = ""
lib_dir = ""
if docker_dir:
    blocked[docker_dir] = f"Docker config root ({docker_dir})"
    secrets_dir = os.path.realpath(os.path.join(docker_dir, ".secrets"))
    lib_dir = os.path.realpath(os.path.join(docker_dir, "lib"))
    blocked[secrets_dir] = "Docker secrets directory (.secrets)"
    blocked[lib_dir] = "Docker runtime library directory (docker/lib)"

sensitive_home_subs = (".ssh", ".aws", ".gnupg", ".kube", ".docker")
if home:
    blocked[home] = f"host home directory ({home})"
    for sub in sensitive_home_subs:
        sub_abs = os.path.realpath(os.path.join(home, sub))
        blocked[sub_abs] = f"host sensitive directory (~/{sub})"
    cac_root = os.path.realpath(os.path.join(home, ".cac"))
    blocked[cac_root] = "host ~/.cac root directory"
    for cac_sub in ("bin", "source"):
        sub_abs = os.path.realpath(os.path.join(cac_root, cac_sub))
        blocked[sub_abs] = f"host ~/.cac/{cac_sub} directory"

if target in blocked:
    print(blocked[target])
    raise SystemExit(1)

for sys_dir in ("/etc", "/proc", "/sys", "/dev"):
    for prefix in {sys_dir, os.path.realpath(sys_dir)}:
        if target.startswith(prefix.rstrip("/") + "/"):
            print(f"path under {sys_dir}")
            raise SystemExit(1)

is_docker_data_subdir = False
if docker_dir:
    if secrets_dir and target.startswith(secrets_dir.rstrip("/") + "/"):
        print("path inside Docker .secrets directory")
        raise SystemExit(1)
    if lib_dir and target.startswith(lib_dir.rstrip("/") + "/"):
        print("path inside Docker runtime library directory (docker/lib)")
        raise SystemExit(1)
    if target.startswith(docker_dir.rstrip("/") + "/"):
        is_docker_data_subdir = True

if home:
    for sub in sensitive_home_subs:
        sub_abs = os.path.realpath(os.path.join(home, sub))
        if target.startswith(sub_abs.rstrip("/") + "/"):
            print(f"path inside sensitive directory (~/{sub})")
            raise SystemExit(1)
    cac_root = os.path.realpath(os.path.join(home, ".cac"))
    bin_abs = os.path.realpath(os.path.join(cac_root, "bin"))
    if target.startswith(bin_abs.rstrip("/") + "/"):
        print("path inside ~/.cac/bin")
        raise SystemExit(1)
    src_abs = os.path.realpath(os.path.join(cac_root, "source"))
    if not is_docker_data_subdir and target.startswith(src_abs.rstrip("/") + "/"):
        print("path inside ~/.cac/source")
        raise SystemExit(1)
PY
}

_dk_assert_safe_data_dir_path() {
  local path="$1" reason=""
  if reason="$(_dk_validate_data_dir_path "$path" CAC_ALLOW_UNSAFE_DATA_DIR)"; then
    return 0
  fi
  _err "Refusing to use ${reason} as CAC_DATA: ${path}"
  _info "Use a dedicated data subdirectory (such as ./data) or override with CAC_ALLOW_UNSAFE_DATA_DIR=1"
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
  local state_file compose_file lines host_path target_path _mode norm_target
  state_file="$(_dk_mounts_state_file)"
  compose_file="$(_dk_mounts_compose_file)"
  if [[ ! -f "$state_file" ]]; then
    rm -f "$compose_file" 2>/dev/null || true
    return 0
  fi

  lines="$(_dk_mounts_list_tsv)" || return 1
  if [[ -n "$lines" ]]; then
    while IFS=$'\t' read -r host_path target_path _mode; do
      [[ -n "$host_path" || -n "$target_path" ]] || continue
      if [[ -z "$host_path" || "$host_path" != /* ]]; then
        _err "Invalid persisted mount source in ${state_file}: ${host_path:-<empty>}"
        return 1
      fi
      _dk_assert_safe_host_mount_path "$host_path" "persisted extra mount" CAC_ALLOW_UNSAFE_MOUNT || return 1
      norm_target="$(_dk_mount_target_normalize "$target_path" 2>/dev/null)" || {
        _err "Invalid persisted mount target in ${state_file}: ${target_path}"
        return 1
      }
      if [[ "$norm_target" != "$target_path" ]] || _dk_mount_target_reserved "$norm_target"; then
        _err "Refusing reserved or non-canonical persisted mount target in ${state_file}: ${target_path}"
        return 1
      fi
    done <<< "$lines"
  fi

  python3 - "$state_file" "$compose_file" <<'PY'
import json, os, posixpath, sys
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

seen_targets = set()
validated = []
for item in items:
    if not isinstance(item, dict):
        raise SystemExit("mounts.json entries must be objects")
    raw_src = str(item.get("host_path") or "").strip()
    raw_dst = str(item.get("container_path") or "").strip()
    if not raw_src.startswith("/") or not raw_dst.startswith("/"):
        raise SystemExit("mounts.json paths must be absolute")
    dst = posixpath.normpath(raw_dst)
    if dst in seen_targets:
        raise SystemExit(f"duplicate mount target in mounts.json: {dst}")
    seen_targets.add(dst)
    validated.append({"host_path": raw_src, "container_path": dst})

with open(compose_path, "w", encoding="utf-8") as fh:
    fh.write("# Generated by `cac docker mount`; do not edit by hand.\n")
    fh.write("services:\n")
    fh.write("  cac:\n")
    fh.write("    volumes:\n")
    for item in sorted(validated, key=lambda x: x["container_path"]):
        src_escaped = item["host_path"].replace("$", "$$")
        dst_escaped = item["container_path"].replace("$", "$$")
        fh.write("      - type: bind\n")
        fh.write(f"        source: {json.dumps(src_escaped)}\n")
        fh.write(f"        target: {json.dumps(dst_escaped)}\n")
        fh.write("        read_only: false\n")
PY
}

_dk_secrets_dir() {
  local docker_dir
  docker_dir="$(_docker_dir)"
  [[ -n "$docker_dir" ]] || return 1
  if [[ -n "${CAC_DOCKER_SECRETS_DIR:-}" ]]; then
    if [[ "$CAC_DOCKER_SECRETS_DIR" == /* ]]; then
      printf '%s\n' "$CAC_DOCKER_SECRETS_DIR"
    else
      printf '%s/%s\n' "$docker_dir" "${CAC_DOCKER_SECRETS_DIR#./}"
    fi
  else
    printf '%s/.secrets\n' "$docker_dir"
  fi
}

_dk_sync_secret_files() {
  local secrets_dir="" env_file="" proxy_val="" b64_val="" ssh_pw="" root_pw="" root_hash=""
  secrets_dir="$(_dk_secrets_dir)" || return 0
  env_file="${_dk_env_file:-}"

  if [[ -n "${PROXY_URI+x}" ]]; then
    proxy_val="$PROXY_URI"
  elif [[ -n "$env_file" && -f "$env_file" ]] && declare -F _dk_read_env >/dev/null 2>&1; then
    proxy_val="$(_dk_read_env PROXY_URI 2>/dev/null || true)"
  fi
  if [[ -n "${CAC_SINGBOX_CONFIG_B64+x}" ]]; then
    b64_val="$CAC_SINGBOX_CONFIG_B64"
  elif [[ -n "$env_file" && -f "$env_file" ]] && declare -F _dk_read_env >/dev/null 2>&1; then
    b64_val="$(_dk_read_env CAC_SINGBOX_CONFIG_B64 2>/dev/null || true)"
  fi
  if [[ -n "${CAC_SSH_PASSWORD+x}" ]]; then
    ssh_pw="$CAC_SSH_PASSWORD"
  elif [[ -n "$env_file" && -f "$env_file" ]] && declare -F _dk_read_env >/dev/null 2>&1; then
    ssh_pw="$(_dk_read_env CAC_SSH_PASSWORD 2>/dev/null || true)"
  fi
  if [[ -n "${CAC_ROOT_PASSWORD+x}" ]]; then
    root_pw="$CAC_ROOT_PASSWORD"
  elif [[ -n "$env_file" && -f "$env_file" ]] && declare -F _dk_read_env >/dev/null 2>&1; then
    root_pw="$(_dk_read_env CAC_ROOT_PASSWORD 2>/dev/null || true)"
  fi
  if [[ -n "${CAC_ROOT_PASSWORD_HASH+x}" ]]; then
    root_hash="$CAC_ROOT_PASSWORD_HASH"
  elif [[ -n "$env_file" && -f "$env_file" ]] && declare -F _dk_read_env >/dev/null 2>&1; then
    root_hash="$(_dk_read_env CAC_ROOT_PASSWORD_HASH 2>/dev/null || true)"
  fi

  python3 - "$secrets_dir" "$proxy_val" "$b64_val" "$ssh_pw" "$root_pw" "$root_hash" <<'PY'
import os, shutil, sys, tempfile

secrets_dir, proxy_val, b64_val, ssh_pw, root_pw, root_hash = sys.argv[1:7]

if os.path.islink(secrets_dir):
    os.unlink(secrets_dir)
os.makedirs(secrets_dir, mode=0o700, exist_ok=True)
os.chmod(secrets_dir, 0o700)

def encode_val(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("$", "\\$")
        .replace("\r", "\\r")
        .replace("\n", "\\n")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'

def write_secret_env(filename: str, pairs: list[tuple[str, str]]) -> None:
    target = os.path.join(secrets_dir, filename)
    if os.path.isdir(target) and not os.path.islink(target):
        shutil.rmtree(target)
    elif os.path.islink(target):
        os.unlink(target)
    fd, tmp_path = tempfile.mkstemp(prefix=f".{filename}.", dir=secrets_dir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            for k, v in pairs:
                if v:
                    fh.write(f"{k}={encode_val(v)}\n")
        os.replace(tmp_path, target)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

write_secret_env("net.env", [("PROXY_URI", proxy_val), ("CAC_SINGBOX_CONFIG_B64", b64_val)])
write_secret_env(
    "cac.env",
    [
        ("CAC_SSH_PASSWORD", ssh_pw),
        ("CAC_ROOT_PASSWORD", root_pw),
        ("CAC_ROOT_PASSWORD_HASH", root_hash),
    ],
)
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

# shellcheck disable=SC2120  # logical display path preserving ~/.cac/docker symlink prefix
_dk_data_dir_display() {
  local raw="${1:-$(_dk_data_dir_raw)}" docker_dir
  docker_dir="$(_docker_dir)"
  python3 - "$docker_dir" "$raw" <<'PY'
import os, sys
base, raw = sys.argv[1:3]
print(os.path.normpath(raw if os.path.isabs(raw) else os.path.join(base, raw)))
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
  local proxy="${1:-}" masked=""
  [[ -n "$proxy" ]] || return 0
  if [[ "$proxy" == *"://"* ]]; then
    masked="$proxy"
    if [[ "$masked" == *"://"*"@"* ]]; then
      masked="$(printf '%s\n' "$masked" | sed 's|://[^@]*@|://***@|')"
    fi
    masked="$(printf '%s\n' "$masked" | sed -E 's/([?&](obfs-password|obfs_password|obfsParam|auth|password)=)[^&#]*/\1***/g')"
    printf '%s\n' "$masked"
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
