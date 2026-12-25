#!/usr/bin/env bash
# install.sh — cac-docker-claude installer
set -euo pipefail

CAC_HOME="${HOME}/.cac"
BIN_DIR="${CAC_HOME}/bin"
SOURCE_DIR="${CAC_HOME}/source"
LEGACY_BIN="${HOME}/bin/cac"
LEGACY_DIST_DIR="${HOME}/.cac-dist"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P || pwd -P)"

NONINTERACTIVE=0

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
  else
    rc=$?
  fi
  red "✗ ${label}"
  return "$rc"
}

usage() {
  cat <<'EOF'
Usage: bash install.sh [options]

Install cac-docker-claude from the current source tree.

Options:
  --local    Accepted for compatibility (default)
  --yes      Non-interactive install (skip interactive prompts)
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
      --yes) NONINTERACTIVE=1; shift ;;
      --local|--skip-identity|--force-identity|--no-build) shift ;;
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
  command -v python3 >/dev/null 2>&1 || {
    red "error: python3 is required to install cac-docker-claude"
    exit 1
  }
  [[ -f "${SCRIPT_DIR}/cac" && -f "${SCRIPT_DIR}/src/main.sh" && -d "${SCRIPT_DIR}/src" && -f "${SCRIPT_DIR}/docker/docker-compose.yml" ]] || {
    red "error: install.sh must be run from a valid cac-docker-claude source tree"
    red "hint: for remote installation, use scripts/install-stable.sh from a GitHub release"
    exit 1
  }
  local syntax_file=""
  for syntax_file in "${SCRIPT_DIR}/cac" "${SCRIPT_DIR}/src"/*.sh; do
    [[ -f "$syntax_file" ]] || continue
    if ! bash -n "$syntax_file"; then
      red "error: source tree failed shell syntax check before install: ${syntax_file}"
      exit 1
    fi
  done
  for syntax_file in \
    "${SCRIPT_DIR}/docker/entrypoint.sh" \
    "${SCRIPT_DIR}/docker/entrypoint.d"/*.sh \
    "${SCRIPT_DIR}/docker/net-entrypoint.sh" \
    "${SCRIPT_DIR}/docker/cac-check" \
    "${SCRIPT_DIR}/docker/cac-cpp-check"; do
    [[ -f "$syntax_file" ]] || continue
    if ! bash -n "$syntax_file"; then
      red "error: source tree failed shell syntax check before install: ${syntax_file}"
      exit 1
    fi
  done
  if [[ -f "${SCRIPT_DIR}/docker/dind-entrypoint.sh" ]] && ! sh -n "${SCRIPT_DIR}/docker/dind-entrypoint.sh"; then
    red "error: source tree failed shell syntax check before install: ${SCRIPT_DIR}/docker/dind-entrypoint.sh"
    exit 1
  fi
  bash "${SCRIPT_DIR}/cac" --help >/dev/null || {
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
  mkdir -p "$parent" || return 1
  safe_rm_path "$tmp" || return 1
  if [[ -n "$label" ]]; then
    echo "$label ..."
    cp -RPp "$src" "$tmp" &
    if ! wait_with_progress "$label" "$!"; then
      safe_rm_path "$tmp" || true
      return 1
    fi
  elif ! cp -RPp "$src" "$tmp"; then
    safe_rm_path "$tmp" || true
    return 1
  fi
  normalize_copy_permissions "$tmp"
  safe_rm_path "$dst" || return 1
  mv "$tmp" "$dst" || return 1
}

harden_docker_state_perms() {
  local dir="$1"
  [[ -f "${dir}/.env" && ! -L "${dir}/.env" ]] && chmod 0600 "${dir}/.env" 2>/dev/null || true
  if [[ -d "${dir}/.secrets" && ! -L "${dir}/.secrets" ]]; then
    chmod 0700 "${dir}/.secrets" 2>/dev/null || true
    chmod 0600 "${dir}/.secrets"/* 2>/dev/null || true
  fi
}

preserved_state_tool() {
  local cand=""
  for cand in \
    "${SCRIPT_DIR}/docker/lib/preserved_state.py" \
    "${SOURCE_DIR}/docker/lib/preserved_state.py" \
    "${CAC_HOME}/docker/lib/preserved_state.py"
  do
    if [[ -f "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

plan_preserved_state() {
  local out_dir="$1" tool="" primary_docker="${CAC_HOME}/docker"
  tool="$(preserved_state_tool)" || {
    red "error: docker/lib/preserved_state.py is required to safely preserve Docker state"
    return 1
  }
  if [[ ! -e "$primary_docker" && ! -L "$primary_docker" ]]; then
    primary_docker="${SOURCE_DIR}/docker"
  fi
  python3 "$tool" plan \
    --source-dir "$SOURCE_DIR" \
    --docker-dir "$primary_docker" \
    --extra-docker-dir "${SOURCE_DIR}/docker" \
    --incoming-src "$SCRIPT_DIR" \
    --manifest-out "${out_dir}/manifest.json" \
    --excludes-out "${out_dir}/excludes.txt" \
    --docker-items-out "${out_dir}/docker-items.txt" \
    --rsync-args-out "${out_dir}/rsync-args.txt" \
    >/dev/null
}

docker_state_exists() {
  local dir="$1" items_file="${2:-}" item=""
  if [[ -n "$items_file" && -f "$items_file" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] || continue
      [[ -e "${dir}/${item}" || -L "${dir}/${item}" ]] && return 0
    done < "$items_file"
    return 1
  fi
  for item in .env .secrets data mounts.json docker-compose.mounts.yml; do
    [[ -e "${dir}/${item}" || -L "${dir}/${item}" ]] && return 0
  done
  return 1
}

install_source_tree() {
  local src_real dst_real="" plan_dir="" item="" tool="" in_place_existing=0
  local -a rsync_preserved=() py_preserved=()
  src_real="$(cd "$SCRIPT_DIR" && pwd -P)" || return 1
  [[ -d "$SOURCE_DIR" ]] && { dst_real="$(cd "$SOURCE_DIR" && pwd -P)" || return 1; }
  if [[ "$src_real" == "$dst_real" ]]; then
    cyan "Using existing source tree at ${SOURCE_DIR}"
    chmod +x "${SOURCE_DIR}/cac" || return 1
    return 0
  fi

  mkdir -p "$CAC_HOME" || return 1
  plan_dir="$(mktemp -d "${CAC_HOME}/.install-plan.XXXXXX")" || return 1
  if ! plan_preserved_state "$plan_dir"; then
    red "error: refusing to sync source tree because existing CAC_DATA could not be safely preserved"
    safe_rm_path "$plan_dir" || true
    return 1
  fi

  if [[ -d "${SOURCE_DIR}/docker" && ( -e "${CAC_HOME}/docker" || -L "${CAC_HOME}/docker" ) ]]; then
    local cur_src_docker="" cur_link_docker=""
    cur_src_docker="$(cd "${SOURCE_DIR}/docker" && pwd -P)" || return 1
    cur_link_docker="$(cd "${CAC_HOME}/docker" 2>/dev/null && pwd -P || true)"
    [[ -n "$cur_link_docker" && "$cur_link_docker" == "$cur_src_docker" ]] && in_place_existing=1
  fi

  while IFS= read -r item; do
    [[ -n "$item" ]] && rsync_preserved+=("$item")
  done < "${plan_dir}/rsync-args.txt"
  while IFS= read -r item; do
    [[ -n "$item" ]] && py_preserved+=(--exclude-path "$item")
  done < "${plan_dir}/excludes.txt"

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
      ${rsync_preserved[@]+"${rsync_preserved[@]}"} \
      --exclude '__pycache__/' \
      --exclude '*.pyc' \
      --exclude '*.pyo' \
      --exclude '.DS_Store' \
      "${SCRIPT_DIR}/" "${SOURCE_DIR}/" &
  elif command -v python3 >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/docker/lib/sync_tree.py" ]]; then
    python3 "${SCRIPT_DIR}/docker/lib/sync_tree.py" --delete \
      --exclude-path '.git' \
      --exclude-path '.github' \
      --exclude-path '.gitignore' \
      --exclude-path 'tests' \
      --exclude-path '.cac' \
      --exclude-path '.cac-dist' \
      --exclude-path 'cac-clip/dist' \
      --exclude-path 'cac-clip/cac-clip' \
      --exclude-path 'cac-clip/cac-clip.exe' \
      --exclude-path 'cac-ebpf/dist' \
      --exclude-path 'cac-ebpf/cac-ebpf' \
      --exclude-path 'dist' \
      --exclude-path 'release' \
      ${py_preserved[@]+"${py_preserved[@]}"} \
      --exclude-name '__pycache__' \
      --exclude-name '*.pyc' \
      --exclude-name '*.pyo' \
      --exclude-name '.DS_Store' \
      "${SCRIPT_DIR}" "${SOURCE_DIR}" &
  else
    safe_rm_path "$plan_dir" || true
    echo "error: rsync or python3 with docker/lib/sync_tree.py is required to install source tree" >&2
    return 1
  fi
  if ! wait_with_progress "Installing full source tree" "$!"; then
    safe_rm_path "$plan_dir" || true
    return 1
  fi
  if [[ "$in_place_existing" -eq 1 ]] && tool="$(preserved_state_tool)"; then
    if ! python3 "$tool" verify \
      --manifest "${plan_dir}/manifest.json" \
      --source-dir "$SOURCE_DIR" \
      --docker-dir "${CAC_HOME}/docker" \
      --mode in-place; then
      red "error: preserved Docker state verification failed after source sync"
      safe_rm_path "$plan_dir" || true
      return 1
    fi
  fi
  safe_rm_path "$plan_dir" || true
  # Remove any stale prebuilt cac-clip artifacts left behind in excluded dist/ dirs so
  # _dk_clip_ensure_binary never silently downgrades ~/.cac/bin/cac-clip after an upgrade.
  rm -f "${SOURCE_DIR}/dist/clip/cac-clip-"* "${SOURCE_DIR}/cac-clip/dist/cac-clip-"* 2>/dev/null || true
  chmod +x "${SOURCE_DIR}/cac" || return 1
}

link_entrypoints() {
  mkdir -p "$BIN_DIR" || return 1
  ln -sfn "${SOURCE_DIR}/cac" "${BIN_DIR}/cac" || return 1

  # Keep pre-existing legacy symlinks working during upgrades without creating ~/bin or ~/.cac-dist on fresh installs.
  if [[ -L "$LEGACY_BIN" ]]; then
    ln -sfn "${SOURCE_DIR}/cac" "$LEGACY_BIN" || return 1
  fi
  if [[ -d "$LEGACY_DIST_DIR" ]]; then
    ln -sfn "${SOURCE_DIR}/cac" "${LEGACY_DIST_DIR}/cac" || return 1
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
      tmp_bin="${BIN_DIR}/.cac-clip.tmp.$$"
      if ! mkdir -p "$BIN_DIR" \
        || ! cp "$candidate" "$tmp_bin" \
        || ! chmod 0755 "$tmp_bin"; then
        rm -f "$tmp_bin" 2>/dev/null || true
        red "error: failed to stage prebuilt clipboard binary: ${candidate}"
        return 1
      fi
      if ! "$tmp_bin" version --short >/dev/null 2>&1; then
        rm -f "$tmp_bin" 2>/dev/null || true
        red "error: prebuilt clipboard binary failed validation: ${candidate}"
        return 1
      fi
      if [[ -d "${BIN_DIR}/cac-clip" ]] \
        || ! mv -f "$tmp_bin" "${BIN_DIR}/cac-clip" \
        || [[ ! -f "${BIN_DIR}/cac-clip" || ! -x "${BIN_DIR}/cac-clip" ]]; then
        rm -f "$tmp_bin" 2>/dev/null || true
        red "error: failed to install clipboard binary into ${BIN_DIR}/cac-clip"
        return 1
      fi
      green "✓ installed clipboard helper → ${BIN_DIR}/cac-clip"
      return 0
    fi
  done
}

link_docker_resources() {
  local source_abs target_dir="${CAC_HOME}/docker" target_abs="" state_dir old_link_target="" old_backup=""
  local tool="" item="" restore_ok=1
  local -a docker_items=()
  mkdir -p "$CAC_HOME" || return 1
  source_abs="$(cd "${SOURCE_DIR}/docker" && pwd -P)" || return 1
  if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    target_abs="$(cd "$target_dir" 2>/dev/null && pwd -P || true)"
  fi
  if [[ -n "$target_abs" && "$target_abs" == "$source_abs" ]]; then
    green "✓ installed Docker resources → ${target_dir}"
    return 0
  fi

  tool="$(preserved_state_tool)" || {
    red "error: docker/lib/preserved_state.py is required to migrate Docker resources"
    return 1
  }
  state_dir="$(mktemp -d "${CAC_HOME}/.docker-state.XXXXXX")" || return 1
  if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    if ! python3 "$tool" plan \
      --source-dir "$SOURCE_DIR" \
      --docker-dir "$target_dir" \
      --incoming-src "$SCRIPT_DIR" \
      --manifest-out "${state_dir}/.manifest.json" \
      --docker-items-out "${state_dir}/.docker-items.txt" \
      >/dev/null; then
      red "error: failed to plan Docker state migration from ${target_dir}"
      cleanup_state_dir "$state_dir"
      return 1
    fi
    while IFS= read -r item; do
      [[ -n "$item" ]] && docker_items+=("$item")
    done < "${state_dir}/.docker-items.txt"

    [[ -L "$target_dir" ]] && old_link_target="$(readlink "$target_dir" || true)"
    for item in "${docker_items[@]+"${docker_items[@]}"}"; do
      if [[ "$item" == "data" || ( "$item" != ".env" && "$item" != ".secrets" && "$item" != "mounts.json" && "$item" != "docker-compose.mounts.yml" ) ]]; then
        copy_if_present "${target_dir}/${item}" "${state_dir}/${item}" "Backing up Docker state (${item})" || {
          yellow "Preserved Docker state backup: ${state_dir}"
          return 1
        }
      else
        copy_if_present "${target_dir}/${item}" "${state_dir}/${item}" || {
          yellow "Preserved Docker state backup: ${state_dir}"
          return 1
        }
      fi
    done
    old_backup="${target_dir}.old.$$"
    if ! mv "$target_dir" "$old_backup"; then
      yellow "Preserved Docker state backup: ${state_dir}"
      return 1
    fi
  fi

  if ! ln -s "$source_abs" "$target_dir"; then
    rm -f "$target_dir"
    [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]] && mv "$old_backup" "$target_dir"
    yellow "Preserved Docker state backup: ${state_dir}"
    return 1
  fi

  for item in "${docker_items[@]+"${docker_items[@]}"}"; do
    if [[ "$item" == "data" || ( "$item" != ".env" && "$item" != ".secrets" && "$item" != "mounts.json" && "$item" != "docker-compose.mounts.yml" ) ]]; then
      copy_if_present "${state_dir}/${item}" "${source_abs}/${item}" "Restoring Docker state (${item})" || { restore_ok=0; break; }
    else
      copy_if_present "${state_dir}/${item}" "${source_abs}/${item}" || { restore_ok=0; break; }
    fi
  done

  if [[ "$restore_ok" -eq 1 && -f "${state_dir}/.manifest.json" ]]; then
    if ! python3 "$tool" verify \
      --manifest "${state_dir}/.manifest.json" \
      --source-dir "$SOURCE_DIR" \
      --docker-dir "$target_dir" \
      --mode migrated; then
      restore_ok=0
    fi
  fi

  if [[ "$restore_ok" -ne 1 ]]; then
    if [[ -n "$old_backup" && ( -e "$old_backup" || -L "$old_backup" ) ]]; then
      rm -f "$target_dir"
      mv "$old_backup" "$target_dir"
      yellow "Docker state restore/verification failed; restored old ${target_dir}."
    fi
    yellow "Preserved Docker state backup: ${state_dir}"
    return 1
  fi

  if docker_state_exists "$state_dir" "${state_dir}/.docker-items.txt"; then
    harden_docker_state_perms "$source_abs"
    cyan "Migrated existing Docker state into ${target_dir}"
    [[ -n "$old_link_target" ]] && cyan "Previous Docker resource link target: ${old_link_target}"
  fi
  [[ -n "$old_backup" ]] && { safe_rm_path "$old_backup" || true; }
  cleanup_state_dir "$state_dir"
  green "✓ installed Docker resources → ${target_dir}"
}

detect_rc_file() {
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

install_shell_path_config() {
  local rc_file
  rc_file="$(detect_rc_file)"
  if [[ -z "$rc_file" ]]; then
    yellow "Shell config file not found; add this manually if cac is not in PATH:"
    printf '  export PATH="$HOME/.cac/bin:$PATH"\n'
    return 0
  fi
  [[ -f "$rc_file" ]] || touch "$rc_file" || return 1

  python3 - "$rc_file" <<'PY' || return 1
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

linux_apparmor_userns_restricted() {
  local sysctl_path="${CAC_APPARMOR_USERNS_SYSCTL_PATH:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}" val=""
  [[ "${CAC_INSTALL_HOST_OS:-$(uname -s)}" == "Linux" ]] || return 1
  [[ -r "$sysctl_path" ]] || return 1
  val="$(tr -d '[:space:]' < "$sysctl_path" 2>/dev/null || true)"
  [[ "$val" == "1" ]]
}

check_linux_apparmor_userns() {
  linux_apparmor_userns_restricted || return 0

  local conf_path="${CAC_APPARMOR_USERNS_CONF_PATH:-/etc/sysctl.d/99-cac-userns.conf}"
  local reply="" applied=0

  echo
  yellow "⚠ Detected Linux host restriction: kernel.apparmor_restrict_unprivileged_userns = 1 (Ubuntu 24.04+ default)."
  yellow "  This blocks both rootless DinD (boris-dind) and in-container agy auto mode sandboxes."

  if [[ "$NONINTERACTIVE" -eq 0 && "${CAC_NONINTERACTIVE:-0}" != "1" && -t 0 && -t 1 ]]; then
    if [[ "$(id -u)" -eq 0 ]] || command -v sudo >/dev/null 2>&1; then
      printf '  Configure %s (kernel.apparmor_restrict_unprivileged_userns = 0) now? [y/N]: ' "$conf_path"
      if read -r reply; then
        case "$reply" in
          y|Y|yes|YES)
            if [[ "$(id -u)" -eq 0 ]]; then
              if printf 'kernel.apparmor_restrict_unprivileged_userns = 0\n' > "$conf_path" \
                && { sysctl -p "$conf_path" >/dev/null 2>&1 || sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 >/dev/null 2>&1; }; then
                applied=1
              fi
            else
              if printf 'kernel.apparmor_restrict_unprivileged_userns = 0\n' | sudo tee "$conf_path" >/dev/null \
                && { sudo sysctl -p "$conf_path" >/dev/null 2>&1 || sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 >/dev/null 2>&1; }; then
                applied=1
              fi
            fi
            if [[ "$applied" -eq 1 ]] && ! linux_apparmor_userns_restricted; then
              green "✓ Enabled unprivileged user namespaces via ${conf_path}"
              return 0
            fi
            yellow "  Could not verify kernel.apparmor_restrict_unprivileged_userns = 0; apply manually below."
            ;;
        esac
      fi
    fi
  fi

  echo "  Recommended fix (persists across reboots; enables rootless DinD + agy auto mode):"
  echo "    echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee ${conf_path}"
  echo "    sudo sysctl -p ${conf_path}"
  echo "  Or, if you prefer not to change host sysctl:"
  echo "    cac docker dind on --mode privileged --allow-linux-privileged   # or: cac docker dind off"
}

INSTALL_STATE_FILE="${CAC_HOME}/.install-state"
INSTALL_LOCK_DIR="${CAC_HOME}/.install.lock"
INSTALL_LOCK_HELD=0

acquire_install_lock() {
  local attempt=0 wait_i=0 holder_pid="" stale_dir=""
  mkdir -p "$CAC_HOME" || return 1
  while (( attempt < 3 )); do
    if (umask 077 && mkdir "$INSTALL_LOCK_DIR" 2>/dev/null); then
      if printf '%s\n' "$$" > "${INSTALL_LOCK_DIR}/pid.tmp.$$" \
        && mv -f "${INSTALL_LOCK_DIR}/pid.tmp.$$" "${INSTALL_LOCK_DIR}/pid"; then
        INSTALL_LOCK_HELD=1
        return 0
      fi
      rm -rf "$INSTALL_LOCK_DIR" 2>/dev/null || true
      return 1
    fi

    holder_pid=""
    wait_i=0
    while (( wait_i < 20 )); do
      if [[ -s "${INSTALL_LOCK_DIR}/pid" ]]; then
        holder_pid="$(tr -d '[:space:]' < "${INSTALL_LOCK_DIR}/pid" 2>/dev/null || true)"
        [[ -n "$holder_pid" ]] && break
      fi
      [[ -d "$INSTALL_LOCK_DIR" ]] || break
      sleep 0.05
      wait_i=$((wait_i + 1))
    done

    if [[ -n "$holder_pid" ]] && install_pid_is_live "$holder_pid"; then
      red "error: another cac install/upgrade/recovery (PID ${holder_pid}) is currently in progress"
      return 1
    fi
    if [[ "$holder_pid" == "$$" ]]; then
      INSTALL_LOCK_HELD=1
      return 0
    fi

    # Atomically reclaim a stale lock directory so only one contender wins cleanup.
    stale_dir="${INSTALL_LOCK_DIR}.stale.$$"
    if [[ -d "$INSTALL_LOCK_DIR" ]] && mv "$INSTALL_LOCK_DIR" "$stale_dir" 2>/dev/null; then
      rm -rf "$stale_dir" 2>/dev/null || true
    fi
    attempt=$((attempt + 1))
  done

  red "error: failed to acquire cac install lock (${INSTALL_LOCK_DIR}); another install/upgrade may be running"
  return 1
}

release_install_lock() {
  local holder_pid=""
  [[ "${INSTALL_LOCK_HELD:-0}" -eq 1 ]] || return 0
  if [[ -d "$INSTALL_LOCK_DIR" ]]; then
    holder_pid="$(tr -d '[:space:]' < "${INSTALL_LOCK_DIR}/pid" 2>/dev/null || true)"
    if [[ -z "$holder_pid" || "$holder_pid" == "$$" ]]; then
      rm -rf "$INSTALL_LOCK_DIR" 2>/dev/null || true
    fi
  fi
  INSTALL_LOCK_HELD=0
}

write_install_state() {
  local stage="$1" backup_dir="${2:-}" tmp_file=""
  mkdir -p "$CAC_HOME" || return 1
  tmp_file="$(umask 077 && mktemp "${INSTALL_STATE_FILE}.tmp.XXXXXX")" || return 1
  if {
    printf 'STAGE=%s\n' "$stage"
    printf 'PID=%s\n' "$$"
    printf 'BACKUP_DIR=%s\n' "$backup_dir"
    printf 'SOURCE_DIR=%s\n' "$SOURCE_DIR"
  } > "$tmp_file" && chmod 0600 "$tmp_file" && mv -f "$tmp_file" "$INSTALL_STATE_FILE"; then
    return 0
  fi
  rm -f "$tmp_file" 2>/dev/null || true
  return 1
}

clear_install_state() {
  rm -f "$INSTALL_STATE_FILE" "${INSTALL_STATE_FILE}.tmp."* 2>/dev/null || true
}

install_pid_is_live() {
  local pid="${1:-}" cmdline=""
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "$$" ]] || return 1
  if command -v ps >/dev/null 2>&1; then
    cmdline="$(ps -p "$pid" -o args= 2>/dev/null || ps -p "$pid" -o command= 2>/dev/null || true)"
    [[ -n "$cmdline" ]] || return 1
    case "$cmdline" in
      *install.sh*|*install-stable.sh*|*install-lan.sh*|*cmd_self.sh*|*cac*)
        return 0
        ;;
      *)
        return 1
        ;;
    esac
  fi
  kill -0 "$pid" 2>/dev/null
}

restore_bin_entry() {
  local src="$1" dst="$2" tmp="" link_target=""
  if [[ -L "$src" ]]; then
    link_target="$(readlink "$src" 2>/dev/null || true)"
    [[ -n "$link_target" ]] || return 1
    [[ -d "$dst" && ! -L "$dst" ]] && { safe_rm_path "$dst" || return 1; }
    ln -sfn "$link_target" "$dst" || return 1
  elif [[ -f "$src" ]]; then
    [[ -d "$dst" && ! -L "$dst" ]] && { safe_rm_path "$dst" || return 1; }
    tmp="${dst}.restore.$$"
    if cp "$src" "$tmp" && chmod 0755 "$tmp" && mv -f "$tmp" "$dst"; then
      return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
    return 1
  elif [[ -d "$src" ]]; then
    safe_rm_path "$dst" || return 1
    cp -RPp "$src" "$dst" || return 1
  else
    return 1
  fi
}

sync_backup_tree() {
  local src="$1" dst="$2" do_delete="${3:-0}" excludes_file="${4:-}" rsync_args_file="${5:-}"
  local item="" backup_root=""
  local -a rsync_preserved=() py_preserved=() delete_rsync=() delete_py=()
  [[ "$do_delete" == "1" ]] && { delete_rsync=(--delete); delete_py=(--delete); }
  if [[ -n "$rsync_args_file" && -s "$rsync_args_file" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] && rsync_preserved+=("$item")
    done < "$rsync_args_file"
  fi
  if [[ -n "$excludes_file" && -s "$excludes_file" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] && py_preserved+=(--exclude-path "$item")
      [[ ${#rsync_preserved[@]} -eq 0 && -n "$item" ]] && rsync_preserved+=("--exclude=/${item}")
    done < "$excludes_file"
  fi
  if [[ "$do_delete" == "1" && ( ${#rsync_preserved[@]} -eq 0 || ${#py_preserved[@]} -eq 0 ) ]]; then
    backup_root=""
    [[ -n "$excludes_file" ]] && backup_root="$(dirname "$excludes_file")"
    if [[ -n "$backup_root" && -f "${backup_root}/preserved-manifest.json" ]]; then
      red "error: refusing --delete rollback without preserved-state exclude lists"
      return 1
    fi
    [[ ${#rsync_preserved[@]} -eq 0 ]] && rsync_preserved=(
      --exclude=/docker/data
      --exclude=/docker/.env
      --exclude=/docker/.secrets
      --exclude=/docker/mounts.json
      --exclude=/docker/docker-compose.mounts.yml
    )
    [[ ${#py_preserved[@]} -eq 0 ]] && py_preserved=(
      --exclude-path docker/data
      --exclude-path docker/.env
      --exclude-path docker/.secrets
      --exclude-path docker/mounts.json
      --exclude-path docker/docker-compose.mounts.yml
    )
  fi
  local sync_py=""
  for sync_py in "${src}/docker/lib/sync_tree.py" "${SCRIPT_DIR}/docker/lib/sync_tree.py" "${SOURCE_DIR}/docker/lib/sync_tree.py"; do
    [[ -f "$sync_py" ]] && break
    sync_py=""
  done
  if command -v rsync >/dev/null 2>&1; then
    rsync -a "${delete_rsync[@]+"${delete_rsync[@]}"}" \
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
      "${rsync_preserved[@]+"${rsync_preserved[@]}"}" \
      --exclude '__pycache__/' \
      --exclude '*.pyc' \
      --exclude '*.pyo' \
      --exclude '.DS_Store' \
      "${src}/" "${dst}/"
  elif command -v python3 >/dev/null 2>&1 && [[ -n "$sync_py" ]]; then
    python3 "$sync_py" "${delete_py[@]+"${delete_py[@]}"}" \
      --exclude-path '.git' \
      --exclude-path '.github' \
      --exclude-path '.gitignore' \
      --exclude-path 'tests' \
      --exclude-path '.cac' \
      --exclude-path '.cac-dist' \
      --exclude-path 'cac-clip/dist' \
      --exclude-path 'cac-clip/cac-clip' \
      --exclude-path 'cac-clip/cac-clip.exe' \
      --exclude-path 'cac-ebpf/dist' \
      --exclude-path 'cac-ebpf/cac-ebpf' \
      --exclude-path 'dist' \
      --exclude-path 'release' \
      "${py_preserved[@]+"${py_preserved[@]}"}" \
      --exclude-name '__pycache__' \
      --exclude-name '*.pyc' \
      --exclude-name '*.pyo' \
      --exclude-name '.DS_Store' \
      "$src" "$dst"
  else
    return 1
  fi
}

backup_existing_direct_install() {
  local backup_dir="$1"
  local source_docker_abs="" docker_abs="" in_place=0 item=""
  local -a docker_items=()
  mkdir -p "$backup_dir" || return 1
  if ! plan_preserved_state "$backup_dir"; then
    return 1
  fi
  cp "${backup_dir}/manifest.json" "${backup_dir}/preserved-manifest.json" || return 1
  cp "${backup_dir}/excludes.txt" "${backup_dir}/source-excludes.txt" || return 1
  while IFS= read -r item; do
    [[ -n "$item" ]] && docker_items+=("$item")
  done < "${backup_dir}/docker-items.txt"

  if [[ -e "${BIN_DIR}/cac" || -L "${BIN_DIR}/cac" ]]; then
    printf '1\n' > "${backup_dir}/has-cac-entry" || return 1
    cp -RPp "${BIN_DIR}/cac" "${backup_dir}/cac-entry" || return 1
  else
    printf '1\n' > "${backup_dir}/no-cac-entry" || return 1
  fi
  if [[ -e "${BIN_DIR}/cac-clip" || -L "${BIN_DIR}/cac-clip" ]]; then
    printf '1\n' > "${backup_dir}/has-cac-clip" || return 1
    cp -RPp "${BIN_DIR}/cac-clip" "${backup_dir}/cac-clip" || return 1
  fi
  if [[ -L "$LEGACY_BIN" ]]; then
    readlink "$LEGACY_BIN" > "${backup_dir}/legacy-bin-target" || return 1
  fi
  if [[ -L "${LEGACY_DIST_DIR}/cac" ]]; then
    readlink "${LEGACY_DIST_DIR}/cac" > "${backup_dir}/legacy-dist-target" || return 1
  fi
  if [[ -d "${SOURCE_DIR}/docker" ]]; then
    source_docker_abs="$(cd "${SOURCE_DIR}/docker" && pwd -P)" || return 1
  fi
  if [[ -e "${CAC_HOME}/docker" ]]; then
    docker_abs="$(cd "${CAC_HOME}/docker" 2>/dev/null && pwd -P || true)"
  fi
  [[ -n "$source_docker_abs" && "$docker_abs" == "$source_docker_abs" ]] && in_place=1

  if [[ -d "$SOURCE_DIR" ]]; then
    if [[ "$in_place" -eq 1 ]]; then
      mkdir -p "${backup_dir}/source" || return 1
      sync_backup_tree "$SOURCE_DIR" "${backup_dir}/source" 0 "${backup_dir}/source-excludes.txt" "${backup_dir}/rsync-args.txt" || return 1
      printf '1\n' > "${backup_dir}/docker-in-place" || return 1
    else
      copy_if_present "$SOURCE_DIR" "${backup_dir}/source" "Backing up source tree" || return 1
      printf '1\n' > "${backup_dir}/docker-non-in-place" || return 1
    fi
  elif [[ "$in_place" -ne 1 ]]; then
    printf '1\n' > "${backup_dir}/docker-non-in-place" || return 1
  fi

  if [[ -L "${CAC_HOME}/docker" ]]; then
    readlink "${CAC_HOME}/docker" > "${backup_dir}/docker-link-target" || return 1
    if [[ "$in_place" -ne 1 ]]; then
      mkdir -p "${backup_dir}/docker-state" || return 1
      for item in "${docker_items[@]+"${docker_items[@]}"}"; do
        copy_if_present "${CAC_HOME}/docker/${item}" "${backup_dir}/docker-state/${item}" || return 1
      done
    fi
  elif [[ -e "${CAC_HOME}/docker" && "$in_place" -ne 1 ]]; then
    copy_if_present "${CAC_HOME}/docker" "${backup_dir}/docker-dir" "Backing up Docker resources" || return 1
  fi

  : > "${backup_dir}/preserved-manifest" || return 1
  for item in "${docker_items[@]+"${docker_items[@]}"}"; do
    if [[ -e "${CAC_HOME}/docker/${item}" || -L "${CAC_HOME}/docker/${item}" ]]; then
      printf '%s\n' "$item" >> "${backup_dir}/preserved-manifest" || return 1
    fi
  done

  printf '1\n' > "${backup_dir}/backup-complete" || return 1
}

verify_preserved_backup() {
  local backup_dir="$1" tool="" mode="migrated" item=""
  if [[ -f "${backup_dir}/preserved-manifest.json" ]] && tool="$(preserved_state_tool 2>/dev/null || true)" && [[ -n "$tool" ]]; then
    [[ -f "${backup_dir}/docker-in-place" ]] && mode="in-place"
    python3 "$tool" verify \
      --manifest "${backup_dir}/preserved-manifest.json" \
      --source-dir "$SOURCE_DIR" \
      --docker-dir "${CAC_HOME}/docker" \
      --mode "$mode" || return 1
    return 0
  fi
  if [[ -f "${backup_dir}/preserved-manifest" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] || continue
      [[ -e "${CAC_HOME}/docker/${item}" || -L "${CAC_HOME}/docker/${item}" ]] || return 1
    done < "${backup_dir}/preserved-manifest"
    return 0
  fi
  return 0
}

restore_direct_install_backup() {
  local backup_dir="$1" target="" item="" rc=0 is_in_place=0
  [[ -f "${backup_dir}/backup-complete" ]] || return 1

  if [[ -f "${backup_dir}/docker-in-place" ]]; then
    is_in_place=1
  elif [[ ! -f "${backup_dir}/docker-non-in-place" && ! -e "${backup_dir}/docker-dir" && ! -d "${backup_dir}/docker-state" && -d "${backup_dir}/source" ]]; then
    is_in_place=1
  fi

  if [[ "$is_in_place" -eq 1 && -d "${backup_dir}/source" ]]; then
    mkdir -p "$SOURCE_DIR" || rc=1
    sync_backup_tree "${backup_dir}/source" "$SOURCE_DIR" 1 "${backup_dir}/source-excludes.txt" "${backup_dir}/rsync-args.txt" || rc=1
    if [[ -f "${backup_dir}/docker-link-target" ]]; then
      target="$(cat "${backup_dir}/docker-link-target" 2>/dev/null || true)"
      if [[ -n "$target" ]]; then
        if [[ -e "${CAC_HOME}/docker" && ! -L "${CAC_HOME}/docker" ]]; then
          safe_rm_path "${CAC_HOME}/docker" || rc=1
        fi
        ln -sfn "$target" "${CAC_HOME}/docker" || rc=1
      fi
    fi
    harden_docker_state_perms "${CAC_HOME}/docker"
  else
    safe_rm_path "$SOURCE_DIR" || rc=1
    if [[ -e "${backup_dir}/source" ]]; then
      mkdir -p "$(dirname "$SOURCE_DIR")" || rc=1
      cp -RPp "${backup_dir}/source" "$SOURCE_DIR" || rc=1
      normalize_copy_permissions "$SOURCE_DIR"
    fi
    safe_rm_path "${CAC_HOME}/docker" || rc=1
    if [[ -f "${backup_dir}/docker-link-target" ]]; then
      target="$(cat "${backup_dir}/docker-link-target" 2>/dev/null || true)"
      if [[ -n "$target" ]]; then
        ln -s "$target" "${CAC_HOME}/docker" || rc=1
      fi
      if [[ -e "${CAC_HOME}/docker" && -d "${backup_dir}/docker-state" ]]; then
        local -a restore_items=()
        if [[ -f "${backup_dir}/docker-items.txt" ]]; then
          while IFS= read -r item; do
            [[ -n "$item" ]] && restore_items+=("$item")
          done < "${backup_dir}/docker-items.txt"
        else
          restore_items=(.env .secrets data mounts.json docker-compose.mounts.yml)
        fi
        for item in "${restore_items[@]+"${restore_items[@]}"}"; do
          copy_if_present "${backup_dir}/docker-state/${item}" "${CAC_HOME}/docker/${item}" || rc=1
        done
      fi
    elif [[ -e "${backup_dir}/docker-dir" ]]; then
      mkdir -p "$(dirname "${CAC_HOME}/docker")" || rc=1
      cp -RPp "${backup_dir}/docker-dir" "${CAC_HOME}/docker" || rc=1
      normalize_copy_permissions "${CAC_HOME}/docker"
    fi
    harden_docker_state_perms "${CAC_HOME}/docker"
  fi

  mkdir -p "$BIN_DIR" || rc=1
  if [[ -f "${backup_dir}/has-cac-entry" ]]; then
    restore_bin_entry "${backup_dir}/cac-entry" "${BIN_DIR}/cac" || rc=1
  elif [[ -f "${backup_dir}/no-cac-entry" ]]; then
    safe_rm_path "${BIN_DIR}/cac" || rc=1
  fi
  if [[ -f "${backup_dir}/has-cac-clip" ]]; then
    restore_bin_entry "${backup_dir}/cac-clip" "${BIN_DIR}/cac-clip" || rc=1
  else
    safe_rm_path "${BIN_DIR}/cac-clip" || rc=1
  fi
  if [[ -f "${backup_dir}/legacy-bin-target" ]]; then
    target="$(cat "${backup_dir}/legacy-bin-target" 2>/dev/null || true)"
    [[ -n "$target" ]] && { ln -sfn "$target" "$LEGACY_BIN" || rc=1; }
  fi
  if [[ -f "${backup_dir}/legacy-dist-target" ]]; then
    target="$(cat "${backup_dir}/legacy-dist-target" 2>/dev/null || true)"
    [[ -n "$target" ]] && { ln -sfn "$target" "${LEGACY_DIST_DIR}/cac" || rc=1; }
  fi
  return "$rc"
}

run_install_steps() {
  install_source_tree \
    && link_docker_resources \
    && install_prebuilt_clip_binary \
    && link_entrypoints \
    && install_shell_path_config \
    && print_docker_data_preserve_notice \
    && PATH="${BIN_DIR}:$PATH" CAC_INSTALL_VERIFY=1 "${BIN_DIR}/cac" docker help >/dev/null
}

main() {
  parse_args "$@"
  echo "=== cac-docker-claude installer ==="
  echo

  verify_source_tree
  detect_host_platform

  local direct_backup="" reused_backup=0 src_real="" dst_real=""
  src_real="$(cd "$SCRIPT_DIR" && pwd -P)"
  [[ -d "$SOURCE_DIR" ]] && dst_real="$(cd "$SOURCE_DIR" && pwd -P)"

  if [[ "${CAC_UPGRADE_MANAGED:-0}" != "1" ]]; then
    if ! acquire_install_lock; then
      exit 1
    fi
    trap release_install_lock EXIT
    if [[ -f "$INSTALL_STATE_FILE" ]]; then
      local prev_pid="" prev_stage="" prev_backup=""
      prev_pid="$(awk -F= '$1=="PID"{print $2; exit}' "$INSTALL_STATE_FILE" 2>/dev/null || true)"
      prev_stage="$(awk -F= '$1=="STAGE"{print $2; exit}' "$INSTALL_STATE_FILE" 2>/dev/null || true)"
      prev_backup="$(awk -F= '$1=="BACKUP_DIR"{print substr($0, index($0, "=") + 1); exit}' "$INSTALL_STATE_FILE" 2>/dev/null || true)"
      if install_pid_is_live "$prev_pid"; then
        red "error: another cac install/upgrade (PID ${prev_pid}, stage=${prev_stage:-unknown}) is currently in progress"
        exit 1
      fi
      if [[ -n "$prev_backup" && -d "$prev_backup" && -f "${prev_backup}/backup-complete" ]]; then
        yellow "⚠ Detected interrupted prior install/upgrade (stage=${prev_stage:-unknown}); reusing pre-crash backup for rollback protection."
        direct_backup="$prev_backup"
        reused_backup=1
      else
        clear_install_state
      fi
    fi

    if [[ ( -d "$SOURCE_DIR" || -e "${CAC_HOME}/docker" || -L "${CAC_HOME}/docker" || "$reused_backup" -eq 1 ) && "$src_real" != "$dst_real" ]]; then
      mkdir -p "$CAC_HOME"
      if [[ "$reused_backup" -eq 0 ]]; then
        direct_backup="$(mktemp -d "${CAC_HOME}/.upgrade-backup.XXXXXX")"
        if ! backup_existing_direct_install "$direct_backup"; then
          cleanup_state_dir "$direct_backup"
          red "error: failed to back up existing installation before syncing; aborting without modifying ${SOURCE_DIR}"
          exit 1
        fi
      fi
      if ! write_install_state "syncing" "$direct_backup"; then
        [[ "$reused_backup" -eq 0 ]] && cleanup_state_dir "$direct_backup"
        red "error: failed to write install transaction journal (${INSTALL_STATE_FILE})"
        exit 1
      fi
      if ! run_install_steps || ! verify_preserved_backup "$direct_backup"; then
        yellow "⚠ Install failed or preserved-state verification failed; rolling back previous installation..."
        write_install_state "rolling_back" "$direct_backup" || true
        if restore_direct_install_backup "$direct_backup" \
          && verify_preserved_backup "$direct_backup" \
          && { [[ ! -f "${direct_backup}/has-cac-entry" ]] || CAC_INSTALL_VERIFY=1 "${BIN_DIR}/cac" docker help >/dev/null 2>&1; }; then
          clear_install_state
          cleanup_state_dir "$direct_backup"
          red "error: install failed and previous installation was restored"
        else
          red "error: install failed and automatic rollback failed; backup preserved at: ${direct_backup}"
          yellow "hint: recover with: cac --recover-upgrade"
        fi
        exit 1
      fi
      clear_install_state
      cleanup_state_dir "$direct_backup"
    else
      if [[ "$src_real" != "$dst_real" ]]; then
        write_install_state "installing" ""
      fi
      if ! run_install_steps; then
        # Leave STAGE=installing in .install-state on partial fresh-install failure so
        # cac refuses executing a half-installed tree and install-stable.sh forces reinstall.
        exit 1
      fi
      if [[ "$src_real" != "$dst_real" ]]; then
        clear_install_state
      fi
    fi
  else
    run_install_steps
  fi
  export PATH="${BIN_DIR}:$PATH"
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
  check_linux_apparmor_userns
}

main "$@"
