# ── cac migrate / cac docker migrate — legacy & version migration ───
# shellcheck disable=SC2154  # globals are initialized across sourced cmd_docker_*.sh modules

_dk_migrate_usage() {
  cat <<'EOF'
Usage: cac migrate [options]
       cac docker migrate [options]

Audit and migrate an older cac / claude-docker / cac-docker-claude installation
to the current dual-container architecture while preserving data/ login state.

Options:
  --dry-run               Audit legacy layout, .env, secrets, and containers without making changes
  --update                Update the CLI from GitHub Release before migrating
  --lan, --gitea          Update the CLI from internal Gitea (implies --update) before migrating
  --ref <branch|tag>      Branch, tag, or commit for --lan update (default: main)
  --repo <target>         Override GitHub owner/repo or Git/Gitea URL for --update
  --sha256 <hex>          Expected SHA-256 digest for --lan archive downloads
  --verify-pubkey <spec>  SSH signing public key for --update verification
  --ca-cert <pem>         Custom TLS CA bundle for internal HTTPS Gitea
  --workspace <dir>       Explicit host directory to mount as /workspace when recreating containers
  --no-restart            Migrate host layout, .env, secrets, and mounts only (do not recreate containers)
  --rebuild               Force local Docker image rebuild when recreating containers
  --no-check              Skip post-migration 'cac docker check'
  --cleanup-images        Automatically remove unused legacy/old project Docker images after migration
  --no-cleanup            Skip the old Docker image cleanup prompt
  -y, --yes               Run non-interactively without confirmation prompts
  -h, --help              Show this help
EOF
}

_dk_migrate_should_manage_host_layout() {
  local docker_dir="$1"
  [[ -n "${HOME:-}" ]] || return 1
  if [[ -z "${CAC_DOCKER_DIR:-}" ]]; then
    return 0
  fi
  python3 - "$docker_dir" "$HOME" <<'PY'
import os, sys
docker_dir = os.path.realpath(sys.argv[1])
home = os.path.realpath(sys.argv[2])
allowed = {
    os.path.realpath(os.path.join(home, ".cac", "docker")),
    os.path.realpath(os.path.join(home, ".cac", "source", "docker")),
}
raise SystemExit(0 if docker_dir in allowed else 1)
PY
}

_dk_migrate_detect_rc_file() {
  local shell_name rc host_os=""
  shell_name="$(basename "${SHELL:-/bin/bash}")"
  host_os="$(uname -s 2>/dev/null || echo Linux)"
  case "$shell_name" in
    zsh)
      printf '%s\n' "${HOME}/.zshrc"
      return 0
      ;;
    bash)
      if [[ "$host_os" == "Darwin" ]]; then
        for rc in "${HOME}/.bash_profile" "${HOME}/.bashrc"; do
          [[ -f "$rc" ]] && { printf '%s\n' "$rc"; return 0; }
        done
        printf '%s\n' "${HOME}/.bash_profile"
        return 0
      else
        for rc in "${HOME}/.bashrc" "${HOME}/.bash_profile"; do
          [[ -f "$rc" ]] && { printf '%s\n' "$rc"; return 0; }
        done
        printf '%s\n' "${HOME}/.bashrc"
        return 0
      fi
      ;;
  esac
  for rc in "${HOME}/.zshrc" "${HOME}/.bashrc" "${HOME}/.bash_profile"; do
    [[ -f "$rc" ]] && { printf '%s\n' "$rc"; return 0; }
  done
  printf '\n'
}

_dk_migrate_rc_status() {
  local rc_file="$1"
  [[ -n "$rc_file" ]] || { printf 'none\n'; return 0; }
  [[ -f "$rc_file" ]] || { printf 'missing\n'; return 0; }
  python3 - "$rc_file" <<'PY'
import os, sys

path = os.path.realpath(sys.argv[1])
with open(path, "r", encoding="utf-8", errors="replace") as fh:
    lines = fh.readlines()

has_legacy = any(
    line.startswith("# >>> cac —") or line.startswith("# >>> cac ")
    for line in lines
)
canonical = (
    "# >>> cac-docker-claude >>>\n"
    'case ":$PATH:" in\n'
    '  *":$HOME/.cac/bin:"*) ;;\n'
    '  *) export PATH="$HOME/.cac/bin:$PATH" ;;\n'
    "esac\n"
    "# <<< cac-docker-claude <<<\n"
)
text = "".join(lines)
if has_legacy:
    print("legacy")
elif canonical not in text:
    print("missing")
else:
    print("ok")
PY
}

_dk_migrate_update_rc_file() {
  local rc_file="$1"
  [[ -n "$rc_file" ]] || return 0
  [[ -f "$rc_file" ]] || touch "$rc_file" || return 1
  python3 - "$rc_file" <<'PY'
import os, stat, sys, tempfile

rc_path = sys.argv[1]
target_path = os.path.realpath(rc_path)
block = (
    "# >>> cac-docker-claude >>>\n"
    'case ":$PATH:" in\n'
    '  *":$HOME/.cac/bin:"*) ;;\n'
    '  *) export PATH="$HOME/.cac/bin:$PATH" ;;\n'
    "esac\n"
    "# <<< cac-docker-claude <<<\n"
)

with open(target_path, "r", encoding="utf-8", errors="surrogateescape") as fh:
    lines = fh.readlines()

out = []
i = 0
n = len(lines)
while i < n:
    if lines[i].startswith("# >>> cac-docker-claude") or lines[i].startswith("# >>> cac —") or lines[i].startswith("# >>> cac "):
        end = None
        for j in range(i + 1, n):
            if lines[j].startswith("# <<< cac-docker-claude") or lines[j].startswith("# <<< cac —") or lines[j].startswith("# <<< cac "):
                end = j
                break
        if end is not None:
            if out and out[-1] == "\n":
                out.pop()
            i = end + 1
            continue
    out.append(lines[i])
    i += 1

if out and not out[-1].endswith("\n"):
    out[-1] += "\n"
if out and out[-1] != "\n":
    out.append("\n")
out.append(block)

mode = stat.S_IMODE(os.stat(target_path).st_mode)
parent = os.path.dirname(os.path.abspath(target_path))
fd, tmp_path = tempfile.mkstemp(prefix=".cac-rc.", dir=parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as fh:
        fh.writelines(out)
    os.chmod(tmp_path, mode)
    os.replace(tmp_path, target_path)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
PY
}

_dk_migrate_is_legacy_bin_symlink() {
  local bin_path="$1"
  [[ -L "$bin_path" ]] || return 1
  python3 - "$bin_path" "${HOME:-}" <<'PY'
import os, sys
bin_path, home = sys.argv[1:3]
raw_target = os.readlink(bin_path)
if not os.path.isabs(raw_target):
    raw_target = os.path.normpath(os.path.join(os.path.dirname(bin_path), raw_target))
home_abs = os.path.realpath(home)
candidates = (
    os.path.normpath(os.path.join(home, ".cac")),
    os.path.normpath(os.path.join(home, ".cac-dist")),
    os.path.normpath(os.path.join(home_abs, ".cac")),
    os.path.normpath(os.path.join(home_abs, ".cac-dist")),
)
norm_target = os.path.normpath(raw_target)
real_target = os.path.realpath(raw_target)
for p in (norm_target, real_target):
    for prefix in candidates:
        if p == prefix or p.startswith(prefix + "/"):
            raise SystemExit(0)
raise SystemExit(1)
PY
}

_dk_migrate_copy_missing_state_item() {
  local src="$1" dst="$2"
  [[ -e "$src" || -L "$src" ]] || return 0
  [[ ! -e "$dst" && ! -L "$dst" ]] || return 0
  cp -RPp "$src" "$dst" || return 1
  [[ -L "$dst" ]] || chmod -R u+rwX "$dst" 2>/dev/null || true
}

_dk_migrate_docker_state_items() {
  local src_dir="$1" docker_dir="$2" tool="" cand=""
  for cand in \
    "${src_dir}/docker/lib/preserved_state.py" \
    "${CAC_ROOT:+${CAC_ROOT}/docker/lib/preserved_state.py}" \
    "${HOME}/.cac/source/docker/lib/preserved_state.py"
  do
    if [[ -n "$cand" && -f "$cand" ]]; then
      tool="$cand"
      break
    fi
  done
  if [[ -n "$tool" ]]; then
    python3 "$tool" plan \
      --source-dir "$src_dir" \
      --docker-dir "$docker_dir" \
      --emit docker-items
    return $?
  fi
  printf '%s\n' .env .secrets data mounts.json docker-compose.mounts.yml
}

_dk_migrate_canonicalize_docker_link() {
  local cac_home="${HOME}/.cac"
  local source_root="${cac_home}/source"
  local source_docker="${source_root}/docker"
  local target_dir="${cac_home}/docker"
  local source_abs="" target_abs="" state_dir="" old_backup="" item=""
  local -a docker_items=()

  [[ -d "$source_docker" && -f "${source_docker}/docker-compose.yml" ]] || return 0
  source_abs="$(cd "$source_docker" && pwd -P)"
  if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    target_abs="$(cd "$target_dir" 2>/dev/null && pwd -P || true)"
  fi
  [[ -n "$target_abs" && "$target_abs" == "$source_abs" ]] && return 0

  state_dir="$(umask 077 && mktemp -d "${cac_home}/.migrate-docker-state.XXXXXX")" || return 1
  if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    local items_out=""
    if ! items_out="$(_dk_migrate_docker_state_items "$source_root" "$target_dir")"; then
      rm -rf "$state_dir"
      return 1
    fi
    while IFS= read -r item; do
      [[ -n "$item" ]] && docker_items+=("$item")
    done <<< "$items_out"

    for item in "${docker_items[@]+"${docker_items[@]}"}"; do
      if [[ -e "${target_dir}/${item}" || -L "${target_dir}/${item}" ]]; then
        mkdir -p "$(dirname "${state_dir}/${item}")" || { rm -rf "$state_dir"; return 1; }
        cp -RPp "${target_dir}/${item}" "${state_dir}/${item}" || { rm -rf "$state_dir"; return 1; }
      fi
    done
    old_backup="${target_dir}.migrate-old.$$"
    if ! mv "$target_dir" "$old_backup"; then
      rm -rf "$state_dir"
      return 1
    fi
  fi

  if ! ln -s "$source_abs" "$target_dir"; then
    rm -f "$target_dir"
    [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]] && mv "$old_backup" "$target_dir"
    rm -rf "$state_dir"
    return 1
  fi

  local collision=0
  for item in "${docker_items[@]+"${docker_items[@]}"}"; do
    if [[ -e "${state_dir}/${item}" || -L "${state_dir}/${item}" ]]; then
      if [[ ! -e "${source_abs}/${item}" && ! -L "${source_abs}/${item}" ]]; then
        mkdir -p "$(dirname "${source_abs}/${item}")" || {
          rm -f "$target_dir"
          [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]] && mv "$old_backup" "$target_dir"
          _warn "Preserved state backup: ${state_dir}"
          return 1
        }
        if ! cp -RPp "${state_dir}/${item}" "${source_abs}/${item}"; then
          rm -f "$target_dir"
          [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]] && mv "$old_backup" "$target_dir"
          _warn "Preserved state backup: ${state_dir}"
          return 1
        fi
        [[ -L "${source_abs}/${item}" ]] || chmod -R u+rwX "${source_abs}/${item}" 2>/dev/null || true
      elif [[ "$item" != ".env" && "$item" != ".secrets" && "$item" != "mounts.json" && "$item" != "docker-compose.mounts.yml" ]]; then
        collision=1
      fi
    fi
  done

  if [[ "$collision" -eq 1 && -n "$old_backup" ]]; then
    _warn "Both old ~/.cac/docker and ~/.cac/source/docker had existing data; preserved previous directory at ${old_backup}"
  elif [[ -n "$old_backup" ]]; then
    chmod -R u+rwX "$old_backup" 2>/dev/null || true
    rm -rf "$old_backup" 2>/dev/null || true
  fi
  chmod -R u+rwX "$state_dir" 2>/dev/null || true
  rm -rf "$state_dir" 2>/dev/null || true
  return 0
}

_dk_migrate_file_mode() {
  local path="$1"
  python3 - "$path" <<'PY'
import os, stat, sys
p = sys.argv[1]
if not os.path.exists(p) or os.path.islink(p):
    raise SystemExit(1)
print(f"{stat.S_IMODE(os.stat(p).st_mode):04o}")
PY
}

_dk_migrate_secrets_need_sync() {
  local secrets_dir="$1" env_file="$2" docker_dir="$3"
  python3 - "$secrets_dir" "$env_file" "$docker_dir" <<'PY'
import os, stat, sys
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
        raise SystemExit(2)

def resolve_secret(key: str) -> str:
    return env_data.get(key, "")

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

if not os.path.isdir(secrets_dir) or os.path.islink(secrets_dir):
    raise SystemExit(0)
if stat.S_IMODE(os.stat(secrets_dir).st_mode) != 0o700:
    raise SystemExit(0)

for filename, keys in (
    ("net.env", ("PROXY_URI", "CAC_SINGBOX_CONFIG_B64")),
    ("cac.env", ("CAC_SSH_PASSWORD", "CAC_ROOT_PASSWORD", "CAC_ROOT_PASSWORD_HASH")),
):
    target = os.path.join(secrets_dir, filename)
    expected = "".join(f"{k}={encode_val(v)}\n" for k in keys if (v := resolve_secret(k)))
    if not os.path.isfile(target) or os.path.islink(target):
        raise SystemExit(0)
    if stat.S_IMODE(os.stat(target).st_mode) != 0o600:
        raise SystemExit(0)
    try:
        with open(target, "r", encoding="utf-8") as fh:
            if fh.read() != expected:
                raise SystemExit(0)
    except OSError:
        raise SystemExit(0)

raise SystemExit(1)
PY
}

_dk_migrate_mounts_need_refresh() {
  local state_file="$1" compose_file="$2" tool=""
  local -a args=()
  tool="$(_dk_mounts_tool)" || return 2
  args=(check "$state_file" "$compose_file" --home "${HOME:-}")
  [[ "${CAC_ALLOW_UNSAFE_MOUNT:-0}" == "1" ]] && args+=(--allow-unsafe)
  python3 "$tool" "${args[@]}"
}

_dk_migrate_check_b64_has_gateway_dns() {
  local b64="$1"
  [[ -n "$b64" ]] || return 1
  python3 -c '
import base64, json, sys
raw = sys.stdin.read().strip()
try:
    cfg = json.loads(base64.b64decode(raw).decode("utf-8"))
except Exception:
    raise SystemExit(1)
inbounds = cfg.get("inbounds") or []
has_dns = any(isinstance(i, dict) and i.get("tag") == "dns-in" for i in inbounds)
raise SystemExit(0 if has_dns else 1)
' <<<"$b64"
}

_dk_migrate_backup_config() {
  local docker_dir="$1" backup_root="" backup_dir="" stamp="" item="" backed_up=0
  backup_root="${CAC_MIGRATE_BACKUP_ROOT:-${CAC_DIR:-$HOME/.cac}/backups}"
  stamp="$(date +%Y%m%d-%H%M%S)"
  (
    umask 077
    mkdir -p "$backup_root"
  ) || return 1
  backup_dir="$(umask 077 && mktemp -d "${backup_root}/migrate-${stamp}.XXXXXX")" || return 1
  chmod 0700 "$backup_dir" 2>/dev/null || true

  for item in .env mounts.json docker-compose.mounts.yml; do
    if [[ -f "${docker_dir}/${item}" && ! -L "${docker_dir}/${item}" ]]; then
      (
        umask 077
        cp -p "${docker_dir}/${item}" "${backup_dir}/${item}" \
          && chmod 0600 "${backup_dir}/${item}" \
          && cmp -s "${docker_dir}/${item}" "${backup_dir}/${item}"
      ) || { rm -rf "$backup_dir"; return 1; }
      backed_up=$((backed_up + 1))
    fi
  done

  if [[ "$backed_up" -eq 0 ]]; then
    rmdir "$backup_dir" 2>/dev/null || true
    printf '\n'
    return 0
  fi
  printf '%s\n' "$backup_dir"
}

_dk_migrate_docker_available() {
  command -v docker >/dev/null 2>&1 && _dk_host_docker info >/dev/null 2>&1
}

_dk_migrate_inspect_stack() {
  local main_name="$1" net_name="$2" dind_name="$3" dind_on="$4" dind_mode="$5"
  local target_main_img="$6" target_net_img="$7" target_dind_img="$8" target_platform="$9"
  local main_json="" net_json="" dind_json=""
  local target_main_id="" target_net_id="" target_dind_id=""
  local main_plat="" net_plat="" dind_plat=""

  main_json="$(_dk_host_docker inspect "$main_name" 2>/dev/null)" || main_json=""
  net_json="$(_dk_host_docker inspect "$net_name" 2>/dev/null)" || net_json=""
  dind_json="$(_dk_host_docker inspect "$dind_name" 2>/dev/null)" || dind_json=""

  target_main_id="$(_dk_host_docker image inspect -f '{{.Id}}' "$target_main_img" 2>/dev/null || true)"
  target_net_id="$(_dk_host_docker image inspect -f '{{.Id}}' "$target_net_img" 2>/dev/null || true)"
  [[ "$dind_on" == "1" && -n "$target_dind_img" ]] && target_dind_id="$(_dk_host_docker image inspect -f '{{.Id}}' "$target_dind_img" 2>/dev/null || true)"

  main_plat="$(_dk_image_platform "$target_main_img")"
  net_plat="$(_dk_image_platform "$target_net_img")"
  [[ "$dind_on" == "1" && -n "$target_dind_img" ]] && dind_plat="$(_dk_image_platform "$target_dind_img")"

  python3 - "$dind_on" "$dind_mode" \
    "$target_main_id" "$target_net_id" "$target_dind_id" \
    "$target_platform" "$main_plat" "$net_plat" "$dind_plat" \
    3<<<"$main_json" 4<<<"$net_json" 5<<<"$dind_json" <<'PY'
import json, os, sys

(
    dind_on_s, dind_mode,
    target_main_id, target_net_id, target_dind_id,
    target_platform, main_plat, net_plat, dind_plat,
) = sys.argv[1:10]

with os.fdopen(3, "r", encoding="utf-8") as fh:
    main_raw = fh.read()
with os.fdopen(4, "r", encoding="utf-8") as fh:
    net_raw = fh.read()
with os.fdopen(5, "r", encoding="utf-8") as fh:
    dind_raw = fh.read()

def load_first(raw: str):
    if not raw.strip():
        return None
    try:
        parsed = json.loads(raw)
    except Exception:
        return None
    if isinstance(parsed, list) and parsed and isinstance(parsed[0], dict):
        return parsed[0]
    return None

def systempaths_unconfined(host_config):
    # Some engines consume the option and expose only the effective path lists.
    opts = host_config.get("SecurityOpt") or []
    return ("systempaths=unconfined" in opts or "systempaths:unconfined" in opts
            or (host_config.get("MaskedPaths") == [] and host_config.get("ReadonlyPaths") == []))

dind_on = dind_on_s == "1"
main = load_first(main_raw)
net = load_first(net_raw)
dind = load_first(dind_raw)

has_any = any(x is not None for x in (main, net, dind))
reasons = []

if not has_any:
    print("EXISTS=0")
    raise SystemExit(0)

print("EXISTS=1")
main_state = ((main or {}).get("State") or {}).get("Status") or "not created"
net_state = ((net or {}).get("State") or {}).get("Status") or "not created"
dind_state = ((dind or {}).get("State") or {}).get("Status") or "not created"
print(f"MAIN_STATE={main_state}")
print(f"NET_STATE={net_state}")
print(f"DIND_STATE={dind_state}")

main_ws = ""
if main is not None:
    for m in (main.get("Mounts") or []):
        if m.get("Destination") == "/workspace":
            main_ws = m.get("Source") or ""
            break
print(f"MAIN_WORKSPACE={main_ws}")

if main is None:
    reasons.append("workstation container missing while gateway/sidecar exists")
else:
    hc = main.get("HostConfig") or {}
    cfg = main.get("Config") or {}
    mounts = main.get("Mounts") or []
    mount_dsts = {m.get("Destination") for m in mounts}
    env_list = cfg.get("Env") or []
    env_map = {}
    for item in env_list:
        if "=" in item:
            k, v = item.split("=", 1)
            env_map[k] = v

    if not target_main_id:
        reasons.append(f"target workstation image is not present locally ({target_platform})")
    elif main_plat and main_plat != target_platform:
        reasons.append(f"workstation image platform mismatch ({main_plat} != {target_platform})")
    elif main.get("Image") != target_main_id:
        reasons.append("workstation container is running an older image")

    devices = [d.get("PathOnHost") or d.get("PathInContainer") or "" for d in (hc.get("Devices") or [])]
    if "/dev/net/tun" in devices:
        reasons.append("workstation container has /dev/net/tun (legacy single-container v0.1.x architecture)")

    if not systempaths_unconfined(hc):
        reasons.append("workstation missing security_opt systempaths=unconfined (needed for agy auto mode)")

    cap_add = set(hc.get("CapAdd") or [])
    if "SYS_PTRACE" not in cap_add and "CAP_SYS_PTRACE" not in cap_add:
        reasons.append("workstation missing SYS_PTRACE capability (needed for bwrap sandbox)")

    if "/run/cac-secrets/cac.env" not in mount_dsts:
        if "/root/.cac-auth.secret" in mount_dsts:
            reasons.append("workstation uses legacy /root/.cac-auth.secret mount (upgrade to isolated /run/cac-secrets/cac.env)")
        else:
            reasons.append("workstation missing .secrets/cac.env mount (pre-secret-split container)")
    if "/root" in mount_dsts:
        reasons.append("workstation bind-mounts host directory directly onto /root (upgrade to isolated /var/lib/cac-root/data)")

    nets = sorted(((main.get("NetworkSettings") or {}).get("Networks") or {}).keys())
    if not nets or not all(n.endswith("cac_lan") for n in nets):
        reasons.append(f"workstation network layout is legacy ({','.join(nets) or 'none'}; expected internal cac_lan only)")

    if dind_on:
        if "/run/cac-dind" not in mount_dsts or env_map.get("DOCKER_HOST") != "unix:///run/cac-dind/docker.sock":
            reasons.append("workstation missing isolated DinD client socket/DOCKER_HOST")
    else:
        if "/run/cac-dind" in mount_dsts or env_map.get("DOCKER_HOST") == "unix:///run/cac-dind/docker.sock":
            reasons.append("workstation still mounts DinD socket/DOCKER_HOST while CAC_ENABLE_DIND=0")

if net is None:
    reasons.append("gateway container missing (legacy single-container architecture)")
else:
    cfg = net.get("Config") or {}
    mounts = net.get("Mounts") or []
    mount_dsts = {m.get("Destination") for m in mounts}
    env_map = {}
    for item in (cfg.get("Env") or []):
        if "=" in item:
            k, v = item.split("=", 1)
            env_map[k] = v
    if not target_net_id:
        reasons.append(f"target gateway image is not present locally ({target_platform})")
    elif net_plat and net_plat != target_platform:
        reasons.append(f"gateway image platform mismatch ({net_plat} != {target_platform})")
    elif net.get("Image") != target_net_id:
        reasons.append("gateway container is running an older image")
    if "/run/cac-secrets/net.env" not in mount_dsts:
        reasons.append("gateway missing .secrets/net.env mount")
    if dind_on:
        net_nets = sorted(((net.get("NetworkSettings") or {}).get("Networks") or {}).keys())
        if not any(n.endswith("cac_dind_lan") for n in net_nets) or env_map.get("CAC_ENABLE_DIND") != "1":
            reasons.append("gateway missing isolated cac_dind_lan network or DinD configuration")
    else:
        net_nets = sorted(((net.get("NetworkSettings") or {}).get("Networks") or {}).keys())
        if any(n.endswith("cac_dind_lan") for n in net_nets) or env_map.get("CAC_ENABLE_DIND") == "1":
            reasons.append("gateway still attached to cac_dind_lan or CAC_ENABLE_DIND=1 while DinD is disabled")

if dind_on:
    if dind is None:
        reasons.append("isolated DinD sidecar container is not created yet")
    else:
        hc = dind.get("HostConfig") or {}
        if not target_dind_id:
            reasons.append(f"target DinD image is not present locally ({target_platform})")
        elif dind_plat and dind_plat != target_platform:
            reasons.append(f"DinD image platform mismatch ({dind_plat} != {target_platform})")
        elif dind.get("Image") != target_dind_id:
            reasons.append("DinD sidecar container is running an older image")
        if dind_mode == "rootless":
            if bool(hc.get("Privileged")):
                reasons.append("DinD sidecar is privileged while configured mode is rootless")
            if not systempaths_unconfined(hc):
                reasons.append("rootless DinD sidecar missing security_opt systempaths=unconfined")
            dind_devs = [d.get("PathOnHost") or d.get("PathInContainer") or "" for d in (hc.get("Devices") or [])]
            if "/dev/net/tun" not in dind_devs:
                reasons.append("rootless DinD sidecar missing /dev/net/tun device (required by rootlesskit vpnkit)")
elif dind is not None:
    reasons.append("isolated DinD sidecar container still exists while CAC_ENABLE_DIND=0")

for r in reasons:
    print(f"REASON={r}")
PY
}

_dk_migrate_find_legacy_sidecars() {
  local main_name="$1" net_name="$2" dind_name="$3" extra_names="${4:-}"
  local candidate=""
  local -a check_names=("boris-docker-proxy" "boris-proxy-bridge")
  if [[ -n "$extra_names" ]]; then
    local n
    for n in $extra_names; do
      [[ -n "$n" ]] && check_names+=("$n")
    done
  fi
  local seen=" "
  for candidate in "${check_names[@]}"; do
    [[ "$candidate" == "$main_name" || "$candidate" == "$net_name" || "$candidate" == "$dind_name" ]] && continue
    case "$seen" in
      *" ${candidate} "*) continue ;;
    esac
    seen="${seen}${candidate} "
    if _dk_host_docker inspect "$candidate" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
    fi
  done
}

_dk_migrate_cleanup_conflicting_networks() {
  local lan_subnet="$1" dind_subnet="$2" docker_dir="$3"
  local current_proj="" net_list="" net_inspect=""
  current_proj="${_dk_pinned_compose_project:-$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  current_proj="$(_dk_normalize_compose_project_name "$current_proj")"
  if [[ -z "$current_proj" ]]; then
    current_proj="$(_dk_normalize_compose_project_name "$(basename "$docker_dir")")"
  fi
  net_list="$(_dk_host_docker network ls --format '{{.Name}}' 2>/dev/null || true)"
  [[ -n "$net_list" ]] || return 0

  local net_name=""
  while IFS= read -r net_name; do
    [[ -n "$net_name" ]] || continue
    case "$net_name" in
      *_cac_lan|*_cac_dind_lan|cac_lan|cac_dind_lan) ;;
      *) continue ;;
    esac
    net_inspect="$(_dk_host_docker network inspect "$net_name" 2>/dev/null)" || continue
    [[ -n "$net_inspect" ]] || continue
    if python3 - "$net_inspect" "$lan_subnet" "$dind_subnet" "$current_proj" <<'PY'
import json, sys

raw, lan_sub, dind_sub, cur_proj = sys.argv[1:5]
try:
    data = json.loads(raw)
except Exception:
    raise SystemExit(1)
if not isinstance(data, list) or not data or not isinstance(data[0], dict):
    raise SystemExit(1)
net = data[0]
labels = net.get("Labels") or {}
proj = labels.get("com.docker.compose.project") or ""
if proj and proj == cur_proj:
    raise SystemExit(1)
containers = net.get("Containers") or {}
if containers:
    raise SystemExit(1)
configs = ((net.get("IPAM") or {}).get("Config")) or []
subnets = {c.get("Subnet") for c in configs if isinstance(c, dict)}
if lan_sub in subnets or (dind_sub and dind_sub in subnets):
    raise SystemExit(0)
raise SystemExit(1)
PY
    then
      _info "Removing orphaned legacy network with overlapping subnet: ${net_name}"
      _dk_host_docker network rm "$net_name" >/dev/null 2>&1 || true
    fi
  done <<< "$net_list"
}

_dk_migrate_reexec_after_update() {
  local installed_bin="${HOME}/.cac/bin/cac"
  if [[ -x "$installed_bin" ]]; then
    CAC_MIGRATE_POST_UPDATE=1 exec "$installed_bin" migrate "$@"
  fi
  _err "Updated CLI entrypoint not found at ${installed_bin}"
  return 1
}

_dk_cmd_migrate() {
  local dry_run=0 do_update=0 use_lan=0 update_ref="" update_repo="" update_sha256="" update_pubkey="" update_ca=""
  local workspace_opt="" no_restart=0 force_rebuild=0 no_check=0 cleanup_images=0 no_cleanup=0 assume_yes=0
  local -a forward_args=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run|-n)
        dry_run=1
        forward_args+=("--dry-run")
        shift
        ;;
      --update)
        do_update=1
        shift
        ;;
      --lan|--gitea)
        do_update=1
        use_lan=1
        shift
        ;;
      --ref|--branch|--tag)
        [[ -n "${2:-}" ]] || { _err "--ref requires a branch, tag, or commit"; return 1; }
        do_update=1
        use_lan=1
        update_ref="$2"
        shift 2
        ;;
      --ref=*|--branch=*|--tag=*)
        update_ref="${1#*=}"
        [[ -n "$update_ref" ]] || { _err "--ref requires a branch, tag, or commit"; return 1; }
        do_update=1
        use_lan=1
        shift
        ;;
      --repo)
        [[ -n "${2:-}" ]] || { _err "--repo requires a repository URL or owner/repo"; return 1; }
        do_update=1
        update_repo="$2"
        shift 2
        ;;
      --repo=*)
        update_repo="${1#--repo=}"
        [[ -n "$update_repo" ]] || { _err "--repo requires a repository URL or owner/repo"; return 1; }
        do_update=1
        shift
        ;;
      --sha256)
        [[ -n "${2:-}" ]] || { _err "--sha256 requires a 64-char hex digest"; return 1; }
        do_update=1
        update_sha256="$2"
        shift 2
        ;;
      --sha256=*)
        update_sha256="${1#--sha256=}"
        [[ -n "$update_sha256" ]] || { _err "--sha256 requires a 64-char hex digest"; return 1; }
        do_update=1
        shift
        ;;
      --verify-pubkey)
        [[ -n "${2:-}" ]] || { _err "--verify-pubkey requires an SSH public key or path"; return 1; }
        do_update=1
        update_pubkey="$2"
        shift 2
        ;;
      --verify-pubkey=*)
        update_pubkey="${1#--verify-pubkey=}"
        [[ -n "$update_pubkey" ]] || { _err "--verify-pubkey requires an SSH public key or path"; return 1; }
        do_update=1
        shift
        ;;
      --ca-cert)
        [[ -n "${2:-}" ]] || { _err "--ca-cert requires a PEM file path"; return 1; }
        do_update=1
        update_ca="$2"
        shift 2
        ;;
      --ca-cert=*)
        update_ca="${1#--ca-cert=}"
        [[ -n "$update_ca" ]] || { _err "--ca-cert requires a PEM file path"; return 1; }
        do_update=1
        shift
        ;;
      --workspace)
        [[ -n "${2:-}" ]] || { _err "--workspace requires a directory path"; return 1; }
        workspace_opt="$2"
        forward_args+=("--workspace" "$2")
        shift 2
        ;;
      --workspace=*)
        workspace_opt="${1#--workspace=}"
        [[ -n "$workspace_opt" ]] || { _err "--workspace requires a directory path"; return 1; }
        forward_args+=("--workspace" "$workspace_opt")
        shift
        ;;
      --no-restart)
        no_restart=1
        forward_args+=("--no-restart")
        shift
        ;;
      --rebuild)
        force_rebuild=1
        forward_args+=("--rebuild")
        shift
        ;;
      --no-check)
        no_check=1
        forward_args+=("--no-check")
        shift
        ;;
      --cleanup-images)
        cleanup_images=1
        forward_args+=("--cleanup-images")
        shift
        ;;
      --no-cleanup)
        no_cleanup=1
        forward_args+=("--no-cleanup")
        shift
        ;;
      -y|--yes)
        assume_yes=1
        forward_args+=("--yes")
        shift
        ;;
      -h|--help|help)
        _dk_migrate_usage
        return 0
        ;;
      *)
        _err "Unknown option for 'cac migrate': $1"
        _dk_migrate_usage
        return 1
        ;;
    esac
  done

  if [[ "$cleanup_images" -eq 1 && "$no_cleanup" -eq 1 ]]; then
    _err "Cannot combine --cleanup-images and --no-cleanup"
    return 1
  fi

  # Phase 0: optional self-update before auditing/migrating (re-execs newly installed CLI).
  local dry_run_update_desc=""
  if [[ "$do_update" -eq 1 && "${CAC_MIGRATE_POST_UPDATE:-0}" != "1" ]]; then
    if [[ "$dry_run" -eq 1 ]]; then
      dry_run_update_desc="GitHub Releases"
      [[ "$use_lan" -eq 1 ]] && dry_run_update_desc="internal Gitea (--lan${update_ref:+, ref=${update_ref}})"
    else
      local -a upd_args=()
      [[ "$use_lan" -eq 1 ]] && upd_args+=(--lan)
      [[ -n "$update_ref" ]] && upd_args+=(--ref "$update_ref")
      [[ -n "$update_repo" ]] && upd_args+=(--repo "$update_repo")
      [[ -n "$update_sha256" ]] && upd_args+=(--sha256 "$update_sha256")
      [[ -n "$update_pubkey" ]] && upd_args+=(--verify-pubkey "$update_pubkey")
      [[ -n "$update_ca" ]] && upd_args+=(--ca-cert "$update_ca")
      _info "Updating CLI before running migration..."
      _dk_cmd_update ${upd_args[@]+"${upd_args[@]}"} || return 1
      _info "Continuing migration with updated CLI..."
      _dk_migrate_reexec_after_update ${forward_args[@]+"${forward_args[@]}"}
      return $?
    fi
  fi

  _dk_assert_supported_platform || return 1
  local docker_dir="" host_os="" target_platform=""
  docker_dir="$(_docker_dir)"
  if [[ -z "$docker_dir" ]]; then
    _err "Cannot find docker/ directory. Run from the cac repo, or install it first."
    return 1
  fi
  host_os="$(_cac_host_os)" || return 1
  target_platform="$(_dk_docker_platform)" || return 1

  # Strictly read-only initialization until audit is complete and backup is written.
  _dk_env_file="${docker_dir}/.env"
  _dk_compose_base=(-f "${docker_dir}/docker-compose.yml")

  local -a actions=()
  local -a warnings=()
  [[ -n "$dry_run_update_desc" ]] && actions+=("[update] Update CLI from ${dry_run_update_desc} before running migration")
  local manage_layout=0
  _dk_migrate_should_manage_host_layout "$docker_dir" && manage_layout=1

  # ── Audit Phase 1: Host install layout & legacy entrypoints ────────
  local need_docker_link=0 need_cac_dist_migrate=0 need_cac_dist_remove=0 cac_dist_data_collision=0
  local need_legacy_bin_remove=0
  local rc_file="" rc_status="none" need_rc_update=0
  local cac_home="${HOME}/.cac"
  local source_docker="${cac_home}/source/docker"

  if [[ "$manage_layout" -eq 1 ]]; then
    if [[ -d "$source_docker" && -f "${source_docker}/docker-compose.yml" ]]; then
      local src_abs="" cur_abs=""
      src_abs="$(cd "$source_docker" && pwd -P)"
      if [[ -e "${cac_home}/docker" || -L "${cac_home}/docker" ]]; then
        cur_abs="$(cd "${cac_home}/docker" 2>/dev/null && pwd -P || true)"
      fi
      if [[ -z "$cur_abs" || "$cur_abs" != "$src_abs" ]]; then
        need_docker_link=1
        actions+=("[layout] Migrate ~/.cac/docker state into ~/.cac/source/docker and link ~/.cac/docker -> ~/.cac/source/docker")
      fi
    fi

    if [[ -e "${HOME}/.cac-dist" || -L "${HOME}/.cac-dist" ]]; then
      if [[ -d "${HOME}/.cac-dist/docker" ]]; then
        local dist_items_out="" st_item=""
        local -a dist_audit_items=()
        if ! dist_items_out="$(_dk_migrate_docker_state_items "${cac_home}/source" "${HOME}/.cac-dist/docker")"; then
          _err "Failed to inspect preserved state in legacy ~/.cac-dist/docker; fix or remove it manually before migrating."
          return 1
        fi
        while IFS= read -r st_item; do
          [[ -n "$st_item" ]] && dist_audit_items+=("$st_item")
        done <<< "$dist_items_out"

        for st_item in "${dist_audit_items[@]+"${dist_audit_items[@]}"}"; do
          if [[ -e "${HOME}/.cac-dist/docker/${st_item}" || -L "${HOME}/.cac-dist/docker/${st_item}" ]]; then
            if [[ -e "${docker_dir}/${st_item}" || -L "${docker_dir}/${st_item}" ]]; then
              if [[ "$st_item" != ".env" && "$st_item" != ".secrets" && "$st_item" != "mounts.json" && "$st_item" != "docker-compose.mounts.yml" ]]; then
                cac_dist_data_collision=1
                warnings+=("Both ~/.cac-dist/docker/${st_item} and ${docker_dir}/${st_item} exist; ~/.cac-dist will be preserved to prevent data loss.")
              fi
            else
              need_cac_dist_migrate=1
              actions+=("[layout] Migrate legacy ~/.cac-dist/docker/${st_item} into ${docker_dir}/${st_item}")
            fi
          fi
        done
      fi
      if [[ "$cac_dist_data_collision" -eq 0 ]]; then
        need_cac_dist_remove=1
        actions+=("[layout] Remove obsolete legacy directory ~/.cac-dist")
      fi
    fi

    if [[ -L "${HOME}/bin/cac" ]]; then
      if _dk_migrate_is_legacy_bin_symlink "${HOME}/bin/cac" && [[ -x "${cac_home}/bin/cac" ]]; then
        need_legacy_bin_remove=1
        actions+=("[layout] Remove legacy symlink ~/bin/cac (canonical entrypoint is ~/.cac/bin/cac)")
      fi
    elif [[ -e "${HOME}/bin/cac" ]]; then
      warnings+=("Found non-symlink ~/bin/cac; leaving untouched — inspect and remove manually if it is an old wrapper.")
    fi

    rc_file="$(_dk_migrate_detect_rc_file)"
    if [[ -n "$rc_file" ]]; then
      rc_status="$(_dk_migrate_rc_status "$rc_file")"
      if [[ "$rc_status" == "legacy" ]]; then
        need_rc_update=1
        actions+=("[shell] Replace legacy cac shell block in ${rc_file} with canonical ~/.cac/bin PATH block")
      elif [[ "$rc_status" == "missing" ]]; then
        need_rc_update=1
        actions+=("[shell] Add canonical ~/.cac/bin PATH block to ${rc_file}")
      fi
    fi
  fi

  # Determine effective .env source for read-only audit (handles unmigrated ~/.cac/docker or ~/.cac-dist/docker).
  local audit_env_file="$_dk_env_file"
  if [[ ! -f "$audit_env_file" && "$need_docker_link" -eq 1 && -f "${HOME}/.cac/docker/.env" ]]; then
    audit_env_file="${HOME}/.cac/docker/.env"
  elif [[ ! -f "$audit_env_file" && "$need_cac_dist_migrate" -eq 1 && -f "${HOME}/.cac-dist/docker/.env" ]]; then
    audit_env_file="${HOME}/.cac-dist/docker/.env"
  fi
  local has_env=0
  [[ -f "$audit_env_file" ]] && has_env=1

  # Temporarily point _dk_env_file at audit_env_file for read-only reads (restored right after audit).
  local real_env_file="$_dk_env_file"
  _dk_env_file="$audit_env_file"

  # ── Audit Phase 2: .env, secrets, mounts, Mihomo, data hygiene ────
  local -a obsolete_keys_found=()
  local -a env_updates=()
  local raw_image="" target_image="" need_image_update=0
  local raw_net_image="" target_net_image="" need_net_image_update=0
  local raw_dind_image="" target_dind_image_env="" need_dind_image_update=0
  local raw_dind_rootless_image="" target_dind_rootless_env="" need_dind_rootless_update=0
  local raw_cpp_image="" target_cpp_image_env="" need_cpp_image_update=0
  local need_ssh_pw_rotate=0 need_env_chmod=0 need_secrets_sync=0 need_mounts_refresh=0
  local need_mihomo_rerender=0 mihomo_rendered_b64="" mihomo_rendered_policy="" mihomo_source=""
  local need_tun_addr_migrate=0
  local need_dind_mode_fix=0
  local need_root_cac_env_clean=0 has_legacy_root_state=0
  local -a legacy_root_symlinks=()
  local legacy_sidecar_names=""

  local env_container_name="boris-main" env_net_name="boris-net" env_dind_name="boris-dind"
  local env_lan_subnet="192.168.188.0/24" env_dind_subnet="192.168.189.0/24"
  local env_dind_on=1 env_dind_mode="privileged" env_cpp_on=0
  local env_proxy="" env_proxy_kind="" runtime_user="cherny" data_dir_abs=""

  if [[ "$has_env" -eq 1 ]]; then
    local k="" val=""
    for k in "${_DK_LEGACY_ENV_KEYS[@]}"; do
      if _dk_has_env "$k"; then
        obsolete_keys_found+=("$k")
        if [[ "$k" == "CAC_DOCKER_PROXY_NAME" || "$k" == "CAC_CHILD_PROXY_BRIDGE_NAME" ]]; then
          val="$(_dk_read_env "$k" 2>/dev/null || true)"
          [[ -n "$val" ]] && legacy_sidecar_names="${legacy_sidecar_names} ${val}"
        fi
      fi
    done
    if [[ "${#obsolete_keys_found[@]}" -gt 0 ]]; then
      actions+=("[env] Remove ${#obsolete_keys_found[@]} obsolete legacy key(s): ${obsolete_keys_found[*]}")
    fi

    raw_image="$(_dk_read_env CAC_DOCKER_IMAGE 2>/dev/null || true)"
    target_image="$(_dk_default_image_ref)"
    if [[ -n "$raw_image" ]]; then
      if _dk_is_legacy_default_image_ref "$raw_image"; then
        need_image_update=1
        actions+=("[env] Migrate CAC_DOCKER_IMAGE: ${raw_image} -> ${target_image}")
      elif ! _dk_is_pinned_image_ref "$raw_image"; then
        need_image_update=1
        actions+=("[env] Replace mutable CAC_DOCKER_IMAGE '${raw_image}' -> ${target_image}")
      else
        target_image="$raw_image"
      fi
    fi
    _dk_image="$target_image"

    raw_net_image="$(_dk_read_env CAC_NET_IMAGE 2>/dev/null || true)"
    target_net_image="$(_dk_default_net_image_ref)"
    if [[ -n "$raw_net_image" ]]; then
      if _dk_is_legacy_default_net_image_ref "$raw_net_image"; then
        need_net_image_update=1
        actions+=("[env] Migrate CAC_NET_IMAGE: ${raw_net_image} -> ${target_net_image}")
      elif ! _dk_is_pinned_image_ref "$raw_net_image"; then
        need_net_image_update=1
        actions+=("[env] Replace mutable CAC_NET_IMAGE '${raw_net_image}' -> ${target_net_image}")
      else
        target_net_image="$raw_net_image"
      fi
    fi
    _dk_net_image="$target_net_image"

    raw_dind_image="$(_dk_read_env CAC_DIND_IMAGE 2>/dev/null || true)"
    if [[ -n "$raw_dind_image" ]]; then
      if _dk_is_legacy_default_dind_image_ref "$raw_dind_image" "privileged" || ! _dk_is_pinned_image_ref "$raw_dind_image"; then
        target_dind_image_env="$(_dk_default_dind_image_ref privileged)"
        need_dind_image_update=1
        actions+=("[env] Migrate CAC_DIND_IMAGE: ${raw_dind_image} -> ${target_dind_image_env}")
      fi
    fi

    raw_dind_rootless_image="$(_dk_read_env CAC_DIND_ROOTLESS_IMAGE 2>/dev/null || true)"
    if [[ -n "$raw_dind_rootless_image" ]]; then
      if _dk_is_legacy_default_dind_image_ref "$raw_dind_rootless_image" "rootless" || ! _dk_is_pinned_image_ref "$raw_dind_rootless_image"; then
        target_dind_rootless_env="$(_dk_default_dind_image_ref rootless)"
        need_dind_rootless_update=1
        actions+=("[env] Migrate CAC_DIND_ROOTLESS_IMAGE: ${raw_dind_rootless_image} -> ${target_dind_rootless_env}")
      fi
    fi

    raw_cpp_image="$(_dk_read_env CAC_CPP_IMAGE 2>/dev/null || true)"
    if [[ -n "$raw_cpp_image" ]]; then
      if _dk_is_legacy_default_cpp_image_ref "$raw_cpp_image" || ! _dk_is_pinned_image_ref "$raw_cpp_image"; then
        target_cpp_image_env="$(_dk_default_cpp_image_ref)"
        need_cpp_image_update=1
        actions+=("[env] Migrate CAC_CPP_IMAGE: ${raw_cpp_image} -> ${target_cpp_image_env}")
      fi
    fi

    # Inspect CAC_ENABLE_CPP directly from .env so ambient shell env vars never skew migration.
    local file_cpp_flag=""
    file_cpp_flag="$(_dk_read_env CAC_ENABLE_CPP 2>/dev/null || true)"
    case "$file_cpp_flag" in
      1|true|True|TRUE|on|ON|yes|YES) env_cpp_on=1 ;;
      *) env_cpp_on=0 ;;
    esac

    env_container_name="$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)"
    if [[ -z "$env_container_name" ]]; then
      env_container_name="boris-main"
      env_updates+=("CAC_CONTAINER_NAME=${env_container_name}")
    fi
    env_net_name="$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)"
    if [[ -z "$env_net_name" ]]; then
      env_net_name="boris-net"
      env_updates+=("CAC_NET_CONTAINER_NAME=${env_net_name}")
    fi
    if [[ -z "$(_dk_read_env CAC_CONTAINER_RUNTIME_HOSTNAME 2>/dev/null || true)" ]]; then
      env_updates+=("CAC_CONTAINER_RUNTIME_HOSTNAME=${env_container_name}")
    fi
    env_lan_subnet="$(_dk_read_env CAC_LAN_SUBNET 2>/dev/null || true)"
    if [[ -z "$env_lan_subnet" ]]; then
      env_lan_subnet="192.168.188.0/24"
      env_updates+=("CAC_LAN_SUBNET=${env_lan_subnet}")
    fi
    if [[ -z "$(_dk_read_env CAC_GATEWAY_IP 2>/dev/null || true)" ]]; then
      env_updates+=("CAC_GATEWAY_IP=192.168.188.2")
    fi
    if [[ -z "$(_dk_read_env CAC_MAIN_IP 2>/dev/null || true)" ]]; then
      env_updates+=("CAC_MAIN_IP=192.168.188.10")
    fi
    env_proxy="$(_dk_read_env PROXY_URI 2>/dev/null || true)"
    env_proxy_kind="$(_dk_read_env CAC_PROXY_CONFIG_KIND 2>/dev/null || true)"
    if [[ -z "$env_proxy_kind" && -n "$env_proxy" ]]; then
      if [[ "$env_proxy" == "mihomo-chain://generated" ]] || [[ -n "$(_dk_read_env CAC_PROXY_CHAIN_SOURCE 2>/dev/null || true)" ]]; then
        env_proxy_kind="mihomo-chain"
      else
        env_proxy_kind="uri"
      fi
      env_updates+=("CAC_PROXY_CONFIG_KIND=${env_proxy_kind}")
    fi
    if [[ "$(_dk_read_env CAC_HOST_SSH_BIND 2>/dev/null || true)" == "localhost" ]]; then
      env_updates+=("CAC_HOST_SSH_BIND=127.0.0.1")
    fi
    if ! _dk_has_env CAC_DIRECT_DOMAIN_KEYWORDS; then
      env_updates+=("CAC_DIRECT_DOMAIN_KEYWORDS=")
    fi
    if ! _dk_has_env CAC_DOCKER_BUILD_LOCAL && _dk_can_build_local; then
      env_updates+=("CAC_DOCKER_BUILD_LOCAL=1")
    fi
    if [[ "${#env_updates[@]}" -gt 0 ]]; then
      local upd_keys=() item_kv=""
      for item_kv in "${env_updates[@]}"; do
        upd_keys+=("${item_kv%%=*}")
      done
      actions+=("[env] Backfill ${#env_updates[@]} missing dual-container default key(s): ${upd_keys[*]}")
    fi

    if [[ "$(_dk_read_env TUN_ADDRESS 2>/dev/null || true)" == "172.19.0.1/30" ]]; then
      need_tun_addr_migrate=1
      actions+=("[net] Migrate legacy default TUN_ADDRESS (172.19.0.1/30 -> 198.18.0.1/30) to avoid Docker bridge subnet overlap")
    fi

    # SSH password hardening
    local ssh_enabled="" ssh_pw=""
    ssh_enabled="$(_dk_read_env CAC_ENABLE_SSH 2>/dev/null || true)"
    ssh_enabled="${ssh_enabled:-1}"
    ssh_pw="$(_dk_read_env CAC_SSH_PASSWORD 2>/dev/null || true)"
    if [[ "$ssh_enabled" != "0" ]] && [[ -z "$ssh_pw" || "$ssh_pw" == "cherny" ]]; then
      need_ssh_pw_rotate=1
      actions+=("[security] Replace missing or legacy default SSH password ('cherny') with a strong random secret")
    fi

    # DinD mode & native Linux safety (inspect .env values directly so ambient shell env vars never skew migration)
    local file_dind_flag="" file_dind_mode="" file_dind_allow=""
    file_dind_flag="$(_dk_read_env CAC_ENABLE_DIND 2>/dev/null || true)"
    [[ -z "$file_dind_flag" ]] && file_dind_flag="1"
    env_dind_name="$(_dk_read_env CAC_DIND_CONTAINER_NAME 2>/dev/null || true)"
    env_dind_name="${env_dind_name:-boris-dind}"
    if [[ "$file_dind_flag" == "1" || "$file_dind_flag" == "true" ]]; then
      env_dind_on=1
      env_dind_subnet="$(_dk_read_env CAC_DIND_LAN_SUBNET 2>/dev/null || true)"
      env_dind_subnet="${env_dind_subnet:-192.168.189.0/24}"
      file_dind_mode="$(_dk_read_env CAC_DIND_MODE 2>/dev/null || true)"
      file_dind_allow="$(_dk_read_env CAC_DIND_ALLOW_LINUX_PRIVILEGED 2>/dev/null || true)"
      if [[ -n "$file_dind_mode" ]]; then
        env_dind_mode="$file_dind_mode"
      elif [[ "$host_os" == "linux" ]]; then
        env_dind_mode="rootless"
      else
        env_dind_mode="privileged"
      fi
      if [[ "$host_os" == "linux" && "$file_dind_mode" == "privileged" && "$file_dind_allow" != "1" && "$file_dind_allow" != "true" ]]; then
        need_dind_mode_fix=1
        env_dind_mode="rootless"
        actions+=("[security] Switch CAC_DIND_MODE from privileged to rootless on native Linux (or opt in via 'cac docker dind on --allow-linux-privileged')")
      fi
    else
      env_dind_on=0
    fi

    # Mihomo chain re-render check
    if [[ "$env_proxy_kind" == "mihomo-chain" ]]; then
      mihomo_source="$(_dk_read_env CAC_PROXY_CHAIN_SOURCE 2>/dev/null || true)"
      local existing_b64=""
      existing_b64="$(_dk_read_env CAC_SINGBOX_CONFIG_B64 2>/dev/null || true)"
      if [[ -n "$mihomo_source" && -f "$mihomo_source" ]]; then
        local direct_kw="" rendered=""
        direct_kw="$(_dk_effective_direct_keywords)"
        if [[ "$need_tun_addr_migrate" -eq 1 && -z "${TUN_ADDRESS:-}" ]]; then
          rendered="$(TUN_ADDRESS="198.18.0.1/30" _dk_render_mihomo_chain_b64 "$mihomo_source" "$direct_kw" 2>/dev/null || true)"
        else
          rendered="$(_dk_render_mihomo_chain_b64 "$mihomo_source" "$direct_kw" 2>/dev/null || true)"
        fi
        if [[ -n "$rendered" ]]; then
          IFS=$'\t' read -r mihomo_rendered_b64 mihomo_rendered_policy <<<"$rendered"
          if [[ -n "$mihomo_rendered_b64" && "$mihomo_rendered_b64" != "$existing_b64" ]]; then
            need_mihomo_rerender=1
            actions+=("[mihomo] Re-render sing-box TUN config from ${mihomo_source} for current gateway/LAN/direct rules")
          fi
        else
          warnings+=("Could not re-render Mihomo YAML (${mihomo_source}); keeping existing CAC_SINGBOX_CONFIG_B64.")
        fi
      else
        if ! _dk_migrate_check_b64_has_gateway_dns "$existing_b64"; then
          warnings+=("Mihomo YAML source (${mihomo_source:-unset}) is missing and saved CAC_SINGBOX_CONFIG_B64 lacks dual-container dns-in; re-run 'cac docker net proxy /path/to/config.yaml'.")
        fi
      fi
    fi

    # .env permissions
    local env_mode=""
    env_mode="$(_dk_migrate_file_mode "$audit_env_file" 2>/dev/null || true)"
    if [[ -n "$env_mode" && "$env_mode" != "0600" ]]; then
      need_env_chmod=1
      actions+=("[security] Tighten ${real_env_file} permissions from ${env_mode} to 0600")
    fi

    # .secrets sync
    local secrets_dir="" secrets_rc=0
    secrets_dir="$(_dk_secrets_dir)" || secrets_dir="${docker_dir}/.secrets"
    if [[ "$need_ssh_pw_rotate" -eq 1 || "$need_mihomo_rerender" -eq 1 ]]; then
      need_secrets_sync=1
      actions+=("[secrets] Sync isolated secret files (.secrets/net.env & .secrets/cac.env, mode 0600)")
    else
      _dk_migrate_secrets_need_sync "$secrets_dir" "$audit_env_file" "$docker_dir" || secrets_rc=$?
      if [[ "$secrets_rc" -eq 0 ]]; then
        need_secrets_sync=1
        actions+=("[secrets] Sync isolated secret files (.secrets/net.env & .secrets/cac.env, mode 0600)")
      elif [[ "$secrets_rc" -eq 2 ]]; then
        _err "Cannot audit .secrets sync because ${audit_env_file} failed to parse; refusing to overwrite secret files."
        return 1
      fi
    fi

    # Extra mounts compose sync (also inspect legacy ~/.cac-dist/docker/mounts.json if pending migration)
    local mounts_rc=0 audit_mounts_json="${docker_dir}/mounts.json"
    if [[ ! -f "$audit_mounts_json" && "$need_cac_dist_migrate" -eq 1 && -f "${HOME}/.cac-dist/docker/mounts.json" ]]; then
      audit_mounts_json="${HOME}/.cac-dist/docker/mounts.json"
    fi
    _dk_migrate_mounts_need_refresh "$audit_mounts_json" "${docker_dir}/docker-compose.mounts.yml" || mounts_rc=$?
    if [[ "$mounts_rc" -eq 0 ]]; then
      need_mounts_refresh=1
      actions+=("[mounts] Regenerate docker-compose.mounts.yml from mounts.json")
    elif [[ "$mounts_rc" -gt 1 ]]; then
      _err "Invalid mounts configuration in ${audit_mounts_json}"
      return 1
    fi

    # Data dir safety & legacy /root state hygiene (read from .env directly; audit source data dir if not yet migrated).
    runtime_user="$(_dk_read_env CAC_FAKE_USER 2>/dev/null || true)"
    runtime_user="${runtime_user:-cherny}"
    local file_data_raw=""
    file_data_raw="$(_dk_read_env CAC_DATA 2>/dev/null || true)"
    data_dir_abs="$(_dk_data_dir_abs "${file_data_raw:-./data}")" || return 1
    _dk_assert_safe_data_dir_path "$data_dir_abs" || return 1
    local audit_data_dir="$data_dir_abs"
    if [[ ! -d "$audit_data_dir" && "$audit_env_file" != "$real_env_file" ]]; then
      local src_data_candidate="${audit_env_file%/*}/data"
      [[ -d "$src_data_candidate" ]] && audit_data_dir="$src_data_candidate"
    fi

    if [[ -e "${audit_data_dir}/root/.cac-env" || -L "${audit_data_dir}/root/.cac-env" ]]; then
      need_root_cac_env_clean=1
      actions+=("[data] Remove obsolete legacy ${data_dir_abs}/root/.cac-env (root shells now use /etc/cac/root.env)")
    fi
    local r_item=""
    for r_item in .cac .claude .claude.json; do
      if [[ -L "${audit_data_dir}/root/${r_item}" ]]; then
        legacy_root_symlinks+=("$r_item")
      elif [[ -e "${audit_data_dir}/root/${r_item}" && ! -e "${audit_data_dir}/home/${runtime_user}/${r_item}" ]]; then
        has_legacy_root_state=1
      fi
    done
    if [[ "${#legacy_root_symlinks[@]}" -gt 0 ]]; then
      actions+=("[data] Remove ${#legacy_root_symlinks[@]} legacy symlink(s) under ${data_dir_abs}/root/")
    fi
    if [[ "$has_legacy_root_state" -eq 1 ]]; then
      warnings+=("Legacy Claude/cac data detected under ${data_dir_abs}/root/ — container startup will automatically migrate it into /home/${runtime_user}/ without data loss.")
    fi
  fi

  # ── Audit Phase 3: Containers, legacy sidecars & images ───────────
  local docker_ok=0 stack_exists=0 need_recreate=0
  local stack_ws=""
  local -a stack_reasons=()
  local -a legacy_sidecars=()
  local target_ws_image="$_dk_image" target_dind_img=""
  local old_image_candidates="" old_image_count=0

  if [[ "$has_env" -eq 1 && "$env_cpp_on" -eq 1 ]]; then
    if [[ "$need_cpp_image_update" -eq 1 ]]; then
      target_ws_image="$target_cpp_image_env"
    else
      target_ws_image="$(_dk_cpp_image_ref 2>/dev/null || printf '%s:%s\n' "$CAC_CPP_IMAGE_REPO" "$CAC_DOCKER_IMAGE_TAG")"
    fi
  fi
  if [[ "$has_env" -eq 1 && "$env_dind_on" -eq 1 ]]; then
    if [[ "$env_dind_mode" == "rootless" ]]; then
      if [[ "$need_dind_rootless_update" -eq 1 ]]; then
        target_dind_img="$target_dind_rootless_env"
      else
        target_dind_img="$(CAC_DIND_MODE=rootless _dk_dind_image_ref 2>/dev/null || printf '%s:%s\n' "$CAC_DIND_ROOTLESS_IMAGE_REPO" "$CAC_DOCKER_IMAGE_TAG")"
      fi
    else
      if [[ "$need_dind_image_update" -eq 1 ]]; then
        target_dind_img="$target_dind_image_env"
      else
        target_dind_img="$(CAC_DIND_MODE=privileged _dk_dind_image_ref 2>/dev/null || printf '%s:%s\n' "$CAC_DIND_IMAGE_REPO" "$CAC_DOCKER_IMAGE_TAG")"
      fi
    fi
  fi

  # Restore _dk_env_file now that all read-only .env/DinD reads are complete.
  _dk_env_file="$real_env_file"

  if [[ "$has_env" -eq 1 && -z "$env_proxy" ]]; then
    warnings+=("PROXY_URI is not configured in .env; skipping container recreation until you run 'cac docker setup'.")
  fi

  if [[ "$has_env" -eq 1 ]]; then
    if _dk_migrate_docker_available; then
      docker_ok=1
      local inspect_out="" line=""
      inspect_out="$(_dk_migrate_inspect_stack \
        "$env_container_name" "$env_net_name" "$env_dind_name" "$env_dind_on" "$env_dind_mode" \
        "$target_ws_image" "$_dk_net_image" "$target_dind_img" "$target_platform")"
      while IFS= read -r line; do
        case "$line" in
          EXISTS=1) stack_exists=1 ;;
          MAIN_WORKSPACE=*) stack_ws="${line#MAIN_WORKSPACE=}" ;;
          REASON=*) stack_reasons+=("${line#REASON=}") ;;
        esac
      done <<< "$inspect_out"

      local sidecar=""
      while IFS= read -r sidecar; do
        [[ -n "$sidecar" ]] && legacy_sidecars+=("$sidecar")
      done < <(_dk_migrate_find_legacy_sidecars "$env_container_name" "$env_net_name" "$env_dind_name" "$legacy_sidecar_names")

      if [[ "${#legacy_sidecars[@]}" -gt 0 ]]; then
        actions+=("[docker] Remove ${#legacy_sidecars[@]} legacy sidecar container(s): ${legacy_sidecars[*]}")
      fi

      local config_mutated=0
      if [[ "${#obsolete_keys_found[@]}" -gt 0 || "${#env_updates[@]}" -gt 0 || "$need_image_update" -eq 1 \
        || "$need_net_image_update" -eq 1 || "$need_dind_image_update" -eq 1 || "$need_dind_rootless_update" -eq 1 \
        || "$need_cpp_image_update" -eq 1 || "$need_ssh_pw_rotate" -eq 1 || "$need_dind_mode_fix" -eq 1 \
        || "$need_tun_addr_migrate" -eq 1 || "$need_mihomo_rerender" -eq 1 || "$need_secrets_sync" -eq 1 || "$need_mounts_refresh" -eq 1 ]]; then
        config_mutated=1
      fi

      if [[ "$no_restart" -eq 0 && -n "$env_proxy" ]]; then
        if [[ "$stack_exists" -eq 1 ]]; then
          if [[ "${#stack_reasons[@]}" -gt 0 || "$config_mutated" -eq 1 || "$force_rebuild" -eq 1 || "${#legacy_sidecars[@]}" -gt 0 ]]; then
            need_recreate=1
            local r=""
            for r in "${stack_reasons[@]+"${stack_reasons[@]}"}"; do
              actions+=("[docker] Container upgrade needed: ${r}")
            done
            if [[ "${#stack_reasons[@]}" -eq 0 && "$config_mutated" -eq 1 ]]; then
              actions+=("[docker] Recreate running/existing stack to apply migrated configuration")
            fi
            if [[ "$force_rebuild" -eq 1 ]]; then
              actions+=("[docker] Force local image rebuild (--rebuild) and recreate stack")
            fi
          fi
        elif [[ "$force_rebuild" -eq 1 ]]; then
          actions+=("[docker] Force local image rebuild (--rebuild)")
        fi
      elif [[ "$stack_exists" -eq 1 && ( "${#stack_reasons[@]}" -gt 0 || "$config_mutated" -eq 1 ) ]]; then
        warnings+=("--no-restart set: existing containers will keep old runtime until you run 'cac migrate' or 'cac docker restart'.")
      fi

      if old_image_candidates="$(
        CAC_DOCKER_IMAGE="$_dk_image" \
        CAC_NET_IMAGE="$_dk_net_image" \
        CAC_CPP_IMAGE="${target_cpp_image_env:-$target_ws_image}" \
        CAC_DIND_IMAGE="${target_dind_image_env:-$target_dind_img}" \
        CAC_DIND_ROOTLESS_IMAGE="${target_dind_rootless_env:-$target_dind_img}" \
        _dk_project_image_cleanup_candidates retain
      )"; then
        if [[ -n "$old_image_candidates" ]]; then
          old_image_count="$(printf '%s\n' "$old_image_candidates" | grep -c . || true)"
          if [[ "$cleanup_images" -eq 1 ]]; then
            actions+=("[docker] Remove ${old_image_count} unused old project Docker image(s)")
          fi
        fi
      else
        if [[ "$cleanup_images" -eq 1 ]]; then
          _err "Failed to query Docker images for --cleanup-images."
          return 1
        fi
        warnings+=("Could not query local Docker images for old-image cleanup check.")
      fi
    else
      if [[ "$force_rebuild" -eq 1 ]]; then
        _err "Docker daemon is not reachable; cannot run --rebuild."
        return 1
      fi
      if [[ "$no_restart" -eq 0 ]]; then
        warnings+=("Docker daemon is not reachable; skipping container inspection/recreation. Start Docker and re-run 'cac migrate' later.")
      fi
    fi
  fi

  # Native Linux Ubuntu 24.04+ AppArmor unprivileged userns advisory
  local aa_userns_path="${CAC_APPARMOR_USERNS_SYSCTL_PATH:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"
  if [[ "$host_os" == "linux" && -r "$aa_userns_path" ]]; then
    local aa_userns=""
    aa_userns="$(tr -d '[:space:]' < "$aa_userns_path" 2>/dev/null || true)"
    if [[ "$aa_userns" == "1" ]]; then
      warnings+=("Host kernel has kernel.apparmor_restrict_unprivileged_userns=1 (Ubuntu 24.04+ default), which blocks rootless DinD and in-container agy auto mode; persist fix with: echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-cac-userns.conf && sudo sysctl -p /etc/sysctl.d/99-cac-userns.conf")
    fi
  fi

  # Resolve & pre-validate workspace before touching anything if recreation is planned.
  local target_workspace=""
  if [[ "$need_recreate" -eq 1 ]]; then
    if [[ -n "$workspace_opt" ]]; then
      target_workspace="$(CAC_WORKSPACE_HOST="$workspace_opt" _dk_workspace_host_abs 2>/dev/null || true)"
      if [[ -z "$target_workspace" ]]; then
        _err "Specified --workspace directory does not exist: ${workspace_opt}"
        return 1
      fi
    elif [[ -n "${CAC_WORKSPACE_HOST:-}" ]]; then
      target_workspace="$(_dk_workspace_host_abs 2>/dev/null || true)"
    elif [[ -n "$stack_ws" && -d "$stack_ws" ]]; then
      target_workspace="$stack_ws"
    else
      target_workspace="$(_dk_workspace_host_abs 2>/dev/null || true)"
    fi
    if [[ -z "$target_workspace" ]]; then
      if [[ "$dry_run" -eq 1 ]]; then
        warnings+=("Cannot determine a valid /workspace directory; pass --workspace <dir> when running 'cac migrate'.")
      else
        _err "Cannot determine a valid /workspace directory for container recreation; pass --workspace <dir>."
        return 1
      fi
    elif ! _dk_validate_host_mount_path "$target_workspace" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null 2>&1; then
      if [[ "$dry_run" -eq 1 ]]; then
        warnings+=("Resolved /workspace (${target_workspace}) is not a safe project mount path; pass --workspace /path/to/project when running 'cac migrate'.")
      else
        _dk_assert_safe_host_mount_path "$target_workspace" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || true
        _info "Pass \033[1m--workspace /path/to/project\033[0m (or CAC_ALLOW_UNSAFE_WORKSPACE=1) to recreate the container safely."
        return 1
      fi
    fi
  fi

  # ── Present Audit Plan ───────────────────────────────────────────
  echo ""
  printf "\033[1mcac migrate\033[0m (target version: v%s, platform: %s)\n" "$CAC_VERSION" "$target_platform"
  echo ""

  if [[ "$has_env" -eq 0 ]]; then
    _info "No Docker .env found under ${docker_dir} (fresh install or clipboard-only client)."
  else
    _info "Docker dir: ${docker_dir}"
    _info "Data dir:   ${data_dir_abs} (preserved untouched)"
    [[ "$need_recreate" -eq 1 && -n "$target_workspace" ]] && _info "Workspace:  ${target_workspace} -> /workspace"
  fi

  local w=""
  for w in "${warnings[@]+"${warnings[@]}"}"; do
    _warn "$w"
  done

  if [[ "${#actions[@]}" -eq 0 ]]; then
    echo ""
    _ok "Everything is already up to date — no migration needed."
    if [[ "$old_image_count" -gt 0 && "$no_cleanup" -eq 0 ]]; then
      _info "Found ${old_image_count} unused old project Docker image(s). Run \033[1mcac migrate --cleanup-images\033[0m to prune them."
    fi
    return 0
  fi

  echo ""
  printf "\033[1mMigration Plan (%d item%s)\033[0m\n" "${#actions[@]}" "$([[ "${#actions[@]}" -eq 1 ]] || printf 's')"
  local act=""
  for act in "${actions[@]}"; do
    printf "  • %s\n" "$act"
  done
  echo ""

  if [[ "$dry_run" -eq 1 ]]; then
    _ok "Dry run complete — ${#actions[@]} item(s) would be migrated. No changes made."
    return 0
  fi

  if [[ "$assume_yes" -eq 0 && -t 0 ]]; then
    if ! _dk_prompt_yes_no "Proceed with migration (config will be backed up first)?" "Y"; then
      _info "Migration cancelled."
      return 0
    fi
    echo ""
  fi

  # Snapshot existing owned Compose project BEFORE Phase 1 relinks ~/.cac/docker or removes ~/.cac-dist,
  # so non-default project names (and their DinD data volumes) are preserved across layout migration.
  local pre_migrate_proj=""
  if [[ "$docker_ok" -eq 1 ]]; then
    local -a pre_owned_dirs=()
    [[ -e "${cac_home}/docker" || -L "${cac_home}/docker" ]] && pre_owned_dirs+=(--extra-dir "${cac_home}/docker")
    [[ -d "${HOME}/.cac-dist/docker" ]] && pre_owned_dirs+=(--extra-dir "${HOME}/.cac-dist/docker")
    [[ -d "$source_docker" ]] && pre_owned_dirs+=(--extra-dir "$source_docker")
    pre_migrate_proj="$(_dk_existing_compose_project --include-dind ${pre_owned_dirs[@]+"${pre_owned_dirs[@]}"} 2>/dev/null || true)"
  fi

  # ── Execute Phase 1: Host layout & legacy entrypoints ────────────
  if [[ "$manage_layout" -eq 1 ]]; then
    if [[ "$need_docker_link" -eq 1 ]]; then
      _info "Migrating ~/.cac/docker into ~/.cac/source/docker..."
      _dk_migrate_canonicalize_docker_link || return 1
      docker_dir="$(_docker_dir)"
      _dk_env_file="${docker_dir}/.env"
      _dk_compose_base=(-f "${docker_dir}/docker-compose.yml")
      if [[ -f "$_dk_env_file" ]]; then
        local refreshed_data_raw=""
        refreshed_data_raw="$(_dk_read_env CAC_DATA 2>/dev/null || true)"
        data_dir_abs="$(_dk_data_dir_abs "${refreshed_data_raw:-./data}")"
      fi
      _ok "Linked ~/.cac/docker -> ~/.cac/source/docker"
    fi

    if [[ "$need_cac_dist_migrate" -eq 1 ]]; then
      local st_item="" dist_items_out=""
      local -a dist_items=()
      if ! dist_items_out="$(_dk_migrate_docker_state_items "${HOME}/.cac/source" "${HOME}/.cac-dist/docker")"; then
        _err "Failed to enumerate preserved state in legacy ~/.cac-dist/docker"
        return 1
      fi
      while IFS= read -r st_item; do
        [[ -n "$st_item" ]] && dist_items+=("$st_item")
      done <<< "$dist_items_out"
      for st_item in "${dist_items[@]+"${dist_items[@]}"}"; do
        mkdir -p "$(dirname "${docker_dir}/${st_item}")" || return 1
        _dk_migrate_copy_missing_state_item "${HOME}/.cac-dist/docker/${st_item}" "${docker_dir}/${st_item}" || return 1
      done
      _ok "Migrated state from legacy ~/.cac-dist/docker"
    fi

    if [[ "$need_cac_dist_remove" -eq 1 ]]; then
      chmod -R u+rwX "${HOME}/.cac-dist" 2>/dev/null || true
      rm -rf "${HOME}/.cac-dist" || { _err "Failed to remove legacy ~/.cac-dist"; return 1; }
      _ok "Removed obsolete legacy ~/.cac-dist"
    fi

    if [[ "$need_legacy_bin_remove" -eq 1 ]]; then
      rm -f "${HOME}/bin/cac" || { _err "Failed to remove legacy ~/bin/cac symlink"; return 1; }
      _ok "Removed legacy symlink ~/bin/cac"
    fi

    if [[ "$need_rc_update" -eq 1 && -n "$rc_file" ]]; then
      _dk_migrate_update_rc_file "$rc_file" || return 1
      _ok "Updated PATH block in ${rc_file}"
    fi
  fi

  # ── Execute Phase 2: Backup + .env / secrets / mounts / data ─────
  local backup_dir="" ssh_password_rotated=0
  if [[ "$has_env" -eq 1 && -f "$_dk_env_file" ]]; then
    backup_dir="$(_dk_migrate_backup_config "$docker_dir")" || {
      _err "Failed to back up existing Docker config before migration"
      return 1
    }
    [[ -n "$backup_dir" ]] && _ok "Backed up config to ${backup_dir}"

    local caller_ws="" caller_ws_set=0
    if [[ -n "${CAC_WORKSPACE_HOST+x}" ]]; then
      caller_ws="$CAC_WORKSPACE_HOST"
      caller_ws_set=1
    fi
    local -a migrate_env_ops=()
    local -a migrate_env_notes=()
    local ok_del=""
    for ok_del in "${obsolete_keys_found[@]+"${obsolete_keys_found[@]}"}"; do
      migrate_env_ops+=(del "$ok_del")
    done
    if [[ "${#obsolete_keys_found[@]}" -gt 0 ]]; then
      migrate_env_notes+=("Removed ${#obsolete_keys_found[@]} obsolete legacy .env key(s)")
    fi
    if [[ "$need_image_update" -eq 1 ]]; then
      migrate_env_ops+=(set CAC_DOCKER_IMAGE "$target_image")
      migrate_env_notes+=("Updated CAC_DOCKER_IMAGE -> ${target_image}")
    fi
    if [[ "$need_net_image_update" -eq 1 ]]; then
      migrate_env_ops+=(set CAC_NET_IMAGE "$target_net_image")
      migrate_env_notes+=("Updated CAC_NET_IMAGE -> ${target_net_image}")
    fi
    if [[ "$need_dind_image_update" -eq 1 ]]; then
      migrate_env_ops+=(set CAC_DIND_IMAGE "$target_dind_image_env")
      migrate_env_notes+=("Updated CAC_DIND_IMAGE -> ${target_dind_image_env}")
    fi
    if [[ "$need_dind_rootless_update" -eq 1 ]]; then
      migrate_env_ops+=(set CAC_DIND_ROOTLESS_IMAGE "$target_dind_rootless_env")
      migrate_env_notes+=("Updated CAC_DIND_ROOTLESS_IMAGE -> ${target_dind_rootless_env}")
    fi
    if [[ "$need_cpp_image_update" -eq 1 ]]; then
      migrate_env_ops+=(set CAC_CPP_IMAGE "$target_cpp_image_env")
      migrate_env_notes+=("Updated CAC_CPP_IMAGE -> ${target_cpp_image_env}")
    fi
    if [[ "${#env_updates[@]}" -gt 0 ]]; then
      local kv="" uk="" uv=""
      for kv in "${env_updates[@]}"; do
        uk="${kv%%=*}"
        uv="${kv#*=}"
        migrate_env_ops+=(set "$uk" "$uv")
      done
      migrate_env_notes+=("Backfilled ${#env_updates[@]} dual-container default key(s) in .env")
    fi
    if [[ "$need_ssh_pw_rotate" -eq 1 ]]; then
      local new_ssh_pw=""
      new_ssh_pw="$(_dk_random_secret)" || return 1
      migrate_env_ops+=(set CAC_SSH_PASSWORD "$new_ssh_pw")
      ssh_password_rotated=1
      migrate_env_notes+=("Rotated legacy/empty SSH password (view with: cac docker ssh-password)")
    fi
    if [[ "$need_dind_mode_fix" -eq 1 ]]; then
      migrate_env_ops+=(set CAC_DIND_MODE "rootless" del CAC_DIND_ALLOW_LINUX_PRIVILEGED)
      migrate_env_notes+=("Switched CAC_DIND_MODE -> rootless for native Linux host")
    fi
    if [[ "$need_tun_addr_migrate" -eq 1 ]]; then
      migrate_env_ops+=(set TUN_ADDRESS "198.18.0.1/30")
      migrate_env_notes+=("Updated legacy TUN_ADDRESS -> 198.18.0.1/30")
    fi
    if [[ "$need_mihomo_rerender" -eq 1 && -n "$mihomo_rendered_b64" ]]; then
      migrate_env_ops+=(set CAC_SINGBOX_CONFIG_B64 "$mihomo_rendered_b64")
      [[ -n "$mihomo_rendered_policy" ]] && migrate_env_ops+=(set CAC_PROXY_CHAIN_POLICY "$mihomo_rendered_policy")
      migrate_env_notes+=("Re-rendered Mihomo sing-box TUN config")
    fi
    if [[ "${#migrate_env_ops[@]}" -gt 0 ]]; then
      _dk_write_env_batch "${migrate_env_ops[@]}" || return 1
      [[ "$caller_ws_set" -eq 1 ]] && export CAC_WORKSPACE_HOST="$caller_ws"
      local note=""
      for note in "${migrate_env_notes[@]}"; do
        _ok "$note"
      done
    fi

    if [[ "$need_env_chmod" -eq 1 ]]; then
      chmod 0600 "$_dk_env_file" || return 1
      _ok "Set ${_dk_env_file} mode to 0600"
    fi

    if [[ "$need_mounts_refresh" -eq 1 ]]; then
      _dk_mounts_refresh_compose || return 1
      _ok "Regenerated docker-compose.mounts.yml"
    fi

    if [[ "$need_secrets_sync" -eq 1 ]]; then
      _dk_sync_secret_files || return 1
      _ok "Synced isolated secret files under $(_dk_secrets_dir)"
    fi

    if [[ "$need_root_cac_env_clean" -eq 1 ]]; then
      rm -f "${data_dir_abs}/root/.cac-env" || true
      _ok "Removed stale ${data_dir_abs}/root/.cac-env"
    fi
    if [[ "${#legacy_root_symlinks[@]}" -gt 0 ]]; then
      local sl=""
      for sl in "${legacy_root_symlinks[@]}"; do
        [[ -L "${data_dir_abs}/root/${sl}" ]] && rm -f "${data_dir_abs}/root/${sl}"
      done
      _ok "Removed ${#legacy_root_symlinks[@]} legacy symlink(s) under ${data_dir_abs}/root/"
    fi
  fi

  # ── Execute Phase 3: Images & container stack recreation ─────────
  local recreated=0
  if [[ "$has_env" -eq 1 && "$docker_ok" -eq 1 ]]; then
    _dk_init || return 1
    _dk_load_env

    # Run host AppArmor/rootless DinD preflight BEFORE heavy image pull/build so Linux hosts fail fast.
    if [[ "$need_recreate" -eq 1 && "$env_dind_on" -eq 1 ]] \
      && declare -F _dk_dind_preflight_rootless_host >/dev/null 2>&1; then
      local preflight_nonint="${CAC_NONINTERACTIVE:-0}"
      [[ "$assume_yes" -eq 1 ]] && preflight_nonint=1
      CAC_NONINTERACTIVE="$preflight_nonint" _dk_dind_preflight_rootless_host "$env_dind_mode" || return 1
    fi

    if [[ "$need_recreate" -eq 1 || ( "$force_rebuild" -eq 1 && "$no_restart" -eq 0 ) ]]; then
      # Prepare target images BEFORE stopping the existing container so a build/pull failure leaves it intact.
      if [[ "$force_rebuild" -eq 1 ]]; then
        if ! _dk_can_build_local; then
          _err "Cannot run --rebuild: local Dockerfiles/build context are not available in this installation"
          return 1
        fi
        CAC_DOCKER_REBUILD=1 _dk_build_runtime_image_locally || return 1
      elif _dk_should_build_local; then
        _dk_build_runtime_image_locally || return 1
      else
        _dk_prepare_pinned_runtime_image || return 1
      fi
    fi

    if [[ "${#legacy_sidecars[@]}" -gt 0 ]]; then
      local sc=""
      for sc in "${legacy_sidecars[@]}"; do
        _info "Removing legacy sidecar container: ${sc}"
        _dk_host_docker rm -f "$sc" >/dev/null 2>&1 || true
      done
    fi

    if [[ "$need_recreate" -eq 1 ]]; then
      local _dk_pinned_compose_project=""
      _dk_preserve_existing_compose_project --best-effort --include-dind || return 1
      _dk_pinned_compose_project="$_dk_preserved_compose_project"
      if [[ -z "$_dk_pinned_compose_project" && -n "$pre_migrate_proj" && -z "$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)" ]]; then
        _dk_persist_compose_project_if_needed "$pre_migrate_proj" 1
        if [[ "$pre_migrate_proj" != "$(_dk_default_compose_project)" ]]; then
          _dk_pinned_compose_project="$pre_migrate_proj"
        fi
      fi
      local snapshot=""
      snapshot="$(_dk_recovery_snapshot 2>/dev/null)" || snapshot=""
      _dk_port_stop_all
      _dk_clip_stop --quiet || true
      _info "Stopping existing containers (preserving ${data_dir_abs})..."
      CAC_WORKSPACE_HOST="$target_workspace" _dk_compose down --remove-orphans >/dev/null 2>&1 || true
      # Remove legacy containers that may belong to an older Compose project name (e.g. v0.1.x claude-docker).
      local cname=""
      for cname in "$env_container_name" "$env_net_name" "$env_dind_name"; do
        [[ -n "$cname" ]] || continue
        if _dk_host_docker inspect "$cname" >/dev/null 2>&1; then
          _dk_host_docker rm -f "$cname" >/dev/null 2>&1 || true
        fi
      done
      _dk_migrate_cleanup_conflicting_networks "$env_lan_subnet" "$env_dind_subnet" "$docker_dir"

      _dk_prepare_host_ports "" || return 1
      _info "Starting migrated stack with workspace: \033[1m${target_workspace}\033[0m -> /workspace"
      if CAC_WORKSPACE_HOST="$target_workspace" _dk_compose up -d --force-recreate --remove-orphans &&
         CAC_WORKSPACE_HOST="$target_workspace" _dk_wait_runtime_ready; then
        recreated=1
        _ok "Migrated stack is up and healthy"
        _dk_clip_autostart_if_supported
      else
        _err "Migrated container did not finish initialization"
        _dk_abort_startup
        _dk_recover_stack "$snapshot" || true
        return 1
      fi
    fi
  fi

  # ── Execute Phase 4: Verification & old image cleanup ────────────
  local check_rc=0
  if [[ "$recreated" -eq 1 && "$no_check" -eq 0 ]]; then
    echo ""
    _info "Running post-migration verification (cac docker check)..."
    _dk_cmd_check || check_rc=$?
  fi

  _dk_migrate_cleanup_after_check "$check_rc" "$docker_ok" "$no_cleanup" "$cleanup_images" "$assume_yes" || return 1

  # ── Summary ──────────────────────────────────────────────────────
  echo ""
  if [[ "$check_rc" -eq 0 ]]; then
    _ok "Migration complete"
  else
    _warn "Migration finished, but 'cac docker check' reported issue(s) — review the output above."
  fi
  [[ -n "$backup_dir" ]] && _info "Config backup: \033[1m${backup_dir}\033[0m"
  if [[ "$ssh_password_rotated" -eq 1 ]]; then
    _info "New SSH password: run \033[1mcac docker ssh-password\033[0m to reveal"
  fi
  if [[ "$has_env" -eq 1 ]]; then
    local root_pw="" root_hash=""
    root_pw="$(_dk_read_env CAC_ROOT_PASSWORD 2>/dev/null || true)"
    root_hash="$(_dk_read_env CAC_ROOT_PASSWORD_HASH 2>/dev/null || true)"
    if [[ -z "$root_pw" && -z "$root_hash" ]]; then
      _info "Root/sudo note: passwordless sudo is disabled; use \033[1mcac docker root\033[0m from host (or set a root password via \033[1mcac docker setup\033[0m)."
    fi
    if [[ "$recreated" -eq 1 ]]; then
      _info "Enter with:    \033[1mcac docker enter\033[0m"
    elif [[ "$stack_exists" -eq 0 ]]; then
      _info "Next:          run \033[1mcac docker start\033[0m from your project directory"
    elif [[ "$no_restart" -eq 1 ]]; then
      _info "Next:          run \033[1mcac migrate\033[0m (or \033[1mcac docker restart\033[0m from your workspace) to recreate containers"
    fi
  else
    _info "Next:          run \033[1mcac docker setup\033[0m (Docker host) or \033[1mcac clip start --ssh ...\033[0m (remote client)"
  fi
  return "$check_rc"
}

_dk_migrate_cleanup_after_check() {
  local docker_ok="$2" no_cleanup="$3" cleanup_images="$4" assume_yes="$5"
  if (( $1 != 0 )); then
    _warn "Verification failed. Keeping all prior images for recovery."
    return 0
  elif [[ "$docker_ok" -eq 1 && "$no_cleanup" -eq 0 ]]; then
    if [[ "$cleanup_images" -eq 1 ]]; then
      _dk_cleanup_project_images_now
    elif [[ "$assume_yes" -eq 0 && -t 0 ]]; then
      _dk_prompt_cleanup_project_images
    else
      local rem_candidates="" rem_count=0
      if rem_candidates="$(_dk_project_image_cleanup_candidates retain)"; then
        if [[ -n "$rem_candidates" ]]; then
          rem_count="$(printf '%s\n' "$rem_candidates" | grep -c . || true)"
          _info "Found ${rem_count} unused old project Docker image(s). Run \033[1mcac migrate --cleanup-images\033[0m to remove them."
        fi
      else
        _warn "Could not query local Docker images for post-migration cleanup summary."
      fi
    fi
  fi
}
