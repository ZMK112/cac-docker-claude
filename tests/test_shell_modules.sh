#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-shell-modules.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

source "$repo_root/src/utils.sh"
source "$repo_root/src/cmd_docker_common.sh"
source "$repo_root/src/cmd_docker_env.sh"
source "$repo_root/src/cmd_docker_runtime.sh"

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

compose_dir="$tmp_dir/source with spaces"
touch "$compose_dir/docker-compose.yml" "$compose_dir/docker-compose.build.yml" "$compose_dir/docker-compose.local.yml"
_docker_dir() { printf '%s\n' "$compose_dir"; }
_dk_get_mode() { printf 'local\n'; }
_dk_should_build_local() { return 0; }
_dk_mounts_compose_file() { printf '%s\n' "$tmp_dir/missing-mounts.yml"; }
_dk_compose_base=(-f "$compose_dir/docker-compose.yml")
_dk_compose_files
[[ "${#_dk_compose_files_result[@]}" -eq 6 ]]
[[ "${_dk_compose_files_result[1]}" == "$compose_dir/docker-compose.yml" ]]
[[ "${_dk_compose_files_result[3]}" == "$compose_dir/docker-compose.build.yml" ]]
[[ "${_dk_compose_files_result[5]}" == "$compose_dir/docker-compose.local.yml" ]]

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

# 4. _dk_proxy_uri_for_host_probe supports compact host:port:user:pass.
_docker_dir() { printf '%s\n' "$repo_root/docker"; }
probe_url="$(_dk_proxy_uri_for_host_probe local "1.2.3.4:1080:alice:p@ss:1")"
[[ "$probe_url" == "socks5h://alice:p%40ss%3A1@1.2.3.4:1080" ]]

# 5. Port validation and _dk_port_list exit status when a port is active.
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

# 6. _dk_host_port_available detects a 127.0.0.1 listener when probing 0.0.0.0 (macOS SO_REUSEADDR bug).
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

# 9. _timer_elapsed survives non-numeric nanoseconds (macOS <=14 / BusyBox).
_TIMER_START="1700000000"
elapsed_out="$(_timer_elapsed)"
[[ "$elapsed_out" =~ ^[0-9]+(\.[0-9]+)?(ms|s)$ ]]

# 10. docker/docker-wrapper.sh argument parsing, container subcommand, and outside-workspace warning.
fake_docker="$tmp_dir/fake-docker-real"
cat > "$fake_docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@"
EOF
chmod +x "$fake_docker"
mkdir -p "$tmp_dir/ws"
wrapper_out="$(
  CAC_REAL_DOCKER_BIN="$fake_docker" \
  CAC_SHARED_WORKSPACE="/workspace" \
  CAC_SHARED_WORKSPACE_HOST="$tmp_dir/ws" \
  CAC_CHILD_CONTAINER_PROXY_URL="socks5h://u:p@host.docker.internal:17891" \
  CAC_CHILD_CONTAINER_HTTP_PROXY_URL="http://u:p@host.docker.internal:17891" \
  CAC_CHILD_CONTAINER_ALL_PROXY_URL="socks5h://u:p@host.docker.internal:17891" \
  bash "$repo_root/docker/docker-wrapper.sh" -H tcp://boris-gateway:2375 run --rm -v /workspace/proj:/app -v /tmp/other:/other alpine rsync -v /workspace/keep:/dest 2>"$tmp_dir/wrapper.err"
)"
grep -Fq -- "--env=ALL_PROXY=socks5h://u:p@host.docker.internal:17891" <<<"$wrapper_out"
grep -Fq -- "$tmp_dir/ws/proj:/app" <<<"$wrapper_out"
grep -Fq -- "/workspace/keep:/dest" <<<"$wrapper_out"
! grep -Fq -- "$tmp_dir/ws/keep:/dest" <<<"$wrapper_out"
grep -Fq "bind mounts outside /workspace are not remapped" "$tmp_dir/wrapper.err"

wrapper_container_out="$(
  CAC_REAL_DOCKER_BIN="$fake_docker" \
  CAC_SHARED_WORKSPACE="/workspace" \
  CAC_SHARED_WORKSPACE_HOST="$tmp_dir/ws" \
  CAC_CHILD_CONTAINER_PROXY_URL="socks5h://u:p@host.docker.internal:17891" \
  bash "$repo_root/docker/docker-wrapper.sh" container run --rm alpine true
)"
grep -Fq -- "--network=bridge" <<<"$wrapper_container_out"
grep -Fq -- "--env=ALL_PROXY=socks5h://u:p@host.docker.internal:17891" <<<"$wrapper_container_out"

# 11. Single canonical claude binary in Dockerfile (no /usr/local/bin/claude or /root/.local/bin in PATH).
grep -q '/usr/local/share/cac-claude-seed/versions' "$repo_root/docker/Dockerfile"
! grep -q 'cp /root/.local/bin/claude /usr/local/bin/claude' "$repo_root/docker/Dockerfile"
! grep -q '/root/.local/bin' "$repo_root/docker/Dockerfile"

# 12. install.sh preserves live docker/data inode across reinstall and reads quoted .env values.
reinstall_home="$tmp_dir/reinstall-home"
mkdir -p "$reinstall_home"
HOME="$reinstall_home" bash "$repo_root/install.sh" --local --no-build >/dev/null
mkdir -p "$reinstall_home/.cac/docker/data/home/cherny/.claude"
printf '{"ok":true}\n' > "$reinstall_home/.cac/docker/data/home/cherny/.claude.json"
python3 "$repo_root/docker/lib/dotenv.py" "$reinstall_home/.cac/docker/.env" set CAC_DATA "./data"
python3 "$repo_root/docker/lib/dotenv.py" "$reinstall_home/.cac/docker/.env" set CAC_FAKE_USER "cherny"
inode_before="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$reinstall_home/.cac/docker/data")"
HOME="$reinstall_home" bash "$repo_root/install.sh" --local --no-build >"$tmp_dir/reinstall.out"
inode_after="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$reinstall_home/.cac/docker/data")"
[[ "$inode_before" == "$inode_after" ]]
grep -q "Existing Claude login/session data detected and will be preserved" "$tmp_dir/reinstall.out"

# 13. Clearing all direct domain keywords via CLI keeps explicit empty value instead of restoring defaults.
tmp_direct_clear="$tmp_dir/direct-clear"
mkdir -p "$tmp_direct_clear/docker/lib"
cp "$repo_root/docker/docker-compose.yml" "$tmp_direct_clear/docker/docker-compose.yml"
cp "$repo_root/docker/lib/dotenv.py" "$tmp_direct_clear/docker/lib/dotenv.py"
cp "$repo_root/cac" "$tmp_direct_clear/cac"
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" set PROXY_URI "socks5h://127.0.0.1:7890"
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" set CAC_CONTAINER_NAME "cac-direct-clear-test-missing"
python3 "$tmp_direct_clear/docker/lib/dotenv.py" "$tmp_direct_clear/docker/.env" set CAC_DIRECT_DOMAIN_KEYWORDS "akamai-access.com,timeresearch"
(
  cd "$tmp_direct_clear"
  CAC_DOCKER_BUILD_LOCAL=0 ./cac docker direct rm akamai-access.com timeresearch >/dev/null
  python3 docker/lib/dotenv.py docker/.env has CAC_DIRECT_DOMAIN_KEYWORDS
  [[ -z "$(python3 docker/lib/dotenv.py docker/.env get CAC_DIRECT_DOMAIN_KEYWORDS)" ]]
  CAC_DOCKER_BUILD_LOCAL=0 ./cac docker direct ls | grep -q "No direct domain keywords configured."
)

# 14. ensure_claude_binary seeds single canonical ~/.local/bin/claude without downgrading newer versions.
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

# Simulate newer auto-updated version 2.5.0: ensure_claude_binary must NOT downgrade.
v25 = home / ".local/share/claude/versions/2.5.0"
v25.write_text("#!/bin/sh\necho 2.5.0\n", encoding="utf-8")
v25.chmod(0o755)
link.unlink()
link.symlink_to(v25)
subprocess.run(["bash", "-c", script], check=True)
assert link.resolve() == v25.resolve()

# Simulate newer image seed 2.6.0: ensure_claude_binary upgrades cleanly.
seed26 = root / "seed/versions/2.6.0"
seed26.write_text("#!/bin/sh\necho 2.6.0\n", encoding="utf-8")
seed26.chmod(0o755)
(root / "seed/version").write_text("2.6.0\n", encoding="utf-8")
subprocess.run(["bash", "-c", script], check=True)
assert link.resolve() == (home / ".local/share/claude/versions/2.6.0").resolve()
PY

# 15. proxy-bridge-entrypoint.sh patches listen_port and auth in base64 Mihomo config.
python3 - "$repo_root/docker/proxy-bridge-entrypoint.sh" <<'PY'
import base64, json, os, re, subprocess, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"python3 - <<'PY'[^\n]*\n(.*?)\nPY", text, re.DOTALL)
assert m, "python block not found"
orig = {"inbounds": [{"type": "mixed", "listen": "0.0.0.0", "listen_port": 17891, "users": [{"username": "old", "password": "old"}]}]}
env = os.environ.copy()
env.update({
    "CAC_PROXY_BRIDGE_CONFIG_B64": base64.b64encode(json.dumps(orig).encode()).decode(),
    "CAC_CHILD_PROXY_BRIDGE_PORT": "17899",
    "CAC_CHILD_PROXY_BRIDGE_USER": "newu",
    "CAC_CHILD_PROXY_BRIDGE_PASSWORD": "newp",
})
out = json.loads(subprocess.check_output([sys.executable, "-c", m.group(1)], env=env, text=True))
assert out["inbounds"][0]["listen_port"] == 17899
assert out["inbounds"][0]["users"] == [{"username": "newu", "password": "newp"}]
PY

# 16. write_default_tmux_conf writes the updated default tmux settings without conflicting h/%/" bindings.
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
