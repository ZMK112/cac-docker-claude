#!/usr/bin/env bash
# Mounts, Dockerfile, entrypoint shims/users/zshrc/seeds, and security hardening tests
# shellcheck disable=SC2034,SC2154  # shared fixtures & sourced src globals live in _common.sh
set -euo pipefail
_cac_test_suite_name="03_mounts_runtime"
# shellcheck source=./_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_common.sh"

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

# 13. ensure_claude_binary seeds single canonical ~/.local/bin/claude without downgrading newer versions.
claude_test_root="$tmp_dir/claude-seed-test"
mkdir -p "$claude_test_root/seed/versions" "$claude_test_root/home"
printf '#!/bin/sh\necho 2.1.0\n' > "$claude_test_root/seed/versions/2.1.0"
chmod +x "$claude_test_root/seed/versions/2.1.0"
printf '2.1.0\n' > "$claude_test_root/seed/version"
python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$repo_root/docker/entrypoint.sh" "$claude_test_root" <<'PY'
import re, subprocess, sys
from pathlib import Path

ep = Path(sys.argv[1]).read_text(encoding="utf-8")
ep_main = Path(sys.argv[2]).read_text(encoding="utf-8")
mv = re.search(r"^version_gt\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
m = re.search(r"^ensure_claude_binary\(\) \{.*?^\}", ep, re.MULTILINE | re.DOTALL)
assert mv and m, "version_gt or ensure_claude_binary not found"
assert "rm -f /usr/local/bin/claude /usr/local/bin/agy" in ep_main
fn = m.group(0).replace("/usr/local/share/cac-claude-seed", f"{sys.argv[3]}/seed")
root = Path(sys.argv[3])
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
python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$tmp_dir/test.tmux.conf" <<'PY'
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

# 19. ensure_agy_binary seeds ~/.local/bin/agy, preserves newer auto-updated binary, and upgrades older binary.
python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$tmp_dir/agy-seed-test" <<'PY'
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

# 21. Default ~/.zshrc includes merged tmux/AI aliases & env defaults, passes zsh syntax check, and preserves user edits across restarts.
python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$tmp_dir/zshrc-test" <<'PY'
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
! grep -q 'NOPASSWD:ALL' "${entrypoint_files[@]}"
grep -q 'Defaults rootpw' "$repo_root/docker/Dockerfile"
grep -q 'Defaults timestamp_timeout=0' "$repo_root/docker/Dockerfile"
grep -q 'Defaults rootpw' "$repo_root/docker/entrypoint.d/10_user_init.sh"
grep -q 'Defaults timestamp_timeout=0' "$repo_root/docker/entrypoint.d/10_user_init.sh"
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

# 25. Root trust boundary & X11 XAUTHORITY isolation checks (G1, S6).
! grep -q '"bash", "-lc"' "$repo_root/docker/docker-compose.yml"
grep -q -- '--noprofile' "$repo_root/docker/docker-compose.yml"
grep -q -- '--norc' "$repo_root/docker/docker-compose.yml"
! grep -Eq '^[[:space:]]*HOME="/home/' "$repo_root/docker/Dockerfile"
! grep -Eq '^[[:space:]]*PATH="/home/' "$repo_root/docker/Dockerfile"
grep -q '/etc/cac/root.env' "$repo_root/docker/entrypoint.d/20_runtime_env.sh"
grep -q 'runtime\.env' "$repo_root/docker/entrypoint.sh"
! grep -q 'ln -sfn "$CAC_RUNTIME_ENV_FILE" /root/.cac-env' "${entrypoint_files[@]}"
! grep -q 'ln -sfn "$PROFILE_HOME/.cac" /root/.cac' "${entrypoint_files[@]}"
grep -q -- '-auth "$DESKTOP_XAUTHORITY"' "$repo_root/docker/entrypoint.d/30_desktop_supervise.sh"
! grep -q -- '-ac +extension GLX' "${entrypoint_files[@]}"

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

# 54. Round-2 regression suite (Items 8, 9, 12, 13, 16, 18, 20, 24, 27, 28, 29, 31, 32, 33, 34a).
(
  tmp54="$(mktemp -d /tmp/cac-c54.XXXXXX)"
  trap 'rm -rf "$tmp54"' EXIT

  # 54a (Item 12): scripts/install-stable.sh must NOT use GNU-only `find -quit` (breaks macOS BSD find).
  ! grep -Eq 'find[[:space:]].*-quit' "$repo_root/scripts/install-stable.sh"

  # 54b (Items 13, 18, 31): entrypoint cat shim spoofs /proc/*/mountstats & /etc/hostname and rejects trailing slash on regular virtual files.
  (
    shim54="$tmp54/shim-cat"
    awk '/^  cat > "\$shim_dir\/cat" <<\x27EOF\x27/{flag=1; next} /^EOF$/ && flag{flag=0; exit} flag' "$repo_root/docker/entrypoint.d/20_runtime_env.sh" > "$shim54"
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
    grep -q 'rm -f "\$key_file" "\${key_file}.pub"' "$repo_root/docker/entrypoint.d/10_user_init.sh"
    grep -q 'ssh-keygen -q -t "\$key_type" -N '\'''\'' -f "\$key_file" </dev/null' "$repo_root/docker/entrypoint.d/10_user_init.sh"
  )

  # 54d (Items 16, 29, 33, 34a, 27): harden_workspace_mount uses in-place remount without shadowing children & covers /home;
  # Dockerfile/compose do not hardcode CAC_FAKE_PROC_VERSION; Openbox timeout kills hung WM & supervisor gates on Xvfb;
  # dind-entrypoint.sh checks actual passwd GID; net-entrypoint.sh rejects DNS_SERVER=local.
  grep -q 'if \[\[ "\$is_mp" == "1" \]\]; then' "$repo_root/docker/entrypoint.d/10_user_init.sh"
  ! awk '/^harden_workspace_mount\(\)/,/^}/' "$repo_root/docker/entrypoint.d/10_user_init.sh" | grep -q '"/home"'
  grep -q 'CAC_FAKE_PROC_VERSION: "\${CAC_FAKE_PROC_VERSION:-}"' "$repo_root/docker/docker-compose.yml"
  ! grep -q 'CAC_FAKE_PROC_VERSION="Linux version 6.6.31-boris' "$repo_root/docker/Dockerfile"
  awk '/^start_desktop_openbox\(\)/,/^}/' "$repo_root/docker/entrypoint.d/30_desktop_supervise.sh" | grep -q 'Openbox failed to become ready'
  grep -q 'start_desktop_xvfb || return 1' "$repo_root/docker/entrypoint.d/30_desktop_supervise.sh"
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
    python3 - "$repo_root/docker/entrypoint.d/10_user_init.sh" <<'PY55B'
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
    grep -q 'mktemp "${tmp_priv_dir}/.ssh-keygen-${key_type}.XXXXXX"' "$repo_root/docker/entrypoint.d/10_user_init.sh"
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
      CAC_ENABLE_SSH=0
      CAC_ENABLE_DIND=1
      CAC_LAN_SUBNET="192.168.188.0/24"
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

  # 55f (Item 26): loopback proxy rewrite messages in setup/net modules always mask credentials.
  (
    ! grep -En 'Rewrote loopback proxy to.*\\\$\{proxy\}' "$repo_root/src/cmd_docker_setup.sh" "$repo_root/src/cmd_docker_net.sh"
    [[ "$(grep -ch 'Rewrote loopback proxy to.*_dk_mask_proxy_display' "$repo_root/src/cmd_docker_setup.sh" "$repo_root/src/cmd_docker_net.sh" | awk '{s+=$1} END{print s+0}')" -ge 2 ]]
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

# 57. v0.2.37 Codex review regression suite: H-01, H-04, H-05, M-02, M-03, M-04, M-07.
(
  tmp57="$tmp_dir/v0237-codex-fixes"
  mkdir -p "$tmp57"

  # 57a (H-01 & H-05): validate_profile_home_path rejects /workspace, .., symlinks, non-dir, mountpoints;
  # home ownership migration does not commit .cac-runtime-owner when find/chown fails.
  (
    fn_57a="$(python3 - "$repo_root/docker/entrypoint.d/10_user_init.sh" <<'PY'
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
    chown_block="$(python3 - "$repo_root/docker/entrypoint.d/10_user_init.sh" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'(  if \[\[ "\$current_owner" != "\$desired_owner" \]\]; then.*?^  fi)', src, re.M | re.S)
assert m, "ownership migration block not found"
print(m.group(1))
PY
)"
    if grep -q 'if ! find "\$PROFILE_HOME"' "${entrypoint_files[@]}"; then
      echo "unexpected negated find in entrypoint.sh" >&2
      exit 1
    fi
    if grep -q 'chown -RP.*PROFILE_HOME' "${entrypoint_files[@]}"; then
      echo "unexpected chown -RP on PROFILE_HOME in entrypoint.sh" >&2
      exit 1
    fi
    (
      PROFILE_HOME="$tmp57/fake-home-chown"
      mkdir -p "$PROFILE_HOME"
      CURRENT_RUNTIME_UID="1000"
      CURRENT_RUNTIME_GID="1000"
      owner_marker="$PROFILE_HOME/.cac-runtime-owner"
      desired_owner="1000:1000"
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
    python3 - "$repo_root/docker/entrypoint.d/10_user_init.sh" "$tmp58" <<'PY'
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
  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$t60/env" <<'PY'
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
