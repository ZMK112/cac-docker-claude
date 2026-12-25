# ── cac docker — common defs and helper functions ───────────────────

_info()  { printf '\033[36m▸\033[0m %b\n' "$*"; }
_ok()    { printf '\033[32m✓\033[0m %b\n' "$*"; }
_warn()  { printf '\033[33m!\033[0m %b\n' "$*"; }
_err()   { printf '\033[31m✗\033[0m %b\n' "$*" >&2; }

_dk_script_dir_cache=""
_dk_docker_dir_cache_key=""
_dk_docker_dir_cache_val=""

_dk_script_dir_into() {
  local _out_var="$1"
  if [[ -n "$_dk_script_dir_cache" && -d "$_dk_script_dir_cache" ]]; then
    printf -v "$_out_var" '%s' "$_dk_script_dir_cache"
    return 0
  fi
  local ref target resolved=""
  ref="${BASH_SOURCE[0]:-$0}"
  [[ "$ref" == /* ]] || ref="$(pwd)/$ref"
  while [[ -L "$ref" ]]; do
    target="$(readlink "$ref")" || break
    [[ "$target" == /* ]] || target="$(cd "$(dirname "$ref")" && pwd -P)/$target"
    ref="$target"
  done
  resolved="$(cd "$(dirname "$ref")" && pwd -P)"
  _dk_script_dir_cache="$resolved"
  printf -v "$_out_var" '%s' "$resolved"
}

_dk_script_dir() {
  local _dir=""
  _dk_script_dir_into _dir
  printf '%s\n' "$_dir"
}

_docker_dir_into() {
  local _out_var="$1"
  local cache_key="${CAC_DOCKER_DIR:-}|${CAC_ROOT:-}|${HOME:-}" resolved=""
  printf -v "$_out_var" '%s' ""
  if [[ -n "$_dk_docker_dir_cache_val" && "$cache_key" == "$_dk_docker_dir_cache_key" && -f "${_dk_docker_dir_cache_val}/docker-compose.yml" ]]; then
    printf -v "$_out_var" '%s' "$_dk_docker_dir_cache_val"
    return 0
  fi
  if [[ -n "${CAC_DOCKER_DIR:-}" && -d "$CAC_DOCKER_DIR" && -f "$CAC_DOCKER_DIR/docker-compose.yml" ]]; then
    resolved="$(cd "$CAC_DOCKER_DIR" && pwd -P)"
    _dk_docker_dir_cache_key="$cache_key"
    _dk_docker_dir_cache_val="$resolved"
    printf -v "$_out_var" '%s' "$resolved"
    return 0
  fi

  local script_dir=""
  script_dir="$(_dk_script_dir)"

  local -a candidates=()
  [[ -n "${CAC_ROOT:-}" ]] && candidates+=("${CAC_ROOT}/docker")
  candidates+=("$script_dir/docker")
  if [[ "${script_dir##*/}" == "src" ]]; then
    candidates+=("$script_dir/../docker")
  fi
  candidates+=("$HOME/.cac/docker")

  local d
  for d in "${candidates[@]}"; do
    if [[ -d "$d" && -f "$d/docker-compose.yml" ]]; then
      resolved="$(cd "$d" && pwd -P)"
      _dk_docker_dir_cache_key="$cache_key"
      _dk_docker_dir_cache_val="$resolved"
      printf -v "$_out_var" '%s' "$resolved"
      return 0
    fi
  done
}

_docker_dir() {
  local _dir=""
  _docker_dir_into _dir
  printf '%s\n' "$_dir"
}

# shellcheck disable=SC2034  # shared across sourced cmd_docker_*.sh modules
_dk_env_file=""
# shellcheck disable=SC2034
_dk_compose_base=()
# shellcheck disable=SC2034
_dk_preserved_compose_project=""
# shellcheck disable=SC2034
_dk_pinned_compose_project=""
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
# Obsolete .env keys from legacy v0.1.x macvlan / multi-sidecar / proxy-bridge deployments.
# shellcheck disable=SC2034
_DK_LEGACY_ENV_KEYS=(
  DEPLOY_MODE HOST_INTERFACE MACVLAN_SUBNET MACVLAN_GATEWAY MACVLAN_IP SHIM_IP
  CAC_DOCKER_PROXY_NAME CAC_DOCKER_PROXY_IP CAC_DOCKER_CLIENT_IP CAC_DOCKER_CONTROL_SUBNET
  CAC_CONTAINER_DOCKER_HOST CAC_CHILD_CONTAINER_NETWORK_MODE
  CAC_CHILD_CONTAINER_PROXY_URL CAC_CHILD_CONTAINER_ALL_PROXY_URL CAC_CHILD_CONTAINER_HTTP_PROXY_URL
  CAC_CHILD_CONTAINER_NO_PROXY CAC_CHILD_CONTAINER_ADD_HOST_GATEWAY
  CAC_CHILD_PROXY_BRIDGE_NAME CAC_CHILD_PROXY_BRIDGE_IP CAC_CHILD_PROXY_BRIDGE_BIND
  CAC_CHILD_PROXY_BRIDGE_PORT CAC_CHILD_PROXY_BRIDGE_USER CAC_CHILD_PROXY_BRIDGE_PASSWORD
  CAC_PROXY_BRIDGE_CONFIG_B64 DOCKER_HOST CAC_WORKSPACE_HOST
  CAC_DIND_CLIENT_IMAGE CAC_CPP_DIND_CLIENT_IMAGE
)

_dk_host_port_available_impl() {
  local bind_addr="$1" port="$2"
  python3 - "$bind_addr" "$port" <<'PY'
import ipaddress, socket, sys
host = sys.argv[1] or "0.0.0.0"
port = int(sys.argv[2])
probes = [host]
if host in ("0.0.0.0", ""):
    probes.append("127.0.0.1")
for probe_host in probes:
    fam = socket.AF_INET
    try:
        if probe_host != "localhost" and ipaddress.ip_address(probe_host).version == 6:
            fam = socket.AF_INET6
    except ValueError:
        pass
    s = socket.socket(fam, socket.SOCK_STREAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((probe_host, port))
    except OSError:
        print("0")
        raise SystemExit(0)
    finally:
        s.close()
print("1")
PY
}

_dk_host_port_available() {
  _dk_host_port_available_impl "$1" "$2"
}

_dk_next_free_host_port() {
  local bind_addr="$1" start_port="$2"
  local limit=$((start_port + 100)) found="" candidate=""
  (( limit > 65535 )) && limit=65535
  # Respect test overrides of _dk_host_port_available; otherwise scan in a single Python process.
  if [[ "$(declare -f _dk_host_port_available 2>/dev/null || true)" != *"_dk_host_port_available_impl"* ]]; then
    candidate="$start_port"
    while (( candidate <= limit )); do
      if [[ "$(_dk_host_port_available "$bind_addr" "$candidate")" == "1" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
      candidate=$((candidate + 1))
    done
    return 1
  fi
  found="$(python3 - "$bind_addr" "$start_port" "$limit" <<'PY' 2>/dev/null || true
import ipaddress, socket, sys

host = sys.argv[1] or "0.0.0.0"
start_port = int(sys.argv[2])
limit = int(sys.argv[3])
probes = [host]
if host in ("0.0.0.0", ""):
    probes.append("127.0.0.1")

probe_fams = []
for probe_host in probes:
    fam = socket.AF_INET
    try:
        if probe_host != "localhost" and ipaddress.ip_address(probe_host).version == 6:
            fam = socket.AF_INET6
    except ValueError:
        pass
    probe_fams.append((probe_host, fam))

for port in range(start_port, limit + 1):
    ok = True
    for probe_host, fam in probe_fams:
        s = socket.socket(fam, socket.SOCK_STREAM)
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind((probe_host, port))
        except OSError:
            ok = False
            break
        finally:
            s.close()
    if ok:
        print(port)
        raise SystemExit(0)
raise SystemExit(1)
PY
)"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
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
    _dk_write_env CAC_SSH_PASSWORD "$ssh_password" || return 1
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

_dk_validate_host_path() {
  local mode="$1" path="$2" allow_env="$3" docker_dir="${4:-}"
  if [[ "${!allow_env:-0}" == "1" ]]; then
    return 0
  fi
  python3 - "$mode" "$path" "${HOME:-}" "$docker_dir" <<'PY'
import os, sys

mode, raw_path, home_env, docker_dir_raw = sys.argv[1:5]
if any(ch in raw_path for ch in ("\x00", "\n", "\r", "\t")):
    print("path containing control characters")
    raise SystemExit(1)

target = os.path.realpath(raw_path)
home = os.path.realpath(home_env) if home_env else ""
docker_dir = os.path.realpath(docker_dir_raw) if docker_dir_raw else ""

case_fold = sys.platform == "darwin" or os.environ.get("CAC_TEST_CASE_INSENSITIVE_FS") == "1"
def norm_cmp(p: str) -> str:
    return p.lower() if case_fold else p

target_cmp = norm_cmp(target)

blocked = {}
for base, desc in (
    ("/", "host filesystem root '/'"),
    ("/Users", "host /Users directory"),
    ("/home", "host /home directory"),
    ("/root", "host /root directory"),
    ("/etc", "host /etc"),
    ("/proc", "host /proc"),
    ("/sys", "host /sys"),
    ("/dev", "host /dev"),
    ("/run", "host /run"),
    ("/var", "host /var"),
    ("/var/run", "host /var/run"),
    ("/var/lib/docker", "host /var/lib/docker"),
):
    blocked[norm_cmp(base)] = desc
    blocked[norm_cmp(os.path.realpath(base))] = desc

secrets_dir = ""
lib_dir = ""
if mode in ("data", "secrets") and docker_dir:
    blocked[norm_cmp(docker_dir)] = f"Docker config root ({docker_dir})"
    lib_dir = os.path.realpath(os.path.join(docker_dir, "lib"))
    blocked[norm_cmp(lib_dir)] = "Docker runtime library directory (docker/lib)"
    if mode == "data":
        secrets_dir = os.path.realpath(os.path.join(docker_dir, ".secrets"))
        blocked[norm_cmp(secrets_dir)] = "Docker secrets directory (.secrets)"
    elif mode == "secrets":
        default_data_dir = os.path.realpath(os.path.join(docker_dir, "data"))
        blocked[norm_cmp(default_data_dir)] = "Docker persistent data directory (docker/data)"
        ws_env = os.environ.get("CAC_WORKSPACE_HOST", "").strip()
        if ws_env:
            ws_abs = os.path.realpath(ws_env)
            blocked[norm_cmp(ws_abs)] = f"active workspace root ({ws_abs})"
        data_env = os.environ.get("CAC_DATA", "").strip()
        if data_env:
            data_abs = os.path.realpath(data_env if os.path.isabs(data_env) else os.path.join(docker_dir, data_env))
            blocked[norm_cmp(data_abs)] = f"CAC_DATA directory ({data_abs})"

sensitive_home_subs = (".ssh", ".aws", ".gnupg", ".kube", ".docker") if mode in ("data", "secrets") else (".ssh", ".aws", ".gnupg", ".kube", ".docker", ".cac")
if home:
    blocked[norm_cmp(home)] = f"host home directory ({home})"
    for sub in sensitive_home_subs:
        sub_abs = os.path.realpath(os.path.join(home, sub))
        blocked[norm_cmp(sub_abs)] = f"host sensitive directory (~/{sub})"
    if mode in ("data", "secrets"):
        cac_root = os.path.realpath(os.path.join(home, ".cac"))
        blocked[norm_cmp(cac_root)] = "host ~/.cac root directory"
        for cac_sub in ("bin", "source"):
            sub_abs = os.path.realpath(os.path.join(cac_root, cac_sub))
            blocked[norm_cmp(sub_abs)] = f"host ~/.cac/{cac_sub} directory"

if target_cmp in blocked:
    print(blocked[target_cmp])
    raise SystemExit(1)

if mode == "secrets" and os.path.isdir(target) and os.path.lexists(os.path.join(target, ".git")):
    print("Git repository root directory")
    raise SystemExit(1)

for sys_dir in ("/root", "/etc", "/proc", "/sys", "/dev", "/run", "/var/run", "/var/lib/docker"):
    for prefix in {sys_dir, os.path.realpath(sys_dir)}:
        if target_cmp.startswith(norm_cmp(prefix).rstrip("/") + "/"):
            print(f"path under {sys_dir}")
            raise SystemExit(1)

is_docker_data_subdir = False
if mode in ("data", "secrets") and docker_dir:
    if mode == "data" and secrets_dir and target_cmp.startswith(norm_cmp(secrets_dir).rstrip("/") + "/"):
        print("path inside Docker .secrets directory")
        raise SystemExit(1)
    if lib_dir and target_cmp.startswith(norm_cmp(lib_dir).rstrip("/") + "/"):
        print("path inside Docker runtime library directory (docker/lib)")
        raise SystemExit(1)
    if target_cmp.startswith(norm_cmp(docker_dir).rstrip("/") + "/"):
        is_docker_data_subdir = True

if home:
    for sub in sensitive_home_subs:
        sub_abs = os.path.realpath(os.path.join(home, sub))
        if target_cmp.startswith(norm_cmp(sub_abs).rstrip("/") + "/"):
            print(f"path inside sensitive directory (~/{sub})")
            raise SystemExit(1)
    if mode in ("data", "secrets"):
        cac_root = os.path.realpath(os.path.join(home, ".cac"))
        bin_abs = os.path.realpath(os.path.join(cac_root, "bin"))
        if target_cmp.startswith(norm_cmp(bin_abs).rstrip("/") + "/"):
            print("path inside ~/.cac/bin")
            raise SystemExit(1)
        src_abs = os.path.realpath(os.path.join(cac_root, "source"))
        if not is_docker_data_subdir and target_cmp.startswith(norm_cmp(src_abs).rstrip("/") + "/"):
            print("path inside ~/.cac/source")
            raise SystemExit(1)
PY
}

_dk_validate_host_mount_path() {
  local path="$1" allow_env="${2:-CAC_ALLOW_UNSAFE_WORKSPACE}"
  _dk_validate_host_path mount "$path" "$allow_env"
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
  docker_dir="$(_docker_dir)"
  _dk_validate_host_path data "$path" "$allow_env" "$docker_dir"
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

_dk_validate_secrets_dir_path() {
  local path="$1" allow_env="${2:-CAC_ALLOW_UNSAFE_SECRETS_DIR}" docker_dir=""
  docker_dir="$(_docker_dir)"
  _dk_validate_host_path secrets "$path" "$allow_env" "$docker_dir"
}

_dk_assert_safe_secrets_dir_path() {
  local path="$1" reason=""
  if reason="$(_dk_validate_secrets_dir_path "$path" CAC_ALLOW_UNSAFE_SECRETS_DIR)"; then
    return 0
  fi
  _err "Refusing to use ${reason} as CAC_DOCKER_SECRETS_DIR: ${path}"
  _info "Use a dedicated secrets directory (such as ./.secrets) instead."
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
if not raw or not raw.startswith("/") or raw.startswith("//"):
    raise SystemExit(1)
norm = posixpath.normpath(raw)
if norm.startswith("//"):
    raise SystemExit(1)
print(norm)
PY
}

_dk_mount_target_reserved() {
  case "$1" in
    /|/root|/root/*|/home|/home/*|/workspace|/workspace/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*|/etc|/etc/*|/usr|/usr/*|/var|/var/*|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/lib64|/lib64/*|/boot|/boot/*|/opt|/opt/*|/tmp|/tmp/*|/ms-playwright|/ms-playwright/*)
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
  [[ -f "$state_file" ]] || return 0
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
  [[ -f "$state_file" ]] || return 0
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
import json, os, sys, tempfile
path, host_path, target_path = sys.argv[1:4]
for val in (host_path, target_path):
    if any(ch in val for ch in ("\x00", "\n", "\r", "\t")):
        raise SystemExit("mount path cannot contain control characters")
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
fd, tmp_path = tempfile.mkstemp(prefix=".mounts.json.", dir=os.path.dirname(os.path.abspath(path)))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp_path, path)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
PY
}

_dk_mounts_remove() {
  local target_path="$1" state_file
  state_file="$(_dk_mounts_state_file)"
  python3 - "$state_file" "$target_path" <<'PY'
import json, os, sys, tempfile
path, target_path = sys.argv[1:3]
if not os.path.exists(path):
    raise SystemExit(1)
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)
new_data = [item for item in data if item.get("container_path") != target_path]
if len(new_data) == len(data):
    raise SystemExit(1)
if new_data:
    fd, tmp_path = tempfile.mkstemp(prefix=".mounts.json.", dir=os.path.dirname(os.path.abspath(path)))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(sorted(new_data, key=lambda x: x["container_path"]), fh, indent=2)
            fh.write("\n")
        os.replace(tmp_path, path)
    finally:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
else:
    os.remove(path)
PY
}

_dk_docker_lib_root() {
  local candidate="" docker_dir="" script_dir=""
  docker_dir="$(_docker_dir 2>/dev/null || true)"
  script_dir="$(_dk_script_dir 2>/dev/null || true)"
  for candidate in \
    "${docker_dir:-}" \
    "${CAC_ROOT:+${CAC_ROOT}/docker}" \
    "${script_dir:+${script_dir}/../docker}"
  do
    if [[ -n "$candidate" && -f "${candidate}/lib/singbox.py" && -f "${candidate}/lib/dns_probe.py" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

_dk_validate_dns_server() {
  local tag="$1" server="$2" detour="${3:-}" lib_root=""
  lib_root="$(_dk_docker_lib_root 2>/dev/null || true)"
  if [[ -z "$lib_root" ]]; then
    _err "Cannot find Docker DNS validator library (docker/lib/dns_probe.py)"
    return 1
  fi
  PYTHONPATH="$lib_root" python3 -m lib.dns_probe validate-dns --tag "$tag" --detour "$detour" -- "$server"
}

_dk_is_local_smart_proxy_uri() {
  local proxy_uri="${1:-}" lib_root=""
  [[ -n "$proxy_uri" ]] || return 1
  lib_root="$(_dk_docker_lib_root 2>/dev/null || true)"
  [[ -n "$lib_root" ]] || return 1
  PROXY_URI="$proxy_uri" PYTHONPATH="$lib_root" python3 -m lib.dns_probe is-local-proxy >/dev/null 2>&1
}

_dk_probe_direct_dns_fakeip_tsv() {
  local direct_dns="${1:-127.0.0.11}" lib_root="" probe_json="" net_state=""
  [[ "${CAC_SKIP_FAKEIP_PROBE:-0}" == "1" ]] && return 1
  lib_root="$(_dk_docker_lib_root 2>/dev/null || true)"
  if declare -F _dk_compose >/dev/null 2>&1; then
    net_state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_net_service" 2>/dev/null | head -n1 || true)"
  fi
  if [[ "$net_state" == "running" ]]; then
    probe_json="$(_dk_compose exec -T "$_dk_net_service" \
      python3 -m ccimage.dns_probe check-fakeip --direct-dns "$direct_dns" --bootstrap-dns 127.0.0.11 --timeout 0.5 2>/dev/null || true)"
  fi
  if [[ -z "$probe_json" && -n "$lib_root" ]]; then
    probe_json="$(PYTHONPATH="$lib_root" python3 -m lib.dns_probe check-fakeip --direct-dns "$direct_dns" --host-resolver --timeout 0.5 2>/dev/null || true)"
  fi
  [[ -n "$probe_json" ]] || return 1
  python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    raise SystemExit(1)
if not isinstance(d, dict):
    raise SystemExit(1)
fake = "1" if d.get("fakeip") else "0"
bs_fake = "1" if d.get("bootstrap_fakeip") else "0"
reason = str(d.get("reason") or "").replace("\t", " ").replace("\n", " ")
print(f"{fake}\t{bs_fake}\t{reason}")
' <<<"$probe_json" 2>/dev/null
}

_dk_mounts_tool() {
  local candidate="" docker_dir="" script_dir=""
  docker_dir="$(_docker_dir 2>/dev/null || true)"
  script_dir="$(_dk_script_dir 2>/dev/null || true)"
  for candidate in \
    "${docker_dir:+${docker_dir}/lib/mounts.py}" \
    "${CAC_ROOT:+${CAC_ROOT}/docker/lib/mounts.py}" \
    "${script_dir:+${script_dir}/../docker/lib/mounts.py}"
  do
    if [[ -n "$candidate" && -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  _err "Cannot find Docker mounts helper: ${docker_dir:-docker}/lib/mounts.py"
  return 1
}

_dk_mounts_refresh_compose() {
  local state_file compose_file tool=""
  local -a args=()
  state_file="$(_dk_mounts_state_file)"
  compose_file="$(_dk_mounts_compose_file)"
  if [[ ! -f "$state_file" ]]; then
    rm -f "$compose_file" 2>/dev/null || true
    return 0
  fi
  tool="$(_dk_mounts_tool)" || return 1
  args=(sync "$state_file" "$compose_file" --home "${HOME:-}")
  [[ "${CAC_ALLOW_UNSAFE_MOUNT:-0}" == "1" ]] && args+=(--allow-unsafe)
  python3 "$tool" "${args[@]}"
}

_dk_secrets_dir() {
  local docker_dir raw=""
  docker_dir="$(_docker_dir)"
  [[ -n "$docker_dir" ]] || return 1
  raw="${CAC_DOCKER_SECRETS_DIR:-}"
  if [[ -z "$raw" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]] && declare -F _dk_read_env >/dev/null 2>&1; then
    raw="$(_dk_read_env CAC_DOCKER_SECRETS_DIR 2>/dev/null || true)"
  fi
  if [[ -n "$raw" ]]; then
    if [[ "$raw" == /* ]]; then
      printf '%s\n' "$raw"
    else
      printf '%s/%s\n' "$docker_dir" "${raw#./}"
    fi
  else
    printf '%s/.secrets\n' "$docker_dir"
  fi
}

_dk_sync_secret_files() {
  local secrets_dir="" env_file="" docker_dir=""
  secrets_dir="$(_dk_secrets_dir)" || return 0
  docker_dir="$(_docker_dir)"
  env_file="${_dk_env_file:-}"
  _dk_assert_safe_secrets_dir_path "$secrets_dir" || return 1

  # Read secret values directly from .env / environment inside Python (never via argv,
  # preventing /proc/<pid>/cmdline exposure and Linux 128 KiB MAX_ARG_STRLEN E2BIG).
  # Skip os.replace when content and 0600 permissions already match to preserve single-file bind mount inodes.
  python3 - "$secrets_dir" "$env_file" "$docker_dir" <<'PY'
import os, stat, sys, tempfile
from pathlib import Path

secrets_dir, env_file, docker_dir = sys.argv[1:4]
env_data = {}
if env_file and os.path.isfile(env_file):
    if docker_dir and docker_dir not in sys.path:
        sys.path.insert(0, docker_dir)
    try:
        from lib.dotenv import parse
        env_data = dict(parse(Path(env_file)))
    except Exception as exc:
        print(f"error: failed to parse Docker env file {env_file}: {exc}", file=sys.stderr)
        raise SystemExit(1)

def resolve_secret(key: str) -> str:
    if key in os.environ:
        return os.environ[key]
    return env_data.get(key, "")

# Never unlink a symlink or mutate permissions on an unowned non-empty host directory.
if os.path.islink(secrets_dir):
    print(f"error: refusing to use symlink as CAC_DOCKER_SECRETS_DIR: {secrets_dir}", file=sys.stderr)
    raise SystemExit(1)
if os.path.lexists(secrets_dir) and not os.path.isdir(secrets_dir):
    print(f"error: CAC_DOCKER_SECRETS_DIR exists and is not a directory: {secrets_dir}", file=sys.stderr)
    raise SystemExit(1)

default_secrets_real = os.path.realpath(os.path.join(docker_dir, ".secrets")) if docker_dir else ""
marker_name = ".cac-secrets-dir"
allowed_existing = {"net.env", "cac.env", marker_name}
if os.path.isdir(secrets_dir):
    secrets_real = os.path.realpath(secrets_dir)
    is_default = bool(default_secrets_real and secrets_real == default_secrets_real)
    marker_path = os.path.join(secrets_dir, marker_name)
    if not is_default and not (os.path.isfile(marker_path) and not os.path.islink(marker_path)):
        try:
            entries = os.listdir(secrets_dir)
        except OSError as exc:
            print(f"error: cannot inspect CAC_DOCKER_SECRETS_DIR ({secrets_dir}): {exc}", file=sys.stderr)
            raise SystemExit(1)
        unexpected = [
            e for e in entries
            if e not in allowed_existing and not (e.startswith((".net.env.", ".cac.env.")) and not os.path.isdir(os.path.join(secrets_dir, e)))
        ]
        if unexpected:
            sample = ", ".join(sorted(unexpected)[:5])
            print(
                f"error: refusing to adopt non-empty directory as CAC_DOCKER_SECRETS_DIR ({secrets_dir}); "
                f"unexpected entries present: {sample}",
                file=sys.stderr,
            )
            raise SystemExit(1)
else:
    os.makedirs(secrets_dir, mode=0o700, exist_ok=True)

os.chmod(secrets_dir, 0o700)

marker_path = os.path.join(secrets_dir, marker_name)
if os.path.islink(marker_path) or os.path.isdir(marker_path):
    print(f"error: unsafe ownership marker in CAC_DOCKER_SECRETS_DIR: {marker_path}", file=sys.stderr)
    raise SystemExit(1)
if not os.path.exists(marker_path):
    fd_m, tmp_m = tempfile.mkstemp(prefix=".cac-secrets-dir.", dir=secrets_dir)
    try:
        os.fchmod(fd_m, 0o600)
        with os.fdopen(fd_m, "w", encoding="utf-8") as fh:
            fh.write("cac-docker-claude secrets directory\n")
        os.replace(tmp_m, marker_path)
    except Exception:
        try:
            os.unlink(tmp_m)
        except OSError:
            pass
        raise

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

def write_secret_env(filename: str, keys: tuple[str, ...]) -> None:
    target = os.path.join(secrets_dir, filename)
    content = "".join(f"{k}={encode_val(v)}\n" for k in keys if (v := resolve_secret(k)))
    if os.path.islink(target):
        print(f"error: refusing to overwrite symlink in secrets directory: {target}", file=sys.stderr)
        raise SystemExit(1)
    if os.path.isdir(target):
        print(f"error: refusing to remove directory in secrets directory: {target}", file=sys.stderr)
        raise SystemExit(1)
    if os.path.isfile(target):
        try:
            st = os.stat(target)
            with open(target, "r", encoding="utf-8") as fh:
                if fh.read() == content:
                    if stat.S_IMODE(st.st_mode) != 0o600:
                        os.chmod(target, 0o600)
                    return
        except OSError:
            pass
    fd, tmp_path = tempfile.mkstemp(prefix=f".{filename}.", dir=secrets_dir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
        os.replace(tmp_path, target)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

write_secret_env("net.env", ("PROXY_URI", "CAC_SINGBOX_CONFIG_B64"))
write_secret_env("cac.env", ("CAC_SSH_PASSWORD", "CAC_ROOT_PASSWORD", "CAC_ROOT_PASSWORD_HASH"))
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
  [[ "$1" != *://* ]] || return 1
  printf '%s' "$1" | python3 -c '
import os, sys
path = os.path.realpath(os.path.expanduser(sys.stdin.read()))
if not os.path.isfile(path) or not path.lower().endswith((".yaml", ".yml")):
    raise SystemExit(1)
print(path)
'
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

_dk_host_uid() { id -u; }
_dk_host_gid() { id -g; }

_dk_runtime_uid() {
  local uid host_os host_uid
  uid="${CAC_FAKE_UID:-$(_dk_read_env CAC_FAKE_UID 2>/dev/null || true)}"
  if [[ -n "$uid" ]]; then
    printf '%s\n' "$uid"
    return 0
  fi
  host_os="$(_cac_host_os 2>/dev/null || echo macos)"
  if [[ "$host_os" == "linux" ]]; then
    host_uid="$(_dk_host_uid 2>/dev/null || true)"
    if [[ "$host_uid" =~ ^[0-9]+$ ]] && (( 10#$host_uid >= 1000 && 10#$host_uid < 65534 )); then
      printf '%s\n' "$host_uid"
      return 0
    fi
  fi
  printf '1001\n'
}

_dk_runtime_gid() {
  local gid host_os host_gid
  gid="${CAC_FAKE_GID:-$(_dk_read_env CAC_FAKE_GID 2>/dev/null || true)}"
  if [[ -n "$gid" ]]; then
    printf '%s\n' "$gid"
    return 0
  fi
  host_os="$(_cac_host_os 2>/dev/null || echo macos)"
  if [[ "$host_os" == "linux" ]]; then
    host_gid="$(_dk_host_gid 2>/dev/null || true)"
    if [[ "$host_gid" =~ ^[0-9]+$ ]] && (( 10#$host_gid >= 1000 && 10#$host_gid < 65534 )); then
      printf '%s\n' "$host_gid"
      return 0
    fi
  fi
  printf '1001\n'
}

_dk_claude_state_summary() {
  local data_dir="${1:-$(_dk_data_dir_abs)}" runtime_user="${2:-$(_dk_runtime_user_name)}"
  local user_home="${data_dir}/home/${runtime_user}" config=absent credentials=absent
  if [[ -d "$user_home/.claude" || -f "$user_home/.claude.json" ]]; then
    config=present
  fi
  if [[ -s "$user_home/.claude/.credentials.json" ]]; then
    credentials=present
  fi
  printf 'user config=%s, credentials file=%s, login not checked (run cac docker check)\n' "$config" "$credentials"
}

_dk_gateway_publishes_ssh_port() {
  local want_bind="$1" want_port="$2" net_name="" ssh_cport="" inspect_json=""
  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  ssh_cport="${CAC_SSH_CONTAINER_PORT:-$(_dk_read_env CAC_SSH_CONTAINER_PORT 2>/dev/null || true)}"
  ssh_cport="${ssh_cport:-22}"
  inspect_json="$(_dk_host_docker inspect "$net_name" 2>/dev/null || true)"
  [[ -n "$inspect_json" ]] || return 1
  python3 -c '
import json, sys

want_bind, want_port, ssh_cport = sys.argv[1:4]
raw = sys.stdin.read()

def norm_ip(ip: str) -> str:
    ip = (ip or "").strip()
    if ip in ("localhost", "127.0.0.1"):
        return "127.0.0.1"
    if ip in ("", "0.0.0.0"):
        return "0.0.0.0"
    if ip in ("::", "[::]"):
        return "::"
    return ip

try:
    data = json.loads(raw)
except Exception:
    raise SystemExit(1)

if isinstance(data, list):
    if not data:
        raise SystemExit(1)
    obj = data[0]
elif isinstance(data, dict):
    obj = data
else:
    raise SystemExit(1)

state = obj.get("State") or {}
if not state.get("Running") and state.get("Status") != "running":
    raise SystemExit(1)

ports = (obj.get("NetworkSettings") or {}).get("Ports") or {}
bindings = ports.get(f"{ssh_cport}/tcp") or []
target_bind = norm_ip(want_bind)
target_port = str(want_port).strip()

for entry in bindings:
    if not isinstance(entry, dict):
        continue
    hip = norm_ip(str(entry.get("HostIp", "")))
    hport = str(entry.get("HostPort", "")).strip()
    if hport == target_port and hip == target_bind:
        raise SystemExit(0)

raise SystemExit(1)
' "$want_bind" "$want_port" "$ssh_cport" <<<"$inspect_json"
}

_dk_prepare_host_ports() {
  local ssh_enabled ssh_bind ssh_port next_port
  ssh_enabled="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
  ssh_enabled="${ssh_enabled:-1}"
  [[ "$ssh_enabled" != "0" ]] || return 0
  ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND)}"
  ssh_bind="${ssh_bind:-0.0.0.0}"
  ssh_port="${CAC_HOST_SSH_PORT:-$(_dk_read_env CAC_HOST_SSH_PORT)}"
  ssh_port="${ssh_port:-2222}"

  # Reuse the configured host SSH bind/port when this project's running gateway container
  # already publishes that exact mapping to container port 22/tcp.
  if _dk_gateway_publishes_ssh_port "$ssh_bind" "$ssh_port"; then
    return 0
  fi

  if [[ "$(_dk_host_port_available "$ssh_bind" "$ssh_port")" != "1" ]]; then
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
  local proxy="${1:-}" scheme="" authority="" auth=""
  local endpoint_re='^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(:[0-9]+)?$'
  local compact_re='^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+):[0-9]+(:.*)?$'
  [[ -n "$proxy" ]] || return 0
  # Only display known endpoint shapes. Paths, queries and fragments may
  # all contain credentials, and opaque share links may encode the entire URI.
  if [[ "$proxy" == *://* ]]; then
    scheme="${proxy%%://*}"
    authority="${proxy#*://}"
    authority="${authority%%[/?#]*}"
    case "$scheme" in
      vmess|socks) printf '%s://***\n' "$scheme"; return 0 ;;
      ss) [[ "$authority" == *@* ]] || { printf 'ss://***\n'; return 0; } ;;
      http|https|socks5|socks5h|vless|trojan|hy2|hysteria2|mihomo-chain) ;;
      *) printf '***\n'; return 0 ;;
    esac
    if [[ "$authority" == *@* ]]; then
      auth='***@'
      authority="${authority##*@}"
    fi
    if [[ "$authority" =~ $endpoint_re ]]; then
      printf '%s://%s%s\n' "$scheme" "$auth" "$authority"
    else
      printf '%s://***\n' "$scheme"
    fi
  elif [[ "$proxy" =~ $compact_re ]]; then
    if [[ -n "${BASH_REMATCH[2]}" ]]; then
      printf '%s:***\n' "${proxy%"${BASH_REMATCH[2]}"}"
    else
      printf '%s\n' "$proxy"
    fi
  else
    printf '***\n'
  fi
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
