#!/usr/bin/env bash
set -euo pipefail
set -E

_test_on_err() {
  local rc=$?
  printf '=== test_shell_modules.sh failed at line %s (rc=%s): %s ===\n' "${BASH_LINENO[0]}" "$rc" "${BASH_COMMAND}" >&2
}
trap _test_on_err ERR

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-shell-modules.XXXXXX")"
trap 'chmod -R u+w "$tmp_dir" 2>/dev/null || true; rm -rf "$tmp_dir"' EXIT

source "$repo_root/src/utils.sh"
source "$repo_root/src/cmd_docker_common.sh"
source "$repo_root/src/cmd_docker_env.sh"
source "$repo_root/src/cmd_docker_runtime.sh"
source "$repo_root/src/cmd_docker_clip.sh"
source "$repo_root/src/cmd_docker_dind.sh"
source "$repo_root/src/cmd_docker_migrate.sh"
source "$repo_root/src/cmd_docker.sh"

_dk_is_legacy_default_image_ref ghcr.io/zmk112/claude-docker:v0.1.28
! _dk_is_legacy_default_image_ref "$(_dk_default_image_ref)"

mkdir -p "$tmp_dir/docker/lib" "$tmp_dir/source with spaces"
cp "$repo_root/docker/lib/dotenv.py" "$tmp_dir/docker/lib/dotenv.py"
_dk_env_file="$tmp_dir/docker/.env"

literal='folder with spaces/$HOME;$(printf unsafe)'
_dk_write_env CAC_DATA "$literal"
unset CAC_DATA
_dk_load_env
[[ "$CAC_DATA" == "$literal" ]]
[[ "$(_dk_read_env CAC_DATA)" == "$literal" ]]
_dk_write_env CAC_SSH_PASSWORD "-leading-hyphen-secret"
[[ "$(_dk_read_env CAC_SSH_PASSWORD)" == "-leading-hyphen-secret" ]]

compose_dir="$tmp_dir/source with spaces"
touch "$compose_dir/docker-compose.yml" "$compose_dir/docker-compose.build.yml"
_docker_dir() { printf '%s\n' "$compose_dir"; }
_dk_should_build_local() { return 0; }
_dk_mounts_compose_file() { printf '%s\n' "$tmp_dir/missing-mounts.yml"; }
_dk_compose_base=(-f "$compose_dir/docker-compose.yml")
_dk_compose_files
[[ "${#_dk_compose_files_result[@]}" -eq 4 ]]
[[ "${_dk_compose_files_result[1]}" == "$compose_dir/docker-compose.yml" ]]
[[ "${_dk_compose_files_result[3]}" == "$compose_dir/docker-compose.build.yml" ]]

# 1. _dk_refresh_build_mode must not create missing .env and must respect explicit 0.
_dk_env_file="$tmp_dir/fresh/.env"
mkdir -p "$tmp_dir/fresh/lib"
cp "$repo_root/docker/lib/dotenv.py" "$tmp_dir/fresh/lib/dotenv.py"
_dk_can_build_local() { return 0; }
unset CAC_DOCKER_BUILD_LOCAL
_dk_refresh_build_mode
[[ ! -e "$_dk_env_file" ]]
_dk_write_env CAC_DOCKER_BUILD_LOCAL "0"
unset CAC_DOCKER_BUILD_LOCAL
_dk_refresh_build_mode
[[ "$(_dk_read_env CAC_DOCKER_BUILD_LOCAL)" == "0" ]]

# 2. _dk_load_env preserves caller CLI overrides; _dk_delete_env_keys unsets shell vars.
_dk_write_env CAC_DOCKER_BUILD_LOCAL "1"
_dk_write_env CAC_SINGBOX_CONFIG_B64 "abc123"
(
  _dk_loaded_env_keys=" "
  export CAC_DOCKER_BUILD_LOCAL="0"
  unset CAC_SINGBOX_CONFIG_B64
  _dk_load_env
  [[ "$CAC_DOCKER_BUILD_LOCAL" == "0" ]]
  [[ "$CAC_SINGBOX_CONFIG_B64" == "abc123" ]]
  _dk_delete_env_keys CAC_SINGBOX_CONFIG_B64
  [[ -z "${CAC_SINGBOX_CONFIG_B64+x}" ]]
)

# 3. _dk_prompt_value writes warnings to stderr only and exits cleanly on EOF.
prompt_err="$tmp_dir/prompt.err"
prompt_val="$(printf '\nmy-value\n' | _dk_prompt_value "Proxy URI" "" 1 2>"$prompt_err")"
[[ "$prompt_val" == "my-value" ]]
grep -q "Proxy URI is required" "$prompt_err"
if _dk_prompt_value "Proxy URI" "" 1 </dev/null >/dev/null 2>&1; then
  echo "expected EOF to return non-zero" >&2
  exit 1
fi

# 4. _dk_proxy_uri_for_host_probe supports compact host:port:user:pass and rewrites host.docker.internal.
_docker_dir() { printf '%s\n' "$repo_root/docker"; }
probe_url="$(_dk_proxy_uri_for_host_probe "1.2.3.4:1080:alice:p@ss:1")"
[[ "$probe_url" == "socks5h://alice:p%40ss%3A1@1.2.3.4:1080" ]]
probe_local="$(_dk_proxy_uri_for_host_probe "socks5h://host.docker.internal:7890")"
[[ "$probe_local" == "socks5h://127.0.0.1:7890" ]]
[[ "$(_dk_normalize_proxy_uri "socks5h://127.0.0.1:7890")" == "socks5h://host.docker.internal:7890" ]]

# 5. Port validation and _dk_port_list exit status.
source "$repo_root/src/cmd_docker_ports.sh"
_dk_validate_port 2222
! _dk_validate_port 0
! _dk_validate_port 70000
! _dk_validate_port "80;id"
! _dk_validate_port "../etc"
_dk_port_dir="$tmp_dir/ports"
mkdir -p "$_dk_port_dir"
sleep 30 &
dummy_pid=$!
trap 'kill "$dummy_pid" 2>/dev/null || true; rm -rf "$tmp_dir"' EXIT
echo "pid:$dummy_pid" > "$_dk_port_dir/18080.pid"
_dk_port_list > "$tmp_dir/port_list.out"
grep -q "localhost:18080" "$tmp_dir/port_list.out"
kill "$dummy_pid" 2>/dev/null || true
wait "$dummy_pid" 2>/dev/null || true

# 6. _dk_host_port_available detects a 127.0.0.1 listener when probing 0.0.0.0.
bound_port="$(python3 - <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)"
python3 - "$bound_port" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(1)
time.sleep(5)
PY
listener_pid=$!
sleep 0.2
[[ "$(_dk_host_port_available "0.0.0.0" "$bound_port")" == "0" ]]
kill "$listener_pid" 2>/dev/null || true
wait "$listener_pid" 2>/dev/null || true

# 7. _docker_dir does not hijack unrelated ~/docker when running from ~/.cac-dist.
fake_home="$tmp_dir/fake-home"
mkdir -p "$fake_home/docker" "$fake_home/.cac/docker" "$fake_home/.cac-dist"
touch "$fake_home/docker/docker-compose.yml" "$fake_home/.cac/docker/docker-compose.yml"
resolved_dir="$(
  HOME="$fake_home" bash -c '
    unset CAC_ROOT CAC_DOCKER_DIR
    source "$1/src/utils.sh"
    source "$1/src/cmd_docker_common.sh"
    _dk_script_dir() { printf "%s\n" "$HOME/.cac-dist"; }
    _docker_dir
  ' _ "$repo_root"
)"
[[ "$resolved_dir" == "$(cd "$fake_home/.cac/docker" && pwd -P)" ]]

# 8. _dk_mounts_refresh_compose escapes $ as $$ for Docker Compose.
mkdir -p "$tmp_dir/mounts-docker"
(
  source "$repo_root/src/cmd_docker_common.sh"
  _docker_dir() { printf '%s\n' "$tmp_dir/mounts-docker"; }
  _dk_mounts_upsert '/tmp/dir$with$dollar' '/mnt/dir$dollar'
  _dk_mounts_refresh_compose
)
grep -q 'dir\$\$with\$\$dollar' "$tmp_dir/mounts-docker/docker-compose.mounts.yml"
grep -q 'dir\$\$dollar' "$tmp_dir/mounts-docker/docker-compose.mounts.yml"

# 9. _timer_elapsed survives non-numeric nanoseconds.
_TIMER_START="1700000000"
elapsed_out="$(_timer_elapsed)"
[[ "$elapsed_out" =~ ^[0-9]+(\.[0-9]+)?(ms|s)$ ]]

# 10. Main Dockerfile keeps single canonical claude seed and has ZERO proxy/sing-box artifacts; Dockerfile.net owns sing-box.
grep -q '/usr/local/share/cac-claude-seed/versions' "$repo_root/docker/Dockerfile"
! grep -q 'cp /root/.local/bin/claude /usr/local/bin/claude' "$repo_root/docker/Dockerfile"
! grep -q '/root/.local/bin' "$repo_root/docker/Dockerfile"
! grep -q 'docker\.io' "$repo_root/docker/Dockerfile"
! grep -q 'docker-real' "$repo_root/docker/Dockerfile"
! grep -q '/usr/local/bin/cac\b' "$repo_root/docker/Dockerfile"
! grep -q 'sing-box' "$repo_root/docker/Dockerfile"
! grep -q 'nftables' "$repo_root/docker/Dockerfile"
! grep -q '/opt/ccimage' "$repo_root/docker/Dockerfile"
grep -q 'sing-box' "$repo_root/docker/Dockerfile.net"
grep -q 'socat' "$repo_root/docker/Dockerfile.net"
grep -q '/opt/ccimage' "$repo_root/docker/Dockerfile.net"

# 11. install.sh keeps everything self-contained under ~/.cac, preserves docker/data inode, and keeps pre-existing legacy links working.
reinstall_home="$tmp_dir/reinstall-home"
mkdir -p "$reinstall_home"
HOME="$reinstall_home" bash "$repo_root/install.sh" --local --yes >/dev/null
[[ -L "$reinstall_home/.cac/bin/cac" ]]
[[ -x "$reinstall_home/.cac/bin/cac" ]]
[[ ! -e "$reinstall_home/bin" ]]
[[ ! -e "$reinstall_home/.cac-dist" ]]
HOME="$reinstall_home" "$reinstall_home/.cac/bin/cac" --version >/dev/null
mkdir -p "$reinstall_home/.cac/docker/data/home/cherny/.claude"
printf '{"ok":true}\n' > "$reinstall_home/.cac/docker/data/home/cherny/.claude.json"
python3 "$repo_root/docker/lib/dotenv.py" "$reinstall_home/.cac/docker/.env" set CAC_DATA "./data"
python3 "$repo_root/docker/lib/dotenv.py" "$reinstall_home/.cac/docker/.env" set CAC_FAKE_USER "cherny"
inode_before="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$reinstall_home/.cac/docker/data")"
HOME="$reinstall_home" bash "$repo_root/install.sh" --local --yes >"$tmp_dir/reinstall.out"
inode_after="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$reinstall_home/.cac/docker/data")"
[[ "$inode_before" == "$inode_after" ]]
grep -q "Existing Claude login/session data detected and will be preserved" "$tmp_dir/reinstall.out"

# Pre-existing legacy ~/bin/cac and ~/.cac-dist stay updated when already present, and symlinked .zshrc is preserved.
legacy_home="$tmp_dir/legacy-home"
mkdir -p "$legacy_home/bin" "$legacy_home/.cac-dist" "$legacy_home/dotfiles"
printf 'export CUSTOM_DOTFILE=1\n' > "$legacy_home/dotfiles/.zshrc"
ln -s "$legacy_home/dotfiles/.zshrc" "$legacy_home/.zshrc"
ln -s /nonexistent/old-cac "$legacy_home/bin/cac"
HOME="$legacy_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --local --yes >/dev/null
[[ -L "$legacy_home/.zshrc" ]]
[[ -x "$legacy_home/.cac/bin/cac" ]]
[[ -x "$legacy_home/bin/cac" ]]
[[ -x "$legacy_home/.cac-dist/cac" ]]
grep -q 'export CUSTOM_DOTFILE=1' "$legacy_home/dotfiles/.zshrc"

# 12. Clearing all direct domain keywords via CLI keeps explicit empty value instead of restoring defaults.
tmp_direct_clear="$tmp_dir/direct-clear"
mkdir -p "$tmp_direct_clear/docker/lib"
cp "$repo_root/docker/docker-compose.yml" "$tmp_direct_clear/docker/docker-compose.yml"
cp "$repo_root/docker/lib/dotenv.py" "$tmp_direct_clear/docker/lib/dotenv.py"
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" set PROXY_URI "socks5h://127.0.0.1:7890"
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" set CAC_CONTAINER_NAME "cac-direct-clear-test-missing"
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" set CAC_DIRECT_DOMAIN_KEYWORDS "akamai-access.com,timeresearch"
CAC_DOCKER_DIR="$tmp_direct_clear/docker" CAC_DOCKER_BUILD_LOCAL=0 "$repo_root/cac" docker direct rm akamai-access.com timeresearch >/dev/null
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" has CAC_DIRECT_DOMAIN_KEYWORDS
[[ -z "$(python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" get CAC_DIRECT_DOMAIN_KEYWORDS)" ]]
CAC_DOCKER_DIR="$tmp_direct_clear/docker" CAC_DOCKER_BUILD_LOCAL=0 "$repo_root/cac" docker direct ls | grep -q "No direct domain keywords configured."

# 13. ensure_claude_binary seeds single canonical ~/.local/bin/claude without downgrading newer versions.
claude_test_root="$tmp_dir/claude-seed-test"
mkdir -p "$claude_test_root/seed/versions" "$claude_test_root/home"
printf '#!/bin/sh\necho 2.1.0\n' > "$claude_test_root/seed/versions/2.1.0"
chmod +x "$claude_test_root/seed/versions/2.1.0"
printf '2.1.0\n' > "$claude_test_root/seed/version"
python3 - "$repo_root/docker/entrypoint.sh" "$claude_test_root" <<'PY'
import re, subprocess, sys
from pathlib import Path

ep = Path(sys.argv[1]).read_text(encoding="utf-8")
mv = re.search(r"^version_gt\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
m = re.search(r"^ensure_claude_binary\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
assert mv and m, "version_gt or ensure_claude_binary not found"
assert "rm -f /usr/local/bin/claude /usr/local/bin/agy" in ep
fn = m.group(0).replace("/usr/local/share/cac-claude-seed", f"{sys.argv[2]}/seed")
root = Path(sys.argv[2])
home = root / "home"

script = f"""
set -euo pipefail
PROFILE_HOME='{home}'
CURRENT_RUNTIME_UID="$(id -u)"
CURRENT_RUNTIME_GID="$(id -g)"
{mv.group(0)}
{fn}
ensure_claude_binary
"""
subprocess.run(["bash", "-c", script], check=True)
link = home / ".local/bin/claude"
assert link.is_symlink()
assert link.resolve() == (home / ".local/share/claude/versions/2.1.0").resolve()

v25 = home / ".local/share/claude/versions/2.5.0"
v25.write_text("#!/bin/sh\necho 2.5.0\n", encoding="utf-8")
v25.chmod(0o755)
link.unlink()
link.symlink_to(v25)
subprocess.run(["bash", "-c", script], check=True)
assert link.resolve() == v25.resolve()

seed26 = root / "seed/versions/2.6.0"
seed26.write_text("#!/bin/sh\necho 2.6.0\n", encoding="utf-8")
seed26.chmod(0o755)
(root / "seed/version").write_text("2.6.0\n", encoding="utf-8")
subprocess.run(["bash", "-c", script], check=True)
assert link.resolve() == (home / ".local/share/claude/versions/2.6.0").resolve()
PY

# 14. write_default_tmux_conf writes the updated default tmux settings without conflicting h/%/" bindings.
python3 - "$repo_root/docker/entrypoint.sh" "$tmp_dir/test.tmux.conf" <<'PY'
import re, subprocess, sys
from pathlib import Path

ep = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^write_default_tmux_conf\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
assert m, "write_default_tmux_conf not found"
out_path = Path(sys.argv[2])
script = f"""
set -euo pipefail
CAC_FAKE_SHELL=/bin/zsh
{m.group(0)}
write_default_tmux_conf '{out_path}'
"""
subprocess.run(["bash", "-c", script], check=True)
conf = out_path.read_text(encoding="utf-8")
for expected in (
    'set -g default-terminal "tmux-256color"',
    'set -g pane-border-status top',
    'set -g pane-border-format " #{pane_id} | #{pane_current_command} "',
    'set -s set-clipboard on',
    'bind-key % split-window -h',
    'bind-key \'"\' split-window -v',
    "set-option -gFq @hidden_pane '#{pane_id}'",
    "set-option -gFq @restore_window '#{window_id}'",
    'break-pane -d',
    'bind-key u run-shell',
    'tmux join-pane -d -v',
):
    assert expected in conf, f"missing: {expected}"
assert "bind h select-pane -L" not in conf
assert "unbind %" not in conf
PY

# 15. Platform detection across macOS (arm64, Intel, Rosetta) and Linux (x86_64 default, override, unsupported OS).
(
  unset CAC_DOCKER_PLATFORM
  _cac_uname_s() { printf 'Darwin\n'; }
  _cac_uname_m() { printf 'arm64\n'; }
  _cac_macos_rosetta() { printf '0\n'; }
  [[ "$(_cac_host_os)" == "macos" ]]
  [[ "$(_cac_host_arch)" == "arm64" ]]
  [[ "$(_cac_docker_platform)" == "linux/arm64" ]]

  _cac_uname_m() { printf 'x86_64\n'; }
  _cac_macos_rosetta() { printf '0\n'; }
  [[ "$(_cac_host_arch)" == "amd64" ]]
  [[ "$(_cac_docker_platform)" == "linux/amd64" ]]

  _cac_macos_rosetta() { printf '1\n'; }
  [[ "$(_cac_host_arch)" == "arm64" ]]
  [[ "$(_cac_docker_platform)" == "linux/arm64" ]]

  _cac_uname_s() { printf 'Linux\n'; }
  _cac_uname_m() { printf 'x86_64\n'; }
  [[ "$(_cac_host_os)" == "linux" ]]
  [[ "$(_cac_host_arch)" == "amd64" ]]
  [[ "$(_cac_docker_platform)" == "linux/amd64" ]]

  # Linux defaults to x86_64 (linux/amd64) unless explicitly overridden.
  _cac_uname_m() { printf 'aarch64\n'; }
  [[ "$(_cac_docker_platform 2>/dev/null)" == "linux/amd64" ]]
  [[ "$(CAC_DOCKER_PLATFORM=linux/arm64 _cac_docker_platform)" == "linux/arm64" ]]

  if CAC_DOCKER_PLATFORM=windows/amd64 _cac_docker_platform >/dev/null 2>&1; then
    echo "expected invalid CAC_DOCKER_PLATFORM to fail" >&2
    exit 1
  fi

  _cac_uname_s() { printf 'MINGW64_NT-10.0\n'; }
  if _cac_host_os >/dev/null 2>&1; then
    echo "expected unsupported OS to fail" >&2
    exit 1
  fi
)

# 16. Local image platform matching catches architecture mismatches and handles missing images under pipefail.
(
  _dk_host_docker() { return 1; }
  # shellcheck disable=SC2218
  missing_plat="$(_dk_image_platform "missing:image")"
  [[ -z "$missing_plat" ]]
  ! _dk_local_image_matches_platform "missing:image" "linux/arm64"
)
(
  _dk_image_platform() { printf 'linux/arm64\n'; }
  _dk_local_image_matches_platform "img:v1" "linux/arm64"
  ! _dk_local_image_matches_platform "img:v1" "linux/amd64"
)

# 17. install.sh respects $SHELL when both .bashrc and .zshrc exist (Linux bash vs macOS zsh).
rc_test_home="$tmp_dir/rc-shell-test"
mkdir -p "$rc_test_home"
touch "$rc_test_home/.bashrc" "$rc_test_home/.zshrc"
HOME="$rc_test_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
grep -q 'cac-docker-claude' "$rc_test_home/.bashrc"
! grep -q 'cac-docker-claude' "$rc_test_home/.zshrc"

# 18. cac docker net restart/proxy and restart net trigger gateway-only restart without stopping main container.
(
  net_test_dir="$tmp_dir/net-cmd/docker"
  mkdir -p "$net_test_dir/lib"
  cp "$repo_root/docker/docker-compose.yml" "$net_test_dir/docker-compose.yml"
  cp "$repo_root/docker/lib/dotenv.py" "$net_test_dir/lib/dotenv.py"
  printf 'PROXY_URI=socks5h://host.docker.internal:7890\nCAC_PROXY_CONFIG_KIND=uri\n' > "$net_test_dir/.env"
  _docker_dir() { printf '%s\n' "$net_test_dir"; }
  restarted=0
  _dk_restart_net_only() { restarted=$((restarted + 1)); }
  _dk_cmd_stop() { echo "unexpected main stop" >&2; return 1; }
  _dk_cmd_start() { echo "unexpected main start" >&2; return 1; }
  _dk_cmd_net restart >/dev/null
  [[ "$restarted" -eq 1 ]]
  _dk_cmd_restart net >/dev/null
  [[ "$restarted" -eq 2 ]]
  _dk_cmd_restart network >/dev/null
  [[ "$restarted" -eq 3 ]]
  _dk_cmd_net proxy "socks5h://127.0.0.1:17891" >/dev/null
  [[ "$restarted" -eq 4 ]]
  [[ "$(python3 "$net_test_dir/lib/dotenv.py" "$net_test_dir/.env" get PROXY_URI)" == "socks5h://host.docker.internal:17891" ]]
)

# 19. ensure_agy_binary seeds ~/.local/bin/agy, preserves newer auto-updated binary, and upgrades older binary.
python3 - "$repo_root/docker/entrypoint.sh" "$tmp_dir/agy-seed-test" <<'PY'
import re, subprocess, sys
from pathlib import Path

ep = Path(sys.argv[1]).read_text(encoding="utf-8")
mv = re.search(r"^version_gt\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
m = re.search(r"^ensure_agy_binary\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
assert mv and m, "version_gt or ensure_agy_binary not found"

root = Path(sys.argv[2])
seed = root / "seed"
home = root / "home"
seed.mkdir(parents=True)
home.mkdir(parents=True)

seed_bin = seed / "agy"
seed_bin.write_text("#!/bin/sh\necho 1.5.26\n", encoding="utf-8")
seed_bin.chmod(0o755)
(seed / "version").write_text("1.5.26\n", encoding="utf-8")

fn = m.group(0).replace("/usr/local/share/cac-agy-seed", str(seed))

script = f"""
set -euo pipefail
PROFILE_HOME='{home}'
CURRENT_RUNTIME_UID="$(id -u)"
CURRENT_RUNTIME_GID="$(id -g)"
{mv.group(0)}
{fn}
ensure_agy_binary
"""
subprocess.run(["bash", "-c", script], check=True)
target = home / ".local/bin/agy"
assert target.is_file()
assert subprocess.check_output([str(target), "--version"], text=True).strip() == "1.5.26"

# Preserve newer user/self-updated binary.
target.write_text("#!/bin/sh\necho 1.9.0\n", encoding="utf-8")
target.chmod(0o755)
subprocess.run(["bash", "-c", script], check=True)
assert subprocess.check_output([str(target), "--version"], text=True).strip() == "1.9.0"

# Upgrade when image seed is newer.
seed_bin.write_text("#!/bin/sh\necho 2.0.0\n", encoding="utf-8")
(seed / "version").write_text("2.0.0\n", encoding="utf-8")
subprocess.run(["bash", "-c", script], check=True)
assert subprocess.check_output([str(target), "--version"], text=True).strip() == "2.0.0"
PY

copy_tree_for_test() {
  local src="$1" dst="$2"
  shift 2
  if command -v rsync >/dev/null 2>&1; then
    rsync -a "$@" "$src/" "$dst/"
  else
    python3 - "$src" "$dst" "$@" <<'PY'
import os, shutil, sys
src, dst = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
excl_dirs, excl_files = set(), set()
i = 3
while i < len(sys.argv):
    if sys.argv[i] == "--exclude" and i + 1 < len(sys.argv):
        pat = sys.argv[i + 1]
        if pat.endswith("/"):
            excl_dirs.add(pat.rstrip("/"))
        else:
            excl_files.add(pat)
        i += 2
    else:
        i += 1
os.makedirs(dst, exist_ok=True)
for root, dirs, files in os.walk(src, topdown=True, followlinks=False):
    rel = os.path.relpath(root, src).replace(os.sep, "/")
    rel = "" if rel == "." else rel
    kept = []
    for d in dirs:
        r = f"{rel}/{d}" if rel else d
        if r in excl_dirs:
            continue
        sd, dd = os.path.join(root, d), os.path.join(dst, r)
        if os.path.islink(sd):
            os.symlink(os.readlink(sd), dd)
        else:
            os.makedirs(dd, exist_ok=True)
            kept.append(d)
    dirs[:] = kept
    for f in files:
        r = f"{rel}/{f}" if rel else f
        if r in excl_files:
            continue
        sf, df = os.path.join(root, f), os.path.join(dst, r)
        os.makedirs(os.path.dirname(df), exist_ok=True)
        if os.path.islink(sf):
            os.symlink(os.readlink(sf), df)
        else:
            shutil.copy2(sf, df)
PY
  fi
}

# 20. scripts/install-lan.sh & cac update --lan enforce verified SSH/HTTPS sources, token origin isolation, and checksum/signature checks (G2).
bash "$repo_root/scripts/install-lan.sh" --help >/dev/null
lan_repo="$tmp_dir/lan-worktree-repo"
mkdir -p "$lan_repo"
copy_tree_for_test "$repo_root" "$lan_repo" --exclude '.git/' --exclude 'docker/.env' --exclude 'docker/data/' --exclude 'dist/' --exclude 'cac-clip/dist/' --exclude 'cac-ebpf/dist/'
git -C "$lan_repo" init -q
git -C "$lan_repo" config user.name test
git -C "$lan_repo" config user.email test@example.com
git -C "$lan_repo" add -A
git -C "$lan_repo" commit -q -m "snapshot"
lan_home="$tmp_dir/lan-install-home"
mkdir -p "$lan_home"
touch "$lan_home/.bashrc"
HOME="$lan_home" SHELL="/bin/bash" bash "$repo_root/scripts/install-lan.sh" --repo "$lan_repo" --ref HEAD --yes >/dev/null
[[ -x "$lan_home/.cac/bin/cac" ]]
[[ ! -e "$lan_home/bin" && ! -e "$lan_home/.cac-dist" ]]
HOME="$lan_home" "$lan_home/.cac/bin/cac" --version >/dev/null
# Verify git archive | tar -xO works cleanly across macOS bsdtar and Linux GNU tar.
lan_pipe_head="$(git -C "$lan_repo" archive HEAD scripts/install-lan.sh | tar -xO | head -n 1)"
[[ "$lan_pipe_head" == "#!/usr/bin/env bash" ]]

# Plaintext HTTP must be refused by both install-lan.sh and cac update --lan (with or without GITEA_TOKEN).
if HOME="$lan_home" GITEA_TOKEN="secret-tok" bash "$repo_root/scripts/install-lan.sh" --repo "http://192.168.31.173:3300/zmk/cac-sandbox" --yes >/dev/null 2>&1; then
  echo "expected install-lan.sh to reject plaintext http:// source" >&2
  exit 1
fi
if HOME="$lan_home" GITEA_TOKEN="secret-tok" "$lan_home/.cac/bin/cac" update --lan --repo "http://192.168.31.173:3300/zmk/cac-sandbox" --force >/dev/null 2>&1; then
  echo "expected cac update --lan to reject plaintext http:// source" >&2
  exit 1
fi

# Signed Git tag verification via --verify-pubkey: unsigned tag fails, signed tag succeeds.
lan_sign_dir="$tmp_dir/lan-signing"
mkdir -p "$lan_sign_dir"
ssh-keygen -q -t ed25519 -N '' -f "$lan_sign_dir/release_ed25519"
git -C "$lan_repo" tag v0.2.3-unsigned
if HOME="$lan_home" bash "$repo_root/scripts/install-lan.sh" --repo "$lan_repo" --ref v0.2.3-unsigned --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null 2>&1; then
  echo "expected unsigned git tag to fail --verify-pubkey" >&2
  exit 1
fi
git -C "$lan_repo" -c gpg.format=ssh -c "user.signingkey=$lan_sign_dir/release_ed25519.pub" \
  -c "gpg.ssh.program=ssh-keygen" tag -s -m "signed release" v0.2.3-signed
HOME="$lan_home" SHELL="/bin/bash" bash "$repo_root/scripts/install-lan.sh" \
  --repo "$lan_repo" --ref v0.2.3-signed --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null

# Package a signed fixed-version release artifact and test verified HTTPS (TLS cert check, cross-origin redirect block, signature tamper check, and valid HTTPS install/update).
lan_pkg_dir="$tmp_dir/lan-pkg"
OUT_DIR="$lan_pkg_dir" PKG_VERSION="v9.9.9" CAC_SIGNING_KEY="$lan_sign_dir/release_ed25519" \
  bash "$repo_root/scripts/package-source.sh" >/dev/null
[[ -s "$lan_pkg_dir/cac-docker-claude-source-v9.9.9.zip" ]]
[[ -s "$lan_pkg_dir/cac-docker-claude-source-v9.9.9.sha256" ]]
[[ -s "$lan_pkg_dir/cac-docker-claude-source-v9.9.9.zip.sig" ]]

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$lan_sign_dir/tls.key" -out "$lan_sign_dir/tls.crt" \
  -days 1 -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" >/dev/null 2>&1

https_port_file="$tmp_dir/https-ports.txt"
token_leak_file="$tmp_dir/token-leaked.txt"
python3 - "$lan_pkg_dir" "$lan_sign_dir/tls.crt" "$lan_sign_dir/tls.key" "$https_port_file" "$token_leak_file" <<'PY' &
import http.server, json, os, ssl, sys, threading

pkg_dir, cert_file, key_file, port_file, leak_file = sys.argv[1:6]
zip_name = "cac-docker-claude-source-v9.9.9.zip"
sha_name = "cac-docker-claude-source-v9.9.9.sha256"
sig_name = "cac-docker-claude-source-v9.9.9.zip.sig"

class EvilHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        if self.headers.get("Authorization"):
            open(leak_file, "w", encoding="utf-8").write(self.headers["Authorization"])
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"evil")

evil_srv = http.server.HTTPServer(("127.0.0.1", 0), EvilHandler)
evil_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
evil_ctx.load_cert_chain(cert_file, key_file)
evil_srv.socket = evil_ctx.wrap_socket(evil_srv.socket, server_side=True)
evil_port = evil_srv.server_address[1]
threading.Thread(target=evil_srv.serve_forever, daemon=True).start()

class GiteaHTTPSHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        if auth != "token gitea-https-secret":
            self.send_response(401)
            self.end_headers()
            return
        host_hdr = self.headers.get("Host", "")
        if self.path.startswith("/api/v1/repos/zmk/redirect-evil/"):
            self.send_response(302)
            self.send_header("Location", f"https://127.0.0.1:{evil_port}/steal")
            self.end_headers()
            return
        if self.path == "/api/v1/repos/zmk/cac-sandbox/releases/tags/v9.9.9":
            base = f"https://{host_hdr}/downloads"
            payload = {
                "tag_name": "v9.9.9",
                "assets": [
                    {"name": zip_name, "browser_download_url": f"{base}/{zip_name}"},
                    {"name": sha_name, "browser_download_url": f"{base}/{sha_name}"},
                    {"name": sig_name, "browser_download_url": f"{base}/{sig_name}"},
                ],
            }
            body = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/downloads/"):
            fname = os.path.basename(self.path)
            fpath = os.path.join(pkg_dir, fname)
            if os.path.isfile(fpath):
                self.send_response(200)
                self.end_headers()
                with open(fpath, "rb") as fh:
                    self.wfile.write(fh.read())
                return
        self.send_response(404)
        self.end_headers()

srv = http.server.HTTPServer(("127.0.0.1", 0), GiteaHTTPSHandler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert_file, key_file)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(f"{srv.server_address[1]}\n")
srv.serve_forever()
PY
https_srv_pid=$!
trap 'kill "$https_srv_pid" 2>/dev/null || true; rm -rf "$tmp_dir"' EXIT
for _ in $(seq 1 30); do
  [[ -s "$https_port_file" ]] && break
  sleep 0.1
done
https_port="$(tr -d '[:space:]' < "$https_port_file")"
[[ -n "$https_port" ]]

https_home="$tmp_dir/lan-https-home"
mkdir -p "$https_home"
touch "$https_home/.bashrc"

# 20a. Untrusted TLS certificate (missing --ca-cert) stops installation.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/zmk/cac-sandbox" --ref v9.9.9 --yes >/dev/null 2>&1; then
  echo "expected untrusted TLS cert to stop install-lan.sh" >&2
  exit 1
fi

# 20b. Wrong token (401 auth failure) stops installation.
if HOME="$https_home" GITEA_TOKEN="wrong-token" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/zmk/cac-sandbox" --ref v9.9.9 --ca-cert "$lan_sign_dir/tls.crt" --yes >/dev/null 2>&1; then
  echo "expected 401 auth failure to stop install-lan.sh" >&2
  exit 1
fi

# 20c. Cross-origin redirect on authenticated request is blocked and NEVER leaks GITEA_TOKEN.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/zmk/redirect-evil" --ref v9.9.9 --ca-cert "$lan_sign_dir/tls.crt" --yes >/dev/null 2>&1; then
  echo "expected cross-origin redirect to stop install-lan.sh" >&2
  exit 1
fi
[[ ! -e "$token_leak_file" ]]

# 20d. Wrong signing public key (--verify-pubkey mismatch) stops installation.
ssh-keygen -q -t ed25519 -N '' -f "$lan_sign_dir/wrong_ed25519"
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/zmk/cac-sandbox" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/wrong_ed25519.pub" --yes >/dev/null 2>&1; then
  echo "expected mismatched --verify-pubkey to stop install-lan.sh" >&2
  exit 1
fi

# 20e. Wrong --sha256 stops installation.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/zmk/cac-sandbox" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --sha256 "0000000000000000000000000000000000000000000000000000000000000000" --yes >/dev/null 2>&1; then
  echo "expected mismatched --sha256 to stop install-lan.sh" >&2
  exit 1
fi

# 20f. Valid verified HTTPS + .sha256 + .sig signature succeeds for both install-lan.sh and cac update --lan!
HOME="$https_home" SHELL="/bin/bash" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/zmk/cac-sandbox" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null
[[ -x "$https_home/.cac/bin/cac" ]]
HOME="$https_home" SHELL="/bin/bash" GITEA_TOKEN="gitea-https-secret" "$https_home/.cac/bin/cac" update --lan \
  --repo "https://127.0.0.1:${https_port}/zmk/cac-sandbox" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --force >/dev/null

kill "$https_srv_pid" 2>/dev/null || true
wait "$https_srv_pid" 2>/dev/null || true

# 21. Default ~/.zshrc includes merged tmux/AI aliases & env defaults, passes zsh syntax check, and preserves user edits across restarts.
python3 - "$repo_root/docker/entrypoint.sh" "$tmp_dir/zshrc-test" <<'PY'
import re, shutil, subprocess, sys
from pathlib import Path

ep = Path(sys.argv[1]).read_text(encoding="utf-8")
parts = []
for name in ("write_default_tmux_conf", "write_default_zshrc", "should_initialize_zshrc", "configure_zsh_defaults_if_selected"):
    m = re.search(rf"^{name}\(\) \{{.*?^\}}", ep, re.MULTILINE | re.DOTALL)
    assert m, f"{name} not found"
    parts.append(m.group(0))

root = Path(sys.argv[2])
home = root / "home"
home.mkdir(parents=True)
zshrc = home / ".zshrc"

script = f"""
set -euo pipefail
PROFILE_HOME='{home}'
PROFILE_ZSHRC='{zshrc}'
CAC_FAKE_SHELL=/bin/zsh
CURRENT_RUNTIME_UID="$(id -u)"
CURRENT_RUNTIME_GID="$(id -g)"
{chr(10).join(parts)}
configure_zsh_defaults_if_selected
"""

# 1) Fresh init creates default ~/.zshrc with all merged items.
subprocess.run(["bash", "-c", script], check=True)
text = zshrc.read_text(encoding="utf-8")
for expected in (
    "alias tl='tmux ls'",
    """alias tll="tmux list-panes -a -F '#{session_name}:#{window_index}.#{pane_index} → #{pane_id}'" """,
    "alias tn='tmux new-session -s'",
    "alias tk='tmux kill-session -t'",
    "alias ta='tmux attach-session -t'",
    "alias tt='tmux switch-client -t'",
    "alias tkw='tmux kill-window -t'",
    "alias cc='claude -r'",
    "export CLAUDE_CODE_SHELL=/usr/bin/bash",
    "export AGY_CLI_AUTO_COMPACT_OVERRIDE=500K",
    "export CMAKE_EXPORT_COMPILE_COMMANDS=ON",
    "export CMAKE_C_COMPILER_LAUNCHER=ccache",
    "[[ ! -r ~/.tmux-agnoster.zsh ]] || builtin source ~/.tmux-agnoster.zsh",
):
    assert expected.strip() in text, f"missing: {expected}"
for forbidden in ("docker-real", "nvim-linux-arm64", "_tmux_before_cac", "codex-panel"):
    assert forbidden not in text, f"unexpected legacy entry: {forbidden}"

if shutil.which("zsh"):
    subprocess.run(["zsh", "-n", str(zshrc)], check=True)

# 2) User edits appended to default ~/.zshrc must survive subsequent restarts.
zshrc.write_text(text + "\nexport USER_CUSTOM_KEEP=42\n", encoding="utf-8")
subprocess.run(["bash", "-c", script], check=True)
assert "export USER_CUSTOM_KEEP=42" in zshrc.read_text(encoding="utf-8")

# 3) Switching from bash (1-line .cac-env placeholder) to zsh initializes the full default ~/.zshrc.
zshrc.write_text("[ -f ~/.cac-env ] && . ~/.cac-env\n", encoding="utf-8")
subprocess.run(["bash", "-c", script], check=True)
assert "alias cc='claude -r'" in zshrc.read_text(encoding="utf-8")
PY

# 22. Security hardening: no passwordless sudo, SUID stripping, cap_drop/pids_limit, and host mount guardrails.
! grep -q 'NOPASSWD:ALL' "$repo_root/docker/Dockerfile"
! grep -q 'NOPASSWD:ALL' "$repo_root/docker/entrypoint.sh"
grep -q 'Defaults rootpw' "$repo_root/docker/Dockerfile"
grep -q 'Defaults timestamp_timeout=0' "$repo_root/docker/Dockerfile"
grep -q 'Defaults rootpw' "$repo_root/docker/entrypoint.sh"
grep -q 'Defaults timestamp_timeout=0' "$repo_root/docker/entrypoint.sh"
grep -q 'chmod a-s' "$repo_root/docker/Dockerfile"
grep -q 'pids_limit:' "$repo_root/docker/docker-compose.yml"
grep -q 'MKNOD' "$repo_root/docker/docker-compose.yml"
grep -q 'NET_RAW' "$repo_root/docker/docker-compose.yml"
grep -q 'SETFCAP' "$repo_root/docker/docker-compose.yml"

(
  guard_home="$tmp_dir/guard-home"
  mkdir -p "$guard_home/.ssh/keys" "$guard_home/.cac/docker" "$guard_home/projects/demo"
  HOME="$guard_home"
  export HOME
  unset CAC_ALLOW_UNSAFE_WORKSPACE CAC_ALLOW_UNSAFE_MOUNT
  ! _dk_validate_host_mount_path "/" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  ! _dk_validate_host_mount_path "$guard_home" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  ! _dk_validate_host_mount_path "$guard_home/.ssh" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  ! _dk_validate_host_mount_path "$guard_home/.ssh/keys" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  ! _dk_validate_host_mount_path "$guard_home/.cac" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  ! _dk_validate_host_mount_path "$guard_home/.cac/docker" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  ! _dk_validate_host_mount_path "/etc" CAC_ALLOW_UNSAFE_MOUNT >/dev/null
  _dk_validate_host_mount_path "$guard_home/projects/demo" CAC_ALLOW_UNSAFE_WORKSPACE
  CAC_ALLOW_UNSAFE_WORKSPACE=1 _dk_validate_host_mount_path "$guard_home" CAC_ALLOW_UNSAFE_WORKSPACE

  # Restart must fail BEFORE stopping containers if cwd is $HOME.
  stopped=0
  _dk_cmd_stop() { stopped=1; return 0; }
  if (cd "$guard_home" && _dk_cmd_restart >/dev/null 2>&1); then
    echo "expected restart from HOME to fail" >&2
    exit 1
  fi
  [[ "$stopped" -eq 0 ]]
)

# 23. Top-level `cac update --lan` upgrades installed ~/.cac atomically, preserves docker state, and skips matching version tags.
update_home="$tmp_dir/update-lan-home"
mkdir -p "$update_home"
touch "$update_home/.bashrc"
HOME="$update_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
mkdir -p "$update_home/.cac/docker/data/home/cherny/.claude"
printf '{"keep":true}\n' > "$update_home/.cac/docker/data/home/cherny/.claude.json"
printf 'PROXY_URI=socks5h://host.docker.internal:7890\n' > "$update_home/.cac/docker/.env"
HOME="$update_home" "$update_home/.cac/bin/cac" update --help >/dev/null
# Matching version ref skips without network access when --force is not set.
skip_out="$(HOME="$update_home" "$update_home/.cac/bin/cac" update --lan --ref "v${CAC_VERSION}" 2>&1)"
grep -q "Already up to date" <<<"$skip_out"
# Updating from local git repo via --lan replaces source cleanly and preserves .env & data.
update_out="$(HOME="$update_home" SHELL="/bin/bash" "$update_home/.cac/bin/cac" update --lan --repo "$lan_repo" --ref HEAD 2>&1)"
grep -q "Upgraded" <<<"$update_out"
grep -q "cac docker restart" <<<"$update_out"
[[ -f "$update_home/.cac/docker/.env" ]]
[[ -f "$update_home/.cac/docker/data/home/cherny/.claude.json" ]]
[[ ! -e "$update_home/bin" && ! -e "$update_home/.cac-dist" ]]

# 24. Host clipboard sync lifecycle (cmd_docker_clip.sh): defaults, desktop/headless detection, autostart toggle, start/status/stop.
(
  clip_home="$tmp_dir/clip-home"
  mkdir -p "$clip_home/bin" "$clip_home/docker/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$clip_home/docker/lib/dotenv.py"
  touch "$clip_home/docker/docker-compose.yml"
  printf 'PROXY_URI=socks5h://host.docker.internal:7890\nCAC_CONTAINER_NAME=boris-main\n' > "$clip_home/docker/.env"

  HOME="$clip_home"
  CAC_DIR="$clip_home"
  export HOME CAC_DIR
  _dk_env_file="$clip_home/docker/.env"

  _cac_host_os() { printf 'macos\n'; }
  [[ "$(_dk_clip_default_hotkey)" == "ctrl+opt+v" ]]
  _cac_host_os() { printf 'linux\n'; }
  [[ "$(_dk_clip_default_hotkey)" == "ctrl+alt+v" ]]
  _cac_host_arch() { printf 'amd64\n'; }

  unset DISPLAY WAYLAND_DISPLAY CAC_CLIP_ASSUME_HEADLESS
  ! _dk_clip_host_has_desktop
  DISPLAY=":0" _dk_clip_host_has_desktop
  CAC_CLIP_ASSUME_HEADLESS=1 DISPLAY=":0" bash -c '
    source "'"$repo_root"'/src/utils.sh"
    source "'"$repo_root"'/src/cmd_docker_common.sh"
    source "'"$repo_root"'/src/cmd_docker_clip.sh"
    ! _dk_clip_host_has_desktop
  '

  cat > "$clip_home/bin/cac-clip" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == "version" && "\${2:-}" == "--short" ]]; then
  printf '%s\n' "${CAC_VERSION}"
  exit 0
fi
sock=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "--socket" ]]; then
    shift
    sock="\${1:-}"
  fi
  shift 2>/dev/null || true
done
child=""
cleanup_stub() {
  [[ -n "\$child" ]] && kill -TERM "\$child" 2>/dev/null || true
  wait "\$child" 2>/dev/null || true
  exit 0
}
trap cleanup_stub TERM INT
python3 - "\$sock" <<'PY' &
import os, socket, signal, sys, time
sock_path = sys.argv[1]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass
srv.bind(sock_path)
srv.listen(1)
print("[00:00:00] connected target=docker:boris-main display=:99 hotkey=ctrl+alt+v (image-only mode)", flush=True)
def stop(_signum, _frame):
    try:
        os.unlink(sock_path)
    except FileNotFoundError:
        pass
    raise SystemExit(0)
signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
while True:
    time.sleep(1)
PY
child=\$!
wait "\$child"
STUB
  chmod +x "$clip_home/bin/cac-clip"

  _dk_init() {
    _dk_env_file="$clip_home/docker/.env"
    _dk_load_env
    return 0
  }
  _dk_container_state() { printf 'running\n'; }

  # Explicit autostart disable skips without starting.
  CAC_CLIP_AUTOSTART=0 _dk_clip_autostart_if_supported
  ! _dk_clip_read_pid >/dev/null 2>&1

  # Start writes clip.pid and sock inside ~/.cac only, status sees running, stop cleans up.
  DISPLAY=":0" _dk_clip_start --hotkey ctrl+alt+y >/dev/null
  started_pid="$(_dk_clip_read_pid)"
  [[ -n "$started_pid" ]]
  [[ -f "$clip_home/clip.pid" && -S "$clip_home/clip.sock" ]]
  status_out="$(DISPLAY=":0" _dk_clip_cmd_status)"
  grep -q 'running' <<<"$status_out"
  grep -q 'ctrl+alt+y' <<<"$status_out"

  _dk_clip_stop >/dev/null
  ! _dk_clip_read_pid >/dev/null 2>&1
  [[ ! -e "$clip_home/clip.pid" && ! -e "$clip_home/clip.sock" && ! -e "$clip_home/clip.hotkey" ]]
)

# 25. Root trust boundary & X11 XAUTHORITY isolation checks (G1, S6).
! grep -q '"bash", "-lc"' "$repo_root/docker/docker-compose.yml"
grep -q -- '--noprofile' "$repo_root/docker/docker-compose.yml"
grep -q -- '--norc' "$repo_root/docker/docker-compose.yml"
! grep -Eq '^[[:space:]]*HOME="/home/' "$repo_root/docker/Dockerfile"
! grep -Eq '^[[:space:]]*PATH="/home/' "$repo_root/docker/Dockerfile"
grep -q '/etc/cac/root.env' "$repo_root/docker/entrypoint.sh"
grep -q 'runtime\.env' "$repo_root/docker/entrypoint.sh"
! grep -q 'ln -sfn "$CAC_RUNTIME_ENV_FILE" /root/.cac-env' "$repo_root/docker/entrypoint.sh"
! grep -q 'ln -sfn "$PROFILE_HOME/.cac" /root/.cac' "$repo_root/docker/entrypoint.sh"
grep -q -- '-auth "$DESKTOP_XAUTHORITY"' "$repo_root/docker/entrypoint.sh"
! grep -q -- '-ac +extension GLX' "$repo_root/docker/entrypoint.sh"

# 26. Upgrade & rollback fault-injection tests: backup failure, mid-install failure with cac-clip rollback, and restore failure preservation (G3).
(
  g3_home="$tmp_dir/g3-home"
  mkdir -p "$g3_home"
  touch "$g3_home/.bashrc"
  HOME="$g3_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
  mkdir -p "$g3_home/.cac/docker/data/home/cherny"
  printf 'KEEP_ENV=1\n' > "$g3_home/.cac/docker/.env"
  printf '{"session":"ok"}\n' > "$g3_home/.cac/docker/data/home/cherny/.claude.json"
  cat > "$g3_home/.cac/bin/cac-clip" <<'CLIP_OLD'
#!/usr/bin/env bash
if [[ "${1:-}" == "version" && "${2:-}" == "--short" ]]; then
  echo "0.2.2-old"
  exit 0
fi
exit 0
CLIP_OLD
  chmod 0755 "$g3_home/.cac/bin/cac-clip"
  printf '# sentinel-old-source\n' >> "$g3_home/.cac/source/src/main.sh"

  # 26a. Backup failure must abort BEFORE running install.sh.
  if HOME="$g3_home" SHELL="/bin/bash" CAC_TEST_FAIL_BACKUP=1 \
    "$g3_home/.cac/bin/cac" update --lan --repo "$lan_repo" --ref HEAD --force >/dev/null 2>&1; then
    echo "expected backup failure to abort upgrade" >&2
    exit 1
  fi
  grep -q '# sentinel-old-source' "$g3_home/.cac/source/src/main.sh"
  [[ "$("$g3_home/.cac/bin/cac-clip" version --short)" == "0.2.2-old" ]]

  # 26b. Mid-install failure (after modifying ~/.cac/source and replacing cac-clip) rolls back cac, cac-clip, source, .env, and data cleanly.
  bad_repo="$tmp_dir/g3-bad-repo"
  mkdir -p "$bad_repo"
  copy_tree_for_test "$lan_repo" "$bad_repo" --exclude '.git/'
  cat > "$bad_repo/install.sh" <<'BAD_INSTALL'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$HOME/.cac/source/src" "$HOME/.cac/bin"
printf '# partially-corrupted-source\n' > "$HOME/.cac/source/src/main.sh"
cat > "$HOME/.cac/bin/cac-clip" <<'NEW_CLIP'
#!/usr/bin/env bash
echo "9.9.9-mixed"
NEW_CLIP
chmod 0755 "$HOME/.cac/bin/cac-clip"
exit 1
BAD_INSTALL
  chmod +x "$bad_repo/install.sh"
  git -C "$bad_repo" init -q
  git -C "$bad_repo" config user.name test
  git -C "$bad_repo" config user.email test@example.com
  git -C "$bad_repo" add -A
  git -C "$bad_repo" commit -q -m "broken install midway"

  if HOME="$g3_home" SHELL="/bin/bash" \
    "$g3_home/.cac/bin/cac" update --lan --repo "$bad_repo" --ref HEAD --force >/dev/null 2>&1; then
    echo "expected mid-install failure to return non-zero" >&2
    exit 1
  fi
  grep -q '# sentinel-old-source' "$g3_home/.cac/source/src/main.sh"
  [[ "$("$g3_home/.cac/bin/cac-clip" version --short)" == "0.2.2-old" ]]
  [[ "$(cat "$g3_home/.cac/docker/.env")" == "KEEP_ENV=1" ]]
  [[ -f "$g3_home/.cac/docker/data/home/cherny/.claude.json" ]]
  HOME="$g3_home" "$g3_home/.cac/bin/cac" docker help >/dev/null

  # 26c. Restore failure must NOT delete backup_dir and must report its exact path.
  restore_fail_out="$tmp_dir/g3-restore-fail.err"
  if HOME="$g3_home" SHELL="/bin/bash" CAC_TEST_FAIL_RESTORE=1 \
    "$g3_home/.cac/bin/cac" update --lan --repo "$bad_repo" --ref HEAD --force >"$restore_fail_out" 2>&1; then
    echo "expected restore failure to return non-zero" >&2
    exit 1
  fi
  ! grep -q "previous install was restored" "$restore_fail_out"
  preserved_path="$(sed -n 's/.*backup preserved at: //p' "$restore_fail_out" | tail -n1 | tr -d '\r')"
  [[ -n "$preserved_path" && -d "$preserved_path" && -f "$preserved_path/backup-complete" ]]
  rm -rf "$preserved_path"
)

# 27. Remote SSH clipboard-only client mode (zero local Docker required) & SHA-256 verified binary download.
(
  remote_home="$(mktemp -d /tmp/cac-rcli.XXXXXX)"
  trap 'rm -rf "$remote_home"' EXIT
  no_docker_bin="$tmp_dir/no-docker-bin"
  mkdir -p "$remote_home" "$no_docker_bin"
  touch "$remote_home/.bashrc"

  python3 - "$no_docker_bin" <<'PY'
import os, sys
dst = sys.argv[1]
for d in os.environ.get("PATH", "").split(":"):
    if not d or not os.path.isdir(d):
        continue
    for name in os.listdir(d):
        if name in ("docker", "docker-compose", "cac", "cac-clip"):
            continue
        src = os.path.join(d, name)
        target = os.path.join(dst, name)
        if not os.path.exists(target) and os.access(src, os.X_OK) and not os.path.isdir(src):
            os.symlink(src, target)
PY

  ! PATH="$no_docker_bin" command -v docker >/dev/null 2>&1

  # Fresh client install without Docker in PATH.
  HOME="$remote_home" PATH="$no_docker_bin" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
  [[ -x "$remote_home/.cac/bin/cac" ]]
  [[ ! -e "$remote_home/bin" && ! -e "$remote_home/.cac-dist" ]]

  client_env=(HOME="$remote_home" CAC_DIR="$remote_home/.cac" PATH="$remote_home/.cac/bin:$no_docker_bin")

  # Status works with zero Docker and reports unconfigured remote mode.
  st_unconf="$(env "${client_env[@]}" cac clip status)"
  grep -q 'unconfigured' <<<"$st_unconf"

  # Starting without --ssh on a pure client fails cleanly with remote SSH guidance.
  if env "${client_env[@]}" cac clip start >"$tmp_dir/remote-no-target.out" 2>&1; then
    echo "expected cac clip start without target to fail on unconfigured client" >&2
    exit 1
  fi
  grep -q 'cac clip start --ssh' "$tmp_dir/remote-no-target.out"

  # Verify _dk_clip_download_release_binary enforces .sha256 (rejects bad checksum, accepts valid checksum).
  stub_src="$tmp_dir/stub-cac-clip"
  cat > "$stub_src" <<'CLIP_REMOTE_STUB'
#!/usr/bin/env bash
set -euo pipefail
sub="daemon"
if [[ $# -gt 0 && "$1" != -* ]]; then
  sub="$1"
  shift
fi
if [[ "$sub" == "version" ]]; then
  ver_file="$(dirname "$0")/../source/src/utils.sh"
  if [[ -f "$ver_file" ]]; then
    sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "$ver_file" | head -n1
  else
    echo "0.2.5"
  fi
  exit 0
fi

log_calls="${CAC_TEST_CLIP_CALL_LOG:-}"
[[ -n "$log_calls" ]] && printf 'SUB=%s ARGS=%s\n' "$sub" "$*" >> "$log_calls"

need_pw="${CAC_TEST_CLIP_REQUIRE_PW:-}"
pw_stdin=0
sock=""
args=("$@")
i=0
while [[ $i -lt ${#args[@]} ]]; do
  case "${args[$i]}" in
    --password-stdin) pw_stdin=1 ;;
    --socket)
      i=$((i + 1))
      sock="${args[$i]:-}"
      ;;
  esac
  i=$((i + 1))
done

if [[ "$sub" == "push" && -n "$sock" && -S "$sock" ]]; then
  [[ -n "$log_calls" ]] && printf 'VIA_SOCKET=%s\n' "$sock" >> "$log_calls"
  echo "OK target=socket display=:99 bytes=128"
  exit 0
fi

if [[ -n "$need_pw" ]]; then
  if [[ "$pw_stdin" -ne 1 ]]; then
    echo "check failed: no SSH password provided (set CAC_CLIP_SSH_PASSWORD or use key auth)" >&2
    exit 1
  fi
  IFS= read -r got_pw || true
  if [[ "$got_pw" != "$need_pw" ]]; then
    echo "check failed: ssh: handshake failed: ssh: unable to authenticate" >&2
    exit 1
  fi
fi

if [[ "$sub" == "check" ]]; then
  echo "READY target=ssh display=:99"
  exit 0
fi
if [[ "$sub" == "push" ]]; then
  echo "OK target=direct display=:99 bytes=256"
  exit 0
fi

# daemon mode
child=""
cleanup_daemon() {
  [[ -n "$child" ]] && kill -TERM "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  rm -f "$sock"
  exit 0
}
trap cleanup_daemon TERM INT
python3 - "$sock" <<'PY' &
import os, signal, socket, sys, time
sock_path = sys.argv[1]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass
srv.bind(sock_path)
srv.listen(2)
print("[00:00:00] connected target=ssh:cherny@10.10.0.2:2200 display=:99 hotkey=disabled (socket-only mode)", flush=True)
def handle_stop(_s, _f):
    try:
        os.unlink(sock_path)
    except FileNotFoundError:
        pass
    raise SystemExit(0)
signal.signal(signal.SIGTERM, handle_stop)
signal.signal(signal.SIGINT, handle_stop)
while True:
    time.sleep(1)
PY
child=$!
wait "$child"
CLIP_REMOTE_STUB
  chmod 0755 "$stub_src"

  (
    HOME="$remote_home"
    CAC_DIR="$remote_home/.cac"
    PATH="$no_docker_bin"
    export HOME CAC_DIR PATH
    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_common.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_clip.sh"

    art="$(_dk_clip_host_artifact_name)"
    valid_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$stub_src")"

    # Tampered checksum must fail closed.
    _self_curl_github() {
      local url="$1" out="$2"
      case "$url" in
        */releases/*)
          cat > "$out" <<JSON
{"tag_name":"v${CAC_VERSION}","assets":[
  {"name":"${art}","url":"https://mock.invalid/${art}"},
  {"name":"${art}.sha256","url":"https://mock.invalid/${art}.sha256"}
]}
JSON
          ;;
        https://mock.invalid/"${art}".sha256)
          printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$art" > "$out"
          ;;
        https://mock.invalid/"${art}")
          cp "$stub_src" "$out"
          ;;
      esac
    }
    rm -f "$remote_home/.cac/bin/cac-clip"
    if _dk_clip_download_release_binary "$remote_home/.cac/bin/cac-clip" 1; then
      echo "expected tampered cac-clip sha256 to fail closed" >&2
      exit 1
    fi
    [[ ! -e "$remote_home/.cac/bin/cac-clip" ]]

    # Valid checksum installs binary atomically.
    _self_curl_github() {
      local url="$1" out="$2"
      case "$url" in
        */releases/*)
          cat > "$out" <<JSON
{"tag_name":"v${CAC_VERSION}","assets":[
  {"name":"${art}","url":"https://mock.invalid/${art}"},
  {"name":"${art}.sha256","url":"https://mock.invalid/${art}.sha256"}
]}
JSON
          ;;
        https://mock.invalid/"${art}".sha256)
          printf '%s  %s\n' "$valid_sha" "$art" > "$out"
          ;;
        https://mock.invalid/"${art}")
          cp "$stub_src" "$out"
          ;;
      esac
    }
    _dk_clip_download_release_binary "$remote_home/.cac/bin/cac-clip" 1
    [[ -x "$remote_home/.cac/bin/cac-clip" ]]
  )

  call_log="$tmp_dir/remote-clip-calls.log"
  : > "$call_log"

  # Connect saves target and 0600 permissions inside ~/.cac/clip.env.
  env "${client_env[@]}" CAC_TEST_CLIP_CALL_LOG="$call_log" \
    cac clip connect cherny@10.10.0.1:2222 --identity /tmp/key-host1 >/dev/null
  [[ -f "$remote_home/.cac/clip.env" ]]
  clip_env_perm="$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$remote_home/.cac/clip.env")"
  [[ "$clip_env_perm" == "0o600" ]]
  grep -q 'SUB=check ARGS=--ssh cherny@10.10.0.1:2222 --identity /tmp/key-host1' "$call_log"
  st_conf="$(env "${client_env[@]}" cac clip status)"
  grep -q 'remote-ssh (cherny@10.10.0.1:2222)' <<<"$st_conf"

  # Switch to a new password-authenticated SSH target: must drop stale --identity /tmp/key-host1 and never persist password to disk.
  : > "$call_log"
  printf 'top-secret-ssh-pw\n' | env "${client_env[@]}" \
    CAC_TEST_CLIP_CALL_LOG="$call_log" \
    CAC_TEST_CLIP_REQUIRE_PW="top-secret-ssh-pw" \
    cac clip start --ssh cherny@10.10.0.2:2200 --no-hotkey --password-stdin >/dev/null

  ! grep -q '/tmp/key-host1' "$call_log"
  ! grep -rn 'top-secret-ssh-pw' "$remote_home/.cac" >/dev/null 2>&1
  st_run="$(env "${client_env[@]}" cac clip status)"
  grep -q 'running' <<<"$st_run"
  grep -q 'cherny@10.10.0.2:2200' <<<"$st_run"

  # Subsequent 'cac clip push' without --ssh reuses the active daemon Unix socket.
  : > "$call_log"
  env "${client_env[@]}" CAC_TEST_CLIP_CALL_LOG="$call_log" cac clip push >/dev/null
  grep -q "VIA_SOCKET=$remote_home/.cac/clip.sock" "$call_log"

  # Explicit 'cac clip push --ssh <other-host> --no-save' bypasses the daemon socket and leaves saved clip.env untouched.
  : > "$call_log"
  env "${client_env[@]}" CAC_TEST_CLIP_CALL_LOG="$call_log" \
    cac clip push --ssh cherny@10.10.0.3:2222 --no-save >/dev/null
  ! grep -q "VIA_SOCKET=" "$call_log"
  grep -q 'SUB=push ARGS=--ssh cherny@10.10.0.3:2222' "$call_log"
  grep -q '10.10.0.2:2200' "$remote_home/.cac/clip.env"
  ! grep -q '10.10.0.3' "$remote_home/.cac/clip.env"

  # Disconnect stops daemon and clears saved SSH target.
  env "${client_env[@]}" cac clip disconnect >/dev/null
  [[ ! -e "$remote_home/.cac/clip.pid" && ! -e "$remote_home/.cac/clip.sock" ]]
  ! grep -q '10.10.0.2' "$remote_home/.cac/clip.env" 2>/dev/null
)

# 28. Hysteria2 CLI probe avoids false TCP connect failure on UDP-only ports and redacts query secrets.
(
  masked="$(_dk_mask_proxy_display "hysteria2://my-pass@198.51.100.10:33335?obfs=salamander&obfs-password=my-obfs#node")"
  [[ "$masked" == "hysteria2://***@198.51.100.10:33335?obfs=salamander&obfs-password=***#node" ]]
  masked_q="$(_dk_mask_proxy_display "hy2://198.51.100.10:443?auth=query-secret&alpn=h3")"
  [[ "$masked_q" == "hy2://198.51.100.10:443?auth=***&alpn=h3" ]]

  # Port 65439 is out of range -> fails parse; unused loopback UDP port 65432 (no TCP listener) -> passes UDP endpoint probe!
  _dk_probe_proxy_uri "hysteria2://test-secret@127.0.0.1:65432?alpn=h3&insecure=1" >/dev/null
  ! _dk_probe_proxy_uri "socks5://127.0.0.1:65432" >/dev/null 2>&1
  ! _dk_probe_proxy_uri "hysteria2://test-secret@nonexistent.invalid:33335?alpn=h3" >/dev/null 2>&1
)

# 29. Security audit hardening: zero compose env secrets (N1), unprivileged gateway + no SYS_PTRACE + mem_limit (A2/M4),
#     persisted mount & CAC_DATA validation (A4), and redacted build hints / no Dockerfile xtrace on BUILD_PROXY (N4).
(
  ! grep -q 'privileged:[[:space:]]*true' "$repo_root/docker/docker-compose.yml"
  grep -q 'SYS_PTRACE' "$repo_root/docker/docker-compose.yml"
  ! grep -qE '^[[:space:]]+(CAC_SSH_PASSWORD|CAC_ROOT_PASSWORD|CAC_ROOT_PASSWORD_HASH|PROXY_URI|CAC_SINGBOX_CONFIG_B64):' "$repo_root/docker/docker-compose.yml"
  [[ "$(grep -c 'mem_limit:' "$repo_root/docker/docker-compose.yml")" -ge 2 ]]
  [[ "$(grep -c 'pids_limit:' "$repo_root/docker/docker-compose.yml")" -ge 2 ]]
  ! grep -q 'set -eux' "$repo_root/docker/Dockerfile.net"

  sec_test_dir="$tmp_dir/sec-audit/docker"
  mkdir -p "$sec_test_dir/lib"
  cp "$repo_root/docker/docker-compose.yml" "$sec_test_dir/docker-compose.yml"
  cp "$repo_root/docker/lib/dotenv.py" "$sec_test_dir/lib/dotenv.py"
  _docker_dir() { printf '%s\n' "$sec_test_dir"; }
  _dk_env_file="$sec_test_dir/.env"
  _dk_write_env PROXY_URI "socks5://u:p\$w@198.51.100.8:1080"
  _dk_write_env CAC_SSH_PASSWORD "ssh\$secret\"pw"
  _dk_write_env CAC_ROOT_PASSWORD "root\$secret"
  _dk_sync_secret_files

  [[ -f "$sec_test_dir/.secrets/net.env" && -f "$sec_test_dir/.secrets/cac.env" ]]
  net_perm="$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$sec_test_dir/.secrets/net.env")"
  cac_perm="$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$sec_test_dir/.secrets/cac.env")"
  [[ "$net_perm" == "0o600" && "$cac_perm" == "0o600" ]]
  [[ "$(python3 "$sec_test_dir/lib/dotenv.py" "$sec_test_dir/.secrets/net.env" get PROXY_URI)" == 'socks5://u:p$w@198.51.100.8:1080' ]]
  [[ "$(python3 "$sec_test_dir/lib/dotenv.py" "$sec_test_dir/.secrets/cac.env" get CAC_SSH_PASSWORD)" == 'ssh$secret"pw' ]]
  [[ "$(python3 "$sec_test_dir/lib/dotenv.py" "$sec_test_dir/.secrets/cac.env" get CAC_ROOT_PASSWORD)" == 'root$secret' ]]

  # CAC_DATA validation allows ./data under docker_dir, but blocks /, $HOME, ~/.ssh, docker_dir itself, .secrets, and lib.
  _dk_assert_safe_data_dir_path "$sec_test_dir/data"
  ! _dk_assert_safe_data_dir_path "/" >/dev/null 2>&1
  ! _dk_assert_safe_data_dir_path "$HOME" >/dev/null 2>&1
  ! _dk_assert_safe_data_dir_path "$HOME/.ssh" >/dev/null 2>&1
  ! _dk_assert_safe_data_dir_path "$HOME/.cac" >/dev/null 2>&1
  ! _dk_assert_safe_data_dir_path "$sec_test_dir" >/dev/null 2>&1
  ! _dk_assert_safe_data_dir_path "$sec_test_dir/.secrets" >/dev/null 2>&1
  ! _dk_assert_safe_data_dir_path "$sec_test_dir/lib" >/dev/null 2>&1

  # Installed symlink layout (~/.cac/docker -> ~/.cac/source/docker):
  # - install.sh prints 'Base data dir:' pointing to ~/.cac/docker/data
  # - default CAC_DATA=./data (resolving via realpath to ~/.cac/source/docker/data) MUST pass validation
  # - ~/.cac/source, ~/.cac/source/src, ~/.cac/bin, ~/.cac/docker, ~/.cac/docker/lib, ~/.cac/docker/.secrets MUST still fail
  sym_home="$tmp_dir/sym-install-home"
  mkdir -p "$sym_home"
  sym_home="$(cd "$sym_home" && pwd)"
  touch "$sym_home/.zshrc"
  install_out="$(HOME="$sym_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --yes)"
  grep -Fq "Base data dir:    ${sym_home}/.cac/docker/data" <<<"$install_out"
  [[ -L "$sym_home/.cac/docker" ]]
  (
    HOME="$sym_home"
    export HOME
    _docker_dir() { printf '%s\n' "$sym_home/.cac/docker"; }
    resolved_default="$(_dk_data_dir_abs "./data")"
    display_default="$(_dk_data_dir_display "./data")"
    [[ "$display_default" == "$sym_home/.cac/docker/data" ]]
    _dk_assert_safe_data_dir_path "$resolved_default"
    _dk_assert_safe_data_dir_path "$sym_home/.cac/data"
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac/docker" >/dev/null 2>&1
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac/docker/.secrets" >/dev/null 2>&1
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac/docker/lib" >/dev/null 2>&1
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac/source" >/dev/null 2>&1
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac/source/src" >/dev/null 2>&1
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac/bin" >/dev/null 2>&1
    ! _dk_assert_safe_data_dir_path "$sym_home/.cac" >/dev/null 2>&1
  )

  # Tampered mounts.json with sensitive host path or reserved container target must fail _dk_mounts_refresh_compose.
  printf '[{"host_path": "/etc", "container_path": "/mnt/etc", "mode": "rw"}]\n' > "$sec_test_dir/mounts.json"
  ! _dk_mounts_refresh_compose >/dev/null 2>&1
  printf '[{"host_path": "%s/safe-extra", "container_path": "/root/hijack", "mode": "rw"}]\n' "$tmp_dir" > "$sec_test_dir/mounts.json"
  ! _dk_mounts_refresh_compose >/dev/null 2>&1
  rm -f "$sec_test_dir/mounts.json"

  # Build failure hint must redact proxy credentials.
  hint_out="$(_dk_build_proxy_hint "socks5://alice:ultra-secret-build-pw@198.51.100.9:1080" 2>&1)"
  ! grep -Fq "ultra-secret-build-pw" <<<"$hint_out"
  grep -Fq "socks5://***@198.51.100.9:1080" <<<"$hint_out"
)

# 30. Clipboard compression threshold CLI/env wiring (default 1MB, custom threshold, 0 disable, socket override).
(
  ct_home="$(mktemp -d /tmp/cac-ct.XXXXXX)"
  trap 'rm -rf "$ct_home"' EXIT
  mkdir -p "$ct_home/.cac/bin"
  touch "$ct_home/.bashrc"
  HOME="$ct_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null

  ct_log="$ct_home/clip-ct-calls.log"
  cat > "$ct_home/.cac/bin/cac-clip" <<'CT_STUB'
#!/usr/bin/env bash
set -euo pipefail
sub="daemon"
if [[ $# -gt 0 && "$1" != -* ]]; then
  sub="$1"
  shift
fi
if [[ "$sub" == "version" ]]; then
  ver_file="$(dirname "$0")/../source/src/utils.sh"
  sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "$ver_file" | head -n1
  exit 0
fi
[[ -n "${CAC_TEST_CT_LOG:-}" ]] && printf 'SUB=%s ARGS=%s\n' "$sub" "$*" >> "$CAC_TEST_CT_LOG"
if [[ "$sub" == "check" ]]; then
  echo "READY target=ssh display=:99"
  exit 0
fi
if [[ "$sub" == "push" ]]; then
  echo "OK target=ssh display=:99 bytes=512"
  exit 0
fi
sock=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--socket" ]]; then
    shift
    sock="${1:-}"
  fi
  shift 2>/dev/null || true
done
python3 - "$sock" <<'PY' &
import os, signal, socket, sys, time
sp = sys.argv[1]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    os.unlink(sp)
except FileNotFoundError:
    pass
s.bind(sp)
s.listen(1)
print("[00:00:00] connected target=ssh:cherny@10.20.0.1:2222 display=:99 hotkey=disabled (socket-only mode)", flush=True)
def stop(_a, _b):
    try:
        os.unlink(sp)
    except FileNotFoundError:
        pass
    raise SystemExit(0)
signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
while True:
    time.sleep(1)
PY
child=$!
trap 'kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; exit 0' TERM INT
wait "$child"
CT_STUB
  chmod 0755 "$ct_home/.cac/bin/cac-clip"

  ct_env=(HOME="$ct_home" CAC_DIR="$ct_home/.cac" CAC_TEST_CT_LOG="$ct_log")

  # Default threshold is 1MB.
  st_def="$(env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip status)"
  grep -q 'auto above 1MB (PNG)' <<<"$st_def"

  # Invalid --compress-threshold fails closed.
  ! env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip start --ssh cherny@10.20.0.1:2222 --compress-threshold 99GB >/dev/null 2>&1

  # Start daemon with default 1MB threshold, verify flag passed to daemon.
  : > "$ct_log"
  env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip start --ssh cherny@10.20.0.1:2222 --no-hotkey >/dev/null
  grep -q -- '--compress-threshold 1MB' "$ct_log"

  # Push with matching threshold uses daemon socket without redundant override; push with --compress-threshold 0 passes explicit override on socket push.
  : > "$ct_log"
  env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip push >/dev/null
  grep -q 'SUB=push ARGS=--socket ' "$ct_log"
  ! grep -q -- '--compress-threshold' "$ct_log"

  : > "$ct_log"
  env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip push --compress-threshold 0 >/dev/null
  grep -q -- '--compress-threshold 0' "$ct_log"

  # Restart with --compress-threshold 0 persists to clip.env and status reports disabled.
  env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip restart --compress-threshold 0 >/dev/null
  st_dis="$(env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip status)"
  grep -q 'Compress:[[:space:]]*disabled' <<<"$st_dis"
  env "${ct_env[@]}" "$ct_home/.cac/bin/cac" clip stop >/dev/null
)

# 30. Audit regression suite: sha256 filename binding, port validation & DinD wan_net selection,
#     mounts.json TSV injection & /bin + /run/* blocking, proxy masking, env allowlist, sync_tree read-only tolerance.
(
  sec_dir="$tmp_dir/audit-regressions"
  mkdir -p "$sec_dir/sha" "$sec_dir/docker/lib" "$sec_dir/ro-src/sub" "$sec_dir/ro-dst/docker"
  cp "$repo_root/docker/lib/dotenv.py" "$sec_dir/docker/lib/dotenv.py"

  # 30a. _verify_sha256_file rejects filename mismatch, /dev/null traversal, and empty files.
  printf 'real-payload\n' > "$sec_dir/sha/real.zip"
  printf 'other-payload\n' > "$sec_dir/sha/other.json"
  other_sum="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$sec_dir/sha/other.json")"
  real_sum="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$sec_dir/sha/real.zip")"
  null_sum="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  printf '%s  other.json\n' "$other_sum" > "$sec_dir/sha/mismatch.sha256"
  printf '%s  /dev/null\n' "$null_sum" > "$sec_dir/sha/devnull.sha256"
  : > "$sec_dir/sha/empty.sha256"
  printf '%s  real.zip\n' "$real_sum" > "$sec_dir/sha/good.sha256"
  ! _verify_sha256_file "$sec_dir/sha" mismatch.sha256 real.zip
  ! _verify_sha256_file "$sec_dir/sha" devnull.sha256 real.zip
  ! _verify_sha256_file "$sec_dir/sha" empty.sha256 real.zip
  _verify_sha256_file "$sec_dir/sha" good.sha256 real.zip

  # 30b. _dk_validate_port rejects leading-zero octal and out-of-range values; _dk_port_select_wan_net skips internal cac_dind_lan.
  ! _dk_validate_port "08080"
  ! _dk_validate_port "0"
  ! _dk_validate_port "65536"
  _dk_validate_port "8080"
  _dk_host_docker() {
    if [[ "$1" == "inspect" ]]; then
      printf 'proj_cac_dind_lan\nproj_cac_lan\nproj_cac_wan\n'
    elif [[ "$1" == "network" && "$2" == "inspect" ]]; then
      [[ "$5" == "proj_cac_wan" ]] && printf 'false\n' || printf 'true\n'
    fi
  }
  [[ "$(_dk_port_select_wan_net boris-net proj_cac_lan)" == "proj_cac_wan" ]]

  # 30c. mounts.json rejects tab-injection, /run/* subdir, and /bin reserved target.
  _docker_dir() { printf '%s\n' "$sec_dir/docker"; }
  printf '[{"host_path":"/tmp/safe\\t/mnt/ok","container_path":"/root/hijack","mode":"rw"}]\n' > "$sec_dir/docker/mounts.json"
  ! _dk_mounts_refresh_compose >/dev/null 2>&1
  printf '[{"host_path":"/run/user/1000","container_path":"/mnt/runuser","mode":"rw"}]\n' > "$sec_dir/docker/mounts.json"
  ! _dk_mounts_refresh_compose >/dev/null 2>&1
  printf '[{"host_path":"/tmp/okdir","container_path":"/bin","mode":"rw"}]\n' > "$sec_dir/docker/mounts.json"
  ! _dk_mounts_refresh_compose >/dev/null 2>&1
  rm -f "$sec_dir/docker/mounts.json" "$sec_dir/docker/docker-compose.mounts.yml"

  # 30d. _dk_mask_proxy_display masks vmess://, legacy ss://, and passwords containing '@'; _dk_normalize_proxy_uri splits on last '@'.
  [[ "$(_dk_mask_proxy_display 'vmess://eyJhZGQiOiIxLjIuMy40In0=')" == "vmess://***" ]]
  [[ "$(_dk_mask_proxy_display 'ss://YWVzLTI1Ni1nY206c2VjcmV0QDEuMi4zLjQ6ODM4OA==')" == "ss://***" ]]
  [[ "$(_dk_mask_proxy_display 'http://alice:p@ss@proxy.test:8080')" == "http://***@proxy.test:8080" ]]
  [[ "$(_dk_normalize_proxy_uri 'http://alice:p@ss@127.0.0.1:8080')" == "http://alice:p@ss@host.docker.internal:8080" ]]

  # 30e. _dk_load_env blocks non-allowlisted vars (e.g. BASH_ENV, LD_PRELOAD).
  _dk_env_file="$sec_dir/docker/.env"
  printf 'CAC_FAKE_USER=alice\nBASH_ENV=/tmp/pwn\nLD_PRELOAD=/tmp/pwn.so\n' > "$_dk_env_file"
  unset CAC_FAKE_USER BASH_ENV LD_PRELOAD
  _dk_load_env
  [[ "${CAC_FAKE_USER:-}" == "alice" ]]
  [[ -z "${BASH_ENV:-}" && -z "${LD_PRELOAD:-}" ]]

  # 30f. sync_tree.py tolerates read-only dirs/files and preserves broken docker/data symlink.
  printf 'v1\n' > "$sec_dir/ro-src/sub/file.txt"
  chmod 0444 "$sec_dir/ro-src/sub/file.txt"
  chmod 0555 "$sec_dir/ro-src/sub"
  ln -s "/nonexistent/target" "$sec_dir/ro-dst/docker/data"
  python3 "$repo_root/docker/lib/sync_tree.py" --delete --exclude-path 'docker/data' "$sec_dir/ro-src" "$sec_dir/ro-dst"
  [[ -L "$sec_dir/ro-dst/docker/data" ]]
  [[ "$(cat "$sec_dir/ro-dst/sub/file.txt")" == "v1" ]]
  chmod 0755 "$sec_dir/ro-src/sub" "$sec_dir/ro-dst/sub"
  chmod 0644 "$sec_dir/ro-src/sub/file.txt" "$sec_dir/ro-dst/sub/file.txt"

  # 30g. Standalone install-lan.sh passes auth header via env (not argv); entrypoint avoids g+rwX & cleans CAC_FAKE_*.
  grep -q 'CAC_HTTPS_AUTH_HEADER=' "$repo_root/scripts/install-lan.sh"
  ! grep -q 'python3 - "$url" "$output" "$token_header"' "$repo_root/scripts/install-lan.sh"
  ! grep -q 'chmod -R u+rwX,g+rwX' "$repo_root/docker/entrypoint.sh"
  grep -q 'append_runtime_export HOSTNAME "\$CAC_HOSTNAME"' "$repo_root/docker/entrypoint.sh"
  grep -q 'CAC_FAKE_USER' "$repo_root/docker/entrypoint.sh"
  grep -q 'CAC_AGENT_CACHE_BUST' "$repo_root/src/cmd_docker_runtime.sh"
  grep -q 'helper_listen_port=18080' "$repo_root/src/cmd_docker_ports.sh"
  grep -q 'systempaths=unconfined' "$repo_root/docker/docker-compose.yml"
)

# 31. cac migrate — legacy v0.1.x / v0.2.x audit, dry-run immutability, backup, migration, idempotency, safety & stack inspect.
(
  unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_BUILD_LOCAL CAC_SINGBOX_CONFIG_B64 CAC_DIND_MODE CAC_ENABLE_DIND CAC_DOCKER_DIR
  _dk_is_legacy_default_dind_image_ref "ghcr.io/zmk112/cac-docker-claude-dind:v0.2.15" "privileged"
  ! _dk_is_legacy_default_dind_image_ref "${CAC_DIND_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" "privileged"
  _dk_is_legacy_default_dind_image_ref "ghcr.io/ZMK112/cac-docker-claude-dind-rootless:v0.2.15" "rootless"
  ! _dk_is_legacy_default_dind_image_ref "${CAC_DIND_ROOTLESS_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" "rootless"
  _dk_is_legacy_default_dind_client_image_ref "ghcr.io/zmk112/cac-docker-claude-dind-client:v0.2.15"
  ! _dk_is_legacy_default_dind_client_image_ref "${CAC_DIND_CLIENT_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}"

  # 31a. Full v0.1.x legacy host layout + .env + mounts + /root/.cac-env migration (dry-run -> apply -> idempotent re-run).
  m_home="$tmp_dir/migrate-home"
  m_extra="$tmp_dir/migrate-extra-mount"
  mkdir -p "$m_home/bin" "$m_extra"
  cat > "$m_home/.zshrc" <<'EOF'
export USER_LINE=1
# >>> cac — Claude Code Cloak >>>
export PATH="$HOME/bin:$HOME/.cac/bin:$PATH"
alias claude="$HOME/.cac/bin/claude"
# <<< cac — Claude Code Cloak <<<
export USER_TAIL=1
EOF
  HOME="$m_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --yes >/dev/null
  # Re-inject legacy artifacts to simulate an old v0.1.x machine upgraded in-place.
  cat > "$m_home/.zshrc" <<'EOF'
export USER_LINE=1
# >>> cac — Claude Code Cloak >>>
export PATH="$HOME/bin:$HOME/.cac/bin:$PATH"
alias claude="$HOME/.cac/bin/claude"
# <<< cac — Claude Code Cloak <<<
export USER_TAIL=1
EOF
  mkdir -p "$m_home/.cac-dist/docker/data/home/cherny/.claude" "$m_home/.cac-dist/docker/data/root/.claude"
  printf 'preserve-me\n' > "$m_home/.cac-dist/docker/data/home/cherny/.claude/session.txt"
  printf 'legacy-root-claude\n' > "$m_home/.cac-dist/docker/data/root/.claude/old.txt"
  printf 'export STALE=1\n' > "$m_home/.cac-dist/docker/data/root/.cac-env"
  ln -s /home/cherny/.claude "$m_home/.cac-dist/docker/data/root/.cac"
  cat > "$m_home/.cac-dist/docker/.env" <<EOF
PROXY_URI=socks5h://host.docker.internal:7890
CAC_DOCKER_IMAGE=ghcr.io/zmk112/claude-docker:v0.1.28
CAC_NET_IMAGE=ghcr.io/zmk112/claude-docker-net:v0.1.30
CAC_DIND_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind:v0.2.15
CAC_DIND_CLIENT_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind-client:v0.2.15
CAC_SSH_PASSWORD=cherny
CAC_DIND_MODE=privileged
DEPLOY_MODE=macvlan
MACVLAN_SUBNET=10.0.0.0/24
CAC_DOCKER_PROXY_NAME=boris-docker-proxy
CAC_WORKSPACE_HOST=/old/workspace
EOF
  chmod 0644 "$m_home/.cac-dist/docker/.env"
  printf '[{"host_path":"%s","container_path":"/mnt/extra","mode":"rw"}]\n' "$m_extra" > "$m_home/.cac/source/docker/mounts.json"
  ln -s "$m_home/.cac-dist/cac" "$m_home/bin/cac"

  # Dry-run must list planned actions and make ZERO changes.
  env_hash_before="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.cac-dist/docker/.env")"
  rc_hash_before="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.zshrc")"
  dry_out="$(HOME="$m_home" SHELL="/bin/zsh" "$m_home/.cac/bin/cac" migrate --dry-run --no-restart --lan 2>&1)"
  grep -q '\[update\]' <<<"$dry_out"
  grep -q '\[layout\]' <<<"$dry_out"
  grep -q '\[shell\]' <<<"$dry_out"
  grep -q '\[env\]' <<<"$dry_out"
  grep -q '\[security\]' <<<"$dry_out"
  grep -q '\[secrets\]' <<<"$dry_out"
  grep -q '\[mounts\]' <<<"$dry_out"
  grep -q 'Dry run complete' <<<"$dry_out"
  [[ "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.cac-dist/docker/.env")" == "$env_hash_before" ]]
  [[ "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$m_home/.zshrc")" == "$rc_hash_before" ]]
  [[ -d "$m_home/.cac-dist" ]]
  [[ -L "$m_home/bin/cac" ]]
  [[ ! -e "$m_home/.cac/source/docker/.env" ]]
  [[ ! -e "$m_home/.cac/source/docker/.secrets" ]]
  [[ ! -e "$m_home/.cac/source/docker/docker-compose.mounts.yml" ]]
  [[ ! -e "$m_home/.cac/backups" ]]

  # Real migration (--no-restart --yes) applies all host/config/secrets/mounts/data migrations with backup.
  mig_out="$(HOME="$m_home" SHELL="/bin/zsh" "$m_home/.cac/bin/cac" migrate --yes --no-restart --no-cleanup 2>&1)"
  grep -q 'Migration complete' <<<"$mig_out"
  [[ ! -e "$m_home/.cac-dist" ]]
  [[ ! -e "$m_home/bin/cac" ]]
  [[ -f "$m_home/.cac/docker/.env" ]]
  [[ "$(python3 -c 'import os,stat,sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")' "$m_home/.cac/docker/.env")" == "0600" ]]
  [[ -f "$m_home/.cac/docker/data/home/cherny/.claude/session.txt" ]]
  [[ "$(cat "$m_home/.cac/docker/data/home/cherny/.claude/session.txt")" == "preserve-me" ]]
  [[ -f "$m_home/.cac/docker/data/root/.claude/old.txt" ]]
  [[ ! -e "$m_home/.cac/docker/data/root/.cac-env" ]]
  [[ ! -L "$m_home/.cac/docker/data/root/.cac" ]]
  grep -q '# >>> cac-docker-claude >>>' "$m_home/.zshrc"
  ! grep -q 'alias claude=' "$m_home/.zshrc"
  grep -q 'USER_LINE=1' "$m_home/.zshrc"
  grep -q 'USER_TAIL=1' "$m_home/.zshrc"

  dotenv_py="$m_home/.cac/docker/lib/dotenv.py"
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DOCKER_IMAGE)" == "${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_NET_IMAGE)" == "${CAC_NET_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIND_IMAGE)" == "${CAC_DIND_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIND_CLIENT_IMAGE)" == "${CAC_DIND_CLIENT_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_NET_CONTAINER_NAME)" == "boris-net" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_LAN_SUBNET)" == "192.168.188.0/24" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_PROXY_CONFIG_KIND)" == "uri" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIRECT_DOMAIN_KEYWORDS)" == "akamai-access.com,timeresearch,rockbund" ]]
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has DEPLOY_MODE
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has MACVLAN_SUBNET
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_DOCKER_PROXY_NAME
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_WORKSPACE_HOST
  migrated_pw="$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_SSH_PASSWORD)"
  [[ -n "$migrated_pw" && "$migrated_pw" != "cherny" ]]
  if [[ "$(uname -s)" == "Linux" ]]; then
    [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIND_MODE)" == "rootless" ]]
  fi
  [[ -f "$m_home/.cac/docker/.secrets/net.env" && -f "$m_home/.cac/docker/.secrets/cac.env" ]]
  [[ "$(python3 -c 'import os,stat,sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")' "$m_home/.cac/docker/.secrets/cac.env")" == "0600" ]]
  [[ -f "$m_home/.cac/docker/docker-compose.mounts.yml" ]]
  grep -q '/mnt/extra' "$m_home/.cac/docker/docker-compose.mounts.yml"

  # Backup directory exists with 0700 and preserves original pre-migration .env.
  backup_dirs=("$m_home/.cac/backups"/migrate-*)
  [[ "${#backup_dirs[@]}" -eq 1 && -d "${backup_dirs[0]}" ]]
  [[ "$(python3 -c 'import os,stat,sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):04o}")' "${backup_dirs[0]}")" == "0700" ]]
  grep -q 'claude-docker:v0.1.28' "${backup_dirs[0]}/.env"

  # Re-running migrate is strictly idempotent and creates no extra backup.
  second_out="$(HOME="$m_home" SHELL="/bin/zsh" "$m_home/.cac/bin/cac" migrate --yes --no-restart --no-cleanup 2>&1)"
  grep -q 'Everything is already up to date' <<<"$second_out"
  backup_dirs_after=("$m_home/.cac/backups"/migrate-*)
  [[ "${#backup_dirs_after[@]}" -eq 1 ]]

  # 31b. Custom pinned image preserved, ~/.cac-dist data collision preserved, non-symlink ~/bin/cac untouched.
  c_home="$tmp_dir/migrate-safety"
  mkdir -p "$c_home/bin"
  HOME="$c_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --yes >/dev/null
  mkdir -p "$c_home/.cac/docker/data" "$c_home/.cac-dist/docker/data"
  printf 'custom-script\n' > "$c_home/bin/cac"
  cat > "$c_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5h://host.docker.internal:7890
CAC_DOCKER_IMAGE=registry.corp.internal/my-cac:2026.01
CAC_SSH_PASSWORD=already-strong-secret
EOF
  chmod 0600 "$c_home/.cac/docker/.env"
  safe_out="$(HOME="$c_home" SHELL="/bin/zsh" "$c_home/.cac/bin/cac" migrate --yes --no-restart --no-cleanup 2>&1)"
  [[ "$(python3 "$c_home/.cac/docker/lib/dotenv.py" "$c_home/.cac/docker/.env" get CAC_DOCKER_IMAGE)" == "registry.corp.internal/my-cac:2026.01" ]]
  [[ -d "$c_home/.cac-dist/docker/data" ]]
  [[ -f "$c_home/bin/cac" ]]
  grep -q 'preserved to prevent data loss' <<<"$safe_out"
  grep -q 'non-symlink ~/bin/cac' <<<"$safe_out"

  # 31c. _dk_migrate_inspect_stack handles Docker's empty '[]' inspect output, legacy single-container, and clean modern stack.
  (
    _dk_host_docker() {
      if [[ "$1" == "inspect" ]]; then
        printf '[]\n'
        return 1
      fi
      return 1
    }
    _dk_image_platform() { printf '\n'; }
    ins_none="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/amd64)"
    grep -q '^EXISTS=0$' <<<"$ins_none"

    _dk_host_docker() {
      if [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
        cat <<'JSON'
[{"Image":"sha256:oldmain","State":{"Status":"running"},"HostConfig":{"Devices":[{"PathOnHost":"/dev/net/tun"}],"SecurityOpt":["seccomp:unconfined"],"CapAdd":["NET_ADMIN"]},"Config":{"Env":[]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"}],"NetworkSettings":{"Networks":{"bridge":{}}}}]
JSON
      elif [[ "$1" == "inspect" ]]; then
        printf '[]\n'
        return 1
      elif [[ "$1" == "image" && "$2" == "inspect" ]]; then
        printf 'sha256:newimg\n'
      else
        return 1
      fi
    }
    _dk_image_platform() { printf 'linux/arm64\n'; }
    ins_legacy="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 privileged main:v2 net:v2 dind:v2 linux/arm64)"
    grep -q '^EXISTS=1$' <<<"$ins_legacy"
    grep -q '^MAIN_WORKSPACE=/tmp/ws1$' <<<"$ins_legacy"
    grep -q 'legacy single-container v0.1.x' <<<"$ins_legacy"
    grep -q 'systempaths=unconfined' <<<"$ins_legacy"
    grep -q 'SYS_PTRACE' <<<"$ins_legacy"
    grep -q 'gateway container missing' <<<"$ins_legacy"
    grep -q 'isolated DinD sidecar' <<<"$ins_legacy"

    _dk_host_docker() {
      if [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
        cat <<'JSON'
[{"Image":"sha256:maincur","State":{"Status":"running"},"HostConfig":{"Devices":[],"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"CapAdd":["NET_ADMIN","SYS_ADMIN","SYS_PTRACE"]},"Config":{"Env":["DOCKER_HOST=unix:///run/cac-dind/docker.sock"]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"},{"Destination":"/root/.cac-auth.secret","Source":"/s/cac.env"},{"Destination":"/run/cac-dind","Source":"v"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{}}}}]
JSON
      elif [[ "$1" == "inspect" && "$2" == "boris-net" ]]; then
        cat <<'JSON'
[{"Image":"sha256:netcur","State":{"Status":"running"},"Config":{"Env":["CAC_ENABLE_DIND=1"]},"Mounts":[{"Destination":"/run/cac-secrets/net.env","Source":"/s/net.env"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{},"docker_cac_wan":{},"docker_cac_dind_lan":{}}}}]
JSON
      elif [[ "$1" == "inspect" && "$2" == "boris-dind" ]]; then
        cat <<'JSON'
[{"Image":"sha256:dindcur","State":{"Status":"running"},"HostConfig":{"Privileged":false,"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"Devices":[{"PathOnHost":"/dev/fuse"},{"PathOnHost":"/dev/net/tun"}]}}]
JSON
      elif [[ "$1" == "image" && "$2" == "inspect" ]]; then
        case "$5" in
          main:v2) printf 'sha256:maincur\n' ;;
          net:v2)  printf 'sha256:netcur\n' ;;
          dind:v2) printf 'sha256:dindcur\n' ;;
        esac
      else
        return 1
      fi
    }
    ins_clean="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/arm64)"
    grep -q '^EXISTS=1$' <<<"$ins_clean"
    ! grep -q '^REASON=' <<<"$ins_clean"
  )

  # 31d. _dk_migrate_cleanup_conflicting_networks removes only orphaned foreign subnet-colliding networks.
  (
    rm_log="$tmp_dir/net-rm.log"
    : > "$rm_log"
    _dk_host_docker() {
      if [[ "$1" == "network" && "$2" == "ls" ]]; then
        printf 'claude-docker_cac_lan\ndocker_cac_lan\nbusy_cac_lan\nother_bridge\n'
      elif [[ "$1" == "network" && "$2" == "inspect" ]]; then
        case "$3" in
          claude-docker_cac_lan)
            printf '[{"Labels":{"com.docker.compose.project":"claude-docker"},"Containers":{},"IPAM":{"Config":[{"Subnet":"192.168.188.0/24"}]}}]\n' ;;
          docker_cac_lan)
            printf '[{"Labels":{"com.docker.compose.project":"docker"},"Containers":{},"IPAM":{"Config":[{"Subnet":"192.168.188.0/24"}]}}]\n' ;;
          busy_cac_lan)
            printf '[{"Labels":{"com.docker.compose.project":"old"},"Containers":{"cid1":{}},"IPAM":{"Config":[{"Subnet":"192.168.188.0/24"}]}}]\n' ;;
        esac
      elif [[ "$1" == "network" && "$2" == "rm" ]]; then
        printf '%s\n' "$3" >> "$rm_log"
      fi
    }
    _dk_migrate_cleanup_conflicting_networks "192.168.188.0/24" "192.168.189.0/24" "/tmp/src/docker" >/dev/null
    [[ "$(cat "$rm_log")" == "claude-docker_cac_lan" ]]
  )

  # 31e. Ubuntu 24.04+ AppArmor userns restriction detection in install.sh & cac migrate --dry-run.
  (
    aa_one="$tmp_dir/aa_userns_1"
    aa_zero="$tmp_dir/aa_userns_0"
    printf '1\n' > "$aa_one"
    printf '0\n' > "$aa_zero"

    aa_home="$tmp_dir/aa-install-home"
    mkdir -p "$aa_home"
    inst_warn="$(HOME="$aa_home" SHELL="/bin/bash" CAC_INSTALL_HOST_OS=Linux CAC_APPARMOR_USERNS_SYSCTL_PATH="$aa_one" bash "$repo_root/install.sh" --yes 2>&1)"
    grep -q 'kernel.apparmor_restrict_unprivileged_userns = 1' <<<"$inst_warn"
    grep -q '/etc/sysctl.d/99-cac-userns.conf' <<<"$inst_warn"
    grep -q 'sudo sysctl -p' <<<"$inst_warn"

    inst_clean="$(HOME="$aa_home" SHELL="/bin/bash" CAC_INSTALL_HOST_OS=Linux CAC_APPARMOR_USERNS_SYSCTL_PATH="$aa_zero" bash "$repo_root/install.sh" --yes 2>&1)"
    ! grep -q 'kernel.apparmor_restrict_unprivileged_userns = 1' <<<"$inst_clean"

    if [[ "$(uname -s)" == "Linux" ]]; then
      mig_aa="$(HOME="$m_home" SHELL="/bin/zsh" CAC_APPARMOR_USERNS_SYSCTL_PATH="$aa_one" "$m_home/.cac/bin/cac" migrate --dry-run --no-restart 2>&1)"
      grep -q 'rootless DinD' <<<"$mig_aa"
      grep -q 'agy auto mode' <<<"$mig_aa"
      grep -q '99-cac-userns.conf' <<<"$mig_aa"
    fi
  )
)

# 32. Native Linux UID/GID auto-alignment & colliding built-in UID/GID relocation (node:1000).
(
  uid_dir="$tmp_dir/uid-align/docker"
  mkdir -p "$uid_dir/lib" "$tmp_dir/uid-align/ws"
  cp "$repo_root/docker/docker-compose.yml" "$uid_dir/docker-compose.yml"
  cp "$repo_root/docker/lib/dotenv.py" "$uid_dir/lib/dotenv.py"
  _docker_dir() { printf '%s\n' "$uid_dir"; }
  _dk_env_file="$uid_dir/.env"
  : > "$_dk_env_file"
  unset CAC_FAKE_UID CAC_FAKE_GID

  # 32a. Native Linux non-root host (>=1000) aligns to host UID/GID; root/system IDs fall back to 1001.
  _cac_host_os() { printf 'linux\n'; }
  _dk_host_uid() { printf '1000\n'; }
  _dk_host_gid() { printf '1000\n'; }
  [[ "$(_dk_runtime_uid)" == "1000" ]]
  [[ "$(_dk_runtime_gid)" == "1000" ]]

  _dk_host_uid() { printf '1000\n'; }
  _dk_host_gid() { printf '100\n'; }
  [[ "$(_dk_runtime_uid)" == "1000" ]]
  [[ "$(_dk_runtime_gid)" == "1001" ]]

  _dk_host_uid() { printf '0\n'; }
  _dk_host_gid() { printf '0\n'; }
  [[ "$(_dk_runtime_uid)" == "1001" ]]
  [[ "$(_dk_runtime_gid)" == "1001" ]]

  # 32b. macOS always defaults to 1001:1001 even when host UID is >=1000 or 501.
  _cac_host_os() { printf 'macos\n'; }
  _dk_host_uid() { printf '501\n'; }
  _dk_host_gid() { printf '20\n'; }
  [[ "$(_dk_runtime_uid)" == "1001" ]]
  [[ "$(_dk_runtime_gid)" == "1001" ]]

  # 32c. Explicit .env and environment overrides take precedence over auto-alignment.
  _cac_host_os() { printf 'linux\n'; }
  _dk_host_uid() { printf '1000\n'; }
  _dk_host_gid() { printf '1000\n'; }
  _dk_write_env CAC_FAKE_UID "1042"
  _dk_write_env CAC_FAKE_GID "1043"
  unset CAC_FAKE_UID CAC_FAKE_GID
  [[ "$(_dk_runtime_uid)" == "1042" ]]
  [[ "$(_dk_runtime_gid)" == "1043" ]]
  [[ "$(CAC_FAKE_UID=1099 _dk_runtime_uid)" == "1099" ]]
  [[ "$(CAC_FAKE_GID=1098 _dk_runtime_gid)" == "1098" ]]

  # 32d. _dk_compose passes resolved CAC_FAKE_UID/CAC_FAKE_GID to docker compose.
  : > "$_dk_env_file"
  unset CAC_FAKE_UID CAC_FAKE_GID
  _dk_host_uid() { printf '1000\n'; }
  _dk_host_gid() { printf '1000\n'; }
  _dk_workspace_host_abs() { printf '%s\n' "$tmp_dir/uid-align/ws"; }
  _dk_docker_platform() { printf 'linux/amd64\n'; }
  _dk_mounts_refresh_compose() { return 0; }
  _dk_compose_files() { _dk_compose_files_result=(-f "$uid_dir/docker-compose.yml"); }
  mock_docker_dir="$tmp_dir/uid-align/bin"
  mkdir -p "$mock_docker_dir"
  cat > "$mock_docker_dir/docker" <<'MOCK'
#!/usr/bin/env bash
printf 'UID=%s GID=%s\n' "${CAC_FAKE_UID:-}" "${CAC_FAKE_GID:-}"
MOCK
  chmod 0755 "$mock_docker_dir/docker"
  compose_out="$(PATH="$mock_docker_dir:$PATH" _dk_compose ps)"
  [[ "$compose_out" == "UID=1000 GID=1000" ]]

  # 32e. docker/entrypoint.sh relocates colliding >=1000 users/groups (e.g. node:1000), skips <1000, and guards PROFILE_HOME.
  (
    # shellcheck disable=SC1091
    source "$repo_root/docker/entrypoint.sh" --source-only
    PROFILE_HOME="/home/cherny"
    reloc_log="$tmp_dir/uid-align/reloc.log"
    : > "$reloc_log"
    getent() {
      case "$1" in
        group)
          if [[ -n "${2:-}" ]]; then
            return 1
          fi
          printf 'root:x:0:\ndialout:x:20:\nnode:x:1000:\ncherny:x:1001:\n'
          ;;
        passwd)
          if [[ "${2:-}" == "node" ]]; then
            printf 'node:x:1000:1000::/home/node:/bin/bash\n'
          elif [[ "${2:-}" == "shadow" ]]; then
            printf 'shadow:x:1002:1002::/home/cherny:/bin/bash\n'
          else
            printf 'root:x:0:0::/root:/bin/bash\nnode:x:1000:1000::/home/node:/bin/bash\ncherny:x:1001:1001::/home/cherny:/bin/bash\nshadow:x:1002:1002::/home/cherny:/bin/bash\n'
          fi
          ;;
      esac
    }
    groupmod() { printf 'groupmod %s\n' "$*" >> "$reloc_log"; }
    usermod() { printf 'usermod %s\n' "$*" >> "$reloc_log"; }

    _relocate_conflicting_groups 1000 cherny
    _relocate_conflicting_users 1000 cherny
    grep -q '^groupmod -g 60000 node$' "$reloc_log"
    grep -q '^usermod -u 60000 node$' "$reloc_log"
    ! grep -q 'usermod -d /nonexistent node' "$reloc_log"

    # Guard: colliding user sharing PROFILE_HOME has home moved to /nonexistent before -u.
    : > "$reloc_log"
    _relocate_conflicting_users 1002 cherny
    grep -q '^usermod -d /nonexistent shadow$' "$reloc_log"
    grep -q '^usermod -u 60000 shadow$' "$reloc_log"

    # Guard: system IDs (<1000) are never relocated.
    : > "$reloc_log"
    _relocate_conflicting_groups 20 cherny
    _relocate_conflicting_users 0 cherny
    [[ ! -s "$reloc_log" ]]
  )
)





