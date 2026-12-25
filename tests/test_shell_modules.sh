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
mkdir -p "$tmp_dir/fake-proc-ipv6"
export CAC_HOST_IPV6_PROC_DIR="$tmp_dir/fake-proc-ipv6"

source "$repo_root/src/utils.sh"
source "$repo_root/src/cmd_docker_common.sh"
source "$repo_root/src/cmd_docker_env.sh"
source "$repo_root/src/cmd_docker_runtime.sh"
source "$repo_root/src/cmd_docker_clip.sh"
source "$repo_root/src/cmd_docker_dind.sh"
source "$repo_root/src/cmd_docker_cpp.sh"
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
fixture_password="fixture-${RANDOM}-${RANDOM}"
_dk_write_env CAC_SSH_PASSWORD "$fixture_password"
[[ "$(_dk_read_env CAC_SSH_PASSWORD)" == "$fixture_password" ]]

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
grep -q 'COPY --from=claude-seed /out/cac-claude-seed /usr/local/share/cac-claude-seed' "$repo_root/docker/Dockerfile"
grep -q '/out/cac-claude-seed/versions' "$repo_root/docker/Dockerfile"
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
# Drain tar output fully before taking the first line to avoid pipefail SIGPIPE flakes.
lan_pipe_body="$(git -C "$lan_repo" archive HEAD scripts/install-lan.sh | tar -xO)"
lan_pipe_head="${lan_pipe_body%%$'\n'*}"
[[ "$lan_pipe_head" == "#!/usr/bin/env bash" ]]

# Plaintext HTTP must be refused by both install-lan.sh and cac update --lan (with or without GITEA_TOKEN).
if HOME="$lan_home" GITEA_TOKEN="secret-tok" bash "$repo_root/scripts/install-lan.sh" --repo "http://192.0.2.173:3300/team/project" --yes >/dev/null 2>&1; then
  echo "expected install-lan.sh to reject plaintext http:// source" >&2
  exit 1
fi
if HOME="$lan_home" GITEA_TOKEN="secret-tok" "$lan_home/.cac/bin/cac" update --lan --repo "http://192.0.2.173:3300/team/project" --force >/dev/null 2>&1; then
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
        if self.path.startswith("/api/v1/repos/team/redirect-evil/"):
            self.send_response(302)
            self.send_header("Location", f"https://127.0.0.1:{evil_port}/steal")
            self.end_headers()
            return
        if self.path == "/api/v1/repos/team/project/releases/tags/v9.9.9":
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
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 --yes >/dev/null 2>&1; then
  echo "expected untrusted TLS cert to stop install-lan.sh" >&2
  exit 1
fi

# 20b. Wrong token (401 auth failure) stops installation.
if HOME="$https_home" GITEA_TOKEN="wrong-token" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 --ca-cert "$lan_sign_dir/tls.crt" --yes >/dev/null 2>&1; then
  echo "expected 401 auth failure to stop install-lan.sh" >&2
  exit 1
fi

# 20c. Cross-origin redirect on authenticated request is blocked and NEVER leaks GITEA_TOKEN.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/redirect-evil" --ref v9.9.9 --ca-cert "$lan_sign_dir/tls.crt" --yes >/dev/null 2>&1; then
  echo "expected cross-origin redirect to stop install-lan.sh" >&2
  exit 1
fi
[[ ! -e "$token_leak_file" ]]

# 20d. Wrong signing public key (--verify-pubkey mismatch) stops installation.
ssh-keygen -q -t ed25519 -N '' -f "$lan_sign_dir/wrong_ed25519"
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/wrong_ed25519.pub" --yes >/dev/null 2>&1; then
  echo "expected mismatched --verify-pubkey to stop install-lan.sh" >&2
  exit 1
fi

# 20e. Wrong --sha256 stops installation.
if HOME="$https_home" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --sha256 "0000000000000000000000000000000000000000000000000000000000000000" --yes >/dev/null 2>&1; then
  echo "expected mismatched --sha256 to stop install-lan.sh" >&2
  exit 1
fi

# 20f. Valid verified HTTPS + .sha256 + .sig signature succeeds for both install-lan.sh and cac update --lan!
HOME="$https_home" SHELL="/bin/bash" GITEA_TOKEN="gitea-https-secret" bash "$repo_root/scripts/install-lan.sh" \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --yes >/dev/null
[[ -x "$https_home/.cac/bin/cac" ]]
HOME="$https_home" SHELL="/bin/bash" GITEA_TOKEN="gitea-https-secret" "$https_home/.cac/bin/cac" update --lan \
  --repo "https://127.0.0.1:${https_port}/team/project" --ref v9.9.9 \
  --ca-cert "$lan_sign_dir/tls.crt" --verify-pubkey "$lan_sign_dir/release_ed25519.pub" --force >/dev/null

kill "$https_srv_pid" 2>/dev/null || true
wait "$https_srv_pid" 2>/dev/null || true

# 21. Default ~/.zshrc includes merged tmux/AI aliases & env defaults, passes zsh syntax check, and preserves user edits across restarts.
python3 - "$repo_root/docker/entrypoint.sh" "$tmp_dir/zshrc-test" <<'PY'
import re, shutil, subprocess, sys
from pathlib import Path

ep = Path(sys.argv[1]).read_text(encoding="utf-8")
parts = []
for name in ("write_default_tmux_conf", "write_default_zshrc", "migrate_default_zshrc", "should_initialize_zshrc", "configure_zsh_defaults_if_selected"):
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
    'export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"',
    'export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"',
    'export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"',
    'export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"',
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
if [[ "\${1:-}" == "validate" ]]; then
  echo 'error: unknown subcommand "validate"' >&2
  exit 2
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
  _dk_init_readonly() {
    _dk_init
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
if [[ "$sub" == "validate" ]]; then
  echo 'error: unknown subcommand "validate"' >&2
  exit 2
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
  [[ "$masked" == "hysteria2://***@198.51.100.10:33335" ]]
  masked_q="$(_dk_mask_proxy_display "hy2://198.51.100.10:443?auth=query-secret&alpn=h3")"
  [[ "$masked_q" == "hy2://198.51.100.10:443" ]]

  [[ "$(_dk_mask_proxy_display 'https://user:pw@proxy.test:443/private?token=secret#label')" == 'https://***@proxy.test:443' ]]
  [[ "$(_dk_mask_proxy_display 'socks://opaque-private-data')" == 'socks://***' ]]
  [[ "$(_dk_mask_proxy_display 'invalid-secret')" == '***' ]]
  [[ "$(_dk_mask_proxy_display 'proxy.test:1080:user:secret')" == 'proxy.test:1080:***' ]]

  # Port 65439 is out of range -> fails parse; unused loopback UDP port 65432 (no TCP listener) -> passes UDP endpoint probe!
  _dk_probe_proxy_uri "hysteria2://probe-example@127.0.0.1:65432?alpn=h3&insecure=1" >/dev/null
  ! _dk_probe_proxy_uri "socks5://127.0.0.1:65432" >/dev/null 2>&1
  ! _dk_probe_proxy_uri "hysteria2://probe-example@nonexistent.invalid:33335?alpn=h3" >/dev/null 2>&1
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
  _dk_write_env CAC_ROOT_PASSWORD_HASH 'fixture-hash'
  _dk_load_env
  python3 -c 'import os; assert not set(os.environ).intersection({"PROXY_URI","CAC_SSH_PASSWORD","CAC_ROOT_PASSWORD","CAC_ROOT_PASSWORD_HASH"})'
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
if [[ "$sub" == "validate" ]]; then
  echo 'error: unknown subcommand "validate"' >&2
  exit 2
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
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_DIND_CLIENT_IMAGE
  ! python3 "$dotenv_py" "$m_home/.cac/docker/.env" has CAC_CPP_DIND_CLIENT_IMAGE
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_NET_CONTAINER_NAME)" == "boris-net" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_LAN_SUBNET)" == "192.168.188.0/24" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_PROXY_CONFIG_KIND)" == "uri" ]]
  [[ "$(python3 "$dotenv_py" "$m_home/.cac/docker/.env" get CAC_DIRECT_DOMAIN_KEYWORDS)" == "" ]]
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
[{"Image":"sha256:maincur","State":{"Status":"running"},"HostConfig":{"Devices":[],"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"CapAdd":["NET_ADMIN","SYS_ADMIN","SYS_PTRACE"]},"Config":{"Env":["DOCKER_HOST=unix:///run/cac-dind/docker.sock"]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"},{"Destination":"/var/lib/cac-root/data","Source":"/s/root"},{"Destination":"/run/cac-secrets/cac.env","Source":"/s/cac.env"},{"Destination":"/run/cac-dind","Source":"v"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{}}}}]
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

    # Legacy /root or /root/.cac-auth.secret mount on boris-main must trigger recreate (Item 1).
    _dk_host_docker() {
      if [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
        cat <<'JSON'
[{"Image":"sha256:maincur","State":{"Status":"running"},"HostConfig":{"Devices":[],"SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"],"CapAdd":["NET_ADMIN","SYS_ADMIN","SYS_PTRACE"]},"Config":{"Env":["DOCKER_HOST=unix:///run/cac-dind/docker.sock"]},"Mounts":[{"Destination":"/workspace","Source":"/tmp/ws1"},{"Destination":"/root","Source":"/s/root"},{"Destination":"/root/.cac-auth.secret","Source":"/s/cac.env"},{"Destination":"/run/cac-dind","Source":"v"}],"NetworkSettings":{"Networks":{"docker_cac_lan":{}}}}]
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
    ins_old_root="$(_dk_migrate_inspect_stack boris-main boris-net boris-dind 1 rootless main:v2 net:v2 dind:v2 linux/arm64)"
    grep -q '/run/cac-secrets/cac.env' <<<"$ins_old_root"
    grep -q 'legacy /root' <<<"$ins_old_root"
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

# 33. Code review v0.2.22 regression suite (#02, #03, #04, #05, #06, #07, #08, #09).
(
  cr_dir="$tmp_dir/code-review-v0222"
  mkdir -p "$cr_dir"

  # 33a (#09). validate.sh rejects invalid/missing --suite; staged & install syntax checks catch errors in non-first files.
  ! bash "$repo_root/scripts/validate.sh" --suite ful >/dev/null 2>&1
  ! bash "$repo_root/scripts/validate.sh" --suite >/dev/null 2>&1
  ! bash "$repo_root/scripts/validate.sh" --suite= >/dev/null 2>&1

  # Put syntax error in 2nd checked file (cac) and last checked file (src/utils.sh) in a staged tree.
  (
    source "$repo_root/src/cmd_self.sh"
    stage_bad="$cr_dir/stage-bad"
    mkdir -p "$stage_bad/src" "$stage_bad/docker"
    cp "$repo_root/install.sh" "$stage_bad/install.sh"
    cp "$repo_root/cac" "$stage_bad/cac"
    cp "$repo_root/src/"*.sh "$stage_bad/src/"
    cp "$repo_root/docker/docker-compose.yml" "$stage_bad/docker/docker-compose.yml"
    _self_validate_staged_source "$stage_bad"
    printf 'if then\n' > "$stage_bad/cac"
    ! _self_validate_staged_source "$stage_bad"
    cp "$repo_root/cac" "$stage_bad/cac"
    printf 'if then\n' >> "$stage_bad/src/utils.sh"
    ! _self_validate_staged_source "$stage_bad"
    ! HOME="$cr_dir/bad-inst-home" bash "$stage_bad/install.sh" --yes >/dev/null 2>&1
  )

  # 33b (#02). Restart validates workspace before stop, propagates down failure without printing Stopped or starting, and keeps `restart net` isolated.
  (
    ws_valid="$cr_dir/ws-valid"
    mkdir -p "$ws_valid"
    stop_calls=0
    start_calls=0
    start_ws_seen=""
    net_restart_calls=0
    _dk_cmd_stop() { stop_calls=$((stop_calls + 1)); return 0; }
    # shellcheck disable=SC2120  # called with workspace arg inside sourced _dk_cmd_restart
    _dk_cmd_start() { start_calls=$((start_calls + 1)); start_ws_seen="${1:-}"; return 0; }
    _dk_restart_net_only() { net_restart_calls=$((net_restart_calls + 1)); return 0; }

    # Non-existent CAC_WORKSPACE_HOST must abort before stopping or starting.
    if CAC_WORKSPACE_HOST="$cr_dir/does-not-exist" _dk_cmd_restart >/dev/null 2>&1; then
      echo "expected restart with missing workspace to fail" >&2
      exit 1
    fi
    [[ "$stop_calls" -eq 0 && "$start_calls" -eq 0 ]]

    # Normal restart passes validated absolute workspace path to _dk_cmd_start.
    CAC_WORKSPACE_HOST="$ws_valid" _dk_cmd_restart >/dev/null 2>&1
    [[ "$stop_calls" -eq 1 && "$start_calls" -eq 1 && "$start_ws_seen" == "$(cd "$ws_valid" && pwd -P)" ]]

    # `restart net` does not stop main workstation.
    _dk_cmd_restart net >/dev/null 2>&1
    [[ "$stop_calls" -eq 1 && "$net_restart_calls" -eq 1 ]]
  )
  (
    # Simulate `_dk_compose down` returning 42 under real `_dk_cmd_stop` called from `_dk_cmd_restart`.
    ws_valid="$cr_dir/ws-valid-down"
    mkdir -p "$ws_valid"
    start_calls=0
    _dk_init() { return 0; }
    _dk_port_stop_all() { return 0; }
    _dk_clip_stop() { return 0; }
    _dk_compose() { [[ "${1:-}" == "down" ]] && return 42; return 0; }
    _dk_cmd_start() { start_calls=$((start_calls + 1)); return 0; }
    rc=0
    out="$(CAC_WORKSPACE_HOST="$ws_valid" _dk_cmd_restart 2>&1)" || rc=$?
    [[ "$rc" -eq 42 ]]
    [[ "$start_calls" -eq 0 ]]
    ! grep -q 'Stopped' <<<"$out"
  )

  # 33c (#03 + #04). Atomic batch writes, failure immutability, URI<->YAML switching, and >150KB CAC_SINGBOX_CONFIG_B64 unexported.
  (
    b_dir="$cr_dir/batch-env/docker"
    mkdir -p "$b_dir/lib"
    cp "$repo_root/docker/lib/dotenv.py" "$b_dir/lib/dotenv.py"
    cp "$repo_root/docker/lib/mihomo.py" "$b_dir/lib/mihomo.py"
    cp "$repo_root/docker/lib/protocols.py" "$b_dir/lib/protocols.py"
    cp "$repo_root/docker/docker-compose.yml" "$b_dir/docker-compose.yml"
    cat > "$b_dir/.env" <<'EOF'
# keep this comment
PROXY_URI='socks5h://host.docker.internal:17890'
CAC_PROXY_CONFIG_KIND='uri'
CAC_DIRECT_DOMAIN_KEYWORDS='alpha'
EOF
    chmod 0644 "$b_dir/.env"
    cp "$b_dir/.env" "$cr_dir/batch-env/orig.env"

    _docker_dir() { printf '%s\n' "$b_dir"; }
    _dk_env_file="$b_dir/.env"
    CAC_DOCKER_DIR="$b_dir"
    _dk_loaded_env_keys=" "
    unset PROXY_URI CAC_PROXY_CONFIG_KIND CAC_SINGBOX_CONFIG_B64 CAC_PROXY_CHAIN_POLICY CAC_PROXY_CHAIN_SOURCE CAC_DIRECT_DOMAIN_KEYWORDS

    # Failed batch write (invalid key) leaves .env byte-for-byte unchanged and does not mutate shell vars.
    if _dk_write_env_batch set PROXY_URI "http://bad:1" set "INVALID-KEY" "x" >/dev/null 2>&1; then
      echo "expected invalid batch key to fail" >&2
      exit 1
    fi
    cmp -s "$cr_dir/batch-env/orig.env" "$b_dir/.env"
    [[ -z "${PROXY_URI:-}" ]]

    # Large >150KB CAC_SINGBOX_CONFIG_B64 written via batch, loaded via _dk_load_env, stays unexported so external commands succeed.
    big_b64="$(python3 -c 'import base64; print(base64.b64encode(b"{" + b" "*120000 + b"}").decode("ascii"))')"
    [[ "${#big_b64}" -gt 150000 ]]
    _dk_write_env_batch \
      set PROXY_URI "mihomo-chain://generated" \
      set CAC_PROXY_CONFIG_KIND "mihomo-chain" \
      set CAC_SINGBOX_CONFIG_B64 "$big_b64" \
      set CAC_PROXY_CHAIN_POLICY "auto" \
      set CAC_DIRECT_DOMAIN_KEYWORDS ""
    [[ "$(stat -c '%a' "$b_dir/.env" 2>/dev/null || stat -f '%Lp' "$b_dir/.env")" == "600" ]]
    grep -q '^# keep this comment$' "$b_dir/.env"

    # External commands (`rm`, `python3`) must NOT fail with E2BIG (exit 126), and CAC_SINGBOX_CONFIG_B64 must NOT be in environ.
    tmp_probe="$cr_dir/batch-env/probe.tmp"
    touch "$tmp_probe"
    rm -f "$tmp_probe"
    python3 -c 'import os; assert "CAC_SINGBOX_CONFIG_B64" not in os.environ'

    # Reload from .env in a fresh subshell and verify _dk_sync_secret_files writes exact 150KB+ payload to .secrets/net.env.
    (
      _dk_loaded_env_keys=" "
      unset CAC_SINGBOX_CONFIG_B64 PROXY_URI CAC_PROXY_CONFIG_KIND
      _dk_load_env
      [[ "${#CAC_SINGBOX_CONFIG_B64}" -eq "${#big_b64}" ]]
      python3 -c 'import os; assert "CAC_SINGBOX_CONFIG_B64" not in os.environ'
      _dk_sync_secret_files
      python3 - "$b_dir/.secrets/net.env" "$b_dir/.env" <<'PY'
from pathlib import Path
import sys
sys.path.insert(0, str(Path(sys.argv[2]).parent / "lib"))
import dotenv
net_env = dict(dotenv.parse(Path(sys.argv[1])))
src_env = dict(dotenv.parse(Path(sys.argv[2])))
assert net_env["CAC_SINGBOX_CONFIG_B64"] == src_env["CAC_SINGBOX_CONFIG_B64"]
assert len(net_env["CAC_SINGBOX_CONFIG_B64"]) > 150000
PY
    )

    # Caller small exported override is preserved by _dk_load_env.
    (
      _dk_loaded_env_keys=" "
      export CAC_SINGBOX_CONFIG_B64="small-override"
      _dk_load_env
      [[ "$CAC_SINGBOX_CONFIG_B64" == "small-override" ]]
      python3 -c 'import os; assert os.environ["CAC_SINGBOX_CONFIG_B64"] == "small-override"'
    )

    # _dk_refresh_mihomo_chain_configs fails cleanly when batch write fails (no silent success).
    (
      _dk_load_env
      _dk_render_mihomo_chain_b64() { printf 'YWJj\tauto\n'; }
      _dk_write_env_batch() { return 1; }
      if _dk_refresh_mihomo_chain_configs "/tmp/fake.yaml"; then
        echo "expected _dk_refresh_mihomo_chain_configs to fail when batch write fails" >&2
        exit 1
      fi
    )

    # Switching Mihomo -> URI via _dk_net_set_proxy clears chain keys atomically; render failure leaves .env untouched.
    (
      restart_net_calls=0
      _dk_init() { _dk_env_file="$b_dir/.env"; return 0; }
      _dk_restart_net_only() { restart_net_calls=$((restart_net_calls + 1)); return 0; }
      _dk_net_set_proxy "socks5h://192.168.1.2:7890" >/dev/null
      [[ "$restart_net_calls" -eq 1 ]]
      [[ "$(_dk_read_env CAC_PROXY_CONFIG_KIND)" == "uri" ]]
      ! _dk_has_env CAC_SINGBOX_CONFIG_B64
      ! _dk_has_env CAC_PROXY_CHAIN_POLICY
      ! _dk_has_env CAC_PROXY_CHAIN_SOURCE
      cp "$b_dir/.env" "$cr_dir/batch-env/before-bad-yaml.env"
      bad_yaml="$cr_dir/batch-env/bad.yaml"
      printf 'proxies: []\n' > "$bad_yaml"
      if _dk_net_set_proxy "$bad_yaml" >/dev/null 2>&1; then
        echo "expected invalid mihomo yaml to fail" >&2
        exit 1
      fi
      [[ "$restart_net_calls" -eq 1 ]]
      cmp -s "$cr_dir/batch-env/before-bad-yaml.env" "$b_dir/.env"
    )
  )

  # 33d (#05). Read-only queries (`direct ls/help`, `mount ls`, `status`) never mutate `.env` or generate files.
  (
    ro_dir="$cr_dir/ro-query/docker"
    mkdir -p "$ro_dir/lib"
    cp "$repo_root/docker/docker-compose.yml" "$ro_dir/docker-compose.yml"
    cp "$repo_root/docker/lib/dotenv.py" "$ro_dir/lib/dotenv.py"
    cp "$repo_root/docker/lib/mounts.py" "$ro_dir/lib/mounts.py"

    # Case 1: Missing .env — `direct ls`, `direct help`, `mount ls`, `status` create zero files.
    before_files="$(ls -A "$ro_dir" | sort)"
    CAC_DOCKER_DIR="$ro_dir" "$repo_root/cac" docker direct help >/dev/null
    CAC_DOCKER_DIR="$ro_dir" "$repo_root/cac" docker direct ls >/dev/null
    CAC_DOCKER_DIR="$ro_dir" "$repo_root/cac" docker mount ls >/dev/null
    CAC_DOCKER_DIR="$ro_dir" "$repo_root/cac" docker status >/dev/null
    after_files="$(ls -A "$ro_dir" | sort)"
    [[ "$before_files" == "$after_files" ]]
    [[ ! -e "$ro_dir/.env" && ! -e "$ro_dir/.secrets" && ! -e "$ro_dir/docker-compose.mounts.yml" ]]

    # Case 2: Legacy default image tag v0.2.21 + mounts.json — read-only queries preserve .env content & mtime and don't create mounts/secrets.
    cat > "$ro_dir/.env" <<'EOF'
CAC_DOCKER_IMAGE='ghcr.io/zmk112/cac-docker-claude:v0.2.21'
CAC_NET_IMAGE='ghcr.io/zmk112/cac-docker-claude-net:v0.2.21'
CAC_DIRECT_DOMAIN_KEYWORDS='example.test'
EOF
    printf '[]\n' > "$ro_dir/mounts.json"
    touch -t 202501010101 "$ro_dir/.env"
    cp "$ro_dir/.env" "$cr_dir/ro-query/orig-legacy.env"
    mtime_before="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$ro_dir/.env")"

    CAC_DOCKER_DIR="$ro_dir" "$repo_root/cac" docker direct ls >/dev/null
    status_out="$(CAC_DOCKER_DIR="$ro_dir" "$repo_root/cac" docker status)"
    mtime_after="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$ro_dir/.env")"
    cmp -s "$cr_dir/ro-query/orig-legacy.env" "$ro_dir/.env"
    [[ "$mtime_before" == "$mtime_after" ]]
    [[ ! -e "$ro_dir/.secrets" && ! -e "$ro_dir/docker-compose.mounts.yml" ]]
    grep -q 'pending update:' <<<"$status_out"

    # Case 3: Custom image ref stays untouched even on full `_dk_init`; legacy default migrates on `_dk_init`.
    (
      _docker_dir() { printf '%s\n' "$ro_dir"; }
      CAC_DOCKER_DIR="$ro_dir"
      unset CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_DOCKER_BUILD_LOCAL
      _dk_init >/dev/null 2>&1
      [[ "$(_dk_read_env CAC_DOCKER_IMAGE)" == "${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
      [[ "$(_dk_read_env CAC_NET_IMAGE)" == "${CAC_NET_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG}" ]]
      _dk_write_env CAC_DOCKER_IMAGE "myreg.local/custom-cac:v9"
      unset CAC_DOCKER_IMAGE
      _dk_init >/dev/null 2>&1
      [[ "$(_dk_read_env CAC_DOCKER_IMAGE)" == "myreg.local/custom-cac:v9" ]]
    )
  )

  # 33e (#06). `_dk_wait_runtime_ready` issues at most 1 `compose ps` + 1 `compose exec` on round 1 and 0 dotenv/mounts calls inside the loop.
  (
    poll_dir="$cr_dir/poll-opt/docker"
    poll_bin="$cr_dir/poll-opt/bin"
    poll_log="$cr_dir/poll-opt/calls.log"
    mkdir -p "$poll_dir/lib" "$poll_bin"
    cp "$repo_root/docker/docker-compose.yml" "$poll_dir/docker-compose.yml"
    cp "$repo_root/docker/docker-compose.dind.yml" "$poll_dir/docker-compose.dind.yml"
    cp "$repo_root/docker/docker-compose.dind-rootless.yml" "$poll_dir/docker-compose.dind-rootless.yml"
    cp "$repo_root/docker/lib/dotenv.py" "$poll_dir/lib/dotenv.py"
    cp "$repo_root/docker/lib/mounts.py" "$poll_dir/lib/mounts.py"
    cat > "$poll_dir/.env" <<'EOF'
CAC_DOCKER_BUILD_LOCAL=0
CAC_ENABLE_DIND=1
CAC_DIND_MODE=rootless
EOF
    printf '[]\n' > "$poll_dir/mounts.json"

    cat > "$poll_bin/docker" <<'MOCK_DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == "compose" ]] || exit 0
shift
while [[ $# -gt 0 && "$1" == "-f" ]]; do shift 2; done
sub="${1:-}"
shift 2>/dev/null || true
printf 'COMPOSE %s\n' "$sub" >> "${CAC_POLL_LOG}"
case "$sub" in
  ps)
    case "${CAC_POLL_MODE:-all_running}" in
      all_running)
        printf 'net running\ncac running\ndind running\n'
        ;;
      dind_off_running)
        printf 'net running\ncac running\n'
        ;;
      exited_main)
        printf 'net running\ncac exited\ndind running\n'
        ;;
      missing_dind)
        printf 'net running\ncac running\n'
        ;;
    esac
    ;;
  exec)
    if [[ "${CAC_POLL_EXEC_READY:-1}" == "1" ]]; then
      printf '0'
    else
      printf '1'
    fi
    ;;
esac
MOCK_DOCKER
    chmod +x "$poll_bin/docker"

    cat > "$poll_bin/python3" <<MOCK_PY
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *dotenv.py) printf 'DOTENV\n' >> "\${CAC_POLL_LOG}" ;;
    *mounts.py) printf 'MOUNTS\n' >> "\${CAC_POLL_LOG}" ;;
  esac
done
exec "$(command -v python3)" "\$@"
MOCK_PY
    chmod +x "$poll_bin/python3"

    export PATH="${poll_bin}:${PATH}"
    export CAC_POLL_LOG="$poll_log"
    _docker_dir() { printf '%s\n' "$poll_dir"; }
    CAC_DOCKER_DIR="$poll_dir"
    _dk_loaded_env_keys=" "
    unset CAC_ENABLE_DIND CAC_DIND_MODE CAC_DOCKER_BUILD_LOCAL CAC_FAKE_UID CAC_FAKE_GID CAC_FAKE_HOME CAC_FAKE_USER
    _dk_init >/dev/null 2>&1
    _dk_load_env

    # Round-1 ready with DinD enabled: <=1 ps, <=1 exec, and bounded setup dotenv calls (none per loop iteration).
    : > "$poll_log"
    CAC_POLL_MODE=all_running CAC_POLL_EXEC_READY=1 _dk_wait_runtime_ready >/dev/null 2>&1
    [[ "$(grep -c '^COMPOSE ps$' "$poll_log")" -eq 1 ]]
    [[ "$(grep -c '^COMPOSE exec$' "$poll_log")" -eq 1 ]]
    [[ "$(grep -c '^MOUNTS$' "$poll_log" || true)" -eq 0 ]]
    dotenv_round1="$(grep -c '^DOTENV$' "$poll_log" || true)"

    # Multi-round wait (timeout after 2s): dotenv count MUST NOT grow with loop iterations (zero inside loop).
    : > "$poll_log"
    ! CAC_RUNTIME_READY_TIMEOUT=2 CAC_POLL_MODE=exited_main _dk_wait_runtime_ready >/dev/null 2>&1
    ps_count_exited="$(grep -c '^COMPOSE ps$' "$poll_log")"
    exec_count_exited="$(grep -c '^COMPOSE exec$' "$poll_log" || true)"
    dotenv_multi="$(grep -c '^DOTENV$' "$poll_log" || true)"
    [[ "$ps_count_exited" -ge 2 && "$exec_count_exited" -eq 0 ]]
    [[ "$dotenv_multi" -eq "$dotenv_round1" ]]

    # DinD missing service times out without running exec.
    : > "$poll_log"
    ! CAC_RUNTIME_READY_TIMEOUT=1 CAC_POLL_MODE=missing_dind _dk_wait_runtime_ready >/dev/null 2>&1
    [[ "$(grep -c '^COMPOSE exec$' "$poll_log" || true)" -eq 0 ]]

    # DinD disabled succeeds with only net + cac running.
    : > "$poll_log"
    CAC_ENABLE_DIND=0 CAC_POLL_MODE=dind_off_running CAC_POLL_EXEC_READY=1 _dk_wait_runtime_ready >/dev/null 2>&1
    [[ "$(grep -c '^COMPOSE ps$' "$poll_log")" -eq 1 ]]
    [[ "$(grep -c '^COMPOSE exec$' "$poll_log")" -eq 1 ]]
  )

  # 33f (#07). Empty mounts.json `[]` converges to no-change after 1 sync; invalid JSON errors without touching existing compose.
  (
    m7_dir="$cr_dir/mounts-empty/docker"
    mkdir -p "$m7_dir/lib"
    cp "$repo_root/docker/lib/mounts.py" "$m7_dir/lib/mounts.py"
    _docker_dir() { printf '%s\n' "$m7_dir"; }
    _dk_mounts_compose_file() { printf '%s/docker-compose.mounts.yml\n' "$m7_dir"; }
    # shellcheck disable=SC2034  # consumed by sourced _dk_mounts_refresh_compose
    CAC_DOCKER_DIR="$m7_dir"
    printf '[]\n' > "$m7_dir/mounts.json"
    printf 'stale: 1\n' > "$m7_dir/docker-compose.mounts.yml"
    _dk_migrate_mounts_need_refresh "$m7_dir/mounts.json" "$m7_dir/docker-compose.mounts.yml"
    _dk_mounts_refresh_compose
    [[ ! -e "$m7_dir/docker-compose.mounts.yml" ]]
    # Second round MUST report up-to-date (exit 1).
    rc=0
    _dk_migrate_mounts_need_refresh "$m7_dir/mounts.json" "$m7_dir/docker-compose.mounts.yml" || rc=$?
    [[ "$rc" -eq 1 ]]
    # Invalid JSON exits 2 and preserves existing compose file.
    printf '{broken\n' > "$m7_dir/mounts.json"
    printf '# keep-me\n' > "$m7_dir/docker-compose.mounts.yml"
    rc=0
    _dk_migrate_mounts_need_refresh "$m7_dir/mounts.json" "$m7_dir/docker-compose.mounts.yml" 2>/dev/null || rc=$?
    [[ "$rc" -eq 2 ]]
    ! _dk_mounts_refresh_compose 2>/dev/null
    [[ "$(cat "$m7_dir/docker-compose.mounts.yml")" == "# keep-me" ]]
  )

  # 33g (#08). Unified clipboard compress-threshold validation rejects 129MB and "1 2MB" before saving config or stopping running daemon.
  (
    for valid_ct in "0" "off" "1.5MB" "128MiB"; do
      _dk_clip_validate_compress_threshold "$valid_ct"
    done
    for bad_ct in "129MB" "1 2MB" "128.1MB" "-1MB" "99GB" ""; do
      ! _dk_clip_validate_compress_threshold "$bad_ct"
    done

    c8_home="$cr_dir/clip-val-home"
    mkdir -p "$c8_home/.cac/bin"
    HOME="$c8_home" SHELL="/bin/bash" bash "$repo_root/install.sh" --yes >/dev/null
    cat > "$c8_home/.cac/bin/cac-clip" <<'C8_STUB'
#!/usr/bin/env bash
set -euo pipefail
sub="daemon"
if [[ $# -gt 0 && "$1" != -* ]]; then
  sub="$1"; shift
fi
case "$sub" in
  version)
    ver_file="$(dirname "$0")/../source/src/utils.sh"
    sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "$ver_file" | head -n1
    exit 0
    ;;
  validate)
    echo 'error: unknown subcommand "validate"' >&2
    exit 2
    ;;
  check)
    echo "READY target=ssh display=:99"
    exit 0
    ;;
esac
sock=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--socket" ]]; then shift; sock="${1:-}"; fi
  shift 2>/dev/null || true
done
python3 - "$sock" <<'PY' &
import os, signal, socket, sys, time
sp = sys.argv[1]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try: os.unlink(sp)
except FileNotFoundError: pass
s.bind(sp); s.listen(1)
print("[00:00:00] connected target=ssh:cherny@10.20.0.1:2222 display=:99 hotkey=disabled (socket-only mode)", flush=True)
def stop(_a, _b):
    try: os.unlink(sp)
    except FileNotFoundError: pass
    raise SystemExit(0)
signal.signal(signal.SIGTERM, stop); signal.signal(signal.SIGINT, stop)
while True: time.sleep(1)
PY
child=$!
trap 'kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; exit 0' TERM INT
wait "$child"
C8_STUB
    chmod 0755 "$c8_home/.cac/bin/cac-clip"
    c8_env=(HOME="$c8_home" CAC_DIR="$c8_home/.cac")
    env "${c8_env[@]}" "$c8_home/.cac/bin/cac" clip start --ssh cherny@10.20.0.1:2222 --no-hotkey --compress-threshold 1.5MB >/dev/null
    orig_pid="$(cat "$c8_home/.cac/clip.pid")"
    cp "$c8_home/.cac/clip.env" "$cr_dir/clip-val-before.env"

    # Invalid CLI flag, invalid env var, and invalid saved value must all fail BEFORE stopping daemon or mutating clip.env.
    ! env "${c8_env[@]}" "$c8_home/.cac/bin/cac" clip start --ssh cherny@10.20.0.1:2222 --compress-threshold 129MB >/dev/null 2>&1
    ! env "${c8_env[@]}" "$c8_home/.cac/bin/cac" clip start --ssh cherny@10.20.0.1:2222 --compress-threshold "1 2MB" >/dev/null 2>&1
    ! env "${c8_env[@]}" CAC_CLIP_COMPRESS_THRESHOLD="129MB" "$c8_home/.cac/bin/cac" clip start >/dev/null 2>&1
    ! env "${c8_env[@]}" CAC_CLIP_COMPRESS_THRESHOLD="1 2MB" "$c8_home/.cac/bin/cac" clip start >/dev/null 2>&1
    kill -0 "$orig_pid" 2>/dev/null
    [[ "$(cat "$c8_home/.cac/clip.pid")" == "$orig_pid" ]]
    cmp -s "$cr_dir/clip-val-before.env" "$c8_home/.cac/clip.env"

    # Invalid saved value in clip.env also fails BEFORE stopping the running daemon.
    printf 'CAC_CLIP_MODE=ssh\nCAC_CLIP_SSH=cherny@10.20.0.1:2222\nCAC_CLIP_COMPRESS_THRESHOLD=129MB\n' > "$c8_home/.cac/clip.env"
    ! env "${c8_env[@]}" "$c8_home/.cac/bin/cac" clip start >/dev/null 2>&1
    kill -0 "$orig_pid" 2>/dev/null
    [[ "$(cat "$c8_home/.cac/clip.pid")" == "$orig_pid" ]]

    env "${c8_env[@]}" "$c8_home/.cac/bin/cac" clip stop >/dev/null
  )
)

# 34. Optional C++ development toolchain variant (cac docker cpp + compose overlays + image refs).
(
  cpp_dir="$tmp_dir/cpp-variant/docker"
  mkdir -p "$cpp_dir/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$cpp_dir/lib/dotenv.py"
  cp "$repo_root/docker/lib/mounts.py" "$cpp_dir/lib/mounts.py"
  for yml in \
    docker-compose.yml \
    docker-compose.build.yml \
    docker-compose.cpp.yml \
    docker-compose.cpp.build.yml \
    docker-compose.dind.yml \
    docker-compose.dind-privileged.yml \
    docker-compose.dind-rootless.yml \
    docker-compose.dind.build.yml \
    docker-compose.seed-cache.yml \
    Dockerfile \
    Dockerfile.net; do
    cp "$repo_root/docker/$yml" "$cpp_dir/$yml"
  done
  mkdir -p "$tmp_dir/cpp-variant/src"
  cp "$repo_root/src/fingerprint-hook.js" "$tmp_dir/cpp-variant/src/fingerprint-hook.js"

  _docker_dir() { printf '%s\n' "$cpp_dir"; }
  _dk_mounts_compose_file() { printf '%s/docker-compose.mounts.yml\n' "$cpp_dir"; }
  _dk_env_file="$cpp_dir/.env"
  _dk_compose_base=(-f "$cpp_dir/docker-compose.yml")
  _dk_image="$(_dk_default_image_ref)"
  _dk_net_image="$(_dk_default_net_image_ref)"

  # Defaults: disabled when CAC_ENABLE_CPP is unset; DinD uses the same base/cpp workstation image.
  unset CAC_ENABLE_CPP CAC_ENABLE_DIND CAC_CPP_IMAGE CAC_DOCKER_BUILD_LOCAL
  if _dk_cpp_enabled; then exit 1; fi
  [[ "$(CAC_ENABLE_DIND=0 _dk_effective_workstation_image_ref)" == "$(_dk_default_image_ref)" ]]
  [[ "$(CAC_ENABLE_DIND=1 _dk_effective_workstation_image_ref)" == "$(_dk_default_image_ref)" ]]

  # Legacy image ref detection for C++ variant.
  _dk_is_legacy_default_cpp_image_ref "ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.19"
  if _dk_is_legacy_default_cpp_image_ref "$(_dk_default_cpp_image_ref)"; then exit 1; fi

  # Compose overlay matrix across (cpp=0/1) x (dind=0/1) with local build enabled (no separate dind-client/cpp-dind files).
  CAC_ENABLE_CPP=0 CAC_ENABLE_DIND=0 CAC_DOCKER_BUILD_LOCAL=1 _dk_compose_files
  if printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.cpp'; then exit 1; fi

  CAC_ENABLE_CPP=1 CAC_ENABLE_DIND=0 CAC_DOCKER_BUILD_LOCAL=1 _dk_compose_files
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.cpp\.yml$'
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.cpp\.build\.yml$'
  [[ "$(CAC_ENABLE_CPP=1 CAC_ENABLE_DIND=0 _dk_effective_workstation_image_ref)" == "$(_dk_default_cpp_image_ref)" ]]

  CAC_ENABLE_CPP=1 CAC_ENABLE_DIND=1 CAC_DIND_MODE=rootless CAC_DOCKER_BUILD_LOCAL=1 _dk_compose_files
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.cpp\.yml$'
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.cpp\.build\.yml$'
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.dind\.yml$'
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.dind-rootless\.yml$'
  printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.dind\.build\.yml$'
  [[ "$(CAC_ENABLE_CPP=1 CAC_ENABLE_DIND=1 _dk_effective_workstation_image_ref)" == "$(_dk_default_cpp_image_ref)" ]]

  # Suppressing C++ compose yields lean base + build only (used by Layer 1 local build).
  CAC_ENABLE_CPP=1 CAC_ENABLE_DIND=1 CAC_DOCKER_BUILD_LOCAL=1 _dk_suppress_cpp_compose=1 _dk_suppress_dind_compose=1 _dk_compose_files
  if printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.cpp'; then exit 1; fi
  if printf '%s\n' "${_dk_compose_files_result[@]}" | grep -q 'docker-compose\.dind'; then exit 1; fi

  # End-to-end CLI toggle with --no-apply and read-only status (must not mutate .env).
  printf 'PROXY_URI=socks5h://host.docker.internal:17890\nCAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.20\nCAC_CPP_IMAGE=ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.20\n' > "$cpp_dir/.env"
  cp "$cpp_dir/.env" "$tmp_dir/cpp-before-status.env"
  CAC_DOCKER_DIR="$cpp_dir" "$repo_root/cac" docker cpp status > "$tmp_dir/cpp-status.out"
  grep -q 'Enabled:        disabled' "$tmp_dir/cpp-status.out"
  cmp -s "$tmp_dir/cpp-before-status.env" "$cpp_dir/.env"

  CAC_DOCKER_DIR="$cpp_dir" "$repo_root/cac" docker cpp on --no-apply >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$cpp_dir/.env" get CAC_ENABLE_CPP)" == "1" ]]
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$cpp_dir/.env" get CAC_CPP_IMAGE)" == "$(_dk_default_cpp_image_ref)" ]]

  CAC_DOCKER_DIR="$cpp_dir" "$repo_root/cac" docker cpp off --no-apply >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$cpp_dir/.env" get CAC_ENABLE_CPP)" == "0" ]]
)

# 37. v0.2.26 Audit #01: Reinstall, legacy migration, upgrade, and rollback preserve custom CAC_DATA (both sync_tree.py and rsync paths).
(
  set -euo pipefail
  audit01_root="$tmp_dir/audit01"
  mkdir -p "$audit01_root"

  # Build a lightweight rsync shim when host lacks rsync so BOTH branches in install.sh & cmd_self.sh are exercised.
  rsync_shim_bin="$audit01_root/rsync-bin"
  rsync_args_log="$audit01_root/rsync-args.log"
  mkdir -p "$rsync_shim_bin"
  if command -v rsync >/dev/null 2>&1; then
    cat > "$rsync_shim_bin/rsync" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$rsync_args_log"
exec "$(command -v rsync)" "\$@"
EOF
  else
    cat > "$rsync_shim_bin/rsync" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "$rsync_args_log"
py_args=()
src=""
dst=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -a) shift ;;
    --delete) py_args+=(--delete); shift ;;
    --exclude=*)
      val="\${1#--exclude=}"
      val="\${val#/}"
      val="\${val%/}"
      if [[ "\$val" == *"*"* || "\$val" == ".DS_Store" || "\$val" == "__pycache__" ]]; then
        py_args+=(--exclude-name "\$val")
      else
        py_args+=(--exclude-path "\$val")
      fi
      shift
      ;;
    --exclude)
      val="\${2#/}"
      val="\${val%/}"
      if [[ "\$val" == *"*"* || "\$val" == ".DS_Store" || "\$val" == "__pycache__" ]]; then
        py_args+=(--exclude-name "\$val")
      else
        py_args+=(--exclude-path "\$val")
      fi
      shift 2
      ;;
    --filter=*) shift ;;
    --filter) shift 2 ;;
    *)
      if [[ -z "\$src" ]]; then
        src="\${1%/}"
      else
        dst="\${1%/}"
      fi
      shift
      ;;
  esac
done
exec python3 "$repo_root/docker/lib/sync_tree.py" "\${py_args[@]}" "\$src" "\$dst"
EOF
  fi
  chmod +x "$rsync_shim_bin/rsync"

  # Prepare a PATH without rsync so we also explicitly test the Python sync_tree.py branch even on hosts with rsync.
  py_only_bin="$audit01_root/py-only-bin"
  mkdir -p "$py_only_bin"
  for tool_name in bash sh python3 mkdir cp mv rm ln chmod cat grep sed awk tr head tail find mktemp dirname basename uname id readlink touch sleep date cmp; do
    tool_path="$(command -v "$tool_name" 2>/dev/null || true)"
    [[ -n "$tool_path" ]] && ln -sfn "$tool_path" "$py_only_bin/$tool_name"
  done

  stat_ino() {
    python3 -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$1"
  }

  for sync_mode in py rsync; do
    run_path="$PATH"
    if [[ "$sync_mode" == "py" ]]; then
      run_path="$py_only_bin"
    else
      : > "$rsync_args_log"
      run_path="$rsync_shim_bin:$PATH"
    fi

    # 37a. Custom relative CAC_DATA + default data: reinstall, upgrade success, and upgrade rollback keep files and inodes intact.
    h_rel="$audit01_root/home-rel-${sync_mode}"
    mkdir -p "$h_rel"
    PATH="$run_path" HOME="$h_rel" bash "$repo_root/install.sh" --yes >/dev/null
    mkdir -p "$h_rel/.cac/docker/state-local/home" "$h_rel/.cac/docker/data/home"
    printf 'rel-custom-%s\n' "$sync_mode" > "$h_rel/.cac/docker/state-local/home/marker.txt"
    printf 'rel-default-%s\n' "$sync_mode" > "$h_rel/.cac/docker/data/home/marker.txt"
    python3 "$repo_root/docker/lib/dotenv.py" "$h_rel/.cac/docker/.env" set CAC_DATA "./state-local"
    ino_custom_0="$(stat_ino "$h_rel/.cac/docker/state-local")"
    ino_default_0="$(stat_ino "$h_rel/.cac/docker/data")"

    PATH="$run_path" HOME="$h_rel" bash "$repo_root/install.sh" --yes >/dev/null
    [[ "$(stat_ino "$h_rel/.cac/docker/state-local")" == "$ino_custom_0" ]]
    [[ "$(stat_ino "$h_rel/.cac/docker/data")" == "$ino_default_0" ]]
    [[ "$(cat "$h_rel/.cac/docker/state-local/home/marker.txt")" == "rel-custom-${sync_mode}" ]]
    [[ "$(cat "$h_rel/.cac/docker/data/home/marker.txt")" == "rel-default-${sync_mode}" ]]
    if [[ "$sync_mode" == "rsync" ]]; then
      grep -q -- '--exclude=/docker/state-local' "$rsync_args_log"
    fi

    # Upgrade success preserves custom directory and inode.
    PATH="$run_path" HOME="$h_rel" bash -euo pipefail -c "
      export CAC_ROOT=\"$h_rel/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      _self_cmd_upgrade \"$repo_root\" >/dev/null
    "
    [[ "$(stat_ino "$h_rel/.cac/docker/state-local")" == "$ino_custom_0" ]]
    [[ "$(cat "$h_rel/.cac/docker/state-local/home/marker.txt")" == "rel-custom-${sync_mode}" ]]

    # Upgrade rollback (broken incoming install.sh) restores previous install and keeps custom CAC_DATA & inode intact.
    bad_src="$audit01_root/bad-src-${sync_mode}"
    python3 "$repo_root/docker/lib/sync_tree.py" --exclude-path .git --exclude-path tests "$repo_root" "$bad_src"
    printf '\nexit 42\n' >> "$bad_src/install.sh"
    if PATH="$run_path" HOME="$h_rel" bash -euo pipefail -c "
      export CAC_ROOT=\"$h_rel/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      _self_cmd_upgrade \"$bad_src\" >/dev/null 2>&1
    "; then
      exit 1
    fi
    [[ "$(stat_ino "$h_rel/.cac/docker/state-local")" == "$ino_custom_0" ]]
    [[ "$(cat "$h_rel/.cac/docker/state-local/home/marker.txt")" == "rel-custom-${sync_mode}" ]]
    [[ "$(cat "$h_rel/.cac/docker/data/home/marker.txt")" == "rel-default-${sync_mode}" ]]

    # 37b. Absolute in-tree CAC_DATA, in-tree symlink to external target, and external CAC_DATA.
    h_abs="$audit01_root/home-abs-${sync_mode}"
    ext_target="$audit01_root/ext-target-${sync_mode}"
    ext_only="$audit01_root/ext-only-${sync_mode}"
    mkdir -p "$h_abs" "$ext_target/home" "$ext_only/home"
    printf 'ext-link-data\n' > "$ext_target/home/link.txt"
    printf 'ext-only-data\n' > "$ext_only/home/only.txt"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null

    abs_custom="$h_abs/.cac/source/docker/abs-state"
    mkdir -p "$abs_custom/home"
    printf 'abs-ok\n' > "$abs_custom/home/a.txt"
    python3 "$repo_root/docker/lib/dotenv.py" "$h_abs/.cac/docker/.env" set CAC_DATA "$abs_custom"
    ino_abs="$(stat_ino "$abs_custom")"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null
    [[ "$(stat_ino "$abs_custom")" == "$ino_abs" ]]
    [[ "$(cat "$abs_custom/home/a.txt")" == "abs-ok" ]]

    # In-tree symlink preserved as symlink, external target intact.
    ln -s "$ext_target" "$h_abs/.cac/docker/link-state"
    python3 "$repo_root/docker/lib/dotenv.py" "$h_abs/.cac/docker/.env" set CAC_DATA "./link-state"
    ino_link="$(stat_ino "$h_abs/.cac/docker/link-state")"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null
    [[ -L "$h_abs/.cac/docker/link-state" ]]
    [[ "$(stat_ino "$h_abs/.cac/docker/link-state")" == "$ino_link" ]]
    [[ "$(cat "$ext_target/home/link.txt")" == "ext-link-data" ]]

    # External path stays untouched in place.
    python3 "$repo_root/docker/lib/dotenv.py" "$h_abs/.cac/docker/.env" set CAC_DATA "$ext_only"
    ino_ext="$(stat_ino "$ext_only")"
    PATH="$run_path" HOME="$h_abs" bash "$repo_root/install.sh" --yes >/dev/null
    [[ "$(stat_ino "$ext_only")" == "$ino_ext" ]]
    [[ "$(cat "$ext_only/home/only.txt")" == "ext-only-data" ]]
  done

  # 37c. Legacy non-symlink ~/.cac/docker with custom CAC_DATA migrates custom directory cleanly into ~/.cac/source/docker.
  h_mig="$audit01_root/home-legacy-mig"
  mkdir -p "$h_mig/.cac/docker/custom-mig/home" "$h_mig/.cac/docker/data/home"
  printf 'mig-custom\n' > "$h_mig/.cac/docker/custom-mig/home/m.txt"
  printf 'mig-default\n' > "$h_mig/.cac/docker/data/home/d.txt"
  python3 "$repo_root/docker/lib/dotenv.py" "$h_mig/.cac/docker/.env" set CAC_DATA "./custom-mig"
  HOME="$h_mig" bash "$repo_root/install.sh" --yes >/dev/null
  [[ -L "$h_mig/.cac/docker" ]]
  [[ "$(cat "$h_mig/.cac/docker/custom-mig/home/m.txt")" == "mig-custom" ]]
  [[ "$(cat "$h_mig/.cac/docker/data/home/d.txt")" == "mig-default" ]]

  # 37d. Conflicting CAC_DATA (managed source path ./lib) aborts reinstall before deleting anything.
  h_bad="$audit01_root/home-conflict"
  mkdir -p "$h_bad"
  HOME="$h_bad" bash "$repo_root/install.sh" --yes >/dev/null
  printf 'keep-extra\n' > "$h_bad/.cac/source/unmanaged-sentinel.txt"
  python3 "$repo_root/docker/lib/dotenv.py" "$h_bad/.cac/docker/.env" set CAC_DATA "./lib"
  if HOME="$h_bad" bash "$repo_root/install.sh" --yes >/dev/null 2>&1; then
    exit 1
  fi
  [[ -f "$h_bad/.cac/source/unmanaged-sentinel.txt" ]]
)

# 38. v0.2.26 Audit #02: cac migrate works when config is already complete, detects standalone CAC_CPP_IMAGE update, and plans recreate for running C++ container.
(
  set -euo pipefail
  m02_home="$tmp_dir/audit02-home"
  m02_bin="$tmp_dir/audit02-bin"
  m02_ws="$tmp_dir/audit02-ws"
  mkdir -p "$m02_home" "$m02_bin" "$m02_ws"
  HOME="$m02_home" bash "$repo_root/install.sh" --yes >/dev/null

  cat > "$m02_bin/docker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  info) exit 0 ;;
  ps) exit 0 ;;
  image)
    if [[ "${2:-}" == "inspect" ]]; then
      echo "Error response from daemon: No such image: ${4:-}" >&2
      exit 1
    fi
    exit 0
    ;;
  inspect)
    if [[ "${MIGRATE_MOCK_RUNNING:-0}" == "1" ]]; then
      target="${2:-}"
      case "$target" in
        boris-main)
          printf '[{"State":{"Status":"running","Running":true},"Image":"sha256:cppold","Config":{"Image":"ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.25","Env":["CAC_PROXY_GATEWAY=192.168.188.2"]},"HostConfig":{"NetworkMode":"cac_lan","SecurityOpt":["seccomp:unconfined","apparmor:unconfined","systempaths=unconfined"]},"Mounts":[{"Destination":"/workspace","Source":"%s"}]}]\n' "${MIGRATE_MOCK_WS:-/tmp}"
          exit 0
          ;;
        boris-net)
          printf '[{"State":{"Status":"running","Running":true},"Image":"sha256:netcur","Config":{"Image":"ghcr.io/zmk112/cac-docker-claude-net:%s"},"HostConfig":{"NetworkMode":"cac_wan"}}]\n' "${MIGRATE_MOCK_TAG:-v0.2.27}"
          exit 0
          ;;
      esac
    fi
    echo "Error: No such object" >&2
    exit 1
    ;;
  compose)
    if [[ "${2:-}" == "version" ]]; then echo "Docker Compose version v2.33.0"; exit 0; fi
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$m02_bin/docker"

  cat > "$m02_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
CAC_ENABLE_DIND=0
EOF

  # Populate all current defaults first.
  PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --yes --no-restart >/dev/null

  # Now config is fully up to date (no obsolete keys, no missing defaults): all three commands must exit 0.
  out_dry="$(PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run 2>&1)"
  printf '%s\n' "$out_dry" | grep -q "no migration needed"
  PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run --no-restart >/dev/null
  PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --yes --no-restart >/dev/null

  # Setting only CAC_CPP_IMAGE to previous release must list only that single update.
  python3 "$repo_root/docker/lib/dotenv.py" "$m02_home/.cac/docker/.env" set CAC_CPP_IMAGE "ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.25"
  out_cpp_only="$(PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run 2>&1)"
  printf '%s\n' "$out_cpp_only" | grep -q "Migration Plan (1 item)"
  printf '%s\n' "$out_cpp_only" | grep -q "Migrate CAC_CPP_IMAGE: ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.25"

  # With CAC_ENABLE_CPP=1 and a running container on old C++ image, dry-run must plan container recreation.
  python3 "$repo_root/docker/lib/dotenv.py" "$m02_home/.cac/docker/.env" set CAC_ENABLE_CPP "1"
  out_cpp_run="$(MIGRATE_MOCK_RUNNING=1 MIGRATE_MOCK_WS="$m02_ws" MIGRATE_MOCK_TAG="$CAC_DOCKER_IMAGE_TAG" PATH="$m02_bin:$PATH" HOME="$m02_home" CAC_DOCKER_DIR="$m02_home/.cac/docker" "$m02_home/.cac/bin/cac" migrate --dry-run --workspace "$m02_ws" 2>&1)"
  printf '%s\n' "$out_cpp_run" | grep -q "Migrate CAC_CPP_IMAGE:"
  printf '%s\n' "$out_cpp_run" | grep -qE "Container upgrade needed|Recreate running/existing stack"
)

# 39. v0.2.26 Audit #03: destroy preserves DinD persistent volumes by default; --purge-dind-data lists actual volumes and requires explicit confirmation.
(
  set -euo pipefail
  d03_home="$tmp_dir/audit03-home"
  d03_bin="$tmp_dir/audit03-bin"
  d03_log="$tmp_dir/audit03-docker.log"
  mkdir -p "$d03_home" "$d03_bin"
  HOME="$d03_home" bash "$repo_root/install.sh" --yes >/dev/null

  cat > "$d03_bin/docker" <<EOF
#!/usr/bin/env bash
printf 'CALL: %s\n' "\$*" >> "$d03_log"
if [[ "\${1:-}" == "inspect" ]]; then
  _rc=1
  for _arg in "\$@"; do
    case "\$_arg" in
      boris-net)  echo "/boris-net|cac03|net|${d03_home}/.cac/docker|${d03_home}/.cac/docker/docker-compose.yml"; _rc=0 ;;
      boris-main) echo "/boris-main|cac03|cac|${d03_home}/.cac/docker|${d03_home}/.cac/docker/docker-compose.yml"; _rc=0 ;;
      boris-dind) echo "/boris-dind|cac03|dind|${d03_home}/.cac/docker|${d03_home}/.cac/docker/docker-compose.yml"; _rc=0 ;;
    esac
  done
  exit \$_rc
fi
if [[ "\${1:-}" == "volume" && "\${2:-}" == "inspect" ]]; then
  case "\${3:-}" in
    \${MOCK_EXISTING_VOLS:-none}) exit 0 ;;
  esac
  for v in \${MOCK_EXISTING_VOLS:-}; do
    if [[ "\$v" == "\${3:-}" ]]; then exit 0; fi
  done
  echo "Error response from daemon: get \${3:-}: no such volume" >&2
  exit 1
fi
if [[ "\${1:-}" == "volume" && "\${2:-}" == "rm" ]]; then
  if [[ "\${MOCK_RM_FAIL:-0}" == "1" ]]; then
    echo "Error response from daemon: volume is in use" >&2
    exit 1
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "$d03_bin/docker"

  # Test across DinD disabled, privileged, rootless, and mode-switched (both volumes existing).
  for case_spec in "0:privileged:cac03_cac_dind_data" "1:privileged:cac03_cac_dind_data" "1:rootless:cac03_cac_dind_rootless_data" "1:rootless:cac03_cac_dind_data cac03_cac_dind_rootless_data"; do
    IFS=':' read -r d_en d_mode vols_exist <<< "$case_spec"
    cat > "$d03_home/.cac/docker/.env" <<EOF
PROXY_URI=socks5://127.0.0.1:1080
CAC_ENABLE_DIND=${d_en}
CAC_DIND_MODE=${d_mode}
CAC_NET_CONTAINER_NAME=boris-net
EOF
    : > "$d03_log"
    MOCK_EXISTING_VOLS="$vols_exist" PATH="$d03_bin:$PATH" HOME="$d03_home" CAC_DOCKER_DIR="$d03_home/.cac/docker" \
      "$d03_home/.cac/bin/cac" docker destroy <<< "y" >/dev/null 2>&1
    # Plain destroy must NEVER pass --volumes or remove persistent DinD data volumes.
    if grep -q -- '--volumes' "$d03_log"; then exit 1; fi
    if grep -qE 'volume rm.*cac03_cac_dind(_rootless)?_data' "$d03_log"; then exit 1; fi
  done

  # --purge-dind-data with cancelled second confirmation must list volumes but NOT delete them.
  : > "$d03_log"
  out_cancel="$(printf 'y\nn\n' | MOCK_EXISTING_VOLS="cac03_cac_dind_data cac03_cac_dind_rootless_data" \
    PATH="$d03_bin:$PATH" HOME="$d03_home" CAC_DOCKER_DIR="$d03_home/.cac/docker" "$d03_home/.cac/bin/cac" docker destroy --purge-dind-data 2>&1)"
  printf '%s\n' "$out_cancel" | grep -q "cac03_cac_dind_data"
  printf '%s\n' "$out_cancel" | grep -q "cac03_cac_dind_rootless_data"
  if grep -qE 'volume rm.*cac03_cac_dind(_rootless)?_data' "$d03_log"; then exit 1; fi

  # --purge-dind-data with both confirmations deletes ONLY the existing listed volume.
  : > "$d03_log"
  printf 'y\ny\n' | MOCK_EXISTING_VOLS="cac03_cac_dind_rootless_data" \
    PATH="$d03_bin:$PATH" HOME="$d03_home" CAC_DOCKER_DIR="$d03_home/.cac/docker" "$d03_home/.cac/bin/cac" docker destroy --purge-dind-data >/dev/null 2>&1
  grep -q 'CALL: volume rm cac03_cac_dind_rootless_data$' "$d03_log"
  if grep -q 'CALL: volume rm cac03_cac_dind_data$' "$d03_log"; then exit 1; fi
)

# 40. v0.2.26 Audit #04: Centralized image resolution keeps CLI preparation and Compose config --images 100% aligned across all 6 modes + custom repo/tag/digest + C++ build.
(
  set -euo pipefail
  unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE \
    CAC_DOCKER_IMAGE_REPO CAC_NET_IMAGE_REPO CAC_CPP_IMAGE_REPO CAC_DIND_IMAGE_REPO CAC_DIND_ROOTLESS_IMAGE_REPO \
    CAC_DOCKER_IMAGE_TAG CAC_IMAGE_VERSION CAC_ENABLE_CPP CAC_ENABLE_DIND CAC_DIND_MODE CAC_DOCKER_BUILD_LOCAL
  r04_home="$tmp_dir/audit04-home"
  mkdir -p "$r04_home"
  HOME="$r04_home" bash "$repo_root/install.sh" --yes >/dev/null
  cat > "$r04_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
EOF

  for cpp in 0 1; do
    for dind_case in off privileged rootless; do
      dind_on=1
      dind_mode="$dind_case"
      if [[ "$dind_case" == "off" ]]; then
        dind_on=0
        dind_mode="privileged"
      fi
      HOME="$r04_home" \
      CAC_DOCKER_DIR="$r04_home/.cac/docker" \
      CAC_DOCKER_IMAGE_TAG="review-test" \
      CAC_DOCKER_BUILD_LOCAL=0 \
      CAC_ENABLE_CPP="$cpp" \
      CAC_ENABLE_DIND="$dind_on" \
      CAC_DIND_MODE="$dind_mode" \
      bash -euo pipefail -c "
        export CAC_ROOT=\"$r04_home/.cac/source\"
        source \"\$CAC_ROOT/src/utils.sh\"
        source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
        source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
        source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
        source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
        source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
        _dk_init_readonly >/dev/null 2>&1
        _dk_load_env
        if [[ $cpp -eq 1 ]]; then
          ws_img=\"\$(_dk_resolved_cpp_image_ref)\"
        else
          ws_img=\"\$(_dk_resolved_base_image_ref)\"
        fi
        net_img=\"\$(_dk_resolved_net_image_ref)\"
        expected=(\"\$ws_img\" \"\$net_img\")
        if [[ $dind_on -eq 1 ]]; then
          expected+=(\"\$(_dk_resolved_dind_image_ref)\")
        fi
        want_sorted=\"\$(printf '%s\n' \"\${expected[@]}\" | sort)\"
        got_sorted=\"\$(_dk_compose config --images 2>/dev/null | sort)\"
        [[ \"\$want_sorted\" == \"\$got_sorted\" ]]
        grep -q ':review-test$' <<< \"\$got_sorted\"
      "
    done
  done

  # Custom repo, explicit tag, digest override, and C++ build base-vs-product distinction.
  digest="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  HOME="$r04_home" \
  CAC_DOCKER_DIR="$r04_home/.cac/docker" \
  CAC_DOCKER_IMAGE_REPO="registry.example.internal/team/cac-base" \
  CAC_DOCKER_IMAGE_TAG="custom-tag" \
  CAC_CPP_IMAGE="registry.example.internal/team/cac-cpp:cpp-explicit" \
  CAC_NET_IMAGE="registry.example.internal/team/cac-net@${digest}" \
  CAC_ENABLE_CPP=1 \
  CAC_ENABLE_DIND=0 \
  CAC_DOCKER_BUILD_LOCAL=1 \
  bash -euo pipefail -c "
    export CAC_ROOT=\"$r04_home/.cac/source\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
    _dk_init_readonly >/dev/null 2>&1
    _dk_load_env
    cfg_json=\"\$(_dk_compose config --format json 2>/dev/null)\"
    python3 - \"\$cfg_json\" \"$digest\" <<'PY'
import json, sys
cfg = json.loads(sys.argv[1])
digest = sys.argv[2]
svcs = cfg['services']
assert svcs['cac']['image'] == 'registry.example.internal/team/cac-cpp:cpp-explicit', svcs['cac']['image']
assert svcs['cac']['build']['target'] == 'workstation-cpp', svcs['cac']['build']
assert svcs['cac']['build']['dockerfile'] == 'docker/Dockerfile', svcs['cac']['build']
assert svcs['net']['image'] == f'registry.example.internal/team/cac-net@{digest}', svcs['net']['image']
PY
  "
)

# 41. v0.2.26 Audit #05: start and rebuild check gateway's actual published 22/tcp binding instead of workstation state.
(
  set -euo pipefail
  p05_home="$tmp_dir/audit05-home"
  mkdir -p "$p05_home"
  HOME="$p05_home" bash "$repo_root/install.sh" --yes >/dev/null

  run_port_case() {
    local mode="$1" ws_state="$2" gw_running="$3" gw_ip="$4" gw_port="$5" cfg_bind="$6" cfg_port="$7" occupied_ports="$8" expect_port="$9"
    local env_path="$p05_home/.cac/docker/.env"
    cat > "$env_path" <<EOF
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
CAC_HOST_SSH_BIND=${cfg_bind}
CAC_HOST_SSH_PORT=${cfg_port}
EOF
    HOME="$p05_home" CAC_DOCKER_DIR="$p05_home/.cac/docker" bash -euo pipefail -c "
      export CAC_ROOT=\"$p05_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_init() { _dk_env_file=\"$env_path\"; _dk_refresh_image_ref; }
      _dk_prepare_ssh_password_env() { :; }
      _dk_container_state() { echo \"$ws_state\"; }
      _dk_cmd_create() { return 0; }
      _dk_wait_runtime_ready() { return 0; }
      _dk_prompt_cleanup_project_images() { return 0; }
      _dk_compose() {
        case \"\${1:-}\" in
          ps) [[ \"$gw_running\" == \"true\" ]] && echo running || echo exited; return 0 ;;
          up) return 0 ;;
          *) return 0 ;;
        esac
      }
      _dk_host_docker() {
        if [[ \"\${1:-}\" == \"inspect\" ]]; then
          printf '[{\"State\":{\"Running\":%s,\"Status\":\"%s\"},\"NetworkSettings\":{\"Ports\":{\"22/tcp\":[{\"HostIp\":\"%s\",\"HostPort\":\"%s\"}]}}}]\n' \
            \"$gw_running\" \"\$([[ \"$gw_running\" == \"true\" ]] && echo running || echo exited)\" \"$gw_ip\" \"$gw_port\"
          return 0
        fi
        return 0
      }
      _dk_host_port_available() {
        case \",${occupied_ports},\" in
          *\",\${2},\"*) echo 0 ;;
          *) echo 1 ;;
        esac
      }
      _dk_dind_enabled() { return 1; }
      _dk_cpp_enabled() { return 1; }
      _dk_docker_platform() { echo linux/amd64; }
      _dk_local_image_matches_platform() { return 0; }
      _dk_can_build_local() { return 1; }
      _dk_assert_safe_data_dir_path() { return 0; }
      _dk_assert_safe_host_mount_path() { return 0; }
      _dk_workspace_host_abs() { echo \"$tmp_dir\"; }
      _dk_workspace_host_current() { echo \"$tmp_dir\"; }
      _dk_data_dir_abs() { echo \"$p05_home/.cac/docker/data\"; }
      _dk_clip_autostart_if_supported() { :; }
      if [[ \"$mode\" == \"start\" ]]; then
        _dk_cmd_start >/dev/null 2>&1
      else
        _dk_cmd_rebuild >/dev/null 2>&1
      fi
      got_port=\"\$(_dk_read_env CAC_HOST_SSH_PORT)\"
      [[ \"\$got_port\" == \"$expect_port\" ]]
    "
  }

  # 1) Exited workstation + running gateway publishing 127.0.0.1:2222 -> reuse 2222 on both start and rebuild.
  run_port_case start   exited  true  127.0.0.1 2222 127.0.0.1 2222 "2222" 2222
  run_port_case rebuild exited  true  127.0.0.1 2222 127.0.0.1 2222 "2222" 2222
  # 2) Running workstation + exited gateway + third-party occupying 2222 -> detect real conflict & switch to 2223.
  run_port_case start   running false 127.0.0.1 2222 127.0.0.1 2222 "2222" 2223
  run_port_case rebuild running false 127.0.0.1 2222 127.0.0.1 2222 "2222" 2223
  # 3) Running gateway on 2222 + user changed configured port to 2225 (free -> keep 2225; occupied -> switch to 2226).
  run_port_case start   exited  true  127.0.0.1 2222 127.0.0.1 2225 "2222"      2225
  run_port_case rebuild running true  127.0.0.1 2222 127.0.0.1 2225 "2222,2225" 2226
)

# 42. v0.2.26 Audit #06: cac docker check uses effective/running workstation image, ignores idle base mismatch, catches running mismatch, and warns on config drift.
(
  set -euo pipefail
  unset CAC_ENABLE_SSH SINGBOX_ENABLE CAC_HOST_SSH_PORT CAC_HOST_SSH_BIND CAC_ENABLE_CPP CAC_ENABLE_DIND \
    CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DOCKER_PLATFORM
  c06_home="$tmp_dir/audit06-home"
  mkdir -p "$c06_home"
  HOME="$c06_home" bash "$repo_root/install.sh" --yes >/dev/null
  cat > "$c06_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
CAC_ENABLE_CPP=1
CAC_DOCKER_PLATFORM=linux/amd64
CAC_ENABLE_SSH=0
SINGBOX_ENABLE=0
EOF

  run_check_case() {
    local run_id="$1" run_ref="$2" cpp_id="$3" run_plat="$4" cpp_plat="$5" base_plat="$6" cpp_tool_ok="$7"
    HOME="$c06_home" CAC_DOCKER_DIR="$c06_home/.cac/docker" bash -euo pipefail -c "
      export CAC_ROOT=\"$c06_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_init_readonly() { _dk_env_file=\"$c06_home/.cac/docker/.env\"; _dk_refresh_image_ref; }
      _dk_docker_platform() { echo linux/amd64; }
      _dk_container_state() { echo running; }
      curl() { echo 198.51.100.1; }
      _dk_host_docker() {
        if [[ \"\${1:-}\" == \"inspect\" && \"\${3:-}\" == \"{{.Image}}\" ]]; then echo \"$run_id\"; return 0; fi
        if [[ \"\${1:-}\" == \"inspect\" && \"\${3:-}\" == \"{{.Config.Image}}\" ]]; then echo \"$run_ref\"; return 0; fi
        if [[ \"\${1:-}\" == \"image\" && \"\${2:-}\" == \"inspect\" && \"\${5:-}\" == *\"-cpp:\"* ]]; then echo \"$cpp_id\"; return 0; fi
        return 1
      }
      _dk_image_platform() {
        case \"\$1\" in
          \"$run_id\") echo \"$run_plat\" ;;
          *\"-cpp:\"*) echo \"$cpp_plat\" ;;
          *\"-net:\"*) echo linux/amd64 ;;
          *\"cac-docker-claude:\"*) echo \"$base_plat\" ;;
          *) echo \"\" ;;
        esac
      }
      _dk_compose() {
        case \"\${1:-}\" in
          ps) echo running; return 0 ;;
          exec)
            if [[ \"\$*\" == *\"cac-cpp-check\"* ]]; then
              if [[ \"$cpp_tool_ok\" == \"1\" ]]; then echo EMBEDDED; else echo MISSING; fi
              return 0
            fi
            if [[ \"\$*\" == *\"curl\"* ]]; then echo 203.0.113.10; return 0; fi
            return 0
            ;;
          *) return 0 ;;
        esac
      }
      _dk_run_cac_check() { return 0; }
      _dk_dind_enabled() { return 1; }
      _dk_port_list() { echo \"(none)\"; }
      _dk_cmd_check
    "
  }

  # 1) Idle base image is linux/arm64 while active C++ running image is linux/amd64 -> PASS (rc=0).
  run_check_case "sha256:cpp1" "ghcr.io/zmk112/cac-docker-claude-cpp:${CAC_DOCKER_IMAGE_TAG}" "sha256:cpp1" "linux/amd64" "linux/amd64" "linux/arm64" 1 >/dev/null

  # 2) Running container image ID is linux/arm64 even though configured tag is linux/amd64 -> FAIL (rc=1).
  if out_bad_run="$(run_check_case "sha256:runarm" "ghcr.io/zmk112/cac-docker-claude-cpp:${CAC_DOCKER_IMAGE_TAG}" "sha256:runarm" "linux/arm64" "linux/amd64" "linux/amd64" 1 2>&1)"; then
    exit 1
  fi
  printf '%s\n' "$out_bad_run" | grep -q "Workstation running image platform mismatch"

  # 3) Config switched to C++ but container still runs base image -> explicit drift warning shown.
  if out_drift="$(run_check_case "sha256:base1" "ghcr.io/zmk112/cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" "sha256:cpp1" "linux/amd64" "linux/amd64" "linux/amd64" 0 2>&1)"; then
    exit 1
  fi
  printf '%s\n' "$out_drift" | grep -q "Workstation image differs from configuration"
)

# 43. v0.2.26 Audit #07: dind off --purge-data inspects and deletes each volume individually, reporting errors & returning non-zero on failure.
(
  set -euo pipefail
  d07_home="$tmp_dir/audit07-home"
  mkdir -p "$d07_home"
  HOME="$d07_home" bash "$repo_root/install.sh" --yes >/dev/null

  run_dind_purge_case() {
    local vol_state="$1"
    cat > "$d07_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
CAC_ENABLE_DIND=1
CAC_DIND_MODE=rootless
EOF
    HOME="$d07_home" CAC_DOCKER_DIR="$d07_home/.cac/docker" bash -euo pipefail -c "
      export CAC_ROOT=\"$d07_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      _dk_init() { _dk_env_file=\"$d07_home/.cac/docker/.env\"; _dk_refresh_image_ref; }
      _dk_container_state() { echo exited; }
      _dk_compose() { return 0; }
      _dk_dind_compose_with_files() { return 0; }
      _dk_workspace_host_current() { echo \"$tmp_dir\"; }
      _dk_host_docker() {
        if [[ \"\${1:-}\" == \"inspect\" ]]; then
          local _arg=\"\" _rc=1
          for _arg in \"\$@\"; do
            if [[ \"\$_arg\" == \"boris-net\" ]]; then
              echo \"/boris-net|cac07|net|${d07_home}/.cac/docker|${d07_home}/.cac/docker/docker-compose.yml\"
              _rc=0
            fi
          done
          return \$_rc
        fi
        if [[ \"\${1:-}\" == \"volume\" && \"\${2:-}\" == \"inspect\" ]]; then
          case \"$vol_state:\${3:-}\" in
            one_missing:cac07_cac_dind_data) echo 'Error: no such volume' >&2; return 1 ;;
            one_missing:cac07_cac_dind_rootless_data) return 0 ;;
            one_in_use:cac07_cac_dind_data) echo 'Error: no such volume' >&2; return 1 ;;
            one_in_use:cac07_cac_dind_rootless_data) return 0 ;;
            both_ok:cac07_cac_dind_data|both_ok:cac07_cac_dind_rootless_data) return 0 ;;
            *) echo 'Error: no such volume' >&2; return 1 ;;
          esac
        fi
        if [[ \"\${1:-}\" == \"volume\" && \"\${2:-}\" == \"rm\" ]]; then
          if [[ \"$vol_state\" == \"one_in_use\" && \"\${3:-}\" == \"cac07_cac_dind_rootless_data\" ]]; then
            echo 'Error response from daemon: volume is in use' >&2
            return 1
          fi
          return 0
        fi
        return 0
      }
      _dk_cmd_dind off --purge-data
    "
  }

  # Case 1: one volume missing, other removed -> rc=0
  out_one_miss="$(run_dind_purge_case one_missing 2>&1)"
  printf '%s\n' "$out_one_miss" | grep -q "Isolated DinD sidecar disabled"
  printf '%s\n' "$out_one_miss" | grep -q "Purged DinD data volume(s): cac07_cac_dind_rootless_data"

  # Case 2: one volume missing, other in use -> rc=1, error preserved, sidecar disable still reported
  if out_in_use="$(run_dind_purge_case one_in_use 2>&1)"; then
    exit 1
  fi
  printf '%s\n' "$out_in_use" | grep -q "Isolated DinD sidecar disabled"
  printf '%s\n' "$out_in_use" | grep -q "volume is in use"

  # Case 3: both volumes present and removed -> rc=0
  out_both="$(run_dind_purge_case both_ok 2>&1)"
  printf '%s\n' "$out_both" | grep -q "cac07_cac_dind_data"
  printf '%s\n' "$out_both" | grep -q "cac07_cac_dind_rootless_data"
)

# 44. v0.2.26 Audit #09: _dk_project_image_cleanup_candidates handles empty protected list, protected IDs, duplicate tags, and Docker query failures.
(
  set -euo pipefail
  c09_home="$tmp_dir/audit09-home"
  mkdir -p "$c09_home"
  HOME="$c09_home" bash "$repo_root/install.sh" --yes >/dev/null
  cat > "$c09_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
EOF

  run_cleanup_case() {
    local case_mode="$1"
    HOME="$c09_home" CAC_DOCKER_DIR="$c09_home/.cac/docker" bash -euo pipefail -c "
      export CAC_ROOT=\"$c09_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_env_file=\"$c09_home/.cac/docker/.env\"
      _dk_refresh_image_ref
      _dk_host_docker() {
        if [[ \"\${1:-}\" == \"image\" && \"\${2:-}\" == \"inspect\" ]]; then
          if [[ \"$case_mode\" == \"with_protected\" && \"\${5:-}\" == \"\$_dk_image\" ]]; then
            echo \"sha256:prot111\"
            return 0
          fi
          echo \"Error response from daemon: No such image: \${5:-}\" >&2
          return 1
        fi
        if [[ \"\${1:-}\" == \"ps\" ]]; then
          if [[ \"$case_mode\" == \"docker_fail\" ]]; then
            echo \"Cannot connect to the Docker daemon\" >&2
            return 1
          fi
          return 0
        fi
        if [[ \"\${1:-}\" == \"image\" && \"\${2:-}\" == \"ls\" ]]; then
          if [[ \"\$*\" == *\"label=com.cac-docker-claude.project=true\"* ]]; then
            printf 'sha256:old111\tghcr.io/zmk112/cac-docker-claude\tv0.2.20\t2.1GB\t2 weeks ago\n'
            if [[ \"$case_mode\" == \"with_protected\" ]]; then
              printf 'sha256:prot111\tghcr.io/zmk112/cac-docker-claude\t%s\t2.2GB\t1 day ago\n' \"\$CAC_DOCKER_IMAGE_TAG\"
            fi
          elif [[ \"\$*\" == *\"ghcr.io/zmk112/cac-docker-claude\"* && \"\$*\" != *\"-cpp\"* && \"\$*\" != *\"-net\"* && \"\$*\" != *\"-dind\"* ]]; then
            # Return duplicate entry for same old tag to verify deduplication.
            printf 'sha256:old111\tghcr.io/zmk112/cac-docker-claude\tv0.2.20\t2.1GB\t2 weeks ago\n'
          fi
          return 0
        fi
        return 0
      }
      if [[ \"$case_mode\" == \"docker_fail\" ]]; then
        _dk_cleanup_project_images_now
      else
        _dk_project_image_cleanup_candidates
      fi
    "
  }

  # 1) Empty protected list still finds old image and deduplicates duplicate label+repo hits.
  out_empty="$(run_cleanup_case empty_protected)"
  [[ "$(printf '%s\n' "$out_empty" | grep -c 'ghcr.io/zmk112/cac-docker-claude:v0.2.20')" -eq 1 ]]

  # 2) Protected ID is excluded while old image remains listed once.
  out_prot="$(run_cleanup_case with_protected)"
  [[ "$(printf '%s\n' "$out_prot" | grep -c 'ghcr.io/zmk112/cac-docker-claude:v0.2.20')" -eq 1 ]]
  if printf '%s\n' "$out_prot" | grep -q "${CAC_DOCKER_IMAGE_TAG}"; then exit 1; fi

  # 3) Docker query failure aborts cleanup with non-zero exit instead of treating as empty list.
  if out_fail="$(run_cleanup_case docker_fail 2>&1)"; then
    exit 1
  fi
  printf '%s\n' "$out_fail" | grep -q "Aborted old project image cleanup"
)

# 45. cac migrate regression: assume_yes (no unbound yes_all), custom CAC_DATA in ~/.cac-dist,
#     ambient CAC_ENABLE_CPP isolation, and resilient post-migration cleanup query.
(
  set -euo pipefail
  m45_home="$tmp_dir/migrate45-home"
  m45_ws="$tmp_dir/migrate45-ws"
  mkdir -p "$m45_home" "$m45_ws"
  HOME="$m45_home" bash "$repo_root/install.sh" --yes >/dev/null

  # (a) Legacy ~/.cac-dist/docker with custom CAC_DATA is detected in audit and migrated cleanly.
  mkdir -p "$m45_home/.cac-dist/docker/custom-dist-state/home/cherny/.claude"
  printf 'dist-login-token\n' > "$m45_home/.cac-dist/docker/custom-dist-state/home/cherny/.claude/token"
  cat > "$m45_home/.cac-dist/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./custom-dist-state
CAC_ENABLE_DIND=1
CAC_ENABLE_CPP=0
EOF
  # Even if target docker dir already has a .env (e.g. from partial reinstall), audit must still
  # detect the missing custom-dist-state directory instead of deleting ~/.cac-dist blindly.
  cat > "$m45_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./custom-dist-state
CAC_ENABLE_DIND=1
CAC_DIND_MODE=rootless
CAC_ENABLE_CPP=0
CAC_DOCKER_BUILD_LOCAL=0
EOF
  chmod 0600 "$m45_home/.cac/docker/.env"

  dry_dist_out="$(
    unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE
    HOME="$m45_home" CAC_ENABLE_CPP=1 CAC_DOCKER_DIR="" bash -euo pipefail -c "
      export CAC_ROOT=\"$m45_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_migrate.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_migrate_docker_available() { return 1; }
      _dk_cmd_migrate --dry-run --no-restart
    "
  )"
  grep -q "Migrate legacy ~/.cac-dist/docker/custom-dist-state into " <<<"$dry_dist_out"

  # (b) Full non-interactive migrate with DinD recreate: must pass CAC_NONINTERACTIVE=1 (no unbound yes_all),
  #     ignore ambient CAC_ENABLE_CPP=1 / CAC_DIND_MODE=privileged, migrate custom-dist-state, and survive failing post-migrate cleanup query.
  preflight_log="$tmp_dir/migrate45-preflight.log"
  ws_img_log="$tmp_dir/migrate45-ws-img.log"
  : > "$preflight_log"
  : > "$ws_img_log"

  run_m45_out="$(
    unset CAC_DATA CAC_SSH_PASSWORD CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE
    HOME="$m45_home" CAC_ENABLE_CPP=1 CAC_DIND_MODE=privileged CAC_DOCKER_DIR="" CAC_WORKSPACE_HOST="$m45_ws" bash -euo pipefail -c "
      export CAC_ROOT=\"$m45_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_self.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_migrate.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_migrate_docker_available() { return 0; }
      _dk_migrate_inspect_stack() {
        printf '%s\n' \"\$6\" > \"$ws_img_log\"
        printf 'EXISTS=1\nMAIN_STATE=running\nNET_STATE=running\nDIND_STATE=running\nMAIN_WORKSPACE=%s\nREASON=workstation container is running an older image\n' \"$m45_ws\"
      }
      _dk_migrate_find_legacy_sidecars() { return 0; }
      _dk_prepare_pinned_runtime_image() { return 0; }
      _dk_dind_preflight_rootless_host() {
        printf 'NONINTERACTIVE=%s MODE=%s\n' \"\${CAC_NONINTERACTIVE:-unset}\" \"\${1:-}\" > \"$preflight_log\"
        return 0
      }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_clip_autostart_if_supported() { return 0; }
      _dk_compose() { return 0; }
      _dk_wait_runtime_ready() { return 0; }
      _dk_prepare_host_ports() { return 0; }
      _dk_migrate_cleanup_conflicting_networks() { return 0; }
      _dk_host_docker() { return 1; }
      _dk_project_image_cleanup_candidates() { return 1; }
      _dk_cmd_migrate --yes --no-check --workspace \"$m45_ws\"
    "
  )"
  grep -q "Migration complete" <<<"$run_m45_out"
  grep -q "Could not query local Docker images for post-migration cleanup summary" <<<"$run_m45_out"
  [[ "$(cat "$preflight_log")" == "NONINTERACTIVE=1 MODE=rootless" ]]
  # Ambient CAC_ENABLE_CPP=1 must NOT override .env CAC_ENABLE_CPP=0 during migration inspection.
  grep -q "cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" "$ws_img_log"
  if grep -q "cac-docker-claude-cpp" "$ws_img_log"; then exit 1; fi
  # Custom CAC_DATA from ~/.cac-dist/docker was migrated and legacy dir cleaned up.
  [[ "$(cat "$m45_home/.cac/docker/custom-dist-state/home/cherny/.claude/token")" == "dist-login-token" ]]
  [[ ! -e "$m45_home/.cac-dist" ]]
)

# 46. v0.2.28 live audit fixes:
#     (a) runtime.env PATH normalization always orders /usr/local/bin before /usr/bin (incl. clean-env zsh) and drops /usr/ucb.
#     (b) host `cac docker check` skips duplicate cac-cpp-check when container cac-check already includes check_cpp_toolchain,
#         and still falls back for older containers or missing cac-cpp-check.
(
  set -euo pipefail

  # (a) Extract runtime.env PATH snippet verbatim from docker/entrypoint.sh and verify in bash (and zsh if present).
  path_snippet="$tmp_dir/test46-path-snippet.sh"
  python3 - "$repo_root/docker/entrypoint.sh" "$path_snippet" <<'PY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"cat <<'EOF'\n(_cac_npm_bin=.*?\nunset _cac_home _cac_user_path _cac_local_bin _cac_shim_bin[^\n]*)\nEOF", text, re.S)
assert m, "PATH normalization snippet not found in docker/entrypoint.sh"
Path(sys.argv[2]).write_text(m.group(1) + "\n", encoding="utf-8")
PY

  for sh_bin in /bin/bash /bin/zsh; do
    [[ -x "$sh_bin" ]] || continue
    # Clean-env zsh default PATH has /bin:/usr/bin:/usr/ucb before /usr/local/bin.
    got_clean="$(
      env -i PATH="/bin:/usr/bin:/usr/ucb:/usr/local/bin" "$sh_bin" -c "
        _cac_home='/home/cherny'
        _cac_local_bin='/home/cherny/.local/bin'
        _cac_shim_bin='/home/cherny/.cac/shim-bin'
        . \"$path_snippet\"
        printf '%s\n' \"\$PATH\"
      "
    )"
    [[ "$got_clean" == "/home/cherny/.cac/shim-bin:/home/cherny/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/home/cherny/.npm-global/bin:/home/cherny/.local/share/pnpm/bin:/home/cherny/.local/share/pnpm:/home/cherny/.yarn/bin:/home/cherny/.cargo/bin" ]]

    # Custom user bin directories remain ahead of system dirs, deduplicated, while /root/.local/bin & /usr/ucb are stripped.
    got_custom="$(
      env -i PATH="/opt/custom/bin:/root/.local/bin:/usr/bin:/opt/custom/bin:/usr/ucb:/bin" "$sh_bin" -c "
        _cac_home='/home/cherny'
        _cac_local_bin='/home/cherny/.local/bin'
        _cac_shim_bin='/home/cherny/.cac/shim-bin'
        . \"$path_snippet\"
        printf '%s\n' \"\$PATH\"
      "
    )"
    [[ "$got_custom" == "/home/cherny/.cac/shim-bin:/home/cherny/.local/bin:/opt/custom/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/home/cherny/.npm-global/bin:/home/cherny/.local/share/pnpm/bin:/home/cherny/.local/share/pnpm:/home/cherny/.yarn/bin:/home/cherny/.cargo/bin" ]]
  done

  # (b) Host `cac docker check` C++ deduplication vs legacy fallback vs missing cac-cpp-check.
  unset CAC_ENABLE_SSH SINGBOX_ENABLE CAC_HOST_SSH_PORT CAC_HOST_SSH_BIND CAC_ENABLE_CPP CAC_ENABLE_DIND \
    CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE \
    CAC_DOCKER_PLATFORM CAC_CONTAINER_NAME
  c46_home="$tmp_dir/test46-home"
  mkdir -p "$c46_home"
  HOME="$c46_home" bash "$repo_root/install.sh" --yes >/dev/null
  cat > "$c46_home/.cac/docker/.env" <<'EOF'
PROXY_URI=socks5://127.0.0.1:1080
CAC_DATA=./data
CAC_ENABLE_CPP=1
CAC_DOCKER_PLATFORM=linux/amd64
CAC_ENABLE_SSH=0
SINGBOX_ENABLE=0
EOF

  run_cpp_dedup_case() {
    local has_cpp_bin="$1" has_builtin_cpp_check="$2" cpp_exec_ok="$3" log_file="$4"
    : > "$log_file"
    local fake_bin="$tmp_dir/test46-bin-${has_cpp_bin}-${has_builtin_cpp_check}-${cpp_exec_ok}"
    rm -rf "$fake_bin"
    mkdir -p "$fake_bin"
    if [[ "$has_cpp_bin" == "1" ]]; then
      cat > "$fake_bin/cac-cpp-check" <<EOF
#!/usr/bin/env bash
printf 'ran-cpp-check\n' >> "$log_file"
[[ "$cpp_exec_ok" == "1" ]]
EOF
      chmod +x "$fake_bin/cac-cpp-check"
    fi
    if [[ "$has_builtin_cpp_check" == "1" ]]; then
      printf '#!/usr/bin/env bash\ncheck_cpp_toolchain\n' > "$fake_bin/cac-check"
    else
      printf '#!/usr/bin/env bash\necho legacy\n' > "$fake_bin/cac-check"
    fi
    chmod +x "$fake_bin/cac-check"
    HOME="$c46_home" CAC_DOCKER_DIR="$c46_home/.cac/docker" bash -euo pipefail -c "
      export CAC_ROOT=\"$c46_home/.cac/source\"
      source \"\$CAC_ROOT/src/utils.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_ports.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_dind.sh\"
      source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
      source \"\$CAC_ROOT/src/cmd_docker.sh\"
      _dk_init_readonly() { _dk_env_file=\"$c46_home/.cac/docker/.env\"; _dk_refresh_image_ref; }
      _dk_docker_platform() { echo linux/amd64; }
      _dk_container_state() { echo running; }
      curl() { echo 198.51.100.1; }
      _dk_host_docker() {
        if [[ \"\${1:-}\" == \"inspect\" && \"\${3:-}\" == \"{{.Image}}\" ]]; then echo sha256:cpp46; return 0; fi
        if [[ \"\${1:-}\" == \"inspect\" && \"\${3:-}\" == \"{{.Config.Image}}\" ]]; then echo \"ghcr.io/zmk112/cac-docker-claude-cpp:\${CAC_DOCKER_IMAGE_TAG}\"; return 0; fi
        if [[ \"\${1:-}\" == \"image\" && \"\${2:-}\" == \"inspect\" ]]; then echo sha256:cpp46; return 0; fi
        return 1
      }
      _dk_image_platform() { echo linux/amd64; }
      _dk_compose() {
        case \"\${1:-}\" in
          ps) echo running; return 0 ;;
          exec)
            if [[ \"\$*\" == *\"cac-cpp-check\"* ]]; then
              local _probe_script=\"\${*: -1}\"
              _probe_script=\"\${_probe_script//\\/usr\\/local\\/bin/$fake_bin}\"
              sh -c \"\$_probe_script\"
              return \$?
            fi
            if [[ \"\$*\" == *\"curl\"* ]]; then echo 203.0.113.10; return 0; fi
            return 0
            ;;
          *) return 0 ;;
        esac
      }
      _dk_run_cac_check() { return 0; }
      _dk_dind_enabled() { return 1; }
      _dk_port_list() { echo \"(none)\"; }
      _dk_cmd_check
    "
  }

  # Modern container (cac-check already runs check_cpp_toolchain): no duplicate cac-cpp-check execution.
  log_modern="$tmp_dir/test46-modern.log"
  run_cpp_dedup_case 1 1 1 "$log_modern" >/dev/null
  [[ ! -s "$log_modern" ]]

  # Older container (cac-check lacks check_cpp_toolchain): falls back to running cac-cpp-check once.
  log_legacy="$tmp_dir/test46-legacy.log"
  out_legacy="$(run_cpp_dedup_case 1 0 1 "$log_legacy")"
  [[ "$(wc -l < "$log_legacy" | tr -d '[:space:]')" == "1" ]]
  grep -q "All 21 pinned C++ development tools verified" <<<"$out_legacy"

  # Drift case (CAC_ENABLE_CPP=1 in .env, container lacks cac-cpp-check): fails with actionable error.
  log_drift="$tmp_dir/test46-drift.log"
  if out_drift46="$(run_cpp_dedup_case 0 1 0 "$log_drift" 2>&1)"; then
    exit 1
  fi
  grep -q "running container lacks /usr/local/bin/cac-cpp-check" <<<"$out_drift46"
)

# 47. v0.2.29 live audit fixes:
#     (a) write_sshd_config disables active AcceptEnv directives in sshd_config so SSH clients cannot leak host LC_* vars.
#     (b) runtime.env unset list strips all 12 POSIX LC_* category vars while preserving LANG/LANGUAGE/LC_ALL.
(
  set -euo pipefail

  # (a) Test write_sshd_config against an isolated temp sshd_config + sshd_config.d.
  sshd_dir="$tmp_dir/test47-ssh"
  mkdir -p "$sshd_dir/sshd_config.d"
  cat > "$sshd_dir/sshd_config" <<'EOF'
Include /etc/ssh/sshd_config.d/*.conf
Port 22
AcceptEnv LANG LC_*
  AcceptEnv COLORTERM
Subsystem sftp /usr/lib/openssh/sftp-server
EOF
  CAC_SSHD_MAIN_CONFIG="$sshd_dir/sshd_config" \
  CAC_SSHD_CONFIG_D="$sshd_dir/sshd_config.d" \
  CAC_SSH_CONTAINER_PORT=22 \
  CAC_FAKE_USER=cherny \
  bash -euo pipefail -c '
    source "$1" --source-only
    write_sshd_config
  ' _ "$repo_root/docker/entrypoint.sh"
  if grep -Eq '^[[:space:]]*AcceptEnv[[:space:]]+' "$sshd_dir/sshd_config"; then
    exit 1
  fi
  grep -q '^# AcceptEnv LANG LC_\*' "$sshd_dir/sshd_config"
  grep -q '^# AcceptEnv COLORTERM' "$sshd_dir/sshd_config"
  grep -q '^PermitUserEnvironment no$' "$sshd_dir/sshd_config.d/cac.conf"

  # (b) Extract runtime.env unset loop from docker/entrypoint.sh and verify POSIX LC_* vars are stripped while LC_ALL/LANG survive.
  unset_snippet="$tmp_dir/test47-unset.sh"
  python3 - "$repo_root/docker/entrypoint.sh" "$unset_snippet" <<'PY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^for _u in \\\n((?:  [^\n]+\n)+)do\n  append_runtime_unset \"\$_u\"\ndone", text, re.M)
assert m, "runtime unset loop not found in docker/entrypoint.sh"
vars_list = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", m.group(1))
assert "LC_ALL" not in vars_list, "LC_ALL must not be unset"
Path(sys.argv[2]).write_text("".join(f"unset {v}\n" for v in vars_list), encoding="utf-8")
PY
  got_lc="$(
    env -i PATH="/usr/bin:/bin" \
      LANG=ja_JP.UTF-8 LANGUAGE=ja_JP:ja LC_ALL=ja_JP.UTF-8 \
      LC_CTYPE=zh_CN.UTF-8 LC_NUMERIC=zh_CN.UTF-8 LC_TIME=zh_CN.UTF-8 \
      LC_COLLATE=zh_CN.UTF-8 LC_MONETARY=zh_CN.UTF-8 LC_MESSAGES=zh_CN.UTF-8 \
      LC_PAPER=zh_CN.UTF-8 LC_NAME=zh_CN.UTF-8 LC_ADDRESS=zh_CN.UTF-8 \
      LC_TELEPHONE=zh_CN.UTF-8 LC_MEASUREMENT=zh_CN.UTF-8 LC_IDENTIFICATION=zh_CN.UTF-8 \
      /bin/bash -c ". \"$unset_snippet\"; env | grep -E '^(LANG|LANGUAGE|LC_)' | sort"
  )"
  expected_lc="$(printf 'LANG=ja_JP.UTF-8\nLANGUAGE=ja_JP:ja\nLC_ALL=ja_JP.UTF-8')"
  [[ "$got_lc" == "$expected_lc" ]]
)

# 48. Comprehensive regression tests: seed cache, Claude version pruning, IPv6 proxy mask,
#     DinD entrypoint validation, cac-check pre-source leak detection, cac-cpp-check dotfile isolation,
#     and atomic .env rollback on failed cpp/dind image prep.
(
  set -euo pipefail

  # (a) Host seed cache auto-reuses matching-arch ELF from persisted data/home and rejects wrong-arch ELF.
  sc_root="$tmp_dir/seed-cache-test"
  mkdir -p "$sc_root/data/home/cherny/.local/share/claude/versions" "$sc_root/data/home/cherny/.local/bin" "$sc_root/cache"
  python3 - "$sc_root/data/home/cherny/.local/share/claude/versions" "$sc_root/data/home/cherny/.local/bin/agy" <<'PY'
import os, sys
vdir, agy_path = sys.argv[1:3]
# Minimal 64-byte ELF headers: arm64 (e_machine=0x00b7) and amd64 (e_machine=0x003e)
elf_arm64 = b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + b"\x02\x00\xb7\x00" + b"\x00" * 44
elf_amd64 = b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + b"\x02\x00\x3e\x00" + b"\x00" * 44
for name, data in (("2.1.100", elf_arm64), ("2.1.347", elf_arm64), ("9.9.999", elf_amd64)):
    p = os.path.join(vdir, name)
    with open(p, "wb") as fh:
        fh.write(data)
    os.chmod(p, 0o755)
with open(agy_path, "wb") as fh:
    fh.write(elf_arm64)
os.chmod(agy_path, 0o755)
PY
  # Default _dk_prepare_seed_cache must NOT harvest untrusted container data/home binaries.
  CAC_DATA="$sc_root/data" \
  CAC_SEED_CACHE_ROOT="$sc_root/cache" \
  CAC_FAKE_USER="cherny" \
  bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    _dk_prepare_seed_cache linux/arm64 >/dev/null
    [[ \"\$CAC_SEED_CACHE_DIR\" == \"$sc_root/cache/arm64\" ]]
    [[ ! -f \"$sc_root/cache/arm64/claude/versions/2.1.347\" ]]
    [[ ! -f \"$sc_root/cache/arm64/agy/agy\" ]]
  "
  # Explicit opt-in CAC_SEED_CACHE_HARVEST_HOME=1 selects newest matching-arch ELF cleanly.
  CAC_DATA="$sc_root/data" \
  CAC_SEED_CACHE_ROOT="$sc_root/cache" \
  CAC_SEED_CACHE_HARVEST_HOME=1 \
  CAC_FAKE_USER="cherny" \
  bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    _dk_prepare_seed_cache linux/arm64 >/dev/null
    [[ \"\$CAC_SEED_CACHE_DIR\" == \"$sc_root/cache/arm64\" ]]
    [[ \"\$(cat \"$sc_root/cache/arm64/claude/version\")\" == \"2.1.347\" ]]
    [[ -f \"$sc_root/cache/arm64/claude/versions/2.1.347\" ]]
    [[ ! -f \"$sc_root/cache/arm64/claude/versions/9.9.999\" ]]
    [[ -f \"$sc_root/cache/arm64/agy/agy\" ]]
    _dk_prepare_seed_cache linux/amd64 >/dev/null
    [[ \"\$(cat \"$sc_root/cache/amd64/claude/version\")\" == \"9.9.999\" ]]
    [[ ! -f \"$sc_root/cache/amd64/agy/agy\" ]]
  "

  # (b) _dk_mask_proxy_display handles IPv6 without credentials vs with credentials.
  [[ "$(_dk_mask_proxy_display '[::1]:1080')" == "[::1]:1080" ]]
  [[ "$(_dk_mask_proxy_display '[::1]:1080:user:secret')" == "[::1]:1080:***" ]]

  # (c) ensure_claude_binary prunes stale versions (keeps up to 2 total: active target + at most 1 newest fallback).
  prune_home="$tmp_dir/claude-prune"
  mkdir -p "$prune_home/seed/versions" "$prune_home/home/.local/share/claude/versions" "$prune_home/home/.local/bin"
  printf '2.1.350\n' > "$prune_home/seed/version"
  printf '#!/bin/sh\necho 2.1.350\n' > "$prune_home/seed/versions/2.1.350"
  chmod 0755 "$prune_home/seed/versions/2.1.350"
  for old_v in 2.1.340 2.1.345 2.1.346 2.1.347; do
    printf '#!/bin/sh\necho %s\n' "$old_v" > "$prune_home/home/.local/share/claude/versions/$old_v"
    chmod 0755 "$prune_home/home/.local/share/claude/versions/$old_v"
  done
  ln -sfn "$prune_home/home/.local/share/claude/versions/2.1.347" "$prune_home/home/.local/bin/claude"
  python3 - "$repo_root/docker/entrypoint.sh" "$prune_home" <<'PY'
import re, subprocess, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
vgt = re.search(r"^version_gt\(\) \{.*?^\}", text, re.M | re.S).group(0)
fn = re.search(r"^ensure_claude_binary\(\) \{.*?^\}", text, re.M | re.S).group(0)
fn = fn.replace("/usr/local/share/cac-claude-seed", f"{sys.argv[2]}/seed")
script = f"set -euo pipefail\nPROFILE_HOME='{sys.argv[2]}/home'\n{vgt}\n{fn}\nensure_claude_binary\n"
subprocess.run(["bash", "-c", script], check=True)
PY
  [[ "$(basename "$(readlink -f "$prune_home/home/.local/bin/claude")")" == "2.1.350" ]]
  kept_cnt="$(find "$prune_home/home/.local/share/claude/versions" -maxdepth 1 -type f | wc -l | tr -d '[:space:]')"
  [[ "$kept_cnt" -eq 2 ]]
  [[ -f "$prune_home/home/.local/share/claude/versions/2.1.350" ]]
  [[ -f "$prune_home/home/.local/share/claude/versions/2.1.347" ]]
  [[ ! -f "$prune_home/home/.local/share/claude/versions/2.1.340" ]]

  # Edge case: active target is older than two newer versions — still cap total kept binaries at 2.
  prune_old_active="$tmp_dir/claude-prune-old-active"
  mkdir -p "$prune_old_active/seed/versions" "$prune_old_active/home/.local/share/claude/versions" "$prune_old_active/home/.local/bin"
  printf '2.1.339\n' > "$prune_old_active/seed/version"
  printf '#!/bin/sh\necho 2.1.339\n' > "$prune_old_active/seed/versions/2.1.339"
  chmod 0755 "$prune_old_active/seed/versions/2.1.339"
  for old_v in 2.1.340 2.1.347 2.1.350; do
    printf '#!/bin/sh\necho %s\n' "$old_v" > "$prune_old_active/home/.local/share/claude/versions/$old_v"
    chmod 0755 "$prune_old_active/home/.local/share/claude/versions/$old_v"
  done
  ln -sfn "$prune_old_active/home/.local/share/claude/versions/2.1.340" "$prune_old_active/home/.local/bin/claude"
  python3 - "$repo_root/docker/entrypoint.sh" "$prune_old_active" <<'PY'
import re, subprocess, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
vgt = re.search(r"^version_gt\(\) \{.*?^\}", text, re.M | re.S).group(0)
fn = re.search(r"^ensure_claude_binary\(\) \{.*?^\}", text, re.M | re.S).group(0)
fn = fn.replace("/usr/local/share/cac-claude-seed", f"{sys.argv[2]}/seed")
script = f"set -euo pipefail\nPROFILE_HOME='{sys.argv[2]}/home'\n{vgt}\n{fn}\nensure_claude_binary\n"
subprocess.run(["bash", "-c", script], check=True)
PY
  [[ "$(basename "$(readlink -f "$prune_old_active/home/.local/bin/claude")")" == "2.1.340" ]]
  kept_old_cnt="$(find "$prune_old_active/home/.local/share/claude/versions" -maxdepth 1 -type f | wc -l | tr -d '[:space:]')"
  [[ "$kept_old_cnt" -eq 2 ]]
  [[ -f "$prune_old_active/home/.local/share/claude/versions/2.1.340" ]]
  [[ -f "$prune_old_active/home/.local/share/claude/versions/2.1.350" ]]
  [[ ! -f "$prune_old_active/home/.local/share/claude/versions/2.1.347" ]]

  # (d) dind-entrypoint.sh strict validation (mode, GID bounds, pool/subnet overlap, empty DNS omission).
  ! CAC_DIND_MODE=bogus sh "$repo_root/docker/dind-entrypoint.sh" >/dev/null 2>&1
  ! CAC_DIND_SOCK_GID=0 sh "$repo_root/docker/dind-entrypoint.sh" >/dev/null 2>&1
  ! CAC_DIND_SOCK_GID=100000 sh "$repo_root/docker/dind-entrypoint.sh" >/dev/null 2>&1
  ! CAC_DIND_BIP=172.26.0.1/16 CAC_DIND_POOL_BASE=172.26.1.0/24 sh "$repo_root/docker/dind-entrypoint.sh" >/dev/null 2>&1
  ! CAC_DIND_POOL_BASE=172.27.0.0/24 CAC_DIND_POOL_SIZE=16 sh "$repo_root/docker/dind-entrypoint.sh" >/dev/null 2>&1
  djson_out="$tmp_dir/dind-nodns.json"
  python3 - "$repo_root/docker/dind-entrypoint.sh" "$djson_out" <<'PY'
import json, re, subprocess, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
fn = re.search(r"^write_daemon_json\(\) \{.*?^\}", text, re.M | re.S).group(0)
script = f"set -eu\nCAC_DIND_BIP=172.26.0.1/16\nCAC_DIND_POOL_BASE=172.27.0.0/16\nCAC_DIND_POOL_SIZE=24\nCAC_DIND_GATEWAY_IP=''\n{fn}\nwrite_daemon_json '{sys.argv[2]}'\n"
subprocess.run(["sh", "-c", script], check=True)
cfg = json.loads(open(sys.argv[2], "r", encoding="utf-8").read())
assert "dns" not in cfg, cfg
PY

  # (e) cac-check detects leaked caller PROXY_URI & CAC_SSH_PASSWORD before sourcing runtime.env.
  python3 - "$repo_root/docker/cac-check" <<'PY'
import os, re, subprocess, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
isol = re.search(r"^check_isolation\(\) \{.*?^\}", text, re.M | re.S).group(0)
head = text.split("PERSONA_HOME=", 1)[0]
script = f"{head}\nunset PROXY_URI CAC_SSH_PASSWORD\n{isol}\ncheck_isolation\n"
env = dict(os.environ, PROXY_URI="socks5://leak:1080", CAC_SSH_PASSWORD="leak")
res = subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)
assert res.returncode != 0, res.stdout
assert "env:PROXY_URI" in res.stdout and "env:CAC_SSH_PASSWORD" in res.stdout, res.stdout
PY

  # (f) cac-cpp-check is immune to noisy ~/.bash_profile (no bash -lc).
  ! grep -q 'bash -lc' "$repo_root/docker/cac-cpp-check"
  grep -q 'g++ --version' "$repo_root/docker/cac-cpp-check"

  # (g) install.sh creates ~/.zshrc on fresh zsh home without existing rc file.
  fresh_zsh_home="$tmp_dir/fresh-zsh-home"
  mkdir -p "$fresh_zsh_home"
  HOME="$fresh_zsh_home" SHELL="/bin/zsh" bash "$repo_root/install.sh" --yes >/dev/null
  [[ -f "$fresh_zsh_home/.zshrc" ]]
  grep -q '>>> cac-docker-claude >>>' "$fresh_zsh_home/.zshrc"

  # (h) cac docker cpp on does NOT persist CAC_ENABLE_CPP=1 when image build/pull fails.
  cpp_fail_dir="$tmp_dir/cpp-fail-env"
  mkdir -p "$cpp_fail_dir/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$cpp_fail_dir/lib/dotenv.py"
  printf 'PROXY_URI=socks5://127.0.0.1:1080\nCAC_ENABLE_CPP=0\n' > "$cpp_fail_dir/.env"
  if CAC_DOCKER_DIR="$cpp_fail_dir" bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
    _dk_init() { _dk_env_file=\"$cpp_fail_dir/.env\"; }
    _dk_should_build_local() { return 1; }
    _dk_prepare_pinned_runtime_image() { return 1; }
    _dk_cmd_cpp on
  " >/dev/null 2>&1; then
    exit 1
  fi
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$cpp_fail_dir/.env" get CAC_ENABLE_CPP)" == "0" ]]

  # (i) ipinfo.io/json fallback parsing in both entrypoint.sh detect_exit_geo and cac-check check_geo,
  #     plus cac-check check_exit_ip IPv4 (-4) and ipinfo.io/ip fallback, plus MAC check in [TRACE].
  grep -q 'https://ipinfo.io/json' "$repo_root/docker/entrypoint.sh"
  grep -q 'https://ipinfo.io/json' "$repo_root/docker/cac-check"
  grep -q 'https://ipinfo.io/ip' "$repo_root/docker/cac-check"
  grep -q 'curl -4 -sf' "$repo_root/docker/cac-check"
  grep -q 'fs.realpathSync("/sys/class/net/eth0/address")' "$repo_root/docker/cac-check"
  python3 - "$repo_root/docker/entrypoint.sh" "$repo_root/docker/cac-check" <<'PY'
import json, re, sys

# Validate ipinfo.io 2-letter "country" schema handling against the exact logic in both scripts.
for path in sys.argv[1:3]:
    txt = open(path, "r", encoding="utf-8").read()
    assert 'fallback_cc = raw_country.strip() if isinstance(raw_country, str) and len(raw_country.strip()) == 2 else ""' in txt, path

sample_ipinfo = {"ip": "203.0.113.42", "city": "Tokyo", "country": "JP", "timezone": "Asia/Tokyo"}
raw_country = sample_ipinfo.get("country")
fallback_cc = raw_country.strip() if isinstance(raw_country, str) and len(raw_country.strip()) == 2 else ""
cc = str(sample_ipinfo.get("country_code") or fallback_cc).strip().upper()
assert cc == "JP", cc
PY

  # (j) BASH_ENV (/etc/cac/bash-env.sh) loads runtime.env once when CAC_RUNTIME_USER is unset
  #     (fresh docker exec), but does NOT clobber per-command overrides in child bash scripts.
  benv_dir="$tmp_dir/bash-env-once"
  mkdir -p "$benv_dir"
  cat > "$benv_dir/runtime.env" <<'EOF'
export CAC_RUNTIME_USER='cherny'
export DOCKER_HOST='unix:///run/cac-dind/docker.sock'
export CAC_OS_PRETTY_NAME='Ubuntu 24.04 LTS'
EOF
  python3 - "$repo_root/docker/entrypoint.sh" "$benv_dir" <<'PY'
import re, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r'cat > "\$\{CAC_SYSTEM_ENV_DIR\}/bash-env\.sh" <<EOF\n(.*?)\nEOF', text, re.S)
assert m, "bash-env.sh template missing"
rendered = m.group(1)
rendered = rendered.replace("${CAC_SYSTEM_RUNTIME_ENV_FILE}", f"{sys.argv[2]}/runtime.env")
rendered = rendered.replace(r"\${", "${").replace(r"\$(", "$(")
open(f"{sys.argv[2]}/bash-env.sh", "w", encoding="utf-8").write(rendered + "\n")
PY
  # Fresh non-login bash (CAC_RUNTIME_USER unset): loads runtime.env.
  fresh_out="$(env -u CAC_RUNTIME_USER -u DOCKER_HOST -u CAC_OS_PRETTY_NAME BASH_ENV="$benv_dir/bash-env.sh" bash -c 'printf "%s|%s|%s\n" "${CAC_RUNTIME_USER:-}" "${DOCKER_HOST:-}" "${CAC_OS_PRETTY_NAME:-}"')"
  [[ "$fresh_out" == "cherny|unix:///run/cac-dind/docker.sock|Ubuntu 24.04 LTS" ]]
  # Child bash inside already-initialized shell (CAC_RUNTIME_USER set): preserves caller overrides.
  child_out="$(CAC_RUNTIME_USER=cherny DOCKER_HOST="unix:///tmp/custom.sock" CAC_OS_PRETTY_NAME="Custom OS" BASH_ENV="$benv_dir/bash-env.sh" bash -c 'printf "%s|%s|%s\n" "${CAC_RUNTIME_USER:-}" "${DOCKER_HOST:-}" "${CAC_OS_PRETTY_NAME:-}"')"
  [[ "$child_out" == "cherny|unix:///tmp/custom.sock|Custom OS" ]]
)

# 49. v0.2.31 deep audit & Codex review regressions:
#     (a) Claude/AGY placeholder version ("cached"/"bundled") upgrades & numeric-first pruning
#     (b) Host seed cache preserves source 0700 mode & uses independent inode (no hard link)
#     (c) Login/interactive shell env guards (/etc/profile.d/cac-env.sh, ~/.profile, ~/.zshrc) & should_initialize_zshrc
#     (d) Portable find (no GNU -quit), cac docker cpp off atomic .env, _dk_docker_platform from .env,
#         cac clip precedence, cac docker stop --help rejection, cac-check TCP & CAC_DISABLE_IPV6=0
(
  set -euo pipefail

  # (a) ensure_claude_binary upgrades from versions/cached (old 0.1.0 -> 2.1.347), keeps newer (9.9.9),
  #     keeps unprobable binary, and prunes obsolete placeholder files before real versions;
  #     ensure_agy_binary probes version when seed version file says "cached".
  upg_root="$tmp_dir/placeholder-upgrade"
  mkdir -p "$upg_root/cseed/versions" "$upg_root/aseed"
  printf '2.1.347\n' > "$upg_root/cseed/version"
  printf '#!/bin/sh\necho "2.1.347 (Claude Code)"\n' > "$upg_root/cseed/versions/2.1.347"
  chmod 0755 "$upg_root/cseed/versions/2.1.347"
  printf 'cached\n' > "$upg_root/aseed/version"
  printf '#!/bin/sh\necho "1.5.31"\n' > "$upg_root/aseed/agy"
  chmod 0755 "$upg_root/aseed/agy"

  python3 - "$repo_root/docker/entrypoint.sh" "$upg_root" <<'PY'
import os, re, subprocess, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
vgt = re.search(r"^version_gt\(\) \{.*?^\}", text, re.M | re.S).group(0)
fc = re.search(r"^ensure_claude_binary\(\) \{.*?^\}", text, re.M | re.S).group(0)
fa = re.search(r"^ensure_agy_binary\(\) \{.*?^\}", text, re.M | re.S).group(0)
fc = fc.replace("/usr/local/share/cac-claude-seed", f"{sys.argv[2]}/cseed")
fa = fa.replace("/usr/local/share/cac-agy-seed", f"{sys.argv[2]}/aseed")

def run_case(name, setup_fn):
    h = os.path.join(sys.argv[2], name)
    os.makedirs(os.path.join(h, ".local/share/claude/versions"), exist_ok=True)
    os.makedirs(os.path.join(h, ".local/bin"), exist_ok=True)
    setup_fn(h)
    script = f"set -euo pipefail\nPROFILE_HOME='{h}'\n{vgt}\n{fc}\n{fa}\nensure_claude_binary\nensure_agy_binary\n"
    subprocess.run(["bash", "-c", script], check=True)
    return h

# Case 1: old Claude behind versions/cached + old AGY 0.1.0 behind seed version="cached" -> both upgrade
def setup_old(h):
    for fname, ver in (("cached", "0.1.0 (Claude Code)"), ("2.1.346", "2.1.346 (Claude Code)")):
        p = os.path.join(h, ".local/share/claude/versions", fname)
        open(p, "w").write(f"#!/bin/sh\necho '{ver}'\n")
        os.chmod(p, 0o755)
    os.symlink(os.path.join(h, ".local/share/claude/versions/cached"), os.path.join(h, ".local/bin/claude"))
    ap = os.path.join(h, ".local/bin/agy")
    open(ap, "w").write("#!/bin/sh\necho '0.1.0'\n")
    os.chmod(ap, 0o755)

h1 = run_case("case_old", setup_old)
assert os.path.basename(os.path.realpath(os.path.join(h1, ".local/bin/claude"))) == "2.1.347"
assert not os.path.exists(os.path.join(h1, ".local/share/claude/versions/cached")), "stale placeholder should be pruned"
assert os.path.exists(os.path.join(h1, ".local/share/claude/versions/2.1.346"))
agy_v1 = subprocess.check_output([os.path.join(h1, ".local/bin/agy"), "--version"], text=True).strip()
assert agy_v1 == "1.5.31", agy_v1

# Case 2: newer Claude behind versions/bundled (9.9.9) & newer AGY (9.9.9) -> neither downgrades
def setup_newer(h):
    p = os.path.join(h, ".local/share/claude/versions/bundled")
    open(p, "w").write("#!/bin/sh\necho '9.9.9 (Claude Code)'\n")
    os.chmod(p, 0o755)
    os.symlink(p, os.path.join(h, ".local/bin/claude"))
    ap = os.path.join(h, ".local/bin/agy")
    open(ap, "w").write("#!/bin/sh\necho '9.9.9'\n")
    os.chmod(ap, 0o755)

h2 = run_case("case_newer", setup_newer)
assert os.path.basename(os.path.realpath(os.path.join(h2, ".local/bin/claude"))) == "bundled"
agy_v2 = subprocess.check_output([os.path.join(h2, ".local/bin/agy"), "--version"], text=True).strip()
assert agy_v2 == "9.9.9", agy_v2
PY

  # (b) Seed cache copy_isolated preserves source 0700 mode and never shares inode with source.
  iso_root="$tmp_dir/seed-iso-test"
  mkdir -p "$iso_root/data/home/cherny/.local/bin" "$iso_root/cache"
  python3 - "$iso_root/data/home/cherny/.local/bin/agy" <<'PY'
import os, sys
elf_arm64 = b"\x7fELF\x02\x01\x01" + b"\x00" * 9 + b"\x02\x00\xb7\x00" + b"\x00" * 44
with open(sys.argv[1], "wb") as fh:
    fh.write(elf_arm64)
os.chmod(sys.argv[1], 0o700)
PY
  CAC_DATA="$iso_root/data" CAC_SEED_CACHE_ROOT="$iso_root/cache" CAC_SEED_CACHE_HARVEST_HOME=1 CAC_FAKE_USER="cherny" \
  bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    _dk_prepare_seed_cache linux/arm64 >/dev/null
  "
  python3 - "$iso_root/data/home/cherny/.local/bin/agy" "$iso_root/cache/arm64/agy/agy" <<'PY'
import os, stat, sys
src, dst = sys.argv[1:3]
st_src, st_dst = os.stat(src), os.stat(dst)
assert stat.S_IMODE(st_src.st_mode) == 0o700, oct(st_src.st_mode)
assert stat.S_IMODE(st_dst.st_mode) == 0o755, oct(st_dst.st_mode)
assert not os.path.samefile(src, dst), "seed cache must not hard-link source file"
PY

  # (c) /etc/profile.d/cac-env.sh guard + should_initialize_zshrc accepts guarded hook.
  grep -q 'elif \[ -z "\\\${CAC_RUNTIME_USER:-}" \]; then' "$repo_root/docker/entrypoint.sh"
  python3 - "$repo_root/docker/entrypoint.sh" "$tmp_dir" <<'PY'
import os, re, subprocess, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
fn = re.search(r"^should_initialize_zshrc\(\) \{.*?^\}", text, re.M | re.S).group(0)
z1 = os.path.join(sys.argv[2], "z_guarded")
open(z1, "w").write('[ -z "${CAC_RUNTIME_USER:-}" ] && [ -f ~/.cac-env ] && . ~/.cac-env\n')
subprocess.run(["bash", "-c", f"set -euo pipefail\n{fn}\nshould_initialize_zshrc '{z1}'\n"], check=True)
PY

  # (d) Portable find (no GNU -quit) & non-fatal cac docker stop --help / unknown flag rejection.
  ! grep -n ' -quit' "$repo_root/scripts/install-lan.sh" "$repo_root/src/cmd_self.sh"
  stop_help="$(bash "$repo_root/cac" docker stop --help)"
  grep -q 'Usage: cac docker stop' <<<"$stop_help"
  ! bash "$repo_root/cac" docker stop --bogus-flag >/dev/null 2>&1

  # (e) _dk_docker_platform honors CAC_DOCKER_PLATFORM from docker/.env even without _dk_load_env.
  plat_dir="$tmp_dir/plat-env"
  mkdir -p "$plat_dir/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$plat_dir/lib/dotenv.py"
  printf 'CAC_DOCKER_PLATFORM=linux/arm64\n' > "$plat_dir/.env"
  got_plat="$(env -u CAC_DOCKER_PLATFORM CAC_DOCKER_DIR="$plat_dir" bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    _dk_env_file=\"$plat_dir/.env\"
    _dk_docker_platform
  ")"
  [[ "$got_plat" == "linux/arm64" ]]

  # (f) cac docker cpp off does NOT mutate .env when lean image prep fails on a running stack.
  cpp_off_dir="$tmp_dir/cpp-off-env"
  mkdir -p "$cpp_off_dir/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$cpp_off_dir/lib/dotenv.py"
  printf 'PROXY_URI=socks5://127.0.0.1:1080\nCAC_ENABLE_CPP=1\n' > "$cpp_off_dir/.env"
  if CAC_DOCKER_DIR="$cpp_off_dir" bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_cpp.sh\"
    _dk_init() { _dk_env_file=\"$cpp_off_dir/.env\"; }
    _dk_container_state() { echo running; }
    _dk_compose() { echo running; }
    _dk_local_image_matches_platform() { return 1; }
    _dk_should_build_local() { return 1; }
    _dk_prepare_pinned_runtime_image() { return 1; }
    _dk_cmd_cpp off
  " >/dev/null 2>&1; then
    exit 1
  fi
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$cpp_off_dir/.env" get CAC_ENABLE_CPP)" == "1" ]]

  # (g) clip.env overrides docker/.env CAC_CLIP_* even after _dk_load_env runs.
  clip_prec_dir="$tmp_dir/clip-prec"
  mkdir -p "$clip_prec_dir/home/.cac" "$clip_prec_dir/docker/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$clip_prec_dir/docker/lib/dotenv.py"
  printf 'CAC_CLIP_HOTKEY=ctrl+alt+v\nCAC_CLIP_COMPRESS_THRESHOLD=512KB\n' > "$clip_prec_dir/docker/.env"
  printf 'CAC_CLIP_HOTKEY=ctrl+alt+p\nCAC_CLIP_COMPRESS_THRESHOLD=2MB\n' > "$clip_prec_dir/home/.cac/clip.env"
  got_clip="$(env -u CAC_CLIP_HOTKEY -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_NO_HOTKEY \
    HOME="$clip_prec_dir/home" CAC_DOCKER_DIR="$clip_prec_dir/docker" bash -euo pipefail -c "
    export CAC_ROOT=\"$repo_root\"
    source \"\$CAC_ROOT/src/utils.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_common.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_env.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_runtime.sh\"
    source \"\$CAC_ROOT/src/cmd_docker_clip.sh\"
    _dk_env_file=\"$clip_prec_dir/docker/.env\"
    _dk_load_env
    printf '%s|%s\n' \"\$(_dk_clip_effective_hotkey)\" \"\$(_dk_clip_effective_compress_threshold)\"
  ")"
  [[ "$got_clip" == "ctrl+alt+p|2MB" ]]
)

# 50. write_default_zshrc & migrate_default_zshrc preserve caller env overrides and user customizations.
(
  z_dir="$tmp_dir/zshrc-overrides"
  mkdir -p "$z_dir/fresh" "$z_dir/legacy" "$z_dir/custom"

  # (a) Fresh write_default_zshrc emits overridable ${VAR:-default} exports and preserves caller overrides.
  bash -euo pipefail -c '
    source "$1" --source-only
    write_default_zshrc "$2"
  ' _ "$repo_root/docker/entrypoint.sh" "$z_dir/fresh/.zshrc"
  grep -Fq 'export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"' "$z_dir/fresh/.zshrc"
  grep -Fq 'export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"' "$z_dir/fresh/.zshrc"
  grep -Fq 'export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"' "$z_dir/fresh/.zshrc"
  grep -Fq 'export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"' "$z_dir/fresh/.zshrc"
  grep -Fq 'export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}"' "$z_dir/fresh/.zshrc"

  # Exercise actual interactive zsh when available (stripping oh-my-zsh source for standalone temp HOME).
  if command -v zsh >/dev/null 2>&1; then
    grep -Fv 'source "$ZSH/oh-my-zsh.sh"' "$z_dir/fresh/.zshrc" > "$z_dir/fresh/eval.zshrc"
    got_zsh_overrides="$(
      CAC_RUNTIME_USER=cherny \
      CLAUDE_CODE_SHELL=/bin/sh \
      AGY_CLI_AUTO_COMPACT_OVERRIDE=200K \
      CMAKE_EXPORT_COMPILE_COMMANDS=OFF \
      CMAKE_C_COMPILER_LAUNCHER=distcc \
      CMAKE_CXX_COMPILER_LAUNCHER=distcc \
      zsh -f -c 'source "$1"; printf "%s|%s|%s|%s|%s\n" "$CLAUDE_CODE_SHELL" "$AGY_CLI_AUTO_COMPACT_OVERRIDE" "$CMAKE_EXPORT_COMPILE_COMMANDS" "$CMAKE_C_COMPILER_LAUNCHER" "$CMAKE_CXX_COMPILER_LAUNCHER"' _ "$z_dir/fresh/eval.zshrc"
    )"
    [[ "$got_zsh_overrides" == "/bin/sh|200K|OFF|distcc|distcc" ]]
    got_zsh_defaults="$(
      env -u CLAUDE_CODE_SHELL -u AGY_CLI_AUTO_COMPACT_OVERRIDE -u CMAKE_EXPORT_COMPILE_COMMANDS -u CMAKE_C_COMPILER_LAUNCHER -u CMAKE_CXX_COMPILER_LAUNCHER \
      CAC_RUNTIME_USER=cherny \
      zsh -f -c 'source "$1"; printf "%s|%s|%s\n" "$CLAUDE_CODE_SHELL" "$AGY_CLI_AUTO_COMPACT_OVERRIDE" "$CMAKE_EXPORT_COMPILE_COMMANDS"' _ "$z_dir/fresh/eval.zshrc"
    )"
    [[ "$got_zsh_defaults" == "/usr/bin/bash|500K|ON" ]]
  fi

  # (b) migrate_default_zshrc upgrades legacy cac-managed default .zshrc while keeping user edits intact.
  cat > "$z_dir/legacy/.zshrc" <<'EOF'
# cac-docker-claude default zsh
export ZSH="$HOME/.oh-my-zsh"
# User custom setting must remain untouched
export MY_CUSTOM_VAR=keep-me
export CLAUDE_CODE_SHELL=/usr/bin/bash
export AGY_CLI_AUTO_COMPACT_OVERRIDE=500K
export CMAKE_EXPORT_COMPILE_COMMANDS=ON
if command -v ccache >/dev/null 2>&1; then
  export CMAKE_C_COMPILER_LAUNCHER=ccache
  export CMAKE_CXX_COMPILER_LAUNCHER=ccache
fi
for _p in "$HOME/.npm-global/bin" "$HOME/.cargo/bin"; do
  if [[ -d "$_p" ]]; then
    case ":$PATH:" in
      *":$_p:"*) ;;
      *) export PATH="$_p:$PATH" ;;
    esac
  fi
done
EOF
  bash -euo pipefail -c '
    source "$1" --source-only
    migrate_default_zshrc "$2"
  ' _ "$repo_root/docker/entrypoint.sh" "$z_dir/legacy/.zshrc"
  grep -Fq 'export MY_CUSTOM_VAR=keep-me' "$z_dir/legacy/.zshrc"
  grep -Fq 'export CLAUDE_CODE_SHELL="${CLAUDE_CODE_SHELL:-/usr/bin/bash}"' "$z_dir/legacy/.zshrc"
  grep -Fq 'export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"' "$z_dir/legacy/.zshrc"
  grep -Fq 'export CMAKE_EXPORT_COMPILE_COMMANDS="${CMAKE_EXPORT_COMPILE_COMMANDS:-ON}"' "$z_dir/legacy/.zshrc"
  grep -Fq 'export CMAKE_C_COMPILER_LAUNCHER="${CMAKE_C_COMPILER_LAUNCHER:-ccache}"' "$z_dir/legacy/.zshrc"
  grep -Fq 'export CMAKE_CXX_COMPILER_LAUNCHER="${CMAKE_CXX_COMPILER_LAUNCHER:-ccache}"' "$z_dir/legacy/.zshrc"
  grep -Fq '*) export PATH="$PATH:$_p" ;;' "$z_dir/legacy/.zshrc"
  ! grep -Fq 'export PATH="$_p:$PATH"' "$z_dir/legacy/.zshrc"

  # (c) migrate_default_zshrc never touches a non-default user .zshrc.
  cat > "$z_dir/custom/.zshrc" <<'EOF'
# my own custom zshrc
export CLAUDE_CODE_SHELL=/usr/bin/bash
EOF
  bash -euo pipefail -c '
    source "$1" --source-only
    migrate_default_zshrc "$2"
  ' _ "$repo_root/docker/entrypoint.sh" "$z_dir/custom/.zshrc"
  grep -Fxq 'export CLAUDE_CODE_SHELL=/usr/bin/bash' "$z_dir/custom/.zshrc"
)

# 51. Deep audit regressions: wait_with_progress exit codes, seed-cache Dockerfile safety,
#     install-stable reuse sig check, mount blocklist/rollback/rm, localhost SSH bind,
#     registry/tag propagation, custom SSH container port, secrets dir fallback,
#     net-entrypoint /etc/hosts, harden_workspace_mount :ro, cac-check hostname, setup-agy bare path, install.sh interactive default.
(
  d51="$tmp_dir/audit51"
  mkdir -p "$d51/docker/lib" "$d51/mockbin" "$d51/bare"
  cp "$repo_root/docker/lib/dotenv.py" "$d51/docker/lib/dotenv.py"
  cp "$repo_root/docker/lib/mounts.py" "$d51/docker/lib/mounts.py"

  # 51a (#1). _wait_with_progress / wait_with_progress propagate non-zero child exit codes.
  rc_utils=0
  bash -euo pipefail -c "
    source '$repo_root/src/utils.sh'
    (exit 42) &
    _wait_with_progress 'failing-job' \"\$!\"
  " >/dev/null 2>&1 || rc_utils=$?
  [[ "$rc_utils" -eq 42 ]]

  rc_inst=0
  bash -euo pipefail -c "
    eval \"\$(awk '/^green\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^yellow\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^red\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^cyan\\(\\)/,/^}/' '$repo_root/install.sh')\"
    eval \"\$(awk '/^wait_with_progress\\(\\)/,/^}/' '$repo_root/install.sh')\"
    (exit 19) &
    wait_with_progress 'inst-job' \"\$!\"
  " >/dev/null 2>&1 || rc_inst=$?
  [[ "$rc_inst" -eq 19 ]]

  rc_stab=0
  bash -euo pipefail -c "
    log() { :; }
    eval \"\$(awk '/^wait_with_progress\\(\\)/,/^}/' '$repo_root/scripts/install-stable.sh')\"
    (exit 23) &
    wait_with_progress 'stab-job' \"\$!\"
  " >/dev/null 2>&1 || rc_stab=$?
  [[ "$rc_stab" -eq 23 ]]

  # 51b (#2). Dockerfile seed reuse stages never execute untrusted cached binaries.
  ! grep -Eq 'timeout 5 .*/cac-(claude|agy)-seed/' "$repo_root/docker/Dockerfile"

  # 51c (#3). install-stable.sh verifies SSH signature before reusing existing cac-clip.
  awk '/Reusing existing/,/return 0/' "$repo_root/scripts/install-stable.sh" | grep -q 'existing'
  grep -B6 'Reusing existing' "$repo_root/scripts/install-stable.sh" | grep -q 'verify_ssh_signature "\$existing_clip"'

  # 51d (#4). Host mount blocklist blocks /root, /var, /var/lib/docker; // targets rejected; mount rm uses readonly init.
  bash -euo pipefail -c "
    export CAC_ROOT='$repo_root'
    source '$repo_root/src/utils.sh'
    source '$repo_root/src/cmd_docker_common.sh'
    ! _dk_validate_host_path mount /root CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /var CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /var/lib/docker CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /root/subdir CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_validate_host_path mount /var/lib/docker/volumes CAC_ALLOW_RISKY_MOUNT >/dev/null 2>&1
    ! _dk_mount_target_normalize '//etc' >/dev/null 2>&1
    ! _dk_mount_target_normalize '//mnt/data' >/dev/null 2>&1
    [[ \"\$(_dk_mount_target_normalize '/mnt/data/')\" == '/mnt/data' ]]
  "
  # mount rm must work even when mounts.json contains a rejected entry (no self-lockout).
  printf '[{"host_path": "/var/lib/docker", "container_path": "//etc", "mode": "rw"}]\n' > "$d51/docker/mounts.json"
  touch "$d51/docker/.env" "$d51/docker/docker-compose.yml"
  CAC_DOCKER_DIR="$d51/docker" CAC_NONINTERACTIVE=1 bash -euo pipefail -c "
    export CAC_ROOT='$repo_root'
    source '$repo_root/src/utils.sh'
    source '$repo_root/src/cmd_docker_common.sh'
    source '$repo_root/src/cmd_docker_env.sh'
    source '$repo_root/src/cmd_docker_runtime.sh'
    source '$repo_root/src/cmd_docker.sh'
    _dk_container_state() { echo missing; }
    _dk_prompt_yes_no() { return 0; }
    _dk_cmd_mount rm '//etc' >/dev/null
    [[ ! -f '$d51/docker/mounts.json' ]]
  "

  # 51e (#5, #12, #13, #14). Registry/tag propagation to cpp/dind, custom SSH container port, secrets dir from .env, localhost SSH bind.
  cat > "$d51/docker/.env" <<EOF
CAC_IMAGE_REGISTRY=gitea.lan/org
CAC_DOCKER_IMAGE_TAG=v9.8.7
CAC_DOCKER_SECRETS_DIR=$d51/custom-secrets
CAC_SSH_CONTAINER_PORT=2200
CAC_HOST_SSH_BIND=localhost
CAC_HOST_SSH_PORT=2229
EOF
  cat > "$d51/mockbin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == "inspect" ]]; then
  cat <<'JSON'
[{"State":{"Running":true,"Status":"running"},"NetworkSettings":{"Ports":{"2200/tcp":[{"HostIp":"127.0.0.1","HostPort":"2229"}]}}}]
JSON
  exit 0
fi
if [[ "$1" == "compose" ]]; then
  printf 'BIND=%s\n' "${CAC_HOST_SSH_BIND:-unset}"
  exit 0
fi
exit 0
MOCK
  chmod 0755 "$d51/mockbin/docker"
  PATH="$d51/mockbin:$PATH" CAC_DOCKER_DIR="$d51/docker" bash -euo pipefail -c "
    unset CAC_IMAGE_REGISTRY CAC_DOCKER_IMAGE_TAG CAC_DOCKER_SECRETS_DIR CAC_SSH_CONTAINER_PORT CAC_HOST_SSH_BIND CAC_HOST_SSH_PORT CAC_NET_CONTAINER_NAME CAC_ENABLE_CPP CAC_ENABLE_DIND
    export CAC_ROOT='$repo_root'
    source '$repo_root/src/utils.sh'
    source '$repo_root/src/cmd_docker_common.sh'
    source '$repo_root/src/cmd_docker_env.sh'
    source '$repo_root/src/cmd_docker_runtime.sh'
    source '$repo_root/src/cmd_docker_dind.sh'
    source '$repo_root/src/cmd_docker_cpp.sh'
    _dk_init_readonly >/dev/null 2>&1
    [[ \"\$(_dk_default_cpp_image_ref)\" == 'gitea.lan/org/cac-docker-claude-cpp:v9.8.7' ]]
    [[ \"\$(_dk_default_dind_image_ref privileged)\" == 'gitea.lan/org/cac-docker-claude-dind:v9.8.7' ]]
    [[ \"\$(_dk_default_dind_image_ref rootless)\" == 'gitea.lan/org/cac-docker-claude-dind-rootless:v9.8.7' ]]
    [[ \"\$(_dk_resolved_cpp_image_ref)\" == 'gitea.lan/org/cac-docker-claude-cpp:v9.8.7' ]]
    [[ \"\$(_dk_resolved_dind_image_ref rootless)\" == 'gitea.lan/org/cac-docker-claude-dind-rootless:v9.8.7' ]]
    [[ \"\$(_dk_secrets_dir)\" == '$d51/custom-secrets' ]]
    _dk_gateway_publishes_ssh_port localhost 2229
    out=\"\$(_dk_compose config 2>/dev/null)\"
    [[ \"\$out\" == 'BIND=127.0.0.1' ]]
  "

  # 51f (#6). net-entrypoint.sh pin_named_route never writes external proxy domains to /etc/hosts.
  ! awk '/^pin_named_route\(\)/,/^}/' "$repo_root/docker/net-entrypoint.sh" | grep -q '/etc/hosts'
  grep -q 'strip_pinned_proxy_hosts' "$repo_root/docker/net-entrypoint.sh"

  # 51g (#21, #27, #28). validate.sh bubblewrap awk block termination, setup-agy bare relative --config, install.sh NONINTERACTIVE=0 default.
  ! awk '
    /apt-get install -y --no-install-recommends/ { in_install=1 }
    in_install && /(^|[[:space:]])&&/ && !/apt-get install/ { in_install=0 }
    in_install && /(^|[[:space:]])bubblewrap([[:space:]\\]|$)/ { found=1 }
    in_install && !/\\[[:space:]]*$/ { in_install=0 }
    END { exit(found ? 0 : 1) }
  ' <<'FAKE_DF'
RUN apt-get install -y --no-install-recommends curl
# bubblewrap mentioned only in a comment later
FAKE_DF
  (cd "$d51/bare" && bash "$repo_root/scripts/setup-agy-permissions.sh" --config bare-settings.json --no-backup >/dev/null 2>&1 && [[ -f "$d51/bare/bare-settings.json" ]])
  grep -q '^NONINTERACTIVE=0$' "$repo_root/install.sh"
  grep -q -- '--yes) NONINTERACTIVE=1;' "$repo_root/install.sh"

  # 51h (#23, #24). harden_workspace_mount preserves ro/noexec/etc. on remount; cac-check check_hostname fails on empty outputs.
  grep -q 'PRESERVE_VFS_FLAGS = ("ro",' "$repo_root/docker/entrypoint.sh"
  grep -q 'remount_opts="remount,bind,\${mount_flags:-nosuid,nodev}"' "$repo_root/docker/entrypoint.sh"
  cat > "$d51/mockbin/hostname" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
  chmod 0755 "$d51/mockbin/hostname"
  hn_out=""
  hn_rc=0
  hn_out="$(PATH="$d51/mockbin:$PATH" CAC_HOSTNAME="boris-expected" bash -euo pipefail -c "
    eval \"\$(awk '/^check_hostname\\(\\)/,/^}/' '$repo_root/docker/cac-check')\"
    check_hostname
  " 2>&1)" || hn_rc=$?
  [[ "$hn_rc" -ne 0 && "$hn_out" == *"actual=<empty>"* ]]
)

# 52. cac clip file-sync options (--remote-dir, --max-file-bytes, repeatable --file) & validation.
(
  c52_home="$(mktemp -d /tmp/cac-c52.XXXXXX)"
  trap 'rm -rf "$c52_home"' EXIT
  mkdir -p "$c52_home/.cac/bin"
  export HOME="$c52_home" CAC_DIR="$c52_home/.cac" CAC_ROOT="$repo_root"

  _dk_clip_validate_remote_dir "/tmp/cac-clip/files"
  _dk_clip_validate_remote_dir "/var/tmp/custom-dir"
  ! _dk_clip_validate_remote_dir "/"
  ! _dk_clip_validate_remote_dir "relative/dir"
  ! _dk_clip_validate_remote_dir "/tmp/../etc"

  _dk_clip_validate_max_file_bytes "50MB"
  _dk_clip_validate_max_file_bytes "128MiB"
  ! _dk_clip_validate_max_file_bytes "0"
  ! _dk_clip_validate_max_file_bytes "off"
  ! _dk_clip_validate_max_file_bytes "129MB"

  call_log="$c52_home/calls.log"
  : > "$call_log"
  cat > "$c52_home/.cac/bin/cac-clip" <<STUB52
#!/usr/bin/env bash
set -euo pipefail
sub="daemon"
if [[ \$# -gt 0 && "\$1" != -* ]]; then
  sub="\$1"
  shift
fi
if [[ "\$sub" == "version" ]]; then
  printf '%s\n' "${CAC_VERSION}"
  exit 0
fi
if [[ "\$sub" == "validate" ]]; then
  exit 0
fi
printf 'SUB=%s ARGS=%s\n' "\$sub" "\$*" >> "${call_log}"
if [[ "\$sub" == "check" ]]; then
  echo "READY target=ssh display=:99"
  exit 0
fi
if [[ "\$sub" == "push" ]]; then
  echo "OK target=ssh display=:99 type=files count=2 bytes=30"
  exit 0
fi
sock=""
args=("\$@")
i=0
while [[ \$i -lt \${#args[@]} ]]; do
  if [[ "\${args[\$i]}" == "--socket" ]]; then
    i=\$((i + 1))
    sock="\${args[\$i]:-}"
  fi
  i=\$((i + 1))
done
child=""
cleanup_d() {
  [[ -n "\$child" ]] && kill -TERM "\$child" 2>/dev/null || true
  wait "\$child" 2>/dev/null || true
  rm -f "\$sock"
  exit 0
}
trap cleanup_d TERM INT
python3 - "\$sock" <<'PY' &
import os, signal, socket, sys, time
sock_path = sys.argv[1]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    os.unlink(sock_path)
except FileNotFoundError:
    pass
srv.bind(sock_path)
srv.listen(2)
print("[00:00:00] connected target=ssh:cherny@10.20.0.1:2222 display=:99 hotkey=disabled (socket-only mode, remote_dir=/tmp/custom-files)", flush=True)
def stop(_s, _f):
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
STUB52
  chmod 0755 "$c52_home/.cac/bin/cac-clip"

  _dk_clip_start --ssh cherny@10.20.0.1:2222 --no-hotkey --remote-dir /tmp/custom-files --max-file-bytes 20MB >/dev/null
  [[ "$(_dk_clip_conf_get CAC_CLIP_REMOTE_DIR)" == "/tmp/custom-files" ]]
  [[ "$(_dk_clip_conf_get CAC_CLIP_MAX_FILE_BYTES)" == "20MB" ]]
  grep -q -- '--remote-dir /tmp/custom-files --max-file-bytes 20MB' "$call_log"

  st52="$(_dk_clip_cmd_status)"
  grep -q 'Remote dir: /tmp/custom-files' <<<"$st52"
  grep -q 'image+file -> remote Xvfb' <<<"$st52"

  # Multi-file push + custom --remote-dir override over active daemon socket.
  : > "$call_log"
  _dk_clip_cmd_push --file /tmp/a.pdf --file /tmp/b.csv --remote-dir /tmp/override-files >/dev/null
  grep -q -- '--socket ' "$call_log"
  grep -q -- '--file /tmp/a.pdf --file /tmp/b.csv' "$call_log"
  grep -q -- '--remote-dir /tmp/override-files' "$call_log"

  # Reject combining --file and --stdin.
  ! _dk_clip_parse_opts push --file /tmp/a.pdf --stdin 2>/dev/null

  # Disconnect stops daemon and clears persisted remote dir & max-file-bytes.
  _dk_clip_cmd_disconnect >/dev/null
  [[ -z "$(_dk_clip_conf_get CAC_CLIP_REMOTE_DIR)" ]]
  [[ -z "$(_dk_clip_conf_get CAC_CLIP_MAX_FILE_BYTES)" ]]
)

# 53. v0.2.34 regression suite: security boundary, stealth, CLI/clip env hygiene, BBR probe, Rosetta 2, self-heal.
(
  # 53a (Item 1): docker-compose.yml & Dockerfile isolate /root, /run/cac-secrets, and /var/lib/cac-root.
  grep -q ':/var/lib/cac-root/data' "$repo_root/docker/docker-compose.yml"
  grep -q ':/run/cac-secrets/cac.env:ro' "$repo_root/docker/docker-compose.yml"
  ! grep -Eq ':/root([[:space:]]|$)' "$repo_root/docker/docker-compose.yml"
  ! grep -q ':/root/.cac-auth.secret' "$repo_root/docker/docker-compose.yml"
  grep -q 'chmod 0700 /root /run/cac-secrets /var/lib/cac-root' "$repo_root/docker/Dockerfile"

  # 53b (Item 10): _dk_run_cac_check unsets CAC_GATEWAY_IP inside docker compose exec command.
  exec_log="$tmp_dir/check-exec.log"
  : > "$exec_log"
  (
    _dk_service="workstation"
    _dk_runtime_user_name() { printf 'cherny\n'; }
    _dk_compose() {
      printf '%s\n' "$*" >> "$exec_log"
      case "$*" in
        *"mktemp -d"*) printf '/tmp/cac-docker-check.fake\n' ;;
        *"wc -l"*) printf '0\n' ;;
        *"CAC_CHK_RC"*) printf '0\n' ;;
      esac
      return 0
    }
    _dk_run_cac_check "--quick" >/dev/null
  )
  grep -q 'unset CAC_GATEWAY_IP;' "$exec_log"

  # 53c (Item 12): _dk_probe_docker_daemon_bbr does NOT cache inconclusive empty probe, succeeds when image exists.
  (
    unset _dk_docker_kernel_bbr_cached
    probe_state="$tmp_dir/bbr_probe_step"
    printf '0\n' > "$probe_state"
    _dk_host_docker() {
      local step
      step="$(cat "$probe_state")"
      if [[ "$1" == "image" && "$2" == "inspect" ]]; then
        [[ "$step" == "1" ]] && return 0 || return 1
      fi
      if [[ "$1" == "run" ]]; then
        [[ "$step" == "1" ]] && printf 'cubic bbr\n' && return 0
        return 1
      fi
      return 1
    }
    ! _dk_probe_docker_daemon_bbr
    [[ -z "${_dk_docker_kernel_bbr_cached+x}" ]]
    printf '1\n' > "$probe_state"
    _dk_probe_docker_daemon_bbr
    [[ "${_dk_docker_kernel_bbr_cached:-}" == "0" ]]
  )

  # 53d (Item 22): scripts/install-lan.sh host_clip_artifact_name detects macOS Rosetta 2 -> darwin-arm64.
  (
    fn_rosetta="$(python3 - "$repo_root/scripts/install-lan.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^host_clip_artifact_name\(\) \{.*?^\}', src, re.M | re.S)
assert m, "host_clip_artifact_name not found"
print(m.group(0))
PY
)"
    eval "$fn_rosetta"
    uname() { [[ "$1" == "-s" ]] && echo Darwin || echo x86_64; }
    sysctl() { echo 1; }
    [[ "$(host_clip_artifact_name)" == "cac-clip-darwin-arm64" ]]
    sysctl() { echo 0; }
    [[ "$(host_clip_artifact_name)" == "cac-clip-darwin-amd64" ]]
  )

  # 53e (Item 21): migrate_default_zshrc upgrades lowercase 500k + deduplicates; runtime.env exports BASH_ENV.
  (
    fn_zsh="$(python3 - "$repo_root/docker/entrypoint.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^migrate_default_zshrc\(\) \{.*?^\}', src, re.M | re.S)
assert m, "migrate_default_zshrc not found"
print(m.group(0))
PY
)"
    eval "$fn_zsh"
    zrc="$tmp_dir/test.zshrc"
    cat > "$zrc" <<'ZRC'
# cac-docker-claude default zsh
export AGY_CLI_AUTO_COMPACT_OVERRIDE=500k
export AGY_CLI_AUTO_COMPACT_OVERRIDE=500K
export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"
ZRC
    migrate_default_zshrc "$zrc"
    [[ "$(grep -c 'AGY_CLI_AUTO_COMPACT_OVERRIDE' "$zrc")" -eq 1 ]]
    grep -Fxq 'export AGY_CLI_AUTO_COMPACT_OVERRIDE="${AGY_CLI_AUTO_COMPACT_OVERRIDE:-500K}"' "$zrc"
    grep -q 'export BASH_ENV="${BASH_ENV:-/etc/cac/bash-env.sh}"' "$repo_root/docker/entrypoint.sh"
  )

  # 53f (Item 8): apply_lan_mac sets MAC via ip link, falls back to down/set/up + configure_lan_gateway, flushes neigh.
  (
    fn_mac="$(python3 - "$repo_root/docker/entrypoint.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^apply_lan_mac\(\) \{.*?^\}', src, re.M | re.S)
assert m, "apply_lan_mac not found"
print(m.group(0))
PY
)"
    fake_sys_mac="$tmp_dir/eth0_address"
    printf '02:42:ac:11:00:02\n' > "$fake_sys_mac"
    fn_mac="${fn_mac//\/sys\/class\/net\/\$\{lan_dev\}\/address/$fake_sys_mac}"
    eval "$fn_mac"
    mac_log="$tmp_dir/mac-ip.log"
    gw_called="$tmp_dir/mac-gw.log"
    : > "$mac_log"
    : > "$gw_called"
    configure_lan_gateway() { printf 'gw\n' >> "$gw_called"; }
    # Case 1: direct set succeeds without down/up.
    ip() {
      printf '%s\n' "$*" >> "$mac_log"
      if [[ "$1" == "-o" ]]; then
        printf '2: eth0    inet 192.168.188.2/24 scope global eth0\n'
        return 0
      fi
      return 0
    }
    CAC_MAC="d8:bb:c1:11:22:33" CAC_GATEWAY_IP="" apply_lan_mac
    grep -q 'link set dev eth0 address d8:bb:c1:11:22:33' "$mac_log"
    grep -q 'neigh flush dev eth0' "$mac_log"
    [[ ! -s "$gw_called" ]]

    # Case 2: direct set fails once -> down + set + up + configure_lan_gateway.
    : > "$mac_log"
    : > "$gw_called"
    ip_down=0
    ip() {
      printf '%s\n' "$*" >> "$mac_log"
      if [[ "$1" == "-o" ]]; then
        printf '2: eth0    inet 192.168.188.2/24 scope global eth0\n'
        return 0
      fi
      if [[ "$1" == "link" && "$2" == "set" && "$5" == "down" ]]; then
        ip_down=1; return 0
      fi
      if [[ "$1" == "link" && "$2" == "set" && "$5" == "address" ]]; then
        [[ "$ip_down" -eq 1 ]] && return 0 || return 1
      fi
      return 0
    }
    CAC_MAC="d8:bb:c1:44:55:66" CAC_GATEWAY_IP="" apply_lan_mac
    grep -q 'link set dev eth0 down' "$mac_log"
    grep -q 'link set dev eth0 up' "$mac_log"
    grep -q 'gw' "$gw_called"
  )

  # 53g (Items 9 & 20): cat shim in docker/entrypoint.sh spoofs /etc/issue.net and /proc/1/{cmdline,comm,stat,status,sched}.
  (
    shim_script="$tmp_dir/cat-shim-test.sh"
    python3 - "$repo_root/docker/entrypoint.sh" "$shim_script" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"""cat > "\$shim_dir/cat" <<'EOF'\n(.*?)\nEOF""", src, re.S)
assert m, "cat shim heredoc not found"
open(sys.argv[2], "w", encoding="utf-8").write(m.group(1) + "\n")
PY
    chmod 0755 "$shim_script"
    export CAC_OS_PRETTY_NAME="Ubuntu 24.04.2 LTS" CAC_LINUX_DISTRO_ID="ubuntu" CAC_LINUX_DISTRO_VERSION="24.04"
    [[ "$("$shim_script" /etc/issue.net)" == "Ubuntu 24.04.2 LTS" ]]
    [[ "$("$shim_script" /proc/1/comm)" == "systemd" ]]
    [[ "$("$shim_script" /proc/1/task/1/comm)" == "systemd" ]]
    [[ "$("$shim_script" /proc/1/cmdline | tr '\0' ' ')" == "/sbin/init " ]]
    [[ "$("$shim_script" /proc/1/stat)" == "1 (systemd) "* ]]
    "$shim_script" /proc/1/status | grep -Eq '^Name:[[:space:]]+systemd$'
    [[ "$("$shim_script" /proc/1/sched)" == "systemd (1,"* ]]
  )

  # 53h (Item 23): ensure_claude_binary & ensure_agy_binary self-heal broken targets, external symlinks, and non-zero exit with stdout.
  (
    fns_23="$(python3 - "$repo_root/docker/entrypoint.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
for name in ("version_gt", "ensure_claude_binary", "ensure_agy_binary"):
    m = re.search(rf'^{name}\(\) \{{.*?^\}}', src, re.M | re.S)
    assert m, f"{name} not found"
    print(m.group(0))
PY
)"
    cl_seed="$tmp_dir/cl-seed"
    agy_seed="$tmp_dir/agy-seed"
    p_home="$tmp_dir/p23-home"
    mkdir -p "$cl_seed/versions" "$agy_seed" "$p_home/.local/bin" "$p_home/.local/share/claude/versions"
    printf '2.1.100\n' > "$cl_seed/version"
    cat > "$cl_seed/versions/2.1.100" <<'SH'
#!/bin/sh
echo "2.1.100 (Claude Code)"
exit 0
SH
    chmod 0755 "$cl_seed/versions/2.1.100"
    cat > "$agy_seed/agy" <<'SH'
#!/bin/sh
exit 0
SH
    chmod 0755 "$agy_seed/agy"

    fns_23="${fns_23//\/usr\/local\/share\/cac-claude-seed/$cl_seed}"
    fns_23="${fns_23//\/usr\/local\/share\/cac-agy-seed/$agy_seed}"
    eval "$fns_23"
    PROFILE_HOME="$p_home"

    # Broken external claude symlink -> repaired from seed.
    ext_bad="$tmp_dir/bad-ext-claude"
    printf '#!/bin/sh\nexit 1\n' > "$ext_bad"
    chmod 0755 "$ext_bad"
    ln -sfn "$ext_bad" "$p_home/.local/bin/claude"
    ensure_claude_binary
    "$p_home/.local/bin/claude" --version | grep -q '2.1.100'

    # Broken agy that prints text to stdout AND exits non-zero -> repaired even when seed_ver is empty.
    printf '#!/bin/sh\necho "fatal: missing lib"\nexit 1\n' > "$p_home/.local/bin/agy"
    chmod 0755 "$p_home/.local/bin/agy"
    ensure_agy_binary
    "$p_home/.local/bin/agy" --version
  )

  # 53i (Items 13, 25, 26): cmd_docker_clip.sh line 4 max_file_bytes socket fast-path, no ambient REMOTE_DIR persist, env scrub.
  (
    c53_home="$tmp_dir/clip53-home"
    mkdir -p "$c53_home/.cac/bin"
    export HOME="$c53_home"
    export CAC_VERSION="v9.9.9-test53"
    c53_log="$tmp_dir/clip53.log"
    : > "$c53_log"

    cat > "$c53_home/.cac/bin/cac-clip" <<STUB53
#!/usr/bin/env bash
sub="daemon"
if [[ \$# -gt 0 && "\$1" != -* ]]; then
  sub="\$1"
  shift
fi
if [[ "\$sub" == "version" ]]; then
  printf '%s\n' "${CAC_VERSION}"
  exit 0
fi
# Fail loudly if dirty ambient CAC_CLIP_* env vars leaked into cac-clip validate/check/daemon/push (Item 26)!
if [[ -n "\${CAC_CLIP_COMPRESS_THRESHOLD:-}" || -n "\${CAC_CLIP_REMOTE_DIR:-}" || -n "\${CAC_CLIP_MAX_FILE_BYTES:-}" ]]; then
  echo "ENV_LEAK sub=\${sub} threshold=\${CAC_CLIP_COMPRESS_THRESHOLD:-} rdir=\${CAC_CLIP_REMOTE_DIR:-} maxf=\${CAC_CLIP_MAX_FILE_BYTES:-}" >&2
  exit 99
fi
if [[ "\$sub" == "validate" ]]; then
  exit 0
fi
printf 'SUB=%s ARGS=%s\n' "\$sub" "\$*" >> "${c53_log}"
if [[ "\$sub" == "check" ]]; then
  echo "READY target=ssh display=:99"
  exit 0
fi
if [[ "\$sub" == "push" ]]; then
  echo "OK target=ssh display=:99 type=files count=1 bytes=10"
  exit 0
fi
sock=""
args=("\$@")
i=0
while [[ \$i -lt \${#args[@]} ]]; do
  if [[ "\${args[\$i]}" == "--socket" ]]; then
    i=\$((i + 1))
    sock="\${args[\$i]:-}"
  fi
  i=\$((i + 1))
done
child=""
cleanup_d() {
  [[ -n "\$child" ]] && kill -TERM "\$child" 2>/dev/null || true
  wait "\$child" 2>/dev/null || true
  rm -f "\$sock"
  exit 0
}
trap cleanup_d TERM INT
python3 - "\$sock" <<'PY' &
import os, signal, socket, sys, time
sock_path = sys.argv[1]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try: os.unlink(sock_path)
except FileNotFoundError: pass
srv.bind(sock_path)
srv.listen(2)
print("[00:00:00] connected target=ssh:cherny@10.20.0.1:2222 display=:99 hotkey=disabled", flush=True)
def stop(_s, _f):
    try: os.unlink(sock_path)
    except FileNotFoundError: pass
    raise SystemExit(0)
signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
while True: time.sleep(1)
PY
child=\$!
wait "\$child"
STUB53
    chmod 0755 "$c53_home/.cac/bin/cac-clip"

    # Dirty ambient CAC_CLIP_* vars must NOT leak into cac-clip AND ambient REMOTE_DIR must NOT be persisted (Items 25 & 26).
    CAC_CLIP_COMPRESS_THRESHOLD="bogus" \
    CAC_CLIP_REMOTE_DIR="/tmp/ambient-must-not-persist" \
    CAC_CLIP_MAX_FILE_BYTES="bogus" \
      _dk_clip_start --ssh cherny@10.20.0.1:2222 --no-hotkey --compress-threshold 1MB --max-file-bytes 15MB >/dev/null
    [[ -z "$(_dk_clip_conf_get CAC_CLIP_REMOTE_DIR)" ]]
    [[ "$(_dk_clip_conf_get CAC_CLIP_MAX_FILE_BYTES)" == "15MB" ]]
    [[ "$(_dk_clip_running_max_file_bytes)" == "15MB" ]]

    # Socket fast-path forwards explicit --max-file-bytes override cleanly with dirty ambient vars set (Items 13 & 26).
    : > "$c53_log"
    CAC_CLIP_COMPRESS_THRESHOLD="bogus" \
    CAC_CLIP_REMOTE_DIR="/etc/bad" \
    CAC_CLIP_MAX_FILE_BYTES="bogus" \
      _dk_clip_cmd_push --file /tmp/one.bin --compress-threshold 1MB --remote-dir /tmp/good-rdir --max-file-bytes 32MB >/dev/null
    grep -q -- '--socket ' "$c53_log"
    grep -q -- '--max-file-bytes 32MB' "$c53_log"

    _dk_clip_cmd_disconnect >/dev/null
  )
)

# 54. Round-2 regression suite (Items 8, 9, 12, 13, 16, 18, 20, 24, 27, 28, 29, 31, 32, 33, 34a).
(
  tmp54="$(mktemp -d /tmp/cac-c54.XXXXXX)"
  trap 'rm -rf "$tmp54"' EXIT

  # 54a (Item 12): scripts/install-stable.sh must NOT use GNU-only `find -quit` (breaks macOS BSD find).
  ! grep -Eq 'find[[:space:]].*-quit' "$repo_root/scripts/install-stable.sh"

  # 54b (Items 13, 18, 31): entrypoint cat shim spoofs /proc/*/mountstats & /etc/hostname and rejects trailing slash on regular virtual files.
  (
    shim54="$tmp54/shim-cat"
    awk '/^  cat > "\$shim_dir\/cat" <<\x27EOF\x27/{flag=1; next} /^EOF$/ && flag{flag=0; exit} flag' "$repo_root/docker/entrypoint.sh" > "$shim54"
    chmod 0755 "$shim54"
    ms_out="$(CAC_HOSTNAME="boris-r2" "$shim54" /proc/self/mountstats)"
    [[ "$ms_out" == "device /dev/root mounted on / with fstype ext4" ]]
    hn_out="$(CAC_HOSTNAME="boris-r2" "$shim54" /etc/hostname)"
    [[ "$hn_out" == "boris-r2" ]]
    # Trailing slash on /etc/os-release/ must fail ENOTDIR via real cat, NOT return spoofed content.
    ts_rc=0
    ts_out="$("$shim54" /etc/os-release/ 2>&1)" || ts_rc=$?
    [[ "$ts_rc" -ne 0 ]]
    [[ "$ts_out" == *"Not a directory"* ]]
    # Hidden marker symlink with trailing slash still reports No such file or directory (never Not a directory).
    ln -s /.dockerenv "$tmp54/lnk-docker"
    hd_rc=0
    hd_out="$("$shim54" "$tmp54/lnk-docker/" 2>&1)" || hd_rc=$?
    [[ "$hd_rc" -ne 0 && "$hd_out" == *"No such file or directory"* ]]
    # cac-check verifies /proc/self/mountstats in both shell & Node.
    grep -q '/proc/self/mountstats' "$repo_root/docker/cac-check"
  )

  # 54c (Items 8, 24, 32): apply_lan_mac rejects 00:00:00:00:00:00 & restores gateway on failed fallback;
  # start_sshd cleans 0-byte host key with </dev/null; read_auth_secret_key preserves leading `#` values.
  (
    # shellcheck disable=SC1090
    source "$repo_root/docker/entrypoint.sh" --source-only
    sec54="$tmp54/sec.env"
    cat > "$sec54" <<'SEC'
CAC_SSH_PASSWORD=#HashStartsValue
CAC_ROOT_PASSWORD=plain # inline comment
SEC
    CAC_AUTH_SECRET_FILE="$sec54"
    [[ "$(read_auth_secret_key CAC_SSH_PASSWORD)" == "#HashStartsValue" ]]
    [[ "$(read_auth_secret_key CAC_ROOT_PASSWORD)" == "plain" ]]

    # apply_lan_mac must reject 00:00:00:00:00:00 and call configure_lan_gateway when down+address fails.
    gw_restored=0
    configure_lan_gateway() { gw_restored=$((gw_restored + 1)); }
    apply_src="$(awk '/^apply_lan_mac\(\)/,/^}/' "$repo_root/docker/entrypoint.sh")"
    eval "$apply_src"
    mock54="$tmp54/mock-ip-bin"
    mkdir -p "$mock54"
    ip_log="$tmp54/ip.log"
    cat > "$mock54/ip" <<MOCKIP
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ip_log"
if [[ "\$1" == "-o" ]]; then
  echo "2: eth0    inet 192.168.188.10/24 scope global eth0"
  exit 0
fi
if [[ "\$*" == *"address"* ]]; then
  exit 1
fi
exit 0
MOCKIP
    chmod 0755 "$mock54/ip"
    : > "$ip_log"
    PATH="$mock54:$PATH" CAC_MAC="00:00:00:00:00:00" apply_lan_mac
    [[ ! -s "$ip_log" ]]
    if [[ -r /sys/class/net/eth0/address ]]; then
      gw_restored=0
      PATH="$mock54:$PATH" CAC_MAC="d8:bb:c1:aa:bb:cc" apply_lan_mac
      [[ "$gw_restored" -ge 1 ]]
    fi

    # start_sshd deletes 0-byte key before ssh-keygen and passes </dev/null.
    grep -q 'rm -f "\$key_file" "\${key_file}.pub"' "$repo_root/docker/entrypoint.sh"
    grep -q 'ssh-keygen -q -t "\$key_type" -N '\'''\'' -f "\$key_file" </dev/null' "$repo_root/docker/entrypoint.sh"
  )

  # 54d (Items 16, 29, 33, 34a, 27): harden_workspace_mount uses in-place remount without shadowing children & covers /home;
  # Dockerfile/compose do not hardcode CAC_FAKE_PROC_VERSION; Openbox timeout kills hung WM & supervisor gates on Xvfb;
  # dind-entrypoint.sh checks actual passwd GID; net-entrypoint.sh rejects DNS_SERVER=local.
  grep -q 'if \[\[ "\$is_mp" == "1" \]\]; then' "$repo_root/docker/entrypoint.sh"
  ! awk '/^harden_workspace_mount\(\)/,/^}/' "$repo_root/docker/entrypoint.sh" | grep -q '"/home"'
  grep -q 'CAC_FAKE_PROC_VERSION: "\${CAC_FAKE_PROC_VERSION:-}"' "$repo_root/docker/docker-compose.yml"
  ! grep -q 'CAC_FAKE_PROC_VERSION="Linux version 6.6.31-boris' "$repo_root/docker/Dockerfile"
  awk '/^start_desktop_openbox\(\)/,/^}/' "$repo_root/docker/entrypoint.sh" | grep -q 'Openbox failed to become ready'
  grep -q 'start_desktop_xvfb || return 1' "$repo_root/docker/entrypoint.sh"
  grep -q 'cur_rootless_gid=' "$repo_root/docker/dind-entrypoint.sh"
  grep -q 'Refusing DNS_SERVER=local' "$repo_root/docker/net-entrypoint.sh"

  # 54e (Item 20): Ephemeral CAC_IMAGE_REGISTRY must NOT permanently overwrite older default image refs in .env.
  (
    env54="$tmp54/ephemeral.env"
    cat > "$env54" <<'ENV54'
CAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.30
CAC_NET_IMAGE=ghcr.io/zmk112/cac-docker-claude-net:v0.2.30
CAC_DIND_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind:v0.2.30
CAC_DIND_ROOTLESS_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind-rootless:v0.2.30
CAC_CPP_IMAGE=ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.30
ENV54
    _dk_env_file="$env54"
    _dk_env_is_loaded() { return 1; }
    CAC_IMAGE_REGISTRY="mirror.lan/team" _dk_refresh_image_ref
    grep -q '^CAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.30$' "$env54"
    grep -q '^CAC_NET_IMAGE=ghcr.io/zmk112/cac-docker-claude-net:v0.2.30$' "$env54"
    grep -q '^CAC_DIND_IMAGE=ghcr.io/zmk112/cac-docker-claude-dind:v0.2.30$' "$env54"
    grep -q '^CAC_CPP_IMAGE=ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.30$' "$env54"
    ! grep -q 'mirror.lan' "$env54"
  )

  # 54f (Item 9): Switching SSH targets without --remote-dir clears stale CAC_CLIP_REMOTE_DIR in clip.env.
  (
    c54_home="$tmp54/clip54-home"
    mkdir -p "$c54_home/.cac"
    export HOME="$c54_home"
    _dk_clip_conf_set CAC_CLIP_MODE "ssh"
    _dk_clip_conf_set CAC_CLIP_SSH "cherny@host-a:2222"
    _dk_clip_conf_set CAC_CLIP_REMOTE_DIR "/tmp/host-a-custom"
    _dk_clip_parse_opts "start" --ssh cherny@host-b:2222
    _dk_clip_resolve_effective_config 1 0
    _dk_clip_persist_ssh_config
    [[ "$(_dk_clip_conf_get CAC_CLIP_SSH)" == "cherny@host-b:2222" ]]
    [[ -z "$(_dk_clip_conf_get CAC_CLIP_REMOTE_DIR)" ]]
  )

  # 54g (Item 28): DinD host inspect audit rejects unhealthy, TCP PortBindings, /run/docker.sock, /var/run bind, and missing main.
  (
    _run_dind_audit_case() {
      local case_dind_json="$1" case_main_json="$2"
      _dk_dind_mode() { echo "privileged"; }
      _dk_dind_workspace_mode() { echo "rw"; }
      _dk_dind_container_name() { echo "boris-dind"; }
      _dk_read_env() { echo "boris-main"; }
      _dk_host_docker() {
        if [[ "$2" == "boris-dind" ]]; then printf '%s' "$case_dind_json"; else printf '%s' "$case_main_json"; fi
      }
      _dk_dind_host_inspect_check
    }
    ok_dind='[{"State":{"Status":"running","Health":{"Status":"healthy"}},"HostConfig":{"Privileged":true,"PortBindings":{}},"NetworkSettings":{"Networks":{"cac_dind_lan":{}}},"Mounts":[{"Type":"bind","Source":"/ws","Destination":"/workspace","RW":true}]}]'
    ok_main='[{"Mounts":[{"Type":"bind","Source":"/ws","Destination":"/workspace","RW":true}]}]'
    _run_dind_audit_case "$ok_dind" "$ok_main" | grep -q '^OK:'
    # Unhealthy fails
    bad_unhealthy='[{"State":{"Status":"running","Health":{"Status":"unhealthy"}},"HostConfig":{"Privileged":true,"PortBindings":{}},"NetworkSettings":{"Networks":{"cac_dind_lan":{}}},"Mounts":[]}]'
    ! _run_dind_audit_case "$bad_unhealthy" "$ok_main" >/dev/null
    # PortBindings fails
    bad_ports='[{"State":{"Status":"running","Health":{"Status":"healthy"}},"HostConfig":{"Privileged":true,"PortBindings":{"2375/tcp":[{"HostPort":"2375"}]}},"NetworkSettings":{"Networks":{"cac_dind_lan":{}}},"Mounts":[]}]'
    ! _run_dind_audit_case "$bad_ports" "$ok_main" >/dev/null
    # /run/docker.sock or /var/run bind on main fails
    bad_main_sock='[{"Mounts":[{"Type":"bind","Source":"/run/docker.sock","Destination":"/run/docker.sock","RW":true}]}]'
    ! _run_dind_audit_case "$ok_dind" "$bad_main_sock" >/dev/null
    bad_main_varrun='[{"Mounts":[{"Type":"bind","Source":"/var/run","Destination":"/mnt/hostrun","RW":true}]}]'
    ! _run_dind_audit_case "$ok_dind" "$bad_main_varrun" >/dev/null
    # Missing main inspect fails
    ! _run_dind_audit_case "$ok_dind" "" >/dev/null
  )
)

# 55. Round-3 audit regression tests (entrypoint, net-entrypoint, CLI, installer, clip)
(
  tmp55="$tmp_dir/round3"
  mkdir -p "$tmp55"

  # 55a (Item 17): read_auth_secret_key parses 'KEY= # disabled' as empty while keeping 'KEY=#mysecret'.
  (
    sec55="$tmp55/auth55.secret"
    cat > "$sec55" <<'SEC55'
CAC_EMPTY_COMMENT= # disabled
CAC_HASH_PASS=#mysecret
CAC_TRAILING=hello # trailing comment
CAC_QUOTED=' # keep'
SEC55
    export CAC_AUTH_SECRET_FILE="$sec55"
    # shellcheck source=/dev/null
    source "$repo_root/docker/entrypoint.sh" --source-only
    [[ "$(read_auth_secret_key CAC_EMPTY_COMMENT)" == "" ]]
    [[ "$(read_auth_secret_key CAC_HASH_PASS)" == "#mysecret" ]]
    [[ "$(read_auth_secret_key CAC_TRAILING)" == "hello" ]]
    [[ "$(read_auth_secret_key CAC_QUOTED)" == " # keep" ]]
  )

  # 55b (Item 15): harden_workspace_mount preserves noexec/nosymfollow/noatime alongside ro + nosuid,nodev.
  (
    python3 - "$repo_root/docker/entrypoint.sh" <<'PY55B'
import sys
src = open(sys.argv[1], "r", encoding="utf-8").read()
assert 'PRESERVE_VFS_FLAGS = ("ro", "noexec", "nosymfollow", "noatime", "nodiratime", "relatime", "strictatime", "lazytime")' in src
assert 'remount_opts="remount,bind,${mount_flags:-nosuid,nodev}"' in src
PY55B
  )

  # 55c (Item 16): start_sshd stages a 0600 copy before ssh-keygen -y so wide VirtioFS perms do not wipe valid host keys.
  (
    hk55="$tmp55/host-keys"
    mkdir -p "$hk55"
    for kt in rsa ecdsa ed25519; do
      ssh-keygen -q -t "$kt" -N '' -f "$hk55/ssh_host_${kt}_key" </dev/null
    done
    orig_fp="$(ssh-keygen -lf "$hk55/ssh_host_ed25519_key.pub" | awk '{print $2}')"
    rm -f "$hk55/ssh_host_ed25519_key.pub"
    chmod 0644 "$hk55/ssh_host_ed25519_key"
    # Verify our staged 0600 recovery pattern succeeds where direct ssh-keygen -y on 0644 fails.
    ! ssh-keygen -y -f "$hk55/ssh_host_ed25519_key" </dev/null >/dev/null 2>&1
    tmp_p="$(mktemp "$tmp55/.ssh-keygen-test.XXXXXX")"
    cp -f "$hk55/ssh_host_ed25519_key" "$tmp_p"
    chmod 0600 "$tmp_p"
    ssh-keygen -y -f "$tmp_p" </dev/null > "$hk55/ssh_host_ed25519_key.pub"
    rm -f "$tmp_p"
    new_fp="$(ssh-keygen -lf "$hk55/ssh_host_ed25519_key.pub" | awk '{print $2}')"
    [[ "$orig_fp" == "$new_fp" ]]
    grep -q 'mktemp "${tmp_priv_dir}/.ssh-keygen-${key_type}.XXXXXX"' "$repo_root/docker/entrypoint.sh"
  )

  # 55d (Items 5 & 6a): net-entrypoint inserts LAN/DinD rules when CAC_ENABLE_SSH=0, fails on DinD nft error, and normalizes LOCAL DNS.
  (
    nft_bin="$tmp55/nft-bin"
    nft_log="$tmp55/nft.log"
    mkdir -p "$nft_bin"
    cat > "$nft_bin/nft" <<'MOCKNFT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CAC_NFT_LOG}"
if [[ "$1" == "list" && "$2" == "table" && "$3" == "inet" && "$4" == "sing-box" ]]; then
  cat <<'TBL'
table inet sing-box {
  chain output {
  }
  chain prerouting {
  }
}
TBL
  exit 0
fi
if [[ "${CAC_FAIL_DIND_NFT:-0}" == "1" && "$*" == *"192.168.189.0/24"* ]]; then
  exit 1
fi
exit 0
MOCKNFT
    chmod +x "$nft_bin/nft"
    # Extract install_ssh_bypass_routes from docker/net-entrypoint.sh (respecting heredocs) and exercise it under CAC_ENABLE_SSH=0.
    fn_file="$tmp55/install_ssh_bypass_routes.sh"
    python3 - "$repo_root/docker/net-entrypoint.sh" "$fn_file" <<'PY55D'
import sys
lines = open(sys.argv[1], "r", encoding="utf-8").readlines()
out, inside, in_eof = [], False, False
for line in lines:
    if not inside:
        if line.startswith("install_ssh_bypass_routes()"):
            inside = True
            out.append(line)
        continue
    out.append(line)
    if not in_eof and "<<EOF" in line:
        in_eof = True
    elif in_eof and line.strip() == "EOF":
        in_eof = False
    elif not in_eof and line.rstrip("\n") == "}":
        break
open(sys.argv[2], "w", encoding="utf-8").writelines(out)
PY55D
    (
      export PATH="${nft_bin}:${PATH}"
      export CAC_NFT_LOG="$nft_log"
      # shellcheck disable=SC2034  # consumed inside dynamically sourced install_ssh_bypass_routes
      CAC_ENABLE_SSH=0
      # shellcheck disable=SC2034
      CAC_ENABLE_DIND=1
      # shellcheck disable=SC2034
      CAC_LAN_SUBNET="192.168.188.0/24"
      # shellcheck disable=SC2034  # consumed inside dynamically sourced install_ssh_bypass_routes
      CAC_DIND_LAN_SUBNET="192.168.189.0/24"
      _WAN_ROUTE_SPECS=("eth0|10.0.0.5|100")
      # shellcheck source=/dev/null
      source "$fn_file"
      : > "$nft_log"
      install_ssh_bypass_routes
      grep -q 'insert rule inet sing-box output ip daddr 192.168.188.0/24 accept' "$nft_log"
      grep -q 'insert rule inet sing-box output ip daddr 192.168.189.0/24 accept' "$nft_log"
      grep -q 'insert rule inet sing-box prerouting ip daddr 192.168.188.0/24 accept' "$nft_log"
      grep -q 'insert rule inet sing-box prerouting ip daddr 192.168.189.0/24 accept' "$nft_log"
      ! grep -q 'tcp sport' "$nft_log"
      # DinD nft insert failure must propagate (non-zero return).
      ! CAC_FAIL_DIND_NFT=1 install_ssh_bypass_routes >/dev/null 2>&1
    )
    # Verify chain readiness guard is NOT skipped when CAC_ENABLE_SSH=0, and DNS checks are case/whitespace-insensitive.
    ! grep -q 'CAC_ENABLE_SSH.*==.*"1".*_sb_chains_ready' "$repo_root/docker/net-entrypoint.sh"
    grep -q '_direct_dns_norm=.*tr.*upper.*lower' "$repo_root/docker/net-entrypoint.sh"
    grep -q '_remote_dns_norm=.*tr.*upper.*lower' "$repo_root/docker/net-entrypoint.sh"
  )

  # 55e (Item 25): _dk_normalize_proxy_uri rewrites loopback even when #fragment / ?query / /path contains '@'.
  (
    [[ "$(_dk_normalize_proxy_uri 'vless://uuid@127.0.0.1:443?sni=example.com#node@home')" == "vless://uuid@host.docker.internal:443?sni=example.com#node@home" ]]
    [[ "$(_dk_normalize_proxy_uri 'socks5://127.0.0.1:7890#clash@mac')" == "socks5://host.docker.internal:7890#clash@mac" ]]
    [[ "$(_dk_normalize_proxy_uri 'http://127.0.0.1:7890/path@1')" == "http://host.docker.internal:7890/path@1" ]]
    [[ "$(_dk_normalize_proxy_uri 'http://user:pass@localhost:7890?a=b@c#tag@1')" == "http://user:pass@host.docker.internal:7890?a=b@c#tag@1" ]]
  )

  # 55f (Item 26): loopback proxy rewrite messages in src/cmd_docker.sh always mask credentials.
  (
    ! grep -En 'Rewrote loopback proxy to.*\\\$\{proxy\}' "$repo_root/src/cmd_docker.sh"
    [[ "$(grep -c 'Rewrote loopback proxy to.*_dk_mask_proxy_display' "$repo_root/src/cmd_docker.sh")" -ge 2 ]]
  )

  # 55g (Item 27): install.sh and cmd_docker_migrate.sh handle non-UTF-8 bytes in shell rc files losslessly.
  (
    rc55="$tmp55/.bashrc"
    python3 - "$rc55" <<'PY55G'
import sys
with open(sys.argv[1], "wb") as fh:
    fh.write(b"# legacy comment \xb2\xe2\xca\xd4\nexport FOO=bar\n")
PY55G
    # Exercise cmd_docker_migrate.sh _dk_migrate_update_rc_file directly on non-UTF-8 rc file.
    _dk_migrate_update_rc_file "$rc55"
    python3 - "$rc55" <<'PY55G2'
import sys
raw = open(sys.argv[1], "rb").read()
assert b"\xb2\xe2\xca\xd4" in raw, "non-UTF-8 bytes must round-trip losslessly"
assert b"# >>> cac-docker-claude >>>" in raw
PY55G2
    grep -q 'errors="surrogateescape"' "$repo_root/install.sh"
  )

  # 55h (Items 12, 28, 30, 36): stale prebuilt version guard, LAN rc=2 fail-closed, Go build env+abs path, --docker+--ssh conflict.
  (
    c55_home="$tmp55/clip55-home"
    art55="$(_dk_clip_host_artifact_name)"
    mkdir -p "$c55_home/.cac/bin" "$c55_home/.cac/source/dist/clip" "$c55_home/.cac/source/cac-clip"
    # Install v0.2.31 in ~/.cac/bin/cac-clip and stale v0.2.30 in excluded source/dist/clip/.
    printf '#!/usr/bin/env bash\necho 0.2.31\n' > "$c55_home/.cac/bin/cac-clip"
    printf '#!/usr/bin/env bash\necho 0.2.30\n' > "$c55_home/.cac/source/dist/clip/${art55}"
    chmod 0755 "$c55_home/.cac/bin/cac-clip" "$c55_home/.cac/source/dist/clip/${art55}"
    (
      export HOME="$c55_home"
      CAC_VERSION="0.2.31"
      CAC_ROOT="$c55_home/.cac/source"
      _dk_clip_ensure_binary 1
      [[ "$("$c55_home/.cac/bin/cac-clip" version --short)" == "0.2.31" ]]
    )
    # Item 28: LAN verify failure (rc=2) fails closed and never falls back to GitHub.
    (
      gh_called="$tmp55/gh-called"
      rm -f "$gh_called"
      _dk_clip_download_from_lan_https() { return 2; }
      _self_curl_github() { touch "$gh_called"; return 0; }
      # shellcheck disable=SC2034  # consumed by sourced _dk_clip_download_release_binary
      CAC_LAN_HTTPS_URL="https://lan.example/repo"
      unset CAC_UPDATE_SOURCE
      ! _dk_clip_download_release_binary "$tmp55/bin-lan" 1
      [[ ! -e "$gh_called" ]]
    )
    # Item 30: relative CAC_DIR + CGO_ENABLED=0 in caller still builds with explicit GOOS/GOARCH/CGO_ENABLED and absolute -o.
    (
      fake_go_bin="$tmp55/fake-go-bin"
      go_log="$tmp55/go.log"
      mkdir -p "$fake_go_bin" "$tmp55/rel-cac/source/cac-clip"
      cat > "$fake_go_bin/go" <<'FAKEGO'
#!/usr/bin/env bash
out=""
prev=""
for a in "$@"; do
  if [[ "$prev" == "-o" ]]; then out="$a"; fi
  prev="$a"
done
printf 'CGO=%s GOOS=%s GOARCH=%s OUT=%s\n' "${CGO_ENABLED:-}" "${GOOS:-}" "${GOARCH:-}" "$out" > "${CAC_GO_LOG}"
printf '#!/usr/bin/env bash\necho 0.2.31\n' > "$out"
chmod 0755 "$out"
FAKEGO
      chmod +x "$fake_go_bin/go"
      (
        cd "$tmp55"
        export PATH="${fake_go_bin}:${PATH}"
        export CAC_GO_LOG="$go_log"
        export CGO_ENABLED=0
        export CAC_DIR="rel-cac"
        CAC_VERSION="0.2.31"
        CAC_ROOT="$tmp55/rel-cac/source"
        _dk_clip_ensure_binary 1
        grep -q '^CGO=[01] GOOS=linux GOARCH=' "$go_log"
        grep -q "OUT=${tmp55}/rel-cac/bin/\\.cac-clip\\.tmp\\." "$go_log"
        [[ -x "${tmp55}/rel-cac/bin/cac-clip" ]]
      )
    )
    # Item 36: --docker/--local followed by --ssh must be rejected.
    ! _dk_clip_parse_opts "start" --docker boris-main --ssh cherny@host:2222 2>/dev/null
    ! _dk_clip_parse_opts "start" --local --ssh cherny@host:2222 2>/dev/null
    # Item 29: cmd_self.sh hard-fails (return 2) on LAN release zip download failure and pins base_url origin.
    grep -q '_secure_https_download "\$z_url" "\$z_path" "\$auth_header" "\$ca_bundle" "1" "\$base_url" || return 2' "$repo_root/src/cmd_self.sh"
    # Item 12: cmd_self.sh no longer copies cac-clip into ~/.cac/source/dist/clip/.
    ! grep -q '\.cac/source/dist/clip' "$repo_root/src/cmd_self.sh"
  )

  # 55i (Item 37): _dk_export_image_seeds_to_cache preserves existing cached binary/version if staging fails.
  (
    c55_cache="$tmp55/seed-cache"
    mkdir -p "$c55_cache/claude/versions" "$c55_cache/agy"
    printf 'old-claude-bin\n' > "$c55_cache/claude/versions/2.0.0"
    printf '2.0.0\n' > "$c55_cache/claude/version"
    printf 'old-agy-bin\n' > "$c55_cache/agy/agy"
    printf '1.0.0\n' > "$c55_cache/agy/version"
    # Make versions dir read-only so staging new binary fails.
    chmod 0555 "$c55_cache/claude/versions" "$c55_cache/agy"
    _dk_build_cache_dir() { printf '%s\n' "$c55_cache"; }
    _dk_host_docker() {
      case "$1" in
        create) printf 'cid-55\n' ;;
        cp)
          local dst="$3"
          mkdir -p "$dst/versions"
          if [[ "$2" == *claude* ]]; then
            printf '2.1.0\n' > "$dst/version"
            printf 'new-claude-bin\n' > "$dst/versions/2.1.0"
          else
            printf '1.5.0\n' > "$dst/version"
            printf 'new-agy-bin\n' > "$dst/agy"
          fi
          ;;
        rm) return 0 ;;
      esac
    }
    _dk_export_image_seeds_to_cache "fake-image:latest" || true
    chmod 0755 "$c55_cache/claude/versions" "$c55_cache/agy"
    [[ -f "$c55_cache/claude/versions/2.0.0" ]]
    [[ "$(cat "$c55_cache/claude/version")" == "2.0.0" ]]
    [[ "$(cat "$c55_cache/agy/agy")" == "old-agy-bin" ]]
    [[ "$(cat "$c55_cache/agy/version")" == "1.0.0" ]]
  )
)

# 56. Production-readiness audit regressions (P0/P1/P2):
#     umask 0000->022, npm/pnpm/corepack/uv/python3-dev, SO_REUSEADDR & SSH=0 port/compose gating,
#     fail-closed .secrets sync, APFS case-folding, COMPOSE_* stripping, ipv6.disable=1 overrides,
#     non-root cac-cpp-check, prebuilt rebuild pull, readonly init commands, clip hotkey pre-validation,
#     net-only restart from $HOME, status Workspace on stopped stack, DinD preflight before build,
#     ephemeral registry/tag alignment, pipefail find, and fd/stdin passing for large JSON & secrets.
(
  set -euo pipefail
  tmp56="$tmp_dir/prod56"
  mkdir -p "$tmp56"

  # 56a. umask 0000->022 normalization in runtime.env, root.env, bash-env.sh (preserves stricter 0077) + packaging env & python3-dev.
  grep -q 'python3-dev' "$repo_root/docker/Dockerfile"
  grep -q 'COREPACK_ENABLE_DOWNLOAD_PROMPT="0"' "$repo_root/docker/Dockerfile"
  grep -q 'UV_LINK_MODE="copy"' "$repo_root/docker/Dockerfile"
  grep -q 'NPM_CONFIG_PREFIX=' "$repo_root/docker/entrypoint.sh"
  grep -q 'PNPM_HOME=' "$repo_root/docker/entrypoint.sh"
  grep -q 'pnpm_config_store_dir=' "$repo_root/docker/entrypoint.sh"
  grep -q 'COREPACK_ENABLE_DOWNLOAD_PROMPT=' "$repo_root/docker/entrypoint.sh"
  grep -q 'UV_LINK_MODE=' "$repo_root/docker/entrypoint.sh"
  grep -q 'CAC_ALLOW_UNVERIFIED_HY2_PIN:' "$repo_root/docker/docker-compose.yml"
  grep -q 'driver: json-file' "$repo_root/docker/docker-compose.yml"
  for sh_bin in /bin/bash /bin/zsh; do
    [[ -x "$sh_bin" ]] || continue
    got_u0="$( "$sh_bin" -c 'umask 0000; if [ "$(umask 2>/dev/null || true)" = "0000" ] || [ "$(umask 2>/dev/null || true)" = "000" ]; then umask 022; fi; umask' )"
    [[ "$got_u0" == "0022" || "$got_u0" == "022" ]]
    got_u77="$( "$sh_bin" -c 'umask 0077; if [ "$(umask 2>/dev/null || true)" = "0000" ] || [ "$(umask 2>/dev/null || true)" = "000" ]; then umask 022; fi; umask' )"
    [[ "$got_u77" == "0077" || "$got_u77" == "077" ]]
  done

  # 56b. _dk_host_port_available sets SO_REUSEADDR & _dk_prepare_host_ports skips probing when CAC_ENABLE_SSH=0.
  (
    grep -q 'socket.SO_REUSEADDR' "$repo_root/src/cmd_docker_common.sh"
    env56="$tmp56/ssh-off.env"
    printf 'CAC_ENABLE_SSH=0\nCAC_HOST_SSH_PORT=2222\n' > "$env56"
    _dk_env_file="$env56"
    unset CAC_ENABLE_SSH CAC_HOST_SSH_PORT CAC_HOST_SSH_BIND
    _dk_host_port_available() { echo "0"; }
    _dk_gateway_publishes_ssh_port() { return 1; }
    _dk_prepare_host_ports
    [[ "$(_dk_read_env CAC_HOST_SSH_PORT)" == "2222" ]]
  )

  # 56c. _dk_sync_secret_files & _dk_migrate_secrets_need_sync fail loudly instead of wiping .secrets on parse error.
  (
    d56s="$tmp56/secrets-fail"
    mkdir -p "$d56s/.secrets" "$d56s/lib"
    # Inject a broken lib/dotenv.py that raises on parse to simulate parse failure.
    printf 'def parse(p):\n    raise ValueError("corrupted env")\n' > "$d56s/lib/dotenv.py"
    printf 'PROXY_URI=socks5://1.2.3.4:1080\n' > "$d56s/.env"
    printf 'PROXY_URI="socks5://keep-me:1080"\n' > "$d56s/.secrets/net.env"
    chmod 700 "$d56s/.secrets"
    chmod 600 "$d56s/.secrets/net.env"
    _docker_dir() { printf '%s\n' "$d56s"; }
    _dk_env_file="$d56s/.env"
    if _dk_sync_secret_files 2>/dev/null; then
      echo "FAIL: _dk_sync_secret_files should fail on dotenv parse error" >&2
      exit 1
    fi
    grep -q 'keep-me' "$d56s/.secrets/net.env"
    mig_rc=0
    _dk_migrate_secrets_need_sync "$d56s/.secrets" "$d56s/.env" "$d56s" 2>/dev/null || mig_rc=$?
    [[ "$mig_rc" -eq 2 ]]
  )

  # 56d. APFS case-insensitivity protection in _dk_validate_host_path.
  (
    h56="$tmp56/apfs-home"
    mkdir -p "$h56/.ssh/keys" "$h56/project"
    HOME="$h56" CAC_TEST_CASE_INSENSITIVE_FS=1 _dk_validate_host_path mount "$h56/project" CAC_ALLOW_UNSAFE_WORKSPACE
    ! HOME="$h56" CAC_TEST_CASE_INSENSITIVE_FS=1 _dk_validate_host_path mount "/USERS" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
    ! HOME="$h56" CAC_TEST_CASE_INSENSITIVE_FS=1 _dk_validate_host_path mount "/ETC/passwd" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
    ! HOME="$h56" CAC_TEST_CASE_INSENSITIVE_FS=1 _dk_validate_host_path mount "${h56^^}/.SSH/keys" CAC_ALLOW_UNSAFE_WORKSPACE >/dev/null
  )

  # 56e. _dk_compose strips ambient COMPOSE_* vars & _dk_compose_files loads no-ssh and no-ipv6-sysctls overrides.
  (
    d56c="$tmp56/compose-env"
    mkdir -p "$d56c/docker/lib" "$d56c/ws" "$d56c/data" "$d56c/bin"
    cp "$repo_root/docker/docker-compose.yml" "$repo_root/docker/docker-compose.no-ssh.yml" \
       "$repo_root/docker/docker-compose.no-ipv6-sysctls.yml" "$repo_root/docker/docker-compose.dind.yml" \
       "$repo_root/docker/docker-compose.dind.no-ipv6-sysctls.yml" "$repo_root/docker/docker-compose.dind-rootless.yml" \
       "$d56c/docker/"
    cp "$repo_root/docker/lib/dotenv.py" "$d56c/docker/lib/"
    printf 'PROXY_URI=socks5://1.2.3.4:1080\nCAC_DATA=%s/data\n' "$d56c" > "$d56c/docker/.env"
    cat > "$d56c/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "inspect" ]]; then
  shift
  while [[ "${1:-}" == -* ]]; do
    case "$1" in
      -f|--format) shift 2 ;;
      *) shift ;;
    esac
  done
  rc=0
  for target in "$@"; do
    case "$target" in
      boris-net)
        if [[ -n "${MOCK_INSPECT_NET:-}" ]]; then printf '/boris-net|%s\n' "$MOCK_INSPECT_NET"; else rc=1; fi
        ;;
      boris-main)
        if [[ -n "${MOCK_INSPECT_MAIN:-}" ]]; then printf '/boris-main|%s\n' "$MOCK_INSPECT_MAIN"; else rc=1; fi
        ;;
      boris-dind)
        if [[ -n "${MOCK_INSPECT_DIND:-}" ]]; then printf '/boris-dind|%s\n' "$MOCK_INSPECT_DIND"; else rc=1; fi
        ;;
      *)
        rc=1
        ;;
    esac
  done
  exit "$rc"
fi
if [[ "${1:-}" == "volume" && "${2:-}" == "inspect" ]]; then
  target="${@: -1}"
  if [[ -n "${MOCK_DIND_VOL_PROJ:-}" && "$target" == "${MOCK_DIND_VOL_PROJ}_cac_dind_data" ]]; then
    printf '%s|%s|cac_dind_data\n' "$target" "$MOCK_DIND_VOL_PROJ"
    exit 0
  fi
  exit 1
fi
printf 'COMPOSE_PROJECT_NAME=%s|COMPOSE_FILE=%s|COMPOSE_ENV_FILES=%s|ARGS=%s\n' \
  "${COMPOSE_PROJECT_NAME:-<unset>}" "${COMPOSE_FILE:-<unset>}" "${COMPOSE_ENV_FILES:-<unset>}" "$*"
EOF
    chmod +x "$d56c/bin/docker"
    PATH="$d56c/bin:$PATH"
    _docker_dir() { printf '%s\n' "$d56c/docker"; }
    _dk_env_file="$d56c/docker/.env"
    _dk_compose_base=(-f "$d56c/docker/docker-compose.yml")
    _dk_should_build_local() { return 1; }
    _dk_mounts_compose_file() { printf '%s\n' "$d56c/missing-mounts.yml"; }
    _dk_mounts_refresh_compose() { return 0; }
    _dk_sync_secret_files() { return 0; }
    _dk_workspace_host_abs() { printf '%s\n' "$d56c/ws"; }
    _dk_data_dir_abs() { printf '%s\n' "$d56c/data"; }
    _dk_docker_platform() { printf 'linux/amd64\n'; }
    _dk_assert_safe_data_dir_path() { return 0; }
    _dk_assert_safe_host_mount_path() { return 0; }
    _cac_host_os() { printf 'linux\n'; }
    unset CAC_ENABLE_DIND CAC_DIND_MODE CAC_COMPOSE_PROJECT_NAME COMPOSE_PROJECT_NAME

    out56c="$(
      COMPOSE_PROJECT_NAME=ambient-proj \
      COMPOSE_FILE=/tmp/evil.yml \
      COMPOSE_ENV_FILES=/tmp/evil.env \
      CAC_ENABLE_SSH=0 \
      CAC_ENABLE_DIND=1 \
      CAC_DIND_MODE=rootless \
      CAC_HOST_IPV6_PROC_DIR="$tmp56/no-such-ipv6-dir" \
      _dk_compose config
    )"
    grep -q 'COMPOSE_PROJECT_NAME=<unset>|COMPOSE_FILE=<unset>|COMPOSE_ENV_FILES=<unset>' <<<"$out56c"
    grep -q 'docker-compose.no-ssh.yml' <<<"$out56c"
    grep -q 'docker-compose.no-ipv6-sysctls.yml' <<<"$out56c"
    grep -q 'docker-compose.dind.no-ipv6-sysctls.yml' <<<"$out56c"

    # Verified owned stack preserves its com.docker.compose.project label (even when ambient COMPOSE_PROJECT_NAME differs).
    out56c_existing="$(
      MOCK_INSPECT_NET="legacy-stack|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      COMPOSE_PROJECT_NAME=ambient-proj \
      CAC_ENABLE_SSH=0 \
      _dk_compose stop
    )"
    grep -q 'COMPOSE_PROJECT_NAME=legacy-stack|COMPOSE_FILE=<unset>|COMPOSE_ENV_FILES=<unset>' <<<"$out56c_existing"

    # Ownership check also recognizes single-entry config_files when working_dir label is absent.
    out56c_cfg_only="$(
      MOCK_INSPECT_NET="cfg-only-stack|net||${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_SSH=0 \
      _dk_compose stop
    )"
    grep -q 'COMPOSE_PROJECT_NAME=cfg-only-stack|' <<<"$out56c_cfg_only"

    # Unrelated container matching boris-net or boris-dind in another working_dir is NEVER adopted.
    out56c_foreign="$(
      MOCK_INSPECT_NET="foreign-proj|net|/srv/other-app|/srv/other-app/compose.yml" \
      MOCK_INSPECT_DIND="foreign-dind|dind|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_DIND=0 \
      CAC_ENABLE_SSH=0 \
      _dk_compose down
    )"
    grep -q 'COMPOSE_PROJECT_NAME=<unset>|' <<<"$out56c_foreign"

    # Conflicting project labels across owned stack containers fail fast instead of picking one arbitrarily,
    # and setting COMPOSE_PROJECT_NAME in docker/.env resolves the conflict as documented.
    conflict_out="$(
      MOCK_INSPECT_NET="proj-a|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      MOCK_INSPECT_MAIN="proj-b|cac|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_SSH=0 \
      _dk_compose down 2>&1 || true
    )"
    ! MOCK_INSPECT_NET="proj-a|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      MOCK_INSPECT_MAIN="proj-b|cac|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_SSH=0 _dk_compose down >/dev/null 2>&1
    grep -q 'Conflicting Compose project labels' <<<"$conflict_out"
    ! grep -q 'ARGS=compose' <<<"$conflict_out"
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" set COMPOSE_PROJECT_NAME proj-a
    MOCK_INSPECT_NET="proj-a|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      MOCK_INSPECT_MAIN="proj-b|cac|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_SSH=0 _dk_compose down >/dev/null
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" delete COMPOSE_PROJECT_NAME

    # Separate stop -> start persists verified non-default project to docker/.env so later start keeps project-scoped volumes.
    (
      _dk_init_readonly() { _dk_env_file="$d56c/docker/.env"; }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      out_stop="$(
        MOCK_INSPECT_NET="legacy-persist|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
        CAC_ENABLE_SSH=0 \
        _dk_cmd_stop
      )"
      grep -q 'COMPOSE_PROJECT_NAME=legacy-persist|' <<<"$out_stop"
      [[ "$(_dk_read_env COMPOSE_PROJECT_NAME)" == "legacy-persist" ]]
    )
    # Remove saved COMPOSE_PROJECT_NAME and verify legacy caller-supplied COMPOSE_PROJECT_NAME owning a DinD volume is preserved.
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" delete COMPOSE_PROJECT_NAME
    out56c_vol="$(
      MOCK_DIND_VOL_PROJ="vol-legacy" \
      COMPOSE_PROJECT_NAME="vol-legacy" \
      CAC_ENABLE_DIND=0 \
      CAC_ENABLE_SSH=0 \
      _dk_compose up -d
    )"
    grep -q 'COMPOSE_PROJECT_NAME=vol-legacy|' <<<"$out56c_vol"
    # Foreign boris-net container in /srv/other-app must NEVER cause dind off --purge-data to delete foreign DinD volumes.
    (
      rm_log="$d56c/foreign-dind-rm.log"
      : > "$rm_log"
      _dk_init() { _dk_env_file="$d56c/docker/.env"; }
      _dk_container_state() { echo "exited"; }
      _dk_compose() { return 0; }
      _dk_dind_compose_with_files() { return 0; }
      _dk_workspace_host_current() { printf '%s\n' "$d56c/ws"; }
      _dk_host_docker() {
        if [[ "${1:-}" == "inspect" ]]; then
          printf '/boris-net|other-proj|net|/srv/other-app|/srv/other-app/docker-compose.yml\n'
          return 0
        fi
        if [[ "${1:-}" == "volume" && "${2:-}" == "rm" ]]; then
          printf '%s\n' "$*" >> "$rm_log"
          return 0
        fi
        if [[ "${1:-}" == "volume" && "${2:-}" == "inspect" ]]; then
          [[ "${3:-}" == "other-proj_cac_dind_data" ]] && return 0
          echo "Error: no such volume: ${3:-}" >&2
          return 1
        fi
        return 0
      }
      _dk_cmd_dind off --purge-data >/dev/null
      ! grep -q 'other-proj_cac_dind' "$rm_log"
    )
    # Destroy --purge-dind-data declined by user persists verified non-default Compose project so kept volumes stay attached.
    (
      _dk_init_readonly() { _dk_env_file="$d56c/docker/.env"; }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_dind_mode() { echo "privileged"; }
      _dk_dind_compose_with_files() { return 0; }
      _dk_dind_list_existing_data_volumes() { [[ "$1" == "destroy-kept" ]] && printf '%s_cac_dind_data\n' "$1"; }
      MOCK_INSPECT_NET="destroy-kept|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_SSH=0 \
      _dk_cmd_destroy --purge-dind-data <<< $'y\nn\n' >/dev/null
      [[ "$(_dk_read_env COMPOSE_PROJECT_NAME)" == "destroy-kept" ]]
    )
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" delete COMPOSE_PROJECT_NAME
    # Ephemeral CAC_COMPOSE_PROJECT_NAME must NEVER be persisted into docker/.env when --purge-dind-data keeps volumes.
    (
      _dk_init_readonly() { _dk_env_file="$d56c/docker/.env"; }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_dind_mode() { echo "privileged"; }
      _dk_dind_compose_with_files() { return 0; }
      _dk_dind_list_existing_data_volumes() { [[ "$1" == "ephemeral-staging" ]] && printf '%s_cac_dind_data\n' "$1"; }
      CAC_COMPOSE_PROJECT_NAME="ephemeral-staging" \
      CAC_ENABLE_SSH=0 \
      _dk_cmd_destroy --purge-dind-data <<< $'y\nn\n' >/dev/null
      [[ -z "$(_dk_read_env COMPOSE_PROJECT_NAME)" ]]
    )
    # Destroy --purge-dind-data also persists non-default Compose project when compose down fails or volume inspect fails.
    (
      _dk_init_readonly() { _dk_env_file="$d56c/docker/.env"; }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_dind_mode() { echo "privileged"; }
      _dk_dind_compose_with_files() { return 7; }
      ! MOCK_INSPECT_NET="destroy-down-fail|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
        CAC_ENABLE_SSH=0 \
        _dk_cmd_destroy --purge-dind-data <<< $'y\n' >/dev/null 2>&1
      [[ "$(_dk_read_env COMPOSE_PROJECT_NAME)" == "destroy-down-fail" ]]
    )
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" delete COMPOSE_PROJECT_NAME
    (
      _dk_init_readonly() { _dk_env_file="$d56c/docker/.env"; }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_dind_mode() { echo "privileged"; }
      _dk_dind_compose_with_files() { return 0; }
      _dk_dind_list_existing_data_volumes() { return 1; }
      ! MOCK_INSPECT_NET="destroy-inspect-fail|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
        CAC_ENABLE_SSH=0 \
        _dk_cmd_destroy --purge-dind-data <<< $'y\n' >/dev/null 2>&1
      [[ "$(_dk_read_env COMPOSE_PROJECT_NAME)" == "destroy-inspect-fail" ]]
    )
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" delete COMPOSE_PROJECT_NAME
    # Verify _dk_cmd_restart carries pinned project across down -> up even after containers are removed.
    (
      restart_log="$d56c/restart-proj.log"
      _dk_init() { _dk_env_file="$d56c/docker/.env"; }
      _dk_init_readonly() { _dk_env_file="$d56c/docker/.env"; }
      _dk_port_stop_all() { return 0; }
      _dk_clip_stop() { return 0; }
      _dk_cmd_start() {
        unset MOCK_INSPECT_NET MOCK_INSPECT_MAIN MOCK_INSPECT_DIND
        printf 'START_PIN=%s|ENV=%s\n' "${_dk_pinned_compose_project:-<empty>}" "$(_dk_read_env COMPOSE_PROJECT_NAME)" >> "$restart_log"
        _dk_compose up -d >> "$restart_log"
      }
      MOCK_INSPECT_NET="restart-legacy|net|${d56c}/docker|${d56c}/docker/docker-compose.yml" \
      CAC_ENABLE_SSH=0 \
      _dk_cmd_restart >/dev/null
      grep -q 'START_PIN=restart-legacy|ENV=restart-legacy' "$restart_log"
      grep -q 'COMPOSE_PROJECT_NAME=restart-legacy|.*ARGS=compose.*up -d' "$restart_log"
    )
    python3 "$d56c/docker/lib/dotenv.py" "$d56c/docker/.env" delete COMPOSE_PROJECT_NAME

    # Older Compose (< 2.24.4) fails fast with an actionable upgrade diagnostic when !override/!reset overlays are needed.
    old_ver_out="$(
      CAC_COMPOSE_VERSION_OVERRIDE=2.23.3 \
      CAC_ENABLE_SSH=0 \
      CAC_HOST_IPV6_PROC_DIR="$tmp56/no-such-ipv6-dir" \
      _dk_compose config 2>&1 || true
    )"
    ! CAC_COMPOSE_VERSION_OVERRIDE=2.23.3 CAC_ENABLE_SSH=0 CAC_HOST_IPV6_PROC_DIR="$tmp56/no-such-ipv6-dir" _dk_compose config >/dev/null 2>&1
    grep -q 'v2.24.4+' <<<"$old_ver_out"
    grep -q '2.23.3' <<<"$old_ver_out"
    ! grep -q 'ARGS=compose' <<<"$old_ver_out"
    # Compose >= 2.24.4 succeeds cleanly.
    CAC_COMPOSE_VERSION_OVERRIDE=2.24.4 CAC_ENABLE_SSH=0 CAC_HOST_IPV6_PROC_DIR="$tmp56/no-such-ipv6-dir" _dk_compose config >/dev/null

    # Missing docker-compose.no-ssh.yml when CAC_ENABLE_SSH=0 fails explicitly instead of silently publishing SSH port.
    rm -f "$d56c/docker/docker-compose.no-ssh.yml"
    missing_no_ssh_out="$(CAC_ENABLE_SSH=0 _dk_compose config 2>&1 || true)"
    ! CAC_ENABLE_SSH=0 _dk_compose config >/dev/null 2>&1
    grep -q 'docker-compose.no-ssh.yml' <<<"$missing_no_ssh_out"
    ! grep -q 'ARGS=compose' <<<"$missing_no_ssh_out"
  )

  # 56f. cac docker cpp status & legacy cac docker check invoke cac-cpp-check with -u "$runtime_user".
  (
    exec_log="$tmp56/cpp-exec.log"
    _dk_init_readonly() { _dk_env_file="$tmp56/cpp.env"; printf 'CAC_ENABLE_CPP=1\nCAC_FAKE_USER=cherny\n' > "$_dk_env_file"; }
    _dk_cpp_enabled() { return 0; }
    _dk_effective_workstation_image_ref() { echo "ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.35"; }
    _dk_cpp_image_ref() { echo "ghcr.io/zmk112/cac-docker-claude-cpp:v0.2.35"; }
    _dk_image_platform() { echo "linux/amd64"; }
    _dk_container_state() { echo "running"; }
    _dk_compose() {
      printf '%s\n' "$*" >> "$exec_log"
      return 0
    }
    _dk_cmd_cpp status >/dev/null
    grep -q 'exec -T -u cherny cac /usr/local/bin/cac-cpp-check' "$exec_log"
  )

  # 56g. Prebuilt rebuild pulls images when CAC_DOCKER_REBUILD=1 even if local image already matches platform.
  (
    pull_log="$tmp56/rebuild-pull.log"
    _dk_cpp_enabled() { return 1; }
    _dk_dind_enabled() { return 1; }
    _dk_resolved_base_image_ref() { echo "ghcr.io/zmk112/cac-docker-claude:v0.2.35"; }
    _dk_resolved_net_image_ref() { echo "ghcr.io/zmk112/cac-docker-claude-net:v0.2.35"; }
    _dk_docker_platform() { echo "linux/amd64"; }
    _dk_local_image_matches_platform() { return 0; }
    _dk_can_build_local() { return 1; }
    _dk_host_docker() {
      if [[ "$1" == "pull" ]]; then
        printf '%s\n' "$*" >> "$pull_log"
        return 0
      fi
      return 0
    }
    CAC_DOCKER_REBUILD=0 _dk_prepare_pinned_runtime_image >/dev/null
    [[ ! -s "$pull_log" ]]
    CAC_DOCKER_REBUILD=1 _dk_prepare_pinned_runtime_image >/dev/null
    [[ "$(wc -l < "$pull_log" | tr -d '[:space:]')" == "2" ]]
  )

  # 56h. cac clip start --hotkey <invalid|conflicting> fails BEFORE mutating clip.env or stopping running daemon.
  (
    c56_home="$tmp56/clip56-home"
    mkdir -p "$c56_home/.cac"
    export HOME="$c56_home"
    _dk_clip_conf_set CAC_CLIP_HOTKEY "ctrl+alt+v"
    stopped_flag="$tmp56/clip56-stopped"
    _dk_clip_stop() { touch "$stopped_flag"; }
    _dk_clip_ensure_binary() { return 0; }
    if _dk_clip_start --hotkey "not-a-valid-key-xyz" --quiet 2>/dev/null; then
      echo "FAIL: invalid hotkey should be rejected" >&2
      exit 1
    fi
    if _dk_clip_start --hotkey "ctrl+v" --quiet 2>/dev/null; then
      echo "FAIL: conflicting ctrl+v hotkey should be rejected without --allow-paste-override" >&2
      exit 1
    fi
    [[ "$(_dk_clip_conf_get CAC_CLIP_HOTKEY)" == "ctrl+alt+v" ]]
    [[ ! -e "$stopped_flag" ]]
    # Valid hotkey passes validator; ctrl+v with --allow-paste-override passes validator.
    _dk_clip_validate_hotkey "ctrl+alt+v" 0
    _dk_clip_validate_hotkey "f9" 0
    _dk_clip_validate_hotkey "ctrl+v" 1
  )

  # 56i. _dk_restart_net_only succeeds from $HOME when boris-main is stopped, and _dk_cmd_status hides Workspace when stopped.
  (
    h56n="$tmp56/net-home"
    mkdir -p "$h56n/docker/lib" "$h56n/data" "$h56n/bin"
    cp "$repo_root/docker/docker-compose.yml" "$h56n/docker/"
    cp "$repo_root/docker/lib/dotenv.py" "$h56n/docker/lib/"
    printf 'PROXY_URI=socks5://1.2.3.4:1080\nCAC_DATA=%s/data\n' "$h56n" > "$h56n/docker/.env"
    cat > "$h56n/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "compose" ]]; then
  exit 0
fi
exit 1
EOF
    chmod +x "$h56n/bin/docker"
    (
      cd "$h56n"
      export HOME="$h56n"
      export PATH="$h56n/bin:$PATH"
      unset CAC_WORKSPACE_HOST
      _docker_dir() { printf '%s\n' "$h56n/docker"; }
      _dk_env_file="$h56n/docker/.env"
      _dk_compose_base=(-f "$h56n/docker/docker-compose.yml")
      _dk_init() { _dk_init_readonly; }
      _dk_mounts_refresh_compose() { return 0; }
      _dk_sync_secret_files() { return 0; }
      _dk_should_build_local() { return 1; }
      _dk_dind_enabled() { return 1; }
      _dk_wait_net_ready() { return 0; }
      _dk_docker_platform() { printf 'linux/amd64\n'; }
      _dk_restart_net_only >/dev/null
      # Stopped stack status must not claim $HOME as Workspace:
      st_out="$(_dk_cmd_status)"
      ! grep -q 'Workspace:' <<<"$st_out"
    )
  )

  # 56j. _dk_cmd_start runs DinD preflight BEFORE build/pull.
  (
    build_flag="$tmp56/start-built"
    _dk_init() { _dk_env_file="$tmp56/start.env"; printf 'PROXY_URI=socks5://1.2.3.4:1080\nCAC_DATA=%s/data\nCAC_ENABLE_SSH=0\n' "$tmp56" > "$_dk_env_file"; mkdir -p "$tmp56/data" "$tmp56/proj"; }
    _dk_prepare_ssh_password_env() { return 0; }
    _dk_container_state() { echo "not created"; }
    _dk_compose() { echo ""; }
    _dk_dind_enabled() { return 0; }
    _dk_dind_state() { echo "not created"; }
    _dk_dind_mode() { echo "rootless"; }
    _dk_dind_assert_mode_allowed() { return 0; }
    _dk_dind_preflight_rootless_host() { return 1; }
    _dk_prepare_host_ports() { return 0; }
    _dk_data_dir_abs() { printf '%s/data\n' "$tmp56"; }
    _dk_assert_safe_data_dir_path() { return 0; }
    _dk_workspace_host_abs() { printf '%s/proj\n' "$tmp56"; }
    _dk_assert_safe_host_mount_path() { return 0; }
    _dk_should_build_local() { return 0; }
    _dk_build_runtime_image_locally() { touch "$build_flag"; return 0; }
    if _dk_cmd_start >/dev/null 2>&1; then
      echo "FAIL: _dk_cmd_start should fail when DinD preflight fails" >&2
      exit 1
    fi
    [[ ! -e "$build_flag" ]]
  )

  # 56k. Ephemeral CAC_IMAGE_REGISTRY / CAC_DOCKER_IMAGE_TAG overrides managed saved refs across ALL services without mutating .env,
  #      while preserving custom non-managed image refs.
  (
    env56e="$tmp56/ephemeral56.env"
    cat > "$env56e" <<'EOF'
CAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.35
CAC_NET_IMAGE=ghcr.io/zmk112/cac-docker-claude-net:v0.2.35
CAC_CPP_IMAGE=custom.corp/team/my-cpp:v1
EOF
    _dk_env_file="$env56e"
    _dk_env_is_loaded() { return 1; }
    unset CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE
    got_base="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_base_image_ref)"
    got_net="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_net_image_ref)"
    got_cpp="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_cpp_image_ref)"
    [[ "$got_base" == "lan.local/team/cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" ]]
    [[ "$got_net" == "lan.local/team/cac-docker-claude-net:${CAC_DOCKER_IMAGE_TAG}" ]]
    [[ "$got_cpp" == "custom.corp/team/my-cpp:v1" ]]
    got_tag_base="$(_CAC_CALLER_SET_IMAGE_TAG=1 CAC_DOCKER_IMAGE_TAG="v9.9.9" _dk_resolved_base_image_ref)"
    got_tag_net="$(_CAC_CALLER_SET_IMAGE_TAG=1 CAC_DOCKER_IMAGE_TAG="v9.9.9" _dk_resolved_net_image_ref)"
    [[ "$got_tag_base" == "ghcr.io/zmk112/cac-docker-claude:v9.9.9" ]]
    [[ "$got_tag_net" == "ghcr.io/zmk112/cac-docker-claude-net:v9.9.9" ]]
    grep -q '^CAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.35$' "$env56e"

    # Custom registry repo with same basename (cac-docker-claude) must NOT be replaced by ephemeral tag/registry overrides.
    env56custom="$tmp56/ephemeral56-custom.env"
    printf 'CAC_DOCKER_IMAGE=custom.corp/team/cac-docker-claude:patched\n' > "$env56custom"
    _dk_env_file="$env56custom"
    got_custom_tag="$(_CAC_CALLER_SET_IMAGE_TAG=1 CAC_DOCKER_IMAGE_TAG="v9.9.9" _dk_resolved_base_image_ref)"
    got_custom_reg="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_base_image_ref)"
    [[ "$got_custom_tag" == "custom.corp/team/cac-docker-claude:patched" ]]
    [[ "$got_custom_reg" == "custom.corp/team/cac-docker-claude:patched" ]]

    # Explicit caller-set CAC_DOCKER_IMAGE_TAG stays ephemeral even when it equals the saved tag in .env.
    env56match="$tmp56/ephemeral56-match.env"
    printf 'CAC_DOCKER_IMAGE_TAG=v0.2.35\nCAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.30\n' > "$env56match"
    _dk_env_file="$env56match"
    _CAC_CALLER_SET_IMAGE_TAG=1 CAC_DOCKER_IMAGE_TAG="v0.2.35" _dk_image_tag_is_ephemeral_override
    got_match_base="$(_CAC_CALLER_SET_IMAGE_TAG=1 CAC_DOCKER_IMAGE_TAG="v0.2.35" _dk_resolved_base_image_ref)"
    [[ "$got_match_base" == "ghcr.io/zmk112/cac-docker-claude:v0.2.35" ]]

    # Legacy default image refs (e.g. old cac-docker:v1.4.4-zmk.* and saved custom registry :v0.*) still migrate
    # to the current default tag under a registry-only override instead of carrying obsolete tags onto the new registry.
    env56legacy="$tmp56/ephemeral56-legacy.env"
    printf 'CAC_DOCKER_IMAGE=ghcr.io/nmhjklnm/cac-docker:v1.4.4-zmk.9\n' > "$env56legacy"
    _dk_env_file="$env56legacy"
    got_legacy_reg="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_base_image_ref)"
    [[ "$got_legacy_reg" == "lan.local/team/cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" ]]

    env56savedreg="$tmp56/ephemeral56-savedreg.env"
    printf 'CAC_IMAGE_REGISTRY=mirror-a.corp/team\nCAC_DOCKER_IMAGE=mirror-a.corp/team/cac-docker-claude:v0.2.30\n' > "$env56savedreg"
    _dk_env_file="$env56savedreg"
    got_savedreg_mig="$(CAC_IMAGE_REGISTRY="mirror-b.corp/team" _dk_resolved_base_image_ref)"
    [[ "$got_savedreg_mig" == "mirror-b.corp/team/cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" ]]

    # Saved CAC_DOCKER_IMAGE_TAG pinned in .env is NOT misclassified as legacy under an ephemeral registry override.
    env56pintag="$tmp56/ephemeral56-pintag.env"
    printf 'CAC_DOCKER_IMAGE_TAG=v0.2.30\nCAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:v0.2.30\n' > "$env56pintag"
    _dk_env_file="$env56pintag"
    ! CAC_IMAGE_REGISTRY="lan.local/team" _dk_is_legacy_default_image_ref "ghcr.io/zmk112/cac-docker-claude:v0.2.30"
    got_pintag_reg="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_base_image_ref)"
    [[ "$got_pintag_reg" == "lan.local/team/cac-docker-claude:v0.2.30" ]]

    # After _dk_load_env populates CAC_DOCKER_IMAGE / CAC_NET_IMAGE in shell, _dk_resolve_effective_images_readonly
    # and _dk_refresh_image_ref still honor ephemeral CAC_IMAGE_REGISTRY overrides.
    (
      _dk_env_file="$env56e"
      _dk_loaded_env_keys=" "
      unset CAC_DOCKER_IMAGE CAC_NET_IMAGE CAC_CPP_IMAGE CAC_DIND_IMAGE CAC_DIND_ROOTLESS_IMAGE
      _dk_env_is_loaded() { case "$_dk_loaded_env_keys" in *" ${1} "*) return 0 ;; *) return 1 ;; esac; }
      _dk_load_env
      CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolve_effective_images_readonly
      [[ "$_dk_image" == "lan.local/team/cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" ]]
      [[ "$_dk_net_image" == "lan.local/team/cac-docker-claude-net:${CAC_DOCKER_IMAGE_TAG}" ]]
      CAC_IMAGE_REGISTRY="lan.local/team" _dk_refresh_image_ref
      [[ "$_dk_image" == "lan.local/team/cac-docker-claude:${CAC_DOCKER_IMAGE_TAG}" ]]
      [[ "$_dk_net_image" == "lan.local/team/cac-docker-claude-net:${CAC_DOCKER_IMAGE_TAG}" ]]
    )

    # Registry-only override on a managed repo preserves a custom pinned tag (e.g. :patched) consistently
    # across Compose service resolver, _dk_resolve_image_ref, readonly status resolver, and _dk_refresh_image_ref.
    env56pinned="$tmp56/ephemeral56-pinned.env"
    printf 'CAC_DOCKER_IMAGE=ghcr.io/zmk112/cac-docker-claude:patched\nCAC_NET_IMAGE=ghcr.io/zmk112/cac-docker-claude-net:patched\n' > "$env56pinned"
    _dk_env_file="$env56pinned"
    got_pinned_reg="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_base_image_ref)"
    got_pinned_net="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolved_net_image_ref)"
    got_pinned_res="$(CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolve_image_ref)"
    [[ "$got_pinned_reg" == "lan.local/team/cac-docker-claude:patched" ]]
    [[ "$got_pinned_net" == "lan.local/team/cac-docker-claude-net:patched" ]]
    [[ "$got_pinned_res" == "lan.local/team/cac-docker-claude:patched" ]]
    (
      CAC_IMAGE_REGISTRY="lan.local/team" _dk_resolve_effective_images_readonly
      [[ "$_dk_image" == "lan.local/team/cac-docker-claude:patched" ]]
      [[ "$_dk_net_image" == "lan.local/team/cac-docker-claude-net:patched" ]]
      CAC_IMAGE_REGISTRY="lan.local/team" _dk_refresh_image_ref
      [[ "$_dk_image" == "lan.local/team/cac-docker-claude:patched" ]]
      [[ "$_dk_net_image" == "lan.local/team/cac-docker-claude-net:patched" ]]
    )

    # _dk_cmd_restart validates configuration (_dk_init) BEFORE calling _dk_cmd_stop so malformed state never tears down a running stack.
    (
      stop_called="$tmp56/restart-stop-called"
      _dk_workspace_host_abs() { printf '%s\n' "$tmp56/proj"; }
      mkdir -p "$tmp56/proj"
      _dk_assert_safe_host_mount_path() { return 0; }
      _dk_init() { return 1; }
      _dk_cmd_stop() { touch "$stop_called"; return 0; }
      ! _dk_cmd_restart
      [[ ! -e "$stop_called" ]]
    )

    # _dk_render_mihomo_chain_b64 forwards saved CAC_ALLOW_UNVERIFIED_HY2_PIN=1 from .env before _dk_load_env.
    env56hy2="$tmp56/hy2-optout.env"
    yaml56hy2="$tmp56/hy2-optout.yaml"
    printf 'CAC_ALLOW_UNVERIFIED_HY2_PIN=1\nCAC_PROXY_CHAIN_POLICY=Hy2Policy\n' > "$env56hy2"
    cat > "$yaml56hy2" <<'YAML'
proxies:
  - name: jump-hy2
    type: hysteria2
    server: 198.51.100.77
    port: 443
    password: secret
    sni: hy2.example.com
    fingerprint: AA:BB:CC:DD:EE:FF
  - name: exit-s5
    type: socks5
    server: 198.51.100.88
    port: 1080
    dialer-proxy: jump-hy2
proxy-groups:
  - name: Hy2Policy
    type: select
    proxies: [exit-s5]
rules:
  - MATCH,Hy2Policy
YAML
    _dk_env_file="$env56hy2"
    _dk_chain_converter_script() { printf '%s/docker/lib/mihomo.py\n' "$repo_root"; }
    rendered_hy2="$(unset CAC_ALLOW_UNVERIFIED_HY2_PIN; _dk_render_mihomo_chain_b64 "$yaml56hy2" "" 2>/dev/null)"
    [[ -n "$rendered_hy2" ]]
    ! CAC_ALLOW_UNVERIFIED_HY2_PIN=0 _dk_render_mihomo_chain_b64 "$yaml56hy2" "" >/dev/null 2>&1
  )

  # 56l. _self_find_install_dir handles >1 matching install.sh under pipefail + stdin/fd JSON >200KB avoids E2BIG + GITEA_TOKEN not in argv.
  (
    source "$repo_root/src/cmd_self.sh"
    multi_src="$tmp56/multi-install"
    mkdir -p "$multi_src/a-rel" "$multi_src/b-rel" "$multi_src/c-rel"
    touch "$multi_src/a-rel/install.sh" "$multi_src/b-rel/install.sh" "$multi_src/c-rel/install.sh"
    found_dir="$(_self_find_install_dir "$multi_src" "$tmp56/multi-tmp")"
    [[ "$found_dir" == "$(cd "$multi_src/a-rel" && pwd -P)" ]]

    # >200KB docker inspect JSON (exceeds Linux MAX_ARG_STRLEN 128KB per argv) succeeds via fd/stdin!
    big_pad="$(python3 -c 'print("A" * 200000)')"
    big_net_json="$(printf '[{"State":{"Running":true,"Status":"running"},"Config":{"Env":["PAD=%s"]},"NetworkSettings":{"Ports":{"22/tcp":[{"HostIp":"0.0.0.0","HostPort":"2222"}]}}}]' "$big_pad")"
    _dk_host_docker() { printf '%s' "$big_net_json"; }
    _dk_gateway_publishes_ssh_port "0.0.0.0" "2222"

    # _dk_proxy_parse_tsv works via stdin & _self_lan_https_endpoints works without exposing token in argv.
    parsed_tsv="$(_dk_proxy_parse_tsv "socks5://user:s3cr3t@198.51.100.5:1080")"
    [[ "$parsed_tsv" == $'socks5\t198.51.100.5\t1080\tuser\ts3cr3t' ]]
    ep_out="$(GITEA_TOKEN="super-secret-token" _self_lan_https_endpoints "https://gitea.local/team/repo.git" "v1.0.0")"
    grep -q '/api/v1/repos/team/repo/archive/v1.0.0.tar.gz' <<<"$ep_out"
    ! grep -q 'python3 .*GITEA_TOKEN' "$repo_root/src/cmd_self.sh"
    ! grep -q 'python3 .*GITEA_TOKEN' "$repo_root/scripts/install-lan.sh"

    # Single-URI proxy validation rejects hysteria2 pinSHA256 upfront unless CAC_ALLOW_UNVERIFIED_HY2_PIN=1.
    (
      _docker_dir() { printf '%s/docker\n' "$repo_root"; }
      hy2_pin_err="$(_dk_validate_proxy_uri_for_singbox "hysteria2://pw@198.51.100.10:443?sni=hy2.example.com&pinSHA256=AA:BB:CC" "0" 2>&1 || true)"
      ! _dk_validate_proxy_uri_for_singbox "hysteria2://pw@198.51.100.10:443?sni=hy2.example.com&pinSHA256=AA:BB:CC" "0" >/dev/null 2>&1
      grep -q 'pinSHA256' <<<"$hy2_pin_err"
      _dk_validate_proxy_uri_for_singbox "hysteria2://pw@198.51.100.10:443?sni=hy2.example.com&pinSHA256=AA:BB:CC" "1" >/dev/null 2>&1
    )

    # Compose project normalization & --extra-dir ownership discovery + preserved_state ALWAYS_MANAGED_SOURCE_PATHS.
    [[ "$(_dk_normalize_compose_project_name "---My_Stack.Prod!")" == "my_stackprod" ]]
    (
      ext_dir="$tmp56/legacy-dist/docker"
      mkdir -p "$ext_dir"
      _docker_dir() { printf '%s/current/docker\n' "$tmp56"; }
      mkdir -p "$tmp56/current/docker"
      _dk_host_docker() {
        [[ "${1:-}" == "inspect" ]] && printf '/boris-net|cac_prod|net|%s|%s/docker-compose.yml\n' "$ext_dir" "$ext_dir"
      }
      [[ "$(_dk_existing_compose_project --include-dind --extra-dir "$ext_dir")" == "cac_prod" ]]
    )
    python3 - "$repo_root/docker/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import preserved_state as ps
for rel in (
    "docker/docker-compose.no-ssh.yml",
    "docker/docker-compose.no-ipv6-sysctls.yml",
    "docker/docker-compose.dind.no-ipv6-sysctls.yml",
):
    assert rel in ps.ALWAYS_MANAGED_SOURCE_PATHS, f"missing {rel} in ALWAYS_MANAGED_SOURCE_PATHS"
PY

    # _dk_refresh_legacy_tun_address auto-migrates persisted 172.19.0.1/30 in .env while honoring caller override.
    (
      tun_env="$tmp56/legacy-tun.env"
      printf 'TUN_ADDRESS=172.19.0.1/30\n' > "$tun_env"
      _dk_env_file="$tun_env"
      _dk_loaded_env_keys=" "
      unset TUN_ADDRESS
      _dk_refresh_legacy_tun_address 2>/dev/null
      [[ "$(_dk_read_env TUN_ADDRESS)" == "198.18.0.1/30" ]]
      printf 'TUN_ADDRESS=172.19.0.1/30\n' > "$tun_env"
      _dk_loaded_env_keys=" "
      TUN_ADDRESS="172.19.0.1/30" _dk_refresh_legacy_tun_address 2>/dev/null
      [[ "$(_dk_read_env TUN_ADDRESS)" == "172.19.0.1/30" ]]
    )

    # _dk_cmd_net_status reports "blocked (kernel disabled)" when /proc/sys/net/ipv6 is absent and disabled SSH when CAC_ENABLE_SSH=0.
    grep -q 'blocked (kernel disabled)' "$repo_root/src/cmd_docker.sh"
    grep -q 'SSH listen: disabled (CAC_ENABLE_SSH=0)' "$repo_root/src/cmd_docker.sh"
  )
)

# 57. v0.2.37 Codex review regression suite: H-01, H-04, H-05, M-02, M-03, M-04, M-07.
(
  tmp57="$tmp_dir/v0237-codex-fixes"
  mkdir -p "$tmp57"

  # 57a (H-01 & H-05): validate_profile_home_path rejects /workspace, .., symlinks, non-dir, mountpoints;
  # home ownership migration does not commit .cac-runtime-owner when find/chown fails.
  (
    fn_57a="$(python3 - "$repo_root/docker/entrypoint.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^validate_profile_home_path\(\) \{.*?^\}', src, re.M | re.S)
assert m, "validate_profile_home_path not found"
print(m.group(0))
PY
)"
    eval "$fn_57a"
    base_home="$tmp57/fake-home-root"
    mkdir -p "$base_home/cherny" "$base_home/mntparent" "$tmp57/outside-ws"
    ln -s "$tmp57/outside-ws" "$base_home/linkuser"
    printf 'not a dir\n' > "$base_home/regularfile"

    validate_profile_home_path "$base_home/cherny" "$base_home"
    for bad_home in \
      "/workspace" \
      "/" \
      "$base_home" \
      "${base_home}/" \
      "${base_home}/cherny/" \
      "${base_home}/../outside-ws" \
      "${base_home}/a//b" \
      "${base_home}/linkuser" \
      "${base_home}/linkuser/sub" \
      "${base_home}/regularfile" \
      "${base_home}/regularfile/sub" \
      "${base_home}/bad space"
    do
      if validate_profile_home_path "$bad_home" "$base_home" 2>/dev/null; then
        echo "expected validate_profile_home_path to reject: $bad_home" >&2
        exit 1
      fi
    done
    # Non-existent leaf under a mountpoint parent must be rejected too.
    mountpoint() { [[ "${2:-}" == "$base_home/mntparent" ]]; }
    if validate_profile_home_path "$base_home/mntparent/newuser" "$base_home" 2>/dev/null; then
      echo "expected validate_profile_home_path to reject non-existent leaf under mountpoint" >&2
      exit 1
    fi
    unset -f mountpoint

    # H-05 behavioral test: extract ownership-migration block from prepare_runtime_user and run with failing find.
    chown_block="$(python3 - "$repo_root/docker/entrypoint.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'(  if \[\[ "\$current_owner" != "\$desired_owner" \]\]; then.*?^  fi)', src, re.M | re.S)
assert m, "ownership migration block not found"
print(m.group(1))
PY
)"
    if grep -q 'if ! find "\$PROFILE_HOME"' "$repo_root/docker/entrypoint.sh"; then
      echo "unexpected negated find in entrypoint.sh" >&2
      exit 1
    fi
    if grep -q 'chown -RP.*PROFILE_HOME' "$repo_root/docker/entrypoint.sh"; then
      echo "unexpected chown -RP on PROFILE_HOME in entrypoint.sh" >&2
      exit 1
    fi
    (
      PROFILE_HOME="$tmp57/fake-home-chown"
      mkdir -p "$PROFILE_HOME"
      # shellcheck disable=SC2034
      CURRENT_RUNTIME_UID="1000"
      # shellcheck disable=SC2034
      CURRENT_RUNTIME_GID="1000"
      owner_marker="$PROFILE_HOME/.cac-runtime-owner"
      # shellcheck disable=SC2034
      desired_owner="1000:1000"
      # shellcheck disable=SC2034
      current_owner=""
      run_as_runtime_user() { shift; "$@"; }
      find() { echo "find: permission denied" >&2; return 1; }
      _test_chown_fail() {
        eval "$chown_block"
      }
      _test_chown_fail >/dev/null 2>&1
      [[ ! -e "$owner_marker" ]]
    )
  )

  # 57b (H-04): _dk_net_set_proxy rolls back 5 proxy keys in memory (preserving concurrent edits,
  # leaving zero .env.bak.* files, skipping Mihomo re-render on rollback) and restarts previous gateway.
  (
    d57="$tmp57/proxy-rollback/docker"
    mkdir -p "$d57/lib"
    cp "$repo_root/docker/lib/dotenv.py" "$d57/lib/dotenv.py"
    cp "$repo_root/docker/lib/protocols.py" "$d57/lib/protocols.py"
    cp "$repo_root/docker/lib/singbox.py" "$d57/lib/singbox.py"
    cp "$repo_root/docker/lib/__init__.py" "$d57/lib/__init__.py"
    cp "$repo_root/docker/docker-compose.yml" "$d57/docker-compose.yml"
    cat > "$d57/.env" <<'EOF'
PROXY_URI='socks5://198.51.100.10:1080'
CAC_PROXY_CONFIG_KIND='uri'
UNRELATED_KEY='before'
EOF

    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_common.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_env.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_runtime.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker.sh"
    _docker_dir() { printf '%s\n' "$d57"; }
    _dk_init() { _dk_env_file="$d57/.env"; return 0; }
    sync_calls=0
    _dk_sync_secret_files() { sync_calls=$((sync_calls + 1)); return 0; }
    rollback_calls=0
    seen_proxies=""
    seen_skip_flags=""
    _dk_restart_net_only() {
      rollback_calls=$((rollback_calls + 1))
      seen_proxies+="$(_dk_read_env PROXY_URI)|"
      seen_skip_flags+="${_dk_skip_mihomo_refresh:-0}|"
      if [[ "$rollback_calls" -eq 1 ]]; then
        # Simulate concurrent edit to an unrelated .env key while gateway is starting.
        _dk_write_env UNRELATED_KEY "concurrent-edit"
        return 1
      fi
      return 0
    }
    if _dk_net_set_proxy "socks5://198.51.100.99:9999" >/dev/null 2>&1; then
      echo "expected _dk_net_set_proxy to fail when new gateway does not become ready" >&2
      exit 1
    fi
    [[ "$rollback_calls" -eq 2 ]]
    [[ "$seen_proxies" == "socks5://198.51.100.99:9999|socks5://198.51.100.10:1080|" ]]
    [[ "$seen_skip_flags" == "1|1|" ]]
    [[ "$(_dk_read_env PROXY_URI)" == "socks5://198.51.100.10:1080" ]]
    [[ "$(_dk_read_env UNRELATED_KEY)" == "concurrent-edit" ]]
    [[ -z "$(find "$d57" -name '.env.bak.*' -print)" ]]
    [[ "$sync_calls" -ge 1 ]]
    _dk_cmd_net proxy --stdin <<< 'socks5://user:private@198.51.100.20:1080' >"$d57/output"
    [[ "$(_dk_read_env PROXY_URI)" == 'socks5://user:private@198.51.100.20:1080' ]]
    if grep -q private "$d57/output"; then exit 1; fi
    if _dk_cmd_net proxy --stdin </dev/null; then exit 1; fi
  )

  # 57c (M-02): _dk_migrate_backup_config fails if cp fails after creating a truncated file.
  (
    m57="$tmp57/mig-backup"
    mkdir -p "$m57/docker" "$m57/backups" "$m57/bin"
    printf 'PROXY_URI=socks5://1.2.3.4:1080\n' > "$m57/docker/.env"
    cat > "$m57/bin/cp" <<'EOF'
#!/usr/bin/env bash
# Simulate truncated copy failure (creates destination file so chmod succeeds, then exits 1).
printf 'TRUNC' > "${!#}"
exit 1
EOF
    chmod +x "$m57/bin/cp"
    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_migrate.sh"
    if PATH="$m57/bin:$PATH" CAC_MIGRATE_BACKUP_ROOT="$m57/backups" _dk_migrate_backup_config "$m57/docker" >/dev/null 2>&1; then
      echo "expected _dk_migrate_backup_config to fail when cp truncates and exits 1" >&2
      exit 1
    fi
    [[ -z "$(ls -A "$m57/backups")" ]]
  )

  # 57d (M-03): direct install.sh rollback, cac .install-state crash guard (including truncated state
  # and PID=0/reused PID), and cac --recover-upgrade (both in-place and legacy non-in-place layouts).
  (
    h57="$tmp57/home-tx"
    mkdir -p "$h57"
    HOME="$h57" bash "$repo_root/install.sh" --yes >/dev/null
    mkdir -p "$h57/.cac/docker/data/home"
    printf 'keep-tx-data\n' > "$h57/.cac/docker/data/home/file.txt"
    ino_tx="$(python3 -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$h57/.cac/docker/data")"
    [[ ! -e "$h57/.cac/.install-state" ]]

    # Empty/corrupted .install-state must fail closed instead of executing a potentially mixed tree.
    : > "$h57/.cac/.install-state"
    if HOME="$h57" "$h57/.cac/bin/cac" docker help >/dev/null 2>&1; then
      echo "expected cac to refuse execution on truncated/empty .install-state" >&2
      exit 1
    fi
    rm -f "$h57/.cac/.install-state"

    # Simulate an interrupted upgrade (PID=0 must NOT be treated as alive!) + corrupted source file.
    bk57="$h57/.cac/.upgrade-backup.sim"
    mkdir -p "$bk57/source"
    python3 "$repo_root/docker/lib/sync_tree.py" --exclude-path docker/data "$h57/.cac/source" "$bk57/source"
    printf 'docker/data\n' > "$bk57/source-excludes.txt"
    printf -- '--exclude=/docker/data\n' > "$bk57/rsync-args.txt"
    printf '1\n' > "$bk57/docker-in-place"
    printf '1\n' > "$bk57/backup-complete"
    printf 'STAGE=syncing\nPID=0\nBACKUP_DIR=%s\nSOURCE_DIR=%s\n' "$bk57" "$h57/.cac/source" > "$h57/.cac/.install-state"
    printf '# corrupted half-synced file\n' > "$h57/.cac/source/src/cmd_help.sh"

    if HOME="$h57" "$h57/.cac/bin/cac" docker help >/dev/null 2>&1; then
      echo "expected cac to refuse execution when .install-state reports interrupted upgrade" >&2
      exit 1
    fi

    # cac --recover-upgrade restores the pre-crash backup cleanly while keeping docker/data inode intact.
    HOME="$h57" "$h57/.cac/bin/cac" --recover-upgrade >/dev/null 2>&1
    [[ ! -e "$h57/.cac/.install-state" ]]
    HOME="$h57" "$h57/.cac/bin/cac" docker help >/dev/null
    [[ "$(python3 -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$h57/.cac/docker/data")" == "$ino_tx" ]]
    [[ "$(cat "$h57/.cac/docker/data/home/file.txt")" == "keep-tx-data" ]]

    # Non-in-place (legacy real ~/.cac/docker dir) backup & recovery via cac --recover-upgrade preserves docker state.
    h57_legacy="$tmp57/home-tx-legacy"
    mkdir -p "$h57_legacy/.cac/docker/data" "$h57_legacy/.cac/source" "$h57_legacy/.cac/bin"
    printf 'legacy-secret-env\n' > "$h57_legacy/.cac/docker/.env"
    printf 'legacy-data\n' > "$h57_legacy/.cac/docker/data/item.txt"
    bk_leg="$h57_legacy/.cac/.upgrade-backup.legacy"
    mkdir -p "$bk_leg/docker-dir/data"
    cp -RPp "$h57_legacy/.cac/docker/." "$bk_leg/docker-dir/"
    cp -RPp "$h57/.cac/source" "$bk_leg/source"
    printf '1\n' > "$bk_leg/docker-non-in-place"
    printf '1\n' > "$bk_leg/has-cac-entry"
    ln -s "$h57_legacy/.cac/source/cac" "$bk_leg/cac-entry"
    printf '1\n' > "$bk_leg/backup-complete"
    # Wipe ~/.cac/docker to simulate interrupted migration before calling --recover-upgrade.
    rm -rf "$h57_legacy/.cac/docker"
    printf 'STAGE=syncing\nPID=999999\nBACKUP_DIR=%s\nSOURCE_DIR=%s\n' "$bk_leg" "$h57_legacy/.cac/source" > "$h57_legacy/.cac/.install-state"
    HOME="$h57_legacy" "$repo_root/cac" --recover-upgrade >/dev/null 2>&1
    [[ ! -e "$h57_legacy/.cac/.install-state" ]]
    [[ -d "$h57_legacy/.cac/docker" && ! -L "$h57_legacy/.cac/docker" ]]
    [[ "$(cat "$h57_legacy/.cac/docker/.env")" == "legacy-secret-env" ]]
    [[ "$(cat "$h57_legacy/.cac/docker/data/item.txt")" == "legacy-data" ]]
  )

  # 57e (M-04): same-version missing cac-clip install fails loudly when target is a directory or fails validation.
  (
    h57_clip="$tmp57/home-clip-fail"
    mkdir -p "$h57_clip/.cac/source/src" "$h57_clip/.cac/bin" "$tmp57/clip-dl-tmp"
    printf 'CAC_VERSION="1.2.3"\n' > "$h57_clip/.cac/source/src/utils.sh"
    printf '#!/bin/sh\nexit 0\n' > "$h57_clip/.cac/bin/cac"
    chmod 0755 "$h57_clip/.cac/bin/cac"
    # Block ~/.cac/bin/cac-clip creation by placing a non-empty directory at ~/.cac/bin/cac-clip.
    mkdir -p "$h57_clip/.cac/bin/cac-clip/blocker"
    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_self.sh"
    _self_curl_github() { printf '{}\n' > "$2"; }
    _self_latest_stable_asset_info() {
      printf 'v1.2.3\nsrc.zip\nhttps://example.test/src.zip\nsrc.zip.sha256\nhttps://example.test/src.zip.sha256\n\n\n'
    }
    _self_host_clip_artifact_name() { printf 'cac-clip-linux-amd64\n'; }
    _self_stage_release_clip_binary() {
      mkdir -p "$2/staged-clip"
      printf '#!/bin/sh\nexit 0\n' > "$2/staged-clip/cac-clip-linux-amd64"
      chmod 0755 "$2/staged-clip/cac-clip-linux-amd64"
    }
    clip_err=""
    if clip_err="$( ( HOME="$h57_clip" _self_download_latest_stable_release "owner/repo" "$tmp57/clip-dl-tmp" 0 "" ) 2>&1 )"; then
      echo "expected same-version missing cac-clip install failure to exit non-zero" >&2
      exit 1
    fi
    grep -q 'failed to install missing host binary cac-clip-linux-amd64' <<<"$clip_err"
    [[ -z "$(find "$h57_clip/.cac/bin" -name '.cac-clip.tmp.*' -print)" ]]
  )

  # 57f (M-07): _dk_restart_net_only refuses BEFORE Mihomo refresh when main container (running/paused) drifted.
  (
    unset CAC_GATEWAY_IP CAC_MAIN_IP CAC_LAN_SUBNET CAC_SSH_CONTAINER_PORT CAC_ENABLE_SSH CAC_CONTAINER_NAME
    d57_drift="$tmp57/net-drift/docker"
    mkdir -p "$d57_drift/lib"
    cp "$repo_root/docker/lib/dotenv.py" "$d57_drift/lib/dotenv.py"
    cp "$repo_root/docker/docker-compose.yml" "$d57_drift/docker-compose.yml"
    cat > "$d57_drift/.env" <<'EOF'
CAC_GATEWAY_IP=192.168.188.2
CAC_MAIN_IP=192.168.188.20
CAC_SSH_CONTAINER_PORT=2222
CAC_ENABLE_SSH=1
EOF
    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_common.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_env.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_runtime.sh"
    _docker_dir() { printf '%s\n' "$d57_drift"; }
    _dk_init() { _dk_env_file="$d57_drift/.env"; _dk_compose_base=(); return 0; }
    _dk_container_state() { printf 'paused\n'; }
    mihomo_refreshed=0
    _dk_refresh_mihomo_chain_configs() { mihomo_refreshed=1; return 0; }
    _dk_host_docker() {
      if [[ "${1:-}" == "inspect" ]]; then
        [[ "${!#}" == "boris-main" ]] || { echo "unexpected inspect target: ${!#}" >&2; return 1; }
        printf 'ENV:CAC_GATEWAY_IP=192.168.188.2\nENV:CAC_SSH_CONTAINER_PORT=22\nENV:CAC_ENABLE_SSH=1\nIP:192.168.188.10\n'
      fi
    }
    drift_out=""
    if drift_out="$(_dk_restart_net_only 2>&1)"; then
      echo "expected _dk_restart_net_only to fail when paused container SSH port / IP differs from .env" >&2
      exit 1
    fi
    grep -q 'CAC_SSH_CONTAINER_PORT: running=22 vs config=2222' <<<"$drift_out"
    grep -q 'CAC_MAIN_IP: running=192.168.188.10 vs config=192.168.188.20' <<<"$drift_out"
    [[ "$mihomo_refreshed" -eq 0 ]]
  )
)

# 58. Full-codebase audit v0.2.38 regressions:
#     (a) /run/cac-dind mount hardened with noexec,nosuid,nodev in entrypoint.sh & dind-entrypoint.sh
#     (b) direct install.sh re-run after crash verifies preserved backup before deleting it
#     (c) _dk_cmd_rebuild succeeds for mihomo-chain under set -euo pipefail (no unbound override_workspace)
#     (d) _secure_https_download refuses cross-origin Gitea asset URLs before transmitting GITEA_TOKEN
#     (e) net-entrypoint.sh install_killswitch supports CAC_EBPF_TPROXY=1 & fails closed on invalid mark
(
  tmp58="$(mktemp -d)"
  trap 'chmod -R u+rwX "$tmp58" 2>/dev/null || true; rm -rf "$tmp58"' EXIT

  # 58a (#1): harden_workspace_mount Python selector emits noexec,nosuid,nodev for /run/cac-dind
  # while continuing to skip /run/cac-secrets and /run/sshd.
  (
    grep -q 'mount -o remount,bind,noexec,nosuid,nodev "\$CAC_DIND_SOCK_DIR"' "$repo_root/docker/dind-entrypoint.sh"
    python3 - "$repo_root/docker/entrypoint.sh" "$tmp58" <<'PY'
import os, re, sys
src = open(sys.argv[1], encoding="utf-8").read()
tmp = sys.argv[2]
m = re.search(r'harden_workspace_mount\(\).*?<<\x27PY\x27.*?\n(.*?)\nPY\n', src, re.S)
assert m, "harden_workspace_mount python snippet not found"
snippet = m.group(1)

fake_dind = os.path.join(tmp, "run-cac-dind")
fake_sec = os.path.join(tmp, "run-cac-secrets")
fake_ws = os.path.join(tmp, "workspace")
for p in (fake_dind, fake_sec, fake_ws):
    os.makedirs(p, exist_ok=True)

mountinfo = (
    f"357 343 0:38 /vol /run/cac-dind rw,noatime master:69 - btrfs /dev/sda1 rw\n"
    f"358 343 0:38 /sec /run/cac-secrets ro,relatime - tmpfs tmpfs ro\n"
    f"359 343 0:38 /ws /workspace rw,relatime - ext4 /dev/sda1 rw\n"
)
# Patch open('/proc/self/mountinfo') and os.path.exists/islink cleanly in isolated namespace.
import io
orig_open = open
def fake_open(path, *a, **kw):
    if path == "/proc/self/mountinfo":
        return io.StringIO(mountinfo)
    return orig_open(path, *a, **kw)

out_lines = []
ns = {
    "__builtins__": {**__builtins__.__dict__, "open": fake_open, "print": lambda *a: out_lines.append(" ".join(str(x) for x in a))},
}
orig_exists = os.path.exists
orig_islink = os.path.islink
orig_isdir = os.path.isdir
os.path.exists = lambda p: p in ("/run/cac-dind", "/run/cac-secrets", "/workspace") or orig_exists(p)
os.path.islink = lambda p: False if p in ("/run/cac-dind", "/run/cac-secrets", "/workspace") else orig_islink(p)
os.path.isdir = lambda p: True if p in ("/run/cac-dind", "/run/cac-secrets", "/workspace") else orig_isdir(p)
try:
    exec(snippet, ns)
finally:
    os.path.exists = orig_exists
    os.path.islink = orig_islink
    os.path.isdir = orig_isdir

rows = dict((line.split("\t")[2], line.split("\t")[1]) for line in out_lines)
assert "/run/cac-dind" in rows, f"/run/cac-dind missing from hardened mounts: {rows}"
dind_flags = set(rows["/run/cac-dind"].split(","))
assert {"noexec", "nosuid", "nodev", "noatime"} <= dind_flags, f"unexpected flags for /run/cac-dind: {dind_flags}"
assert "/run/cac-secrets" not in rows, f"/run/cac-secrets must stay skipped: {rows}"
assert "/workspace" in rows and {"nosuid", "nodev"} <= set(rows["/workspace"].split(","))
PY
  )

  # 58b (#2): Direct install.sh re-run after interrupted rollback (reused_backup=1 with ~/.cac/docker missing)
  # MUST fail verify_preserved_backup and restore user state from backup instead of deleting the backup.
  (
    h58_rec="$tmp58/recover-rerun"
    mkdir -p "$h58_rec/.cac/source/docker" "$h58_rec/.cac/bin"
    bk58="$h58_rec/.cac/.upgrade-backup.crashed"
    mkdir -p "$bk58/source/docker" "$bk58/docker-dir/data" "$bk58/docker-dir/.secrets"
    printf 'PROXY_URI=socks5://198.51.100.77:1080\n' > "$bk58/docker-dir/.env"
    printf 'precious-session\n' > "$bk58/docker-dir/data/session.txt"
    printf 'CAC_SSH_PASSWORD=secret\n' > "$bk58/docker-dir/.secrets/cac.env"
    printf '1\n' > "$bk58/docker-non-in-place"
    printf '1\n' > "$bk58/backup-complete"
    printf '1\n' > "$bk58/has-cac-entry"
    ln -s "$h58_rec/.cac/source/cac" "$bk58/cac-entry"
    cp -R "$repo_root/src" "$bk58/source/src"
    cp "$repo_root/cac" "$bk58/source/cac"
    cp "$repo_root/docker/lib/preserved_state.py" "$bk58/source/docker/preserved_state.py"
    mkdir -p "$bk58/source/docker/lib"
    cp "$repo_root/docker/lib/preserved_state.py" "$bk58/source/docker/lib/preserved_state.py"
    # Build real preserved-manifest.json matching the pre-crash backup state.
    python3 "$repo_root/docker/lib/preserved_state.py" plan \
      --source-dir "$h58_rec/.cac/source" \
      --docker-dir "$bk58/docker-dir" \
      --manifest-out "$bk58/preserved-manifest.json" \
      --excludes-out "$bk58/preserved-excludes.txt" \
      --rsync-args-out "$bk58/preserved-rsync-args.txt" >/dev/null
    cat > "$h58_rec/.cac/.install-state" <<EOF
PID=999999
STAGE=rolling_back
BACKUP_DIR=${bk58}
EOF
    # Notice ~/.cac/docker does NOT exist (simulating crash mid-rollback after rm ~/.cac/docker).
    if HOME="$h58_rec" bash "$repo_root/install.sh" --yes >/dev/null 2>&1; then
      echo "expected install.sh to fail verify_preserved_backup and trigger rollback instead of deleting backup" >&2
      exit 1
    fi
    [[ -f "$h58_rec/.cac/docker/.env" ]]
    grep -q '198.51.100.77:1080' "$h58_rec/.cac/docker/.env"
    [[ "$(cat "$h58_rec/.cac/docker/data/session.txt")" == "precious-session" ]]
    [[ ! -e "$h58_rec/.cac/.install-state" ]]
  )

  # 58c (#5): _dk_cmd_rebuild with mihomo-chain succeeds under set -euo pipefail (no unbound override_workspace).
  (
    d58_reb="$tmp58/rebuild-mihomo/docker"
    mkdir -p "$d58_reb/lib"
    cp "$repo_root/docker/lib/dotenv.py" "$d58_reb/lib/dotenv.py"
    cp "$repo_root/docker/docker-compose.yml" "$d58_reb/docker-compose.yml"
    printf 'proxies: []\n' > "$tmp58/chain.yaml"
    cat > "$d58_reb/.env" <<EOF
CAC_PROXY_CONFIG_KIND='mihomo-chain'
CAC_PROXY_CHAIN_SOURCE='${tmp58}/chain.yaml'
CAC_DOCKER_BUILD_LOCAL='0'
EOF
    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_common.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_env.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker_runtime.sh"
    # shellcheck disable=SC1091
    source "$repo_root/src/cmd_docker.sh"
    _docker_dir() { printf '%s\n' "$d58_reb"; }
    _dk_init() { _dk_env_file="$d58_reb/.env"; _dk_compose_base=(); return 0; }
    _dk_container_state() { printf 'running\n'; }
    _dk_inspect_running_workspace() { printf '%s\n' "$tmp58"; }
    _dk_host_docker() { return 0; }
    _dk_cmd_create() { return 0; }
    _dk_refresh_mihomo_chain_configs() { return 0; }
    _dk_prepare_host_ports() { return 0; }
    compose_recreated=0
    _dk_compose() {
      if [[ "${1:-}" == "up" ]]; then
        compose_recreated=1
      fi
      return 0
    }
    _dk_wait_runtime_ready() { return 0; }
    _dk_cmd_rebuild >/dev/null
    [[ "$compose_recreated" -eq 1 ]]
  )

  # 58d (#7): _secure_https_download in utils.sh and install-lan.sh refuses cross-origin asset URLs
  # before making any network connection when expected_origin_url differs.
  (
    # shellcheck disable=SC1091
    source "$repo_root/src/utils.sh"
    cross_err=""
    if cross_err="$(_secure_https_download "https://evil.example/asset.zip" "$tmp58/out.zip" "Authorization: token secret-pat" "" "1" "https://gitea.internal/org/repo" 2>&1)"; then
      echo "expected utils.sh _secure_https_download to block cross-origin URL" >&2
      exit 1
    fi
    grep -q 'refusing cross-origin HTTPS download' <<<"$cross_err"
    [[ ! -e "$tmp58/out.zip" ]]

    # Also verify standalone scripts/install-lan.sh fallback _secure_https_download helper.
    lan_helper_err=""
    if lan_helper_err="$(python3 - "$repo_root/scripts/install-lan.sh" "$tmp58/out2.zip" <<'PY' 2>&1
import re, subprocess, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'  _secure_https_download\(\) \{\n(.*?)\n  \}\n', src, re.S)
assert m, "install-lan.sh _secure_https_download not found"
fn = "_secure_https_download() {\n" + m.group(1) + "\n}\n"
cmd = fn + f'_secure_https_download "https://cdn.evil.test/cac.zip" "{sys.argv[2]}" "Authorization: token secret-pat" "" "1" "https://gitea.internal/org/repo"\n'
res = subprocess.run(["bash", "-euo", "pipefail", "-c", cmd], capture_output=True, text=True)
sys.stderr.write(res.stderr)
raise SystemExit(res.returncode)
PY
    )"; then
      echo "expected install-lan.sh _secure_https_download to block cross-origin URL" >&2
      exit 1
    fi
    grep -q 'refusing cross-origin HTTPS download' <<<"$lan_helper_err"
  )

  # 58e (#12): net-entrypoint.sh install_killswitch emits TPROXY input allow rule when CAC_EBPF_TPROXY=1
  # and rejects invalid CAC_EBPF_TPROXY_MARK values fail-closed.
  (
    nft_captured="$tmp58/nft-killswitch.txt"
    python3 - "$repo_root/docker/net-entrypoint.sh" "$nft_captured" <<'PY'
import re, subprocess, sys
src = open(sys.argv[1], encoding="utf-8").read()
out_path = sys.argv[2]
m = re.search(r'(^install_killswitch\(\) \{.*?Gateway forward kill-switch verification failed.*?\n^\})', src, re.M | re.S)
assert m, "install_killswitch not found"
fn = m.group(1)
harness = f"""
set -euo pipefail
CAC_GATEWAY_IP=192.168.188.2
CAC_LAN_SUBNET=192.168.188.0/24
CAC_ENABLE_SSH=0
CAC_ENABLE_DIND=0
CAC_EBPF_TPROXY=1
CAC_EBPF_TPROXY_MARK=0x2080
iface_for_ip() {{ echo eth1; }}
nft() {{
  if [[ "${{1:-}}" == "-f" ]]; then
    cat > "{out_path}"
  fi
  return 0
}}
{fn}
install_killswitch
"""
subprocess.run(["bash", "-c", harness], check=True)
rules = open(out_path, encoding="utf-8").read()
assert "meta l4proto tcp meta mark 0x2080 socket transparent 1 accept" in rules, rules

bad_harness = harness.replace("CAC_EBPF_TPROXY_MARK=0x2080", "CAC_EBPF_TPROXY_MARK='0x2080; drop'")
res = subprocess.run(["bash", "-c", bad_harness], capture_output=True, text=True)
assert res.returncode != 0 and "Invalid CAC_EBPF_TPROXY_MARK" in res.stderr, (res.returncode, res.stderr)
PY
  )
)

# 59. Codex v0.2.38 audit regression suite (H2 install lock, H3 package-source whitelist, H4 secrets dir safety, M1 Mihomo refresh fail-closed).
(
  set -euo pipefail
  tmp59="$tmp_dir/codex38"
  mkdir -p "$tmp59"

  # 59a (H2): Atomic cross-process install/upgrade/recovery lock blocks concurrent install.sh,
  # cac self upgrade, cac --recover-upgrade, and normal cac execution, while reclaiming stale dead-PID locks.
  (
    h2_home="$tmp59/h2-home"
    mkdir -p "$h2_home"
    HOME="$h2_home" bash "$repo_root/install.sh" --yes >/dev/null

    # Simulate a live upgrade holder process matching install_pid_is_live (*cac*).
    bash -c 'exec -a cac-upgrade-holder sleep 30' &
    holder_pid=$!
    trap 'kill "$holder_pid" 2>/dev/null || true' EXIT

    mkdir -p "$h2_home/.cac/.install.lock"
    printf '%s\n' "$holder_pid" > "$h2_home/.cac/.install.lock/pid"

    # 1) Direct install.sh must fail while lock is held.
    lock_err=""
    if lock_err="$(HOME="$h2_home" bash "$repo_root/install.sh" --yes 2>&1)"; then
      echo "expected direct install.sh to fail while install lock is held" >&2
      exit 1
    fi
    grep -q 'currently in progress' <<<"$lock_err"

    # 2) cac --recover-upgrade must also fail while lock is held.
    rec_err=""
    if rec_err="$(HOME="$h2_home" "$h2_home/.cac/bin/cac" --recover-upgrade 2>&1)"; then
      echo "expected cac --recover-upgrade to fail while install lock is held" >&2
      exit 1
    fi
    grep -q 'currently in progress' <<<"$rec_err"

    # 3) Normal cac invocation must fail while lock is held (even before .install-state exists).
    cli_err=""
    if cli_err="$(HOME="$h2_home" "$h2_home/.cac/bin/cac" docker help 2>&1)"; then
      echo "expected normal cac command to fail while install lock is held" >&2
      exit 1
    fi
    grep -q 'currently in progress' <<<"$cli_err"

    # 4) _self_cmd_upgrade must fail while lock is held.
    self_err=""
    if self_err="$(HOME="$h2_home" bash -euo pipefail -c "
      export CAC_ROOT='$repo_root'
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_self.sh'
      _self_cmd_upgrade '$repo_root'
    " 2>&1)"; then
      echo "expected _self_cmd_upgrade to fail while install lock is held" >&2
      exit 1
    fi
    grep -q 'currently in progress' <<<"$self_err"

    # 5) After holder dies, stale lock is atomically reclaimed and direct install succeeds cleanly.
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    HOME="$h2_home" bash "$repo_root/install.sh" --yes >/dev/null
    [[ ! -d "$h2_home/.cac/.install.lock" ]]
  )

  # 59b (H3): scripts/package-source.sh uses Git tracked-file whitelist (and dynamic exclusions in non-git fallback),
  # never leaking custom CAC_DATA, custom CAC_DOCKER_SECRETS_DIR, or docker/.env.lock.
  (
    h3_git="$tmp59/h3-git-repo"
    h3_nongit="$tmp59/h3-nongit-tree"
    h3_out1="$tmp59/h3-out-git"
    h3_out2="$tmp59/h3-out-nongit"
    mkdir -p "$h3_git/scripts" "$h3_git/docker/lib" "$h3_out1" "$h3_out2"
    cp "$repo_root/scripts/package-source.sh" "$h3_git/scripts/"
    cp "$repo_root/docker/lib/dotenv.py" "$repo_root/docker/lib/sync_tree.py" "$h3_git/docker/lib/"
    printf '#!/usr/bin/env bash\necho ok\n' > "$h3_git/cac"
    chmod +x "$h3_git/cac"
    printf 'PROXY_URI=\n' > "$h3_git/docker/.env.example"
    git -C "$h3_git" init -q
    git -C "$h3_git" -c user.name=test -c user.email=test@example.com add cac scripts/package-source.sh docker/lib/dotenv.py docker/lib/sync_tree.py docker/.env.example
    git -C "$h3_git" -c user.name=test -c user.email=test@example.com commit -q -m init

    # Plant untracked custom CAC_DATA, custom CAC_DOCKER_SECRETS_DIR, and docker/.env.lock.
    mkdir -p "$h3_git/docker/local-state" "$h3_git/docker/private-runtime"
    printf 'CAC_DATA=./local-state\nCAC_DOCKER_SECRETS_DIR=./private-runtime\nPROXY_URI=socks5://127.0.0.1:1080\n' > "$h3_git/docker/.env"
    printf 'secret-token\n' > "$h3_git/docker/private-runtime/net.env"
    printf 'ssh-private-key\n' > "$h3_git/docker/local-state/id_ed25519"
    : > "$h3_git/docker/.env.lock"

    OUT_DIR="$h3_out1" PKG_VERSION="v0.0.1-h3git" bash "$h3_git/scripts/package-source.sh" >/dev/null
    python3 - "$h3_out1/cac-docker-claude-source-v0.0.1-h3git.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    names = zf.namelist()
assert any(n.endswith("/docker/.env.example") for n in names), names
for bad in ("local-state", "private-runtime", "docker/.env.lock", "id_ed25519", "net.env"):
    assert not any(bad in n for n in names), f"leaked {bad} in {names}"
assert not any(n.endswith("/docker/.env") for n in names), names
PY

    # Also test non-Git fallback copy (no .git directory): dynamic exclusions must still drop custom dirs and .env.lock.
    cp -R "$h3_git" "$h3_nongit"
    rm -rf "$h3_nongit/.git"
    OUT_DIR="$h3_out2" PKG_VERSION="v0.0.1-h3nogit" bash "$h3_nongit/scripts/package-source.sh" >/dev/null
    python3 - "$h3_out2/cac-docker-claude-source-v0.0.1-h3nogit.zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    names = zf.namelist()
assert any(n.endswith("/docker/.env.example") for n in names), names
for bad in ("local-state", "private-runtime", "docker/.env.lock", "id_ed25519", "net.env"):
    assert not any(bad in n for n in names), f"leaked {bad} in {names}"
assert not any(n.endswith("/docker/.env") for n in names), names
PY
  )

  # 59c (H4): _dk_sync_secret_files enforces safe path checks, refuses symlinks, refuses non-empty
  # unowned directories without chmodding them, and never rmtree's a directory named net.env/cac.env.
  (
    h4_dir="$tmp59/h4"
    h4_docker="$h4_dir/docker"
    mkdir -p "$h4_docker/lib" "$h4_dir/shared-proj" "$h4_dir/real-target"
    cp "$repo_root/docker/lib/dotenv.py" "$h4_docker/lib/"
    touch "$h4_docker/docker-compose.yml" "$h4_docker/.env"
    printf 'user-file\n' > "$h4_dir/shared-proj/important.txt"
    chmod 0755 "$h4_dir/shared-proj"
    ln -s "$h4_dir/real-target" "$h4_dir/link-secrets"

    h4_home="$h4_dir/home"
    mkdir -p "$h4_home"

    # 1) Refuses $HOME without modifying permissions.
    if HOME="$h4_home" CAC_DOCKER_DIR="$h4_docker" CAC_DOCKER_SECRETS_DIR="$h4_home" bash -euo pipefail -c "
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      _dk_env_file='$h4_docker/.env'
      _dk_sync_secret_files
    " >/dev/null 2>&1; then
      echo "expected _dk_sync_secret_files to refuse HOME" >&2
      exit 1
    fi

    # 2) Refuses symlink secrets dir without unlinking it.
    if HOME="$h4_home" CAC_DOCKER_DIR="$h4_docker" CAC_DOCKER_SECRETS_DIR="$h4_dir/link-secrets" bash -euo pipefail -c "
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      _dk_env_file='$h4_docker/.env'
      _dk_sync_secret_files
    " >/dev/null 2>&1; then
      echo "expected _dk_sync_secret_files to refuse symlink secrets dir" >&2
      exit 1
    fi
    [[ -L "$h4_dir/link-secrets" ]]

    # 3) Refuses non-empty unowned shared directory without modifying its 0755 mode or deleting contents.
    if HOME="$h4_home" CAC_DOCKER_DIR="$h4_docker" CAC_DOCKER_SECRETS_DIR="$h4_dir/shared-proj" bash -euo pipefail -c "
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      _dk_env_file='$h4_docker/.env'
      _dk_sync_secret_files
    " >/dev/null 2>&1; then
      echo "expected _dk_sync_secret_files to refuse non-empty unowned directory" >&2
      exit 1
    fi
    [[ "$(stat -c %a "$h4_dir/shared-proj" 2>/dev/null || stat -f %Lp "$h4_dir/shared-proj")" == "755" ]]
    [[ -f "$h4_dir/shared-proj/important.txt" ]]

    # 4) Refuses directory at net.env inside an owned secrets dir instead of rmtree'ing it.
    mkdir -p "$h4_dir/owned-secrets/net.env"
    printf 'keep\n' > "$h4_dir/owned-secrets/net.env/precious.txt"
    printf 'cac-docker-claude secrets directory\n' > "$h4_dir/owned-secrets/.cac-secrets-dir"
    if HOME="$h4_home" CAC_DOCKER_DIR="$h4_docker" CAC_DOCKER_SECRETS_DIR="$h4_dir/owned-secrets" bash -euo pipefail -c "
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      _dk_env_file='$h4_docker/.env'
      _dk_sync_secret_files
    " >/dev/null 2>&1; then
      echo "expected _dk_sync_secret_files to refuse directory at net.env" >&2
      exit 1
    fi
    [[ -f "$h4_dir/owned-secrets/net.env/precious.txt" ]]

    # 5) Clean custom secrets dir succeeds, writes ownership marker and 0600 net.env/cac.env.
    HOME="$h4_home" CAC_DOCKER_DIR="$h4_docker" CAC_DOCKER_SECRETS_DIR="$h4_dir/clean-secrets" PROXY_URI="socks5://127.0.0.1:1080" bash -euo pipefail -c "
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      _dk_env_file='$h4_docker/.env'
      _dk_sync_secret_files
    "
    [[ -f "$h4_dir/clean-secrets/.cac-secrets-dir" ]]
    [[ -f "$h4_dir/clean-secrets/net.env" ]]
    [[ -f "$h4_dir/clean-secrets/cac.env" ]]
  )

  # 59d (M1): Both _dk_cmd_start and _dk_cmd_rebuild fail closed when Mihomo YAML source exists
  # and _dk_refresh_mihomo_chain_configs fails (never starting/recreating with stale cached config).
  (
    m1_dir="$tmp59/m1"
    mkdir -p "$m1_dir/docker" "$m1_dir/ws"
    touch "$m1_dir/docker/docker-compose.yml"
    printf 'bad: [yaml\n' > "$m1_dir/chain.yaml"
    cat > "$m1_dir/docker/.env" <<EOF
PROXY_URI=mihomo-chain://generated
CAC_PROXY_CONFIG_KIND=mihomo-chain
CAC_PROXY_CHAIN_SOURCE=$m1_dir/chain.yaml
CAC_SINGBOX_CONFIG_B64=e30=
CAC_DATA=$m1_dir/data
EOF
    mkdir -p "$m1_dir/data"

    # 1) _dk_cmd_start must abort before calling _dk_compose when refresh fails.
    m1_start_err=""
    if m1_start_err="$(CAC_DOCKER_DIR="$m1_dir/docker" CAC_WORKSPACE_HOST="$m1_dir/ws" bash -euo pipefail -c "
      export CAC_ROOT='$repo_root'
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      source '$repo_root/src/cmd_docker_env.sh'
      source '$repo_root/src/cmd_docker_runtime.sh'
      source '$repo_root/src/cmd_docker_dind.sh'
      source '$repo_root/src/cmd_docker.sh'
      _dk_init() { _dk_env_file='$m1_dir/docker/.env'; }
      _dk_container_state() { echo missing; }
      _dk_net_state() { echo missing; }
      _dk_dind_enabled() { return 1; }
      _dk_refresh_mihomo_chain_configs() { return 1; }
      _dk_compose() { echo 'BUG:compose-called-on-start'; return 0; }
      _dk_cmd_start '$m1_dir/ws'
    " 2>&1)"; then
      echo "expected _dk_cmd_start to fail closed when Mihomo refresh fails" >&2
      exit 1
    fi
    grep -q 'refusing to start with stale cached config' <<<"$m1_start_err"
    if grep -q 'BUG:compose-called-on-start' <<<"$m1_start_err"; then exit 1; fi

    # 2) _dk_cmd_rebuild must also abort before recreating container when refresh fails.
    m1_rebuild_err=""
    if m1_rebuild_err="$(CAC_DOCKER_DIR="$m1_dir/docker" CAC_WORKSPACE_HOST="$m1_dir/ws" bash -euo pipefail -c "
      export CAC_ROOT='$repo_root'
      source '$repo_root/src/utils.sh'
      source '$repo_root/src/cmd_docker_common.sh'
      source '$repo_root/src/cmd_docker_env.sh'
      source '$repo_root/src/cmd_docker_runtime.sh'
      source '$repo_root/src/cmd_docker_dind.sh'
      source '$repo_root/src/cmd_docker.sh'
      _dk_init() { _dk_env_file='$m1_dir/docker/.env'; }
      _dk_container_state() { echo running; }
      _dk_workspace_host_mounted() { echo '$m1_dir/ws'; }
      _dk_workspace_host_abs() { echo '$m1_dir/ws'; }
      _dk_preserve_existing_compose_project() { _dk_preserved_compose_project=cac; return 0; }
      _dk_should_build_local() { return 1; }
      _dk_cmd_create() { return 0; }
      _dk_refresh_mihomo_chain_configs() { return 1; }
      _dk_compose() { echo 'BUG:compose-called-on-rebuild'; return 0; }
      _dk_cmd_rebuild
    " 2>&1)"; then
      echo "expected _dk_cmd_rebuild to fail closed when Mihomo refresh fails" >&2
      exit 1
    fi
    grep -q 'refusing to recreate container with stale cached config' <<<"$m1_rebuild_err"
    if grep -q 'BUG:compose-called-on-rebuild' <<<"$m1_rebuild_err"; then exit 1; fi
  )

  # 57. v0.2.41 Codex review fixes: symlinked .env cache invalidation, parent-shell stat flavor cache,
  # and exact {{.Name}}:service matching in _dk_existing_compose_project.
  (
    v41_dir="$tmp_dir/v0241-checks"
    mkdir -p "$v41_dir/docker/lib"
    cp "$repo_root/docker/lib/dotenv.py" "$v41_dir/docker/lib/dotenv.py"
    touch "$v41_dir/docker/docker-compose.yml"
    printf 'CAC_TEST_VAL=first-target\n' > "$v41_dir/env-a"
    printf 'CAC_TEST_VAL=second-target-updated\n' > "$v41_dir/env-b"
    ln -s "$v41_dir/env-a" "$v41_dir/docker/.env"
    _dk_env_file="$v41_dir/docker/.env"
    _dk_env_stat_flavor=""
    _dk_env_cache_clear
    [[ "$(_dk_read_env CAC_TEST_VAL)" == "first-target" ]]
    # Warm in parent shell via _dk_env_cache_ensure and verify _dk_env_stat_flavor persists.
    _dk_env_cache_ensure "$_dk_env_file"
    [[ -n "$_dk_env_stat_flavor" ]]
    [[ -n "$_dk_env_cache_sig" ]]
    # A warm read must work without invoking the parser again.
    ( _dk_env_tool_into() { return 1; }; [[ "$(_dk_read_env CAC_TEST_VAL)" == "first-target" ]] )
    # Retarget symlink to env-b -> stat -L detects target change and invalidates cache.
    ln -sfn "$v41_dir/env-b" "$v41_dir/docker/.env"
    _dk_env_cache_ensure "$_dk_env_file"
    [[ "${_DK_ENV_CACHE_VAL_CAC_TEST_VAL:-}" == "second-target-updated" ]]

    # Mismatched container name vs service label (boris-main claiming service 'net') must be ignored.
    _docker_dir() { printf '%s/docker\n' "$v41_dir"; }
    _dk_host_docker() {
      [[ "${1:-}" == "inspect" ]] && printf '/boris-main|spoofed-proj|net|%s/docker|%s/docker/docker-compose.yml\n' "$v41_dir" "$v41_dir"
    }
    [[ -z "$(_dk_existing_compose_project)" ]]
  )
)

# 60. Runtime performance & bug-fix regressions:
#     (a) zero-fork /proc/self/status umask repair in bash-env.sh, runtime.env, root.env
#     (b) runtime shims (cat multi-file/flag/stdin/argv0, uname $HOSTTYPE, id fast-path & /etc/group)
#     (c) apply_lan_mac non-empty UDP ARP refresh probe
#     (d) NODE_COMPILE_CACHE prefers XDG_RUNTIME_DIR over VirtioFS HOME
#     (e) port forwarder uses socat fast-path with python3 fallback
(
  set -euo pipefail
  t60="$tmp_dir/perf-fixes-60"
  mkdir -p "$t60/cac" "$t60/env"

  # (a) bash-env.sh umask 0000 -> 0022 repair and non-zero umask 0077 preservation
  cat > "$t60/env/runtime.env" <<'EOF'
export CAC_RUNTIME_USER='cherny'
EOF
  python3 - "$repo_root/docker/entrypoint.sh" "$t60/env" <<'PY'
import re, sys
text = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r'cat > "\$\{CAC_SYSTEM_ENV_DIR\}/bash-env\.sh" <<EOF\n(.*?)\nEOF', text, re.S)
assert m, "bash-env.sh template missing"
rendered = m.group(1)
rendered = rendered.replace("${CAC_SYSTEM_RUNTIME_ENV_FILE}", f"{sys.argv[2]}/runtime.env")
rendered = rendered.replace(r"\${", "${").replace(r"\$(", "$(")
open(f"{sys.argv[2]}/bash-env.sh", "w", encoding="utf-8").write(rendered + "\n")
PY
  got_u0="$(CAC_RUNTIME_USER=cherny BASH_ENV="$t60/env/bash-env.sh" bash -c 'umask 0000; bash -c umask')"
  [[ "$got_u0" == "0022" ]]
  got_u77="$(CAC_RUNTIME_USER=cherny BASH_ENV="$t60/env/bash-env.sh" bash -c 'umask 0077; bash -c umask')"
  [[ "$got_u77" == "0077" ]]

  # (b) write_runtime_shims: cat multi-file/flags/stdin/argv0/virtual-spoof, uname, id
  bash -euo pipefail -c '
    source "$1" --source-only
    CAC_DIR="$2"
    write_runtime_shims
  ' _ "$repo_root/docker/entrypoint.sh" "$t60/cac"
  shim="$t60/cac/shim-bin"
  printf 'alpha\n' > "$t60/a.txt"
  printf 'beta\n' > "$t60/b.txt"
  ln -s /etc/hostname "$t60/link-host"

  # cat: 0-arg stdin, 1 file, 2 files, -n flag, virtual file, symlink-to-virtual, argv0 error prefix
  [[ "$(printf 'hi\n' | "$shim/cat")" == "hi" ]]
  [[ "$("$shim/cat" "$t60/a.txt")" == "alpha" ]]
  [[ "$("$shim/cat" "$t60/a.txt" "$t60/b.txt")" == $'alpha\nbeta' ]]
  [[ "$("$shim/cat" -n "$t60/a.txt")" == *"1"*"alpha" ]]
  [[ "$(CAC_HOSTNAME=shim-host-60 "$shim/cat" /etc/hostname)" == "shim-host-60" ]]
  [[ "$(CAC_HOSTNAME=shim-host-60 "$shim/cat" "$t60/link-host")" == "shim-host-60" ]]
  [[ "$(CAC_HOSTNAME=shim-host-60 "$shim/cat" -n /etc/hostname "$t60/a.txt")" == *"shim-host-60"*"alpha"* ]]
  miss_err="$("$shim/cat" "$t60/no-such-file" 2>&1 || true)"
  [[ "$miss_err" == cat:* ]]

  # uname & id shims
  got_un="$(CAC_HOSTNAME=shim-host-60 CAC_OS_RELEASE=6.6.31-test CAC_KERNEL_VERSION='#1 SMP TEST' "$shim/uname" -s -n -r -m)"
  [[ "$got_un" == "Linux shim-host-60 6.6.31-test "* ]]
  [[ "$(CAC_UID=1234 CAC_GID=5678 CAC_USERNAME=alice "$shim/id" -u)" == "1234" ]]
  [[ "$(CAC_UID=1234 CAC_GID=5678 CAC_USERNAME=alice "$shim/id" -g)" == "5678" ]]
  [[ "$(CAC_UID=1234 CAC_GID=5678 CAC_USERNAME=alice "$shim/id" -un)" == "alice" ]]
  got_gn0="$(CAC_UID=1234 CAC_GID=0 CAC_USERNAME=alice "$shim/id" -gn)"
  [[ "$got_gn0" == "root" || "$got_gn0" == "wheel" ]]

  # (c) apply_lan_mac sends a non-empty UDP byte so kernel emits ARP/UDP packet
  _lan_mac_fn="$(awk '/^apply_lan_mac\(\)/,/^}/' "$repo_root/docker/entrypoint.sh")"
  grep -Fq '/dev/udp/${CAC_GATEWAY_IP}/9"' <<<"$_lan_mac_fn"
  grep -Fq "printf '\\0' >&3" <<<"$_lan_mac_fn"

  # (d) NODE_COMPILE_CACHE prefers XDG_RUNTIME_DIR over HOME/.cache
  grep -Fq 'export NODE_COMPILE_CACHE="${NODE_COMPILE_CACHE:-${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}}/node-compile-cache}"' "$repo_root/docker/entrypoint.sh"

  # (e) _dk_port_forward uses socat fast-path with python3 fallback
  grep -Fq 'command -v socat' "$repo_root/src/cmd_docker_ports.sh"
  grep -Fq 'exec python3 -c' "$repo_root/src/cmd_docker_ports.sh"
)

# 61. Docker call deduplication & five-state parity (healthy, starting, unhealthy, not created, DinD off):
#     (a) _dk_cmd_status / _dk_cmd_net_status / _dk_cmd_start subcommand call counts
#     (b) partial missing containers preserve existing services' fields
#     (c) missing service is never misjudged healthy; starting/unhealthy/not-created/DinD-off parity
#     (d) running image update warning & read-only cache invalidation on config/image mutation
(
  set -euo pipefail
  t61="$tmp_dir/docker-dedup-61"
  mkdir -p "$t61/docker/lib" "$t61/data/home/cherny" "$t61/data/root" "$t61/ws"
  cp "$repo_root/docker/docker-compose.yml" "$repo_root/docker/docker-compose.no-ssh.yml" "$t61/docker/"
  cp "$repo_root/docker/lib/dotenv.py" "$t61/docker/lib/"
  cat > "$t61/docker/.env" <<EOF
PROXY_URI=socks5h://127.0.0.1:17890
CAC_PROXY_CONFIG_KIND=uri
CAC_DOCKER_PLATFORM=linux/arm64
CAC_DOCKER_IMAGE=test/ws:v1
CAC_NET_IMAGE=test/net:v1
CAC_DIND_IMAGE=test/dind:v1
CAC_DIND_ROOTLESS_IMAGE=test/dind-rl:v1
CAC_CONTAINER_NAME=t61-main
CAC_NET_CONTAINER_NAME=t61-net
CAC_DIND_CONTAINER_NAME=t61-dind
CAC_ENABLE_SSH=0
CAC_ENABLE_DIND=1
CAC_DIND_MODE=rootless
CAC_DOCKER_BUILD_LOCAL=0
CAC_DATA=$t61/data
CAC_FAKE_USER=cherny
CAC_FAKE_HOME=/home/cherny
CAC_CLIP_AUTOSTART=0
COMPOSE_PROJECT_NAME=t61proj
EOF

  # (a) & (b) Call-counting + five states for _dk_cmd_status and _dk_cmd_net_status
  run_status_case() {
    local mode="$1" dind_on="$2"
    local call_log="$t61/calls-${mode}-${dind_on}.log"
    : > "$call_log"
    (
      _docker_dir() { printf '%s\n' "$t61/docker"; }
      _dk_env_file="$t61/docker/.env"
      _dk_compose_base=(-f "$t61/docker/docker-compose.yml")
      export CAC_ENABLE_DIND="$dind_on" CAC_ENABLE_CPP=0 CAC_DOCKER_PLATFORM=linux/arm64 CAC_CLIP_AUTOSTART=0
      _dk_clip_host_has_desktop() { return 1; }
      _dk_port_list() { :; }
      _dk_compose() {
        printf 'compose %s\n' "${1:-}" >> "$call_log"
        if [[ "${1:-}" == "exec" ]]; then
          printf 'BACKEND=active (sing-box + tun0)\nKS=enforced (forward drop)\nV6=blocked\n'
          return 0
        fi
        return 0
      }
      _dk_host_docker() {
        if [[ "${1:-}" == "image" && "${2:-}" == "inspect" ]]; then
          printf 'image inspect\n' >> "$call_log"
          printf 'sha256:aaa111|linux/arm64|test/ws:v1,|\n'
          printf 'sha256:bbb222|linux/arm64|test/net:v1,|\n'
          return 0
        fi
        if [[ "${1:-}" == "inspect" ]]; then
          printf 'inspect\n' >> "$call_log"
          case "$mode" in
            healthy)
              printf '/t61-main|cac|running|healthy|sha256:aaa111|test/ws:v1|%s/ws\n' "$t61"
              printf '/t61-net|net|running|healthy|sha256:bbb222|test/net:v1|\n'
              [[ "$dind_on" == "1" ]] && printf '/t61-dind|dind|running|healthy|sha256:ccc333|test/dind-rl:v1|\n'
              ;;
            starting)
              printf '/t61-main|cac|running|starting|sha256:aaa111|test/ws:v1|%s/ws\n' "$t61"
              printf '/t61-net|net|running|healthy|sha256:bbb222|test/net:v1|\n'
              [[ "$dind_on" == "1" ]] && printf '/t61-dind|dind|running|starting|sha256:ccc333|test/dind-rl:v1|\n'
              ;;
            unhealthy)
              printf '/t61-main|cac|running|unhealthy|sha256:aaa111|test/ws:v1|%s/ws\n' "$t61"
              printf '/t61-net|net|running|healthy|sha256:bbb222|test/net:v1|\n'
              [[ "$dind_on" == "1" ]] && printf '/t61-dind|dind|running|unhealthy|sha256:ccc333|test/dind-rl:v1|\n'
              ;;
            partial_missing)
              # Only main exists; net and dind are missing -> Docker exits 1 after printing existing rows
              printf '/t61-main|cac|running|healthy|sha256:aaa111|test/ws:v1|%s/ws\n' "$t61"
              return 1
              ;;
            not_created)
              return 1
              ;;
          esac
          return 0
        fi
        printf '%s\n' "${1:-}" >> "$call_log"
      }
      st_out="$(_dk_cmd_status)"
      [[ "$(grep -cx 'inspect' "$call_log" || true)" == "1" ]]
      [[ "$(grep -cx 'image inspect' "$call_log" || true)" == "1" ]]
      [[ "$(grep -c '^compose ' "$call_log" || true)" == "0" ]]
      case "$mode" in
        healthy)
          grep -Fq 'gateway: running' <<<"$st_out"
          grep -Fq 'Health:     healthy' <<<"$st_out"
          if [[ "$dind_on" == "1" ]]; then
            grep -Fq 'state=running, healthy' <<<"$st_out"
          else
            grep -Fq 'DinD:       disabled' <<<"$st_out"
          fi
          ;;
        starting)
          grep -Fq 'Health:     starting' <<<"$st_out"
          [[ "$dind_on" == "1" ]] && grep -Fq 'state=running, starting' <<<"$st_out"
          ;;
        unhealthy)
          grep -Fq 'Health:     unhealthy' <<<"$st_out"
          [[ "$dind_on" == "1" ]] && grep -Fq 'state=running, unhealthy' <<<"$st_out"
          ;;
        partial_missing)
          grep -Fq 'gateway: not created' <<<"$st_out"
          grep -Fq 'Health:     healthy' <<<"$st_out"
          [[ "$dind_on" == "1" ]] && grep -Fq 'state=not created,' <<<"$st_out"
          ;;
        not_created)
          grep -Fq 'gateway: not created' <<<"$st_out"
          grep -Fq 'not created' <<<"$st_out"
          ! grep -Fq 'Workspace:' <<<"$st_out"
          ;;
      esac

      : > "$call_log"
      ns_out="$(_dk_cmd_net_status)"
      [[ "$(grep -cx 'inspect' "$call_log" || true)" == "1" ]]
      [[ "$(grep -cx 'image inspect' "$call_log" || true)" == "1" ]]
      [[ "$(grep -cx 'compose ps' "$call_log" || true)" == "0" ]]
      case "$mode" in
        healthy|starting|unhealthy)
          grep -Fq 'Gateway:    t61-net (running, healthy)' <<<"$ns_out"
          grep -Fq 'Main state: running' <<<"$ns_out"
          [[ "$(grep -cx 'compose exec' "$call_log" || true)" == "1" ]]
          ;;
        partial_missing)
          grep -Fq 'Gateway:    t61-net (not created)' <<<"$ns_out"
          grep -Fq 'Main state: running' <<<"$ns_out"
          [[ "$(grep -cx 'compose exec' "$call_log" || true)" == "0" ]]
          ;;
        not_created)
          grep -Fq 'Gateway:    t61-net (not created)' <<<"$ns_out"
          grep -Fq 'Main state: not created' <<<"$ns_out"
          ;;
      esac
    )
  }

  run_status_case healthy 1
  run_status_case healthy 0
  run_status_case starting 1
  run_status_case unhealthy 1
  run_status_case partial_missing 1
  run_status_case not_created 1

  # (c) & (d) _dk_cmd_start five-state checks, missing-service safety, and image-update warning
  (
    call_log="$t61/start-calls.log"
    _docker_dir() { printf '%s\n' "$t61/docker"; }
    _dk_env_file="$t61/docker/.env"
    _dk_compose_base=(-f "$t61/docker/docker-compose.yml")
    export CAC_ENABLE_DIND=1 CAC_DIND_MODE=rootless CAC_ENABLE_CPP=0 CAC_DOCKER_PLATFORM=linux/arm64 CAC_CLIP_AUTOSTART=0 CAC_SKIP_USERNS_PREFLIGHT=1
    _dk_init() { _dk_init_readonly; }
    _dk_prepare_ssh_password_env() { return 0; }
    _dk_prepare_host_ports() { return 0; }
    _dk_assert_safe_data_dir_path() { return 0; }
    _dk_assert_safe_host_mount_path() { return 0; }
    _dk_clip_autostart_if_supported() { :; }
    _dk_should_build_local() { return 1; }

    # 1) All healthy + outdated running image ID -> warns about image update with minimal Docker calls
    : > "$call_log"
    _dk_compose() {
      printf 'compose %s\n' "${1:-}" >> "$call_log"
      case "${1:-}" in
        ps)
          printf 'net running healthy\ncac running healthy\ndind running healthy\n'
          ;;
        exec)
          printf '0'
          ;;
      esac
    }
    _dk_host_docker() {
      if [[ "${1:-}" == "image" && "${2:-}" == "inspect" ]]; then
        printf 'image inspect\n' >> "$call_log"
        printf 'sha256:new999|linux/arm64|test/ws:v1,|\n'
        return 0
      fi
      if [[ "${1:-}" == "inspect" ]]; then
        printf 'inspect\n' >> "$call_log"
        printf 'sha256:old111|test/ws:v1|%s/ws\n' "$t61"
        return 0
      fi
    }
    start_out="$(_dk_cmd_start "$t61/ws" 2>&1)"
    grep -Fq 'Container already running' <<<"$start_out"
    grep -Fq 'differs from configured image' <<<"$start_out"
    [[ "$(grep -cx 'compose ps' "$call_log" || true)" == "2" ]]
    [[ "$(grep -cx 'inspect' "$call_log" || true)" == "1" ]]
    [[ "$(grep -cx 'image inspect' "$call_log" || true)" == "1" ]]

    # 2) Unhealthy running service -> _dk_cmd_start returns non-zero (never falsely reports ready)
    _dk_compose() {
      case "${1:-}" in
        ps) printf 'net running healthy\ncac running unhealthy\ndind running healthy\n' ;;
        exec) printf '0' ;;
      esac
    }
    if _dk_cmd_start "$t61/ws" >/dev/null 2>&1; then
      echo "FAIL: _dk_cmd_start must fail when cac is unhealthy" >&2
      exit 1
    fi

    # 3) Missing service (net missing while cac+dind running) -> must enter compose up, NOT already-running!
    up_called=0
    _dk_compose() {
      case "${1:-}" in
        ps)
          if [[ "$up_called" -eq 0 ]]; then
            printf 'cac running healthy\ndind running healthy\n'
          else
            printf 'net running healthy\ncac running healthy\ndind running healthy\n'
          fi
          ;;
        up)
          up_called=1
          ;;
        exec)
          printf '0'
          ;;
      esac
    }
    _dk_host_docker() {
      if [[ "${1:-}" == "image" && "${2:-}" == "inspect" ]]; then
        printf 'sha256:aaa|linux/arm64|test/ws:v1,|\n'
        printf 'sha256:bbb|linux/arm64|test/net:v1,|\n'
        printf 'sha256:ccc|linux/arm64|test/dind-rl:v1,|\n'
        return 0
      fi
      if [[ "${1:-}" == "inspect" ]]; then
        printf '%s/ws\n' "$t61"
        return 0
      fi
    }
    _dk_cmd_start "$t61/ws" >/dev/null 2>&1
    [[ "$up_called" -eq 1 ]]

    # 4) Read-only image cache resets on _dk_write_env mutation (e.g. toggling C++/DinD/platform)
    _dk_image_meta_cache_put "test/ws:v1" "sha256:cached" "linux/arm64"
    [[ "${#_dk_ro_img_refs[@]}" -gt 0 ]]
    _dk_write_env CAC_ENABLE_CPP "1"
    [[ "${#_dk_ro_img_refs[@]}" -eq 0 ]]
    _dk_write_env CAC_ENABLE_CPP "0"
  )
)
