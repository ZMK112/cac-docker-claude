#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-shell-modules.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

source "$repo_root/src/utils.sh"
source "$repo_root/src/cmd_docker_common.sh"
source "$repo_root/src/cmd_docker_env.sh"
source "$repo_root/src/cmd_docker_runtime.sh"
source "$repo_root/src/cmd_docker_clip.sh"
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
m = re.search(r"^ensure_claude_binary\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
assert m, "ensure_claude_binary not found"
fn = m.group(0).replace("/usr/local/share/cac-claude-seed", f"{sys.argv[2]}/seed").replace("/usr/local/bin/claude", f"{sys.argv[2]}/legacy-claude")
root = Path(sys.argv[2])
home = root / "home"
(root / "legacy-claude").write_text("legacy", encoding="utf-8")

script = f"""
set -euo pipefail
PROFILE_HOME='{home}'
CURRENT_RUNTIME_UID="$(id -u)"
CURRENT_RUNTIME_GID="$(id -g)"
{fn}
ensure_claude_binary
"""
subprocess.run(["bash", "-c", script], check=True)
assert not (root / "legacy-claude").exists()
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
m = re.search(r"^ensure_agy_binary\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
assert m, "ensure_agy_binary not found"

root = Path(sys.argv[2])
seed = root / "seed"
home = root / "home"
seed.mkdir(parents=True)
home.mkdir(parents=True)

seed_bin = seed / "agy"
seed_bin.write_text("#!/bin/sh\necho 1.5.26\n", encoding="utf-8")
seed_bin.chmod(0o755)
(seed / "version").write_text("1.5.26\n", encoding="utf-8")

fn = m.group(0).replace("/usr/local/share/cac-agy-seed", str(seed)).replace("/usr/local/bin/agy", str(root / "legacy-agy"))
(root / "legacy-agy").write_text("#!/bin/sh\necho legacy\n", encoding="utf-8")

script = f"""
set -euo pipefail
PROFILE_HOME='{home}'
CURRENT_RUNTIME_UID="$(id -u)"
CURRENT_RUNTIME_GID="$(id -g)"
{fn}
ensure_agy_binary
"""
subprocess.run(["bash", "-c", script], check=True)
assert not (root / "legacy-agy").exists()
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

# 20. scripts/install-lan.sh supports piped git-archive execution, HTTP Gitea archives (public & GITEA_TOKEN), and --repo/--ref overrides.
bash "$repo_root/scripts/install-lan.sh" --help >/dev/null
lan_repo="$tmp_dir/lan-worktree-repo"
mkdir -p "$lan_repo"
rsync -a --exclude '.git/' --exclude 'docker/.env' --exclude 'docker/data/' --exclude 'dist/' "$repo_root/" "$lan_repo/"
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
# Verify Gitea HTTP archive download (both public web archive and private GITEA_TOKEN API archive) without requiring network.
lan_http_dir="$tmp_dir/lan-http"
mkdir -p "$lan_http_dir/bin" "$lan_http_dir/home-pub" "$lan_http_dir/home-tok"
touch "$lan_http_dir/home-pub/.bashrc" "$lan_http_dir/home-tok/.bashrc"
git -C "$lan_repo" archive --prefix=cac-sandbox/ --format=tar.gz HEAD -o "$lan_http_dir/main.tar.gz"
cat > "$lan_http_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out="" auth="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -H) auth="$2"; shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    --connect-timeout|--max-time) shift 2 ;;
    *) shift ;;
  esac
done
if [[ "${MOCK_REQUIRE_AUTH:-0}" == "1" ]]; then
  [[ "$auth" == "Authorization: token secret-test-token" ]] || exit 22
  [[ "$url" == "http://192.168.31.173:3300/api/v1/repos/zmk/cac-sandbox/archive/main.tar.gz" ]] || exit 22
else
  [[ -z "$auth" ]] || exit 22
  [[ "$url" == "http://192.168.31.173:3300/zmk/cac-sandbox/archive/main.tar.gz" ]] || exit 22
fi
cp "$MOCK_TARBALL" "$out"
EOF
chmod +x "$lan_http_dir/bin/curl"
HOME="$lan_http_dir/home-pub" SHELL="/bin/bash" PATH="$lan_http_dir/bin:$PATH" MOCK_TARBALL="$lan_http_dir/main.tar.gz" MOCK_REQUIRE_AUTH=0 \
  bash "$repo_root/scripts/install-lan.sh" --yes >/dev/null
[[ -x "$lan_http_dir/home-pub/.cac/bin/cac" ]]
[[ ! -e "$lan_http_dir/home-pub/bin" && ! -e "$lan_http_dir/home-pub/.cac-dist" ]]
HOME="$lan_http_dir/home-pub" "$lan_http_dir/home-pub/.cac/bin/cac" --version >/dev/null
HOME="$lan_http_dir/home-tok" SHELL="/bin/bash" PATH="$lan_http_dir/bin:$PATH" MOCK_TARBALL="$lan_http_dir/main.tar.gz" MOCK_REQUIRE_AUTH=1 GITEA_TOKEN="secret-test-token" \
  bash "$repo_root/scripts/install-lan.sh" --yes >/dev/null
[[ -x "$lan_http_dir/home-tok/.cac/bin/cac" ]]
[[ ! -e "$lan_http_dir/home-tok/bin" && ! -e "$lan_http_dir/home-tok/.cac-dist" ]]
HOME="$lan_http_dir/home-tok" "$lan_http_dir/home-tok/.cac/bin/cac" --version >/dev/null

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


