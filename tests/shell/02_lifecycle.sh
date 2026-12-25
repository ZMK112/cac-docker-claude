#!/usr/bin/env bash
# Lifecycle, ports, net gateway, DinD, cleanup, recovery, and Docker call-dedup tests
# shellcheck disable=SC2034,SC2154  # shared fixtures & sourced src globals live in _common.sh
set -euo pipefail
_cac_test_suite_name="02_lifecycle"
# shellcheck source=./_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_common.sh"

# 5. Port validation and _dk_port_list exit status.
(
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
  trap 'kill "$dummy_pid" 2>/dev/null || true' EXIT
  echo "pid:$dummy_pid" > "$_dk_port_dir/18080.pid"
  _dk_port_list > "$tmp_dir/port_list.out"
  grep -q "localhost:18080" "$tmp_dir/port_list.out"
  kill "$dummy_pid" 2>/dev/null || true
  wait "$dummy_pid" 2>/dev/null || true
)

# 6. _dk_host_port_available detects a 127.0.0.1 listener when probing 0.0.0.0.
(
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
  trap 'kill "$listener_pid" 2>/dev/null || true' EXIT
  sleep 0.2
  [[ "$(_dk_host_port_available "0.0.0.0" "$bound_port")" == "0" ]]
  kill "$listener_pid" 2>/dev/null || true
  wait "$listener_pid" 2>/dev/null || true
)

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

  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$upg_root" <<'PY'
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
  grep -q 'elif \[ -z "\\\${CAC_RUNTIME_USER:-}" \]; then' "$repo_root/docker/entrypoint.d/20_runtime_env.sh"
  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$tmp_dir" <<'PY'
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
    grep -q 'blocked (kernel disabled)' "$repo_root/src/cmd_docker_net.sh"
    grep -q 'SSH listen: disabled (CAC_ENABLE_SSH=0)' "$repo_root/src/cmd_docker_net.sh"
  )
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
