#!/usr/bin/env bash
# install.sh — cac-docker-claude installer
set -euo pipefail

CAC_HOME="${HOME}/.cac"
BIN_DIR="${CAC_HOME}/bin"
SOURCE_DIR="${CAC_HOME}/source"
LEGACY_BIN="${HOME}/bin/cac"
LEGACY_DIST_DIR="${HOME}/.cac-dist"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P || pwd -P)"

green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
cyan()   { printf '\033[36m%s\033[0m\n' "$*"; }

wait_with_progress() {
  local label="$1" pid="$2" interval="${CAC_INSTALL_PROGRESS_INTERVAL:-5}" elapsed=0 rc=0
  [[ "$interval" =~ ^[0-9]+$ && "$interval" -gt 0 ]] || interval=5
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    elapsed=$((elapsed + 1))
    if (( elapsed % interval == 0 )); then
      cyan "  ${label} still running (${elapsed}s)"
    fi
  done
  if wait "$pid"; then
    green "✓ ${label}"
    return 0
  fi
  rc=$?
  red "✗ ${label}"
  return "$rc"
}

usage() {
  cat <<'EOF'
Usage: bash install.sh [options]

Install cac-docker-claude from the current source tree.

Options:
  --local    Accepted for compatibility (default)
  --yes      Non-interactive install (default)
  -h, --help Show this help

Install layout:
  ~/.cac/source            Full source tree (cac, src/, docker/)
  ~/.cac/docker         -> ~/.cac/source/docker
  ~/.cac/bin/cac        -> ~/.cac/source/cac
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --local|--yes|--skip-identity|--force-identity|--no-build) shift ;;
      -h|--help) usage; exit 0 ;;
      *)
        red "error: unknown argument: $1"
        usage
        exit 1
        ;;
    esac
  done
}

verify_source_tree() {
  [[ -f "${SCRIPT_DIR}/cac" && -f "${SCRIPT_DIR}/src/main.sh" && -d "${SCRIPT_DIR}/src" && -f "${SCRIPT_DIR}/docker/docker-compose.yml" ]] || {
    red "error: install.sh must be run from a valid cac-docker-claude source tree"
    red "hint: for remote installation, use scripts/install-stable.sh from a GitHub release"
    exit 1
  }
  bash -n "${SCRIPT_DIR}/cac" "${SCRIPT_DIR}/src/main.sh" || {
    red "error: source tree failed shell syntax check before install"
    exit 1
  }
  CAC_ROOT="${SCRIPT_DIR}" bash "${SCRIPT_DIR}/cac" --help >/dev/null || {
    red "error: staged cac entrypoint failed self-check before install"
    exit 1
  }
}

detect_host_platform() {
  local raw_os raw_arch host_os host_arch docker_platform
  raw_os="$(uname -s)"
  raw_arch="$(uname -m)"
  case "$raw_os" in
    Darwin) host_os="macos" ;;
    Linux)  host_os="linux" ;;
    *)
      red "error: unsupported host OS: ${raw_os} (supported: macOS, Linux)"
      exit 1
      ;;
  esac
  case "$raw_arch" in
    x86_64|amd64)
      if [[ "$host_os" == "macos" && "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
        host_arch="arm64"
      else
        host_arch="amd64"
      fi
      ;;
    arm64|aarch64) host_arch="arm64" ;;
    *)
      red "error: unsupported host architecture: ${raw_arch}"
      exit 1
      ;;
  esac
  if [[ -n "${CAC_DOCKER_PLATFORM:-}" ]]; then
    docker_platform="$CAC_DOCKER_PLATFORM"
  elif [[ "$host_os" == "linux" ]]; then
    docker_platform="linux/amd64"
  elif [[ "$host_arch" == "arm64" ]]; then
    docker_platform="linux/arm64"
  else
    docker_platform="linux/amd64"
  fi
  cyan "Host platform: ${host_os}/${host_arch} (Docker image: ${docker_platform})"
}

safe_rm_path() {
  local path="$1"
  [[ -e "$path" || -L "$path" ]] || return 0
  [[ -L "$path" ]] || chmod -R u+rwX "$path" 2>/dev/null || true
  rm -rf "$path" 2>/dev/null
}

normalize_copy_permissions() {
  local path="$1"
  [[ -e "$path" && ! -L "$path" ]] || return 0
  chmod -R u+rwX "$path" 2>/dev/null || true
}

cleanup_state_dir() {
  local path="$1"
  [[ -n "$path" ]] || return 0
  if ! safe_rm_path "$path"; then
    yellow "Preserved Docker state backup: ${path}"
    yellow "Cleanup skipped because some migrated files are not removable by the current user."
  fi
}

copy_if_present() {
  local src="$1" dst="$2" label="${3:-}" parent base tmp
  [[ -e "$src" || -L "$src" ]] || return 0
  parent="$(dirname "$dst")"
  base="$(basename "$dst")"
  tmp="${parent}/.${base}.$$.new"
  mkdir -p "$parent"
  safe_rm_path "$tmp" || return 1
  if [[ -n "$label" ]]; then
    echo "$label ..."
    cp -R "$src" "$tmp" &
    if ! wait_with_progress "$label" "$!"; then
      safe_rm_path "$tmp" || true
      return 1
    fi
  elif ! cp -R "$src" "$tmp"; then
    safe_rm_path "$tmp" || true
    return 1
  fi
  normalize_copy_permissions "$tmp"
  safe_rm_path "$dst" || return 1
  mv "$tmp" "$dst"
}

docker_state_exists() {
  local dir="$1" item
  for item in .env .secrets data mounts.json docker-compose.mounts.yml; do
    [[ -e "${dir}/${item}" || -L "${dir}/${item}" ]] && return 0
  done
  return 1
}

install_source_tree() {
  local src_real dst_real=""
  src_real="$(cd "$SCRIPT_DIR" && pwd -P)"
  [[ -d "$SOURCE_DIR" ]] && dst_real="$(cd "$SOURCE_DIR" && pwd -P)"
  if [[ "$src_real" == "$dst_real" ]]; then
    cyan "Using existing source tree at ${SOURCE_DIR}"
    chmod +x "${SOURCE_DIR}/cac"
    return 0
  fi

  mkdir -p "$CAC_HOME"
  echo "Installing full source tree ..."
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete \
      --exclude '.git/' \
      --exclude '.github/' \
      --exclude '.gitignore' \
      --exclude 'tests/' \
      --exclude '.cac/' \
      --exclude '.cac-dist/' \
      --exclude 'cac-clip/dist/' \
      --exclude 'cac-clip/cac-clip' \
      --exclude 'cac-clip/cac-clip.exe' \
      --exclude 'cac-ebpf/dist/' \
      --exclude 'cac-ebpf/cac-ebpf' \
      --exclude 'dist/' \
      --exclude 'release/' \
      --exclude 'docker/.env' \
      --exclude 'docker/.secrets/' \
      --exclude 'docker/mounts.json' \
      --exclude 'docker/docker-compose.mounts.yml' \
      --exclude 'docker/data/' \
      --exclude '__pycache__/' \
      --exclude '*.pyc' \
      --exclude '*.pyo' \
      --exclude '.DS_Store' \
      "${SCRIPT_DIR}/" "${SOURCE_DIR}/" &
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "${SCRIPT_DIR}" "${SOURCE_DIR}" <<'PY' &
import fnmatch, os, shutil, sys

src_root, dst_root = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
exclude_dirs = {
    ".git", ".github", "tests", ".cac", ".cac-dist",
    "cac-clip/dist", "cac-ebpf/dist", "dist", "release",
    "docker/.secrets", "docker/data",
}
exclude_files = {
    ".gitignore", "cac-clip/cac-clip", "cac-clip/cac-clip.exe",
    "cac-ebpf/cac-ebpf", "docker/.env", "docker/mounts.json",
    "docker/docker-compose.mounts.yml",
}
exclude_name_patterns = ("*.pyc", "*.pyo", ".DS_Store")

def is_excluded(rel: str, is_dir: bool) -> bool:
    parts = rel.split("/")
    if "__pycache__" in parts:
        return True
    name = parts[-1]
    if any(fnmatch.fnmatch(name, pat) for pat in exclude_name_patterns):
        return True
    if is_dir and rel in exclude_dirs:
        return True
    if not is_dir and rel in exclude_files:
        return True
    return False

os.makedirs(dst_root, exist_ok=True)
expected_dirs = {""}
expected_files = set()

for root, dirs, files in os.walk(src_root, topdown=True, followlinks=False):
    rel_dir = os.path.relpath(root, src_root).replace(os.sep, "/")
    if rel_dir == ".":
        rel_dir = ""
    kept_dirs = []
    for d in dirs:
        r = f"{rel_dir}/{d}" if rel_dir else d
        if is_excluded(r, True):
            continue
        src_d = os.path.join(root, d)
        dst_d = os.path.join(dst_root, r)
        if os.path.islink(src_d):
            expected_files.add(r)
            if os.path.isdir(dst_d) and not os.path.islink(dst_d):
                shutil.rmtree(dst_d)
            elif os.path.lexists(dst_d):
                os.unlink(dst_d)
            os.symlink(os.readlink(src_d), dst_d)
        else:
            expected_dirs.add(r)
            if os.path.islink(dst_d) or (os.path.exists(dst_d) and not os.path.isdir(dst_d)):
                os.unlink(dst_d)
            os.makedirs(dst_d, exist_ok=True)
            shutil.copystat(src_d, dst_d, follow_symlinks=False)
            kept_dirs.append(d)
    dirs[:] = kept_dirs
    for f in files:
        r = f"{rel_dir}/{f}" if rel_dir else f
        if is_excluded(r, False):
            continue
        expected_files.add(r)
        src_f = os.path.join(root, f)
        dst_f = os.path.join(dst_root, r)
        os.makedirs(os.path.dirname(dst_f), exist_ok=True)
        if os.path.islink(src_f):
            if os.path.isdir(dst_f) and not os.path.islink(dst_f):
                shutil.rmtree(dst_f)
            elif os.path.lexists(dst_f):
                os.unlink(dst_f)
            os.symlink(os.readlink(src_f), dst_f)
        else:
            if os.path.isdir(dst_f) and not os.path.islink(dst_f):
                shutil.rmtree(dst_f)
            elif os.path.islink(dst_f):
                os.unlink(dst_f)
            shutil.copy2(src_f, dst_f)

# Delete stale non-excluded paths in dst_root (preserving excluded state like docker/.env & docker/data/).
for root, dirs, files in os.walk(dst_root, topdown=True, followlinks=False):
    rel_dir = os.path.relpath(root, dst_root).replace(os.sep, "/")
    if rel_dir == ".":
        rel_dir = ""
    kept_dirs = []
    for d in dirs:
        r = f"{rel_dir}/{d}" if rel_dir else d
        dst_d = os.path.join(root, d)
        if is_excluded(r, True):
            continue
        if os.path.islink(dst_d):
            if r not in expected_files:
                os.unlink(dst_d)
        elif r not in expected_dirs:
            shutil.rmtree(dst_d)
        else:
            kept_dirs.append(d)
    dirs[:] = kept_dirs
    for f in files:
        r = f"{rel_dir}/{f}" if rel_dir else f
        if is_excluded(r, False):
            continue
        if r not in expected_files:
            os.unlink(os.path.join(root, f))
PY
  else
    echo "error: either rsync or python3 is required to install source tree" >&2
    return 1
  fi
  wait_with_progress "Installing full source tree" "$!"
  chmod +x "${SOURCE_DIR}/cac"
}

link_entrypoints() {
  mkdir -p "$BIN_DIR"
  ln -sfn "${SOURCE_DIR}/cac" "${BIN_DIR}/cac"

  # Keep pre-existing legacy symlinks working during upgrades without creating ~/bin or ~/.cac-dist on fresh installs.
  if [[ -L "$LEGACY_BIN" ]]; then
    ln -sfn "${SOURCE_DIR}/cac" "$LEGACY_BIN"
  fi
  if [[ -d "$LEGACY_DIST_DIR" ]]; then
    ln -sfn "${SOURCE_DIR}/cac" "${LEGACY_DIST_DIR}/cac"
  fi
}

install_prebuilt_clip_binary() {
  local raw_os raw_arch host_os host_arch art="" candidate="" tmp_bin=""
  raw_os="$(uname -s)"
  raw_arch="$(uname -m)"
  case "$raw_os" in
    Darwin) host_os="darwin" ;;
    Linux)  host_os="linux" ;;
    *) return 0 ;;
  esac
  case "$raw_arch" in
    x86_64|amd64)
      if [[ "$host_os" == "darwin" && "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
        host_arch="arm64"
      else
        host_arch="amd64"
      fi
      ;;
    arm64|aarch64) host_arch="arm64" ;;
    *) return 0 ;;
  esac
  art="cac-clip-${host_os}-${host_arch}"
  for candidate in "${SCRIPT_DIR}/dist/clip/${art}" "${SCRIPT_DIR}/cac-clip/dist/${art}"; do
    if [[ -s "$candidate" ]]; then
      mkdir -p "$BIN_DIR"
      tmp_bin="${BIN_DIR}/.cac-clip.tmp.$$"
      cp "$candidate" "$tmp_bin"
      chmod 0755 "$tmp_bin"
      if ! "$tmp_bin" version --short >/dev/null 2>&1; then
        rm -f "$tmp_bin"
        red "error: prebuilt clipboard binary failed validation: ${candidate}"
        return 1
      fi
      mv -f "$tmp_bin" "${BIN_DIR}/cac-clip"
      green "✓ installed clipboard helper → ${BIN_DIR}/cac-clip"
      return 0
    fi
  done
}

link_docker_resources() {
  local source_abs target_dir="${CAC_HOME}/docker" target_abs="" state_dir old_link_target="" old_backup=""
  mkdir -p "$CAC_HOME"
  source_abs="$(cd "${SOURCE_DIR}/docker" && pwd -P)"
  if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    target_abs="$(cd "$target_dir" 2>/dev/null && pwd -P || true)"
  fi
  if [[ -n "$target_abs" && "$target_abs" == "$source_abs" ]]; then
    green "✓ installed Docker resources → ${target_dir}"
    return 0
  fi

  state_dir="$(mktemp -d "${CAC_HOME}/.docker-state.XXXXXX")"
  if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    [[ -L "$target_dir" ]] && old_link_target="$(readlink "$target_dir" || true)"
    copy_if_present "${target_dir}/.env" "${state_dir}/.env"
    copy_if_present "${target_dir}/.secrets" "${state_dir}/.secrets"
    copy_if_present "${target_dir}/data" "${state_dir}/data" "Backing up Docker data"
    copy_if_present "${target_dir}/mounts.json" "${state_dir}/mounts.json"
    copy_if_present "${target_dir}/docker-compose.mounts.yml" "${state_dir}/docker-compose.mounts.yml"
    old_backup="${target_dir}.old.$$"
    mv "$target_dir" "$old_backup"
  fi

  if ! ln -s "$source_abs" "$target_dir"; then
    rm -f "$target_dir"
    [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]] && mv "$old_backup" "$target_dir"
    yellow "Preserved Docker state backup: ${state_dir}"
    return 1
  fi

  if ! {
    copy_if_present "${state_dir}/.env" "${source_abs}/.env" &&
    copy_if_present "${state_dir}/.secrets" "${source_abs}/.secrets" &&
    copy_if_present "${state_dir}/data" "${source_abs}/data" "Restoring Docker data" &&
    copy_if_present "${state_dir}/mounts.json" "${source_abs}/mounts.json" &&
    copy_if_present "${state_dir}/docker-compose.mounts.yml" "${source_abs}/docker-compose.mounts.yml"
  }; then
    if [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]]; then
      rm -f "$target_dir"
      mv "$old_backup" "$target_dir"
      yellow "Docker state restore failed; restored old ${target_dir}."
    fi
    yellow "Preserved Docker state backup: ${state_dir}"
    return 1
  fi

  if docker_state_exists "$state_dir"; then
    cyan "Migrated existing Docker state into ${target_dir}"
    [[ -n "$old_link_target" ]] && cyan "Previous Docker resource link target: ${old_link_target}"
  fi
  [[ -n "$old_backup" ]] && { safe_rm_path "$old_backup" || true; }
  cleanup_state_dir "$state_dir"
  green "✓ installed Docker resources → ${target_dir}"
}

detect_rc_file() {
  local shell_name rc
  shell_name="$(basename "${SHELL:-/bin/bash}")"
  case "$shell_name" in
    zsh)
      [[ -f "${HOME}/.zshrc" ]] && { printf '%s\n' "${HOME}/.zshrc"; return 0; }
      ;;
    bash)
      for rc in "${HOME}/.bashrc" "${HOME}/.bash_profile"; do
        [[ -f "$rc" ]] && { printf '%s\n' "$rc"; return 0; }
      done
      ;;
  esac
  for rc in "${HOME}/.zshrc" "${HOME}/.bashrc" "${HOME}/.bash_profile"; do
    [[ -f "$rc" ]] && { printf '%s\n' "$rc"; return 0; }
  done
  printf '\n'
}

install_shell_path_config() {
  local rc_file
  rc_file="$(detect_rc_file)"
  if [[ -z "$rc_file" ]]; then
    yellow "Shell config file not found; add this manually if cac is not in PATH:"
    printf '  export PATH="$HOME/.cac/bin:$PATH"\n'
    return 0
  fi

  python3 - "$rc_file" <<'PY'
import os
import stat
import sys
import tempfile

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

with open(target_path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()

out = []
i = 0
n = len(lines)
while i < n:
    if lines[i].startswith("# >>> cac"):
        end = None
        for j in range(i + 1, n):
            if lines[j].startswith("# <<< cac"):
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
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.writelines(out)
    os.chmod(tmp_path, mode)
    os.replace(tmp_path, target_path)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
PY
  green "✓ PATH written to $rc_file"
}

read_kv_file() {
  local file="$1" key="$2" dotenv_tool=""
  [[ -f "$file" ]] || return 1
  for dotenv_tool in "${CAC_HOME}/docker/lib/dotenv.py" "${SOURCE_DIR}/docker/lib/dotenv.py" "${SCRIPT_DIR}/docker/lib/dotenv.py"; do
    if [[ -f "$dotenv_tool" ]]; then
      python3 "$dotenv_tool" "$file" get "$key" 2>/dev/null
      return $?
    fi
  done
  return 1
}

resolved_base_data_dir() {
  local env_file="${CAC_HOME}/docker/.env" raw=""
  if [[ -f "$env_file" ]]; then
    raw="$(read_kv_file "$env_file" CAC_DATA || true)"
  fi
  raw="${raw:-./data}"
  python3 - "${CAC_HOME}/docker" "$raw" <<'PY'
import os, sys
base, raw = sys.argv[1:3]
print(os.path.normpath(raw if os.path.isabs(raw) else os.path.join(base, raw)))
PY
}

print_docker_data_preserve_notice() {
  local env_file="${CAC_HOME}/docker/.env"
  [[ -f "$env_file" ]] || return 0

  local raw base data_dir runtime_user
  raw="$(read_kv_file "$env_file" CAC_DATA || true)"
  raw="${raw:-./data}"
  base="$(cd "$(dirname "$env_file")" && pwd -P)"
  data_dir="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[2] if os.path.isabs(sys.argv[2]) else os.path.join(sys.argv[1], sys.argv[2])))' "$base" "$raw")"
  runtime_user="$(read_kv_file "$env_file" CAC_FAKE_USER || true)"
  runtime_user="${runtime_user:-cherny}"

  cyan "Docker Claude state mode: preserve"
  printf '  data dir: %s\n' "$data_dir"
  if [[ -d "${data_dir}/home/${runtime_user}/.cac" || -d "${data_dir}/home/${runtime_user}/.claude" || -f "${data_dir}/home/${runtime_user}/.claude.json" || -d "${data_dir}/root/.cac" || -d "${data_dir}/root/.claude" || -f "${data_dir}/root/.claude.json" ]]; then
    yellow "Existing Claude login/session data detected and will be preserved."
  else
    cyan "No existing Claude login/session data detected yet."
  fi
  yellow "Install/update leave existing containers running by default; explicit rebuilds do not delete this data directory."
}

main() {
  parse_args "$@"
  echo "=== cac-docker-claude installer ==="
  echo

  verify_source_tree
  detect_host_platform
  install_source_tree
  link_docker_resources
  install_prebuilt_clip_binary
  link_entrypoints
  install_shell_path_config
  print_docker_data_preserve_notice

  export PATH="${BIN_DIR}:$PATH"
  "${BIN_DIR}/cac" docker help >/dev/null
  cyan "Existing containers are left untouched."

  local rc_file base_data_dir
  rc_file="$(detect_rc_file)"
  base_data_dir="$(resolved_base_data_dir)"
  echo
  green "✓ install complete"
  echo
  printf 'Entry:            %s\n' "${BIN_DIR}/cac"
  printf 'Source tree:      %s\n' "$SOURCE_DIR"
  printf 'Docker resources: %s\n' "${CAC_HOME}/docker"
  printf 'Base data dir:    %s (persists container /home & /root login/config; project dir mounts on '\''cac docker start'\'')\n' "$base_data_dir"
  echo
  if [[ -n "$rc_file" ]]; then
    echo "Run this to refresh PATH now, or open a new terminal:"
    echo "  source $rc_file"
    echo
  fi
  echo "Next (Docker workstation host):"
  echo "  cac docker setup"
  echo "  cac docker create"
  echo "  cac docker start"
  echo
  echo "Next (Remote SSH clipboard-only client — no local Docker needed):"
  echo "  cac clip start --ssh cherny@<host-ip>:2222"
  echo "  cac clip push"
}

main "$@"
