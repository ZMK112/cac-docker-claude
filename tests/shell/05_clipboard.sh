#!/usr/bin/env bash
# Host and remote SSH clipboard sync tests
# shellcheck disable=SC2034,SC2154  # shared fixtures & sourced src globals live in _common.sh
set -euo pipefail
_cac_test_suite_name="05_clipboard"
# shellcheck source=./_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_common.sh"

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

# 53. Remote macOS target support (--target-os auto|linux|macos, --no-text, status, --remote-dir guard, target isolation).
(
  m_home="$(mktemp -d /tmp/cac-cmac.XXXXXX)"
  trap 'rm -rf "$m_home"' EXIT
  mkdir -p "$m_home/.cac/bin"
  export HOME="$m_home" CAC_DIR="$m_home/.cac" CAC_ROOT="$repo_root"

  # Reject invalid --target-os, --target-os macos with --local/--docker, and --remote-dir with --target-os macos.
  ! _dk_clip_parse_opts start --ssh dev@mac-mini.local:22 --target-os windows 2>/dev/null
  ! _dk_clip_parse_opts start --local --target-os macos 2>/dev/null
  ! _dk_clip_parse_opts start --docker boris-main --target-os macos 2>/dev/null
  ! _dk_clip_parse_opts start --ssh dev@mac-mini.local:22 --target-os macos --remote-dir /tmp/bad 2>/dev/null

  m_log="$m_home/mac-calls.log"
  : > "$m_log"
  cat > "$m_home/.cac/bin/cac-clip" <<STUBMAC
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
if [[ -n "\${CAC_CLIP_TARGET_OS:-}" || -n "\${CAC_CLIP_NO_TEXT:-}" || -n "\${CAC_CLIP_MAX_TEXT_BYTES:-}" ]]; then
  echo "MAC_ENV_LEAK sub=\${sub}" >&2
  exit 98
fi
printf 'SUB=%s ARGS=%s\n' "\$sub" "\$*" >> "${m_log}"
if [[ "\$sub" == "check" ]]; then
  if [[ "\$*" == *"mac-mini"* ]]; then
    echo "READY target=ssh:dev@mac-mini.local:22 target_os=macos platform=darwin arch=arm64 receiver=${CAC_VERSION} session=available path=agent kinds=text,image,files"
  else
    echo "READY target=ssh:cherny@linux-host:2222 display=:99"
  fi
  exit 0
fi
if [[ "\$sub" == "push" ]]; then
  echo "OK target=ssh:dev@mac-mini.local:22 target_os=macos type=text count=1 bytes=12"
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
cleanup_m() {
  [[ -n "\$child" ]] && kill -TERM "\$child" 2>/dev/null || true
  wait "\$child" 2>/dev/null || true
  rm -f "\$sock"
  exit 0
}
trap cleanup_m TERM INT
python3 - "\$sock" <<'PY' &
import os, signal, socket, sys, time
sock_path = sys.argv[1]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try: os.unlink(sock_path)
except FileNotFoundError: pass
srv.bind(sock_path)
srv.listen(2)
print("[00:00:00] connected target=ssh:dev@mac-mini.local:22 display=macos:agent hotkey=disabled (target_os=macos)", flush=True)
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
STUBMAC
  chmod 0755 "$m_home/.cac/bin/cac-clip"

  # 1. Start on auto-detected Mac host: saves CAC_CLIP_TARGET_OS=macos, omits --remote-dir, scrubs ambient env.
  CAC_CLIP_TARGET_OS="linux" CAC_CLIP_NO_TEXT="1" \
    _dk_clip_start --ssh dev@mac-mini.local:22 --target-os auto --no-hotkey --allow-text >/dev/null
  [[ "$(_dk_clip_conf_get CAC_CLIP_TARGET_OS)" == "macos" ]]
  [[ -z "$(_dk_clip_conf_get CAC_CLIP_REMOTE_DIR)" ]]
  [[ -z "$(_dk_clip_conf_get CAC_CLIP_NO_TEXT)" ]]
  grep -q 'SUB=daemon ARGS=--ssh dev@mac-mini.local:22 --target-os macos ' "$m_log"
  ! grep -q -- '--remote-dir' "$m_log"

  # 2. Status displays macOS target info (no remote Xvfb / no Linux remote_dir).
  st_mac="$(_dk_clip_cmd_status)"
  grep -q 'Target OS:[[:space:]]*macos' <<<"$st_mac"
  grep -q 'Plain text:[[:space:]]*enabled' <<<"$st_mac"
  grep -q 'Library/Application Support/cac-clip/inbox/' <<<"$st_mac"
  ! grep -q 'remote Xvfb' <<<"$st_mac"

  # 3. Push without --ssh reuses active macOS daemon socket with --target-os macos.
  : > "$m_log"
  _dk_clip_cmd_push >/dev/null
  grep -q -- '--socket ' "$m_log"
  grep -q -- '--target-os macos' "$m_log"

  # 4. Push with --no-text mismatches active text-enabled daemon -> bypasses daemon socket cleanly!
  : > "$m_log"
  _dk_clip_cmd_push --no-text --no-save >/dev/null
  ! grep -q -- '--socket ' "$m_log"
  grep -q -- '--no-text' "$m_log"

  # 5. Explicit push to a Linux target bypasses running macOS daemon and leaves clip.env targeting Mac.
  : > "$m_log"
  _dk_clip_cmd_push --ssh cherny@linux-host:2222 --target-os linux --no-save >/dev/null
  ! grep -q -- '--socket ' "$m_log"
  grep -q -- '--ssh cherny@linux-host:2222 --target-os linux' "$m_log"
  [[ "$(_dk_clip_conf_get CAC_CLIP_TARGET_OS)" == "macos" ]]

  # 6. Restart with --no-text saves CAC_CLIP_NO_TEXT=1 and status reports disabled.
  _dk_clip_start --no-text --no-hotkey >/dev/null
  [[ "$(_dk_clip_conf_get CAC_CLIP_NO_TEXT)" == "1" ]]
  st_mac_nt="$(_dk_clip_cmd_status)"
  grep -q 'Plain text:[[:space:]]*disabled' <<<"$st_mac_nt"

  # 7. Disconnect stops daemon and clears CAC_CLIP_TARGET_OS and CAC_CLIP_NO_TEXT.
  _dk_clip_cmd_disconnect >/dev/null
  [[ -z "$(_dk_clip_conf_get CAC_CLIP_TARGET_OS)" ]]
  [[ -z "$(_dk_clip_conf_get CAC_CLIP_NO_TEXT)" ]]
)
