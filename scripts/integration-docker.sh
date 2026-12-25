#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
run_id="${PPID}-$$"
main_image="cac-docker-claude:integration-${run_id}"
net_image="cac-docker-claude-net:integration-${run_id}"
dind_image="cac-docker-claude-dind:integration-${run_id}"
dind_rootless_image="cac-docker-claude-dind-rootless:integration-${run_id}"
net_container="cac-int-net-${run_id}"
main_container="cac-int-main-${run_id}"
dind_container="cac-int-dind-${run_id}"
dind_rootless_container="cac-int-dind-rootless-${run_id}"
dind_main_container="cac-int-dind-main-${run_id}"
lan_net="cac-int-lan-${run_id}"
dind_lan_net="cac-int-dind-lan-${run_id}"
wan_net="cac-int-wan-${run_id}"
dind_sock_vol="cac-int-dind-sock-${run_id}"
dind_rootless_sock_vol="cac-int-dind-rl-sock-${run_id}"
lan_subnet="192.168.199.0/24"
dind_lan_subnet="192.168.200.0/24"
gw_ip="192.168.199.2"
dind_gw_ip="192.168.200.2"
main_ip="192.168.199.10"
dind_ip="192.168.200.20"
key_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-integration-key.XXXXXX")"

on_err() {
  local rc=$?
  printf '=== integration-docker.sh error at line %s: %s (rc=%s) ===\n' "${BASH_LINENO[0]}" "${BASH_COMMAND}" "$rc" >&2
}
trap on_err ERR

cleanup() {
  local rc=$?
  trap - ERR
  if [[ "$rc" -ne 0 ]]; then
    printf '=== integration-docker.sh failed (rc=%s) ===\n' "$rc" >&2
    local _c
    for _c in "$main_container" "$net_container" "$dind_container" "$dind_rootless_container" "$dind_main_container"; do
      if docker inspect "$_c" >/dev/null 2>&1; then
        printf -- '--- logs: %s ---\n' "$_c" >&2
        docker logs --tail 60 "$_c" >&2 || true
      fi
    done
  fi
  docker rm -f "$main_container" "$dind_main_container" "$dind_container" "$dind_rootless_container" "$net_container" "${net_container}-sb1" >/dev/null 2>&1 || true
  docker network rm "$lan_net" "$dind_lan_net" "$wan_net" >/dev/null 2>&1 || true
  docker volume rm "$dind_sock_vol" "$dind_rootless_sock_vol" >/dev/null 2>&1 || true
  docker image rm "$dind_image" "$dind_rootless_image" "$main_image" "$net_image" >/dev/null 2>&1 || true
  if [[ -d "$key_dir/rcli/.cac" && -x "$key_dir/rcli/.cac/bin/cac" ]]; then
    env HOME="$key_dir/rcli" CAC_DIR="$key_dir/rcli/.cac" "$key_dir/rcli/.cac/bin/cac" clip disconnect >/dev/null 2>&1 || true
  fi
  chmod -R u+w "$key_dir" 2>/dev/null || true
  rm -rf "$key_dir"
}
trap cleanup EXIT

wait_ready() {
  local previous_instance="${1:-}" instance=""
  for _ in $(seq 1 60); do
    if docker exec "$main_container" sh -c \
      'test -f /run/cac/runtime-ready && test "$(cat /run/cac/runtime-ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)"' \
      >/dev/null 2>&1
    then
      instance="$(docker exec "$main_container" cat /run/cac/runtime-ready)"
      if [[ -z "$previous_instance" || "$instance" != "$previous_instance" ]]; then
        printf '%s\n' "$instance"
        return 0
      fi
    fi
    sleep 0.5
  done
  return 1
}

root_trust_boundary_probe() {
  # G1: Verify root environment files are root-owned, /root has zero symlinks into user home,
  # and user modifications to ~/.cac-env or ~/.bashrc NEVER execute in root login shells or healthchecks.
  docker exec -u root "$main_container" /bin/bash --noprofile --norc -c '
    set -euo pipefail
    test -f /etc/cac/root.env
    test -f /etc/cac/runtime.env
    test -f /etc/cac/image-version
    test "$(stat -c "%u:%g:%a" /etc/cac/root.env)" = "0:0:600"
    test "$(stat -c "%u:%g:%a" /etc/cac/runtime.env)" = "0:0:644"
    test "$(stat -c "%u:%g:%a" /etc/cac/image-version)" = "0:0:644"
    test "$(cat /etc/cac/image-version)" = "integration-test"
    for p in /root/.cac /root/.claude /root/.claude.json /root/.cac-env; do
      ! test -L "$p"
    done
    ! test -e /root/.cac-env
    rm -f /tmp/g1-root-hijack
  '

  # Runtime user tries to poison ~/.cac-env, ~/.bashrc, and ~/.profile.
  docker exec -u cherny "$main_container" sh -c '
    printf "\ntouch /tmp/g1-root-hijack\n" >> /home/cherny/.cac-env
    printf "\ntouch /tmp/g1-root-hijack\n" >> /home/cherny/.bashrc
    printf "\ntouch /tmp/g1-root-hijack\n" >> /home/cherny/.profile
  '

  # Execute both a root login shell (`bash -lc`) and a non-login healthcheck shell as root.
  docker exec -u root "$main_container" /bin/bash -lc '
    set -euo pipefail
    test "$(/usr/bin/id -u)" = "0"
    test "$HOME" = "/root"
    case ":$PATH:" in
      *:/home/*) exit 1 ;;
    esac
    ! test -e /tmp/g1-root-hijack
  '

  # Clean up the test lines from cherny dotfiles.
  docker exec -u cherny "$main_container" sh -c '
    sed -i "/g1-root-hijack/d" /home/cherny/.cac-env /home/cherny/.bashrc /home/cherny/.profile
    rm -f /tmp/g1-root-hijack
  '
}

x11_access_control_probe() {
  # S6: Verify Xvfb runs with -auth (no -ac) and another local UID (nobody) cannot read or overwrite CLIPBOARD.
  docker exec -u root "$main_container" sh -c '
    xvfb_pid="$(pgrep -xo Xvfb)"
    cmdline="$(tr "\0" " " < "/proc/${xvfb_pid}/cmdline")"
    case " $cmdline " in
      *" -ac "*) echo "Xvfb unexpectedly running with -ac: $cmdline" >&2; exit 1 ;;
      *" -auth "*) ;;
      *) echo "Xvfb missing -auth: $cmdline" >&2; exit 1 ;;
    esac
  '
  docker exec -u cherny "$main_container" sh -lc 'printf "secret-x11-guard" | xclip -display :99 -selection clipboard -i </dev/null >/dev/null 2>&1'
  if docker exec -u nobody "$main_container" sh -c 'DISPLAY=:99 xclip -display :99 -selection clipboard -o >/dev/null 2>&1'; then
    echo "expected UID nobody to be denied access to X11 DISPLAY :99" >&2
    return 1
  fi
  docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xsel -b -c'
}

ssh_probe() {
  local port
  port="$(docker inspect "$net_container" --format '{{(index (index .NetworkSettings.Ports "22/tcp") 0).HostPort}}')"
  ssh \
    -i "$key_dir/id_ed25519" \
    -o BatchMode=yes \
    -o ConnectTimeout=5 \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$port" \
    cherny@127.0.0.1 '
      set -e
      test -f /run/cac/runtime-ready
      test "$(type -aP claude | awk '\''!seen[$0]++'\'')" = "/home/cherny/.local/bin/claude"
      ! ip -o link show tun0 >/dev/null 2>&1
      ! command -v sing-box >/dev/null 2>&1
      ! test -e /dev/net/tun
      ! test -d /etc/sing-box
      ! test -d /opt/ccimage
      test -z "${PROXY_URI:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}${ALL_PROXY:-}${SINGBOX_ENABLE:-}"
      test "${DISPLAY:-}" = ":99"
      test -n "${XAUTHORITY:-}" && test -r "$XAUTHORITY"
      xdpyinfo -display "$DISPLAY" >/dev/null 2>&1
      test -S "${DBUS_SESSION_BUS_ADDRESS#unix:path=}"
      pgrep -x Xvfb >/dev/null
      pgrep -x openbox >/dev/null
      ! ss -tln 2>/dev/null | grep -q ":6099 "
      printf "hello-desktop-日本語" | xsel -b -i
      test "$(xsel -b -o)" = "hello-desktop-日本語"
      test "$(xclip -o -selection clipboard)" = "hello-desktop-日本語"
      xsel -b -c
      test "$(fc-list :lang=ja | wc -l)" -gt 0
      ! locale -a | grep -qi "^zh_CN\."
      locale -a | grep -qi "^zh_TW\."
      ! fc-list | grep -Eqi "wqy-zenhei|WenQuanYi"
      test "${PLAYWRIGHT_BROWSERS_PATH:-}" = "/ms-playwright"
      command -v playwright >/dev/null
      command -v codex >/dev/null
      codex --version >/dev/null
      test "$(type -aP agy | awk '\''!seen[$0]++'\'')" = "/home/cherny/.local/bin/agy"
      agy --version >/dev/null
      # Unprivileged user+pid+mount-proc sandbox (required by agy auto mode; depends on security_opt: systempaths=unconfined).
      ! grep -Eq " /proc/(keys|asound|timer_list|interrupts) " /proc/self/mountinfo
      if [ "$(/bin/cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" = "1" ]; then
        echo "[SKIP] unshare --user blocked by host Ubuntu kernel.apparmor_restrict_unprivileged_userns=1" >&2
      else
        timeout 5 unshare --user --map-root-user --pid --fork --mount-proc true
      fi
      ! sh -c '\''echo h > /proc/sysrq-trigger'\'' 2>/dev/null
      ! sh -c '\''echo pwn > /proc/sys/kernel/hostname'\'' 2>/dev/null
      # Root/sudo hardening: passwordless sudo must fail fast without DNS errors; only configured root password works with zero caching.
      test -z "${CAC_SSH_PASSWORD:-}${CAC_ROOT_PASSWORD:-}${CAC_ROOT_PASSWORD_HASH:-}"
      ! cat /proc/1/environ >/dev/null 2>&1
      ! test -r /root/.cac-auth.secret
      ! test -r /run/cac-secrets/cac.env
      ! test -r /root
      ! test -w /root/.bashrc
      test "$(awk '\''/^CapEff:/{print $2}'\'' /proc/self/status)" = "0000000000000000"
      python3 -c "
bnd = int([l.split()[1] for l in open(\"/proc/self/status\") if l.startswith(\"CapBnd:\")][0], 16)
for bit, name in ((13, \"NET_RAW\"), (27, \"MKNOD\"), (31, \"SETFCAP\")):
    assert (bnd & (1 << bit)) == 0, f\"{name} still in CapBnd\"
"
      sshd -T 2>/dev/null | grep -iq "^allowagentforwarding no$" || true
      grep -Fq "AllowAgentForwarding no" /etc/ssh/sshd_config.d/cac.conf
      grep -Fq "PermitTunnel no" /etc/ssh/sshd_config.d/cac.conf
      grep -Fq "GatewayPorts no" /etc/ssh/sshd_config.d/cac.conf
      ! timeout 3 sudo -n /usr/bin/id -u >/dev/null 2>&1
      sudo_err="$(timeout 3 sudo -n /usr/bin/id -u 2>&1 >/dev/null || true)"
      ! printf "%s" "$sudo_err" | grep -qi "unable to resolve host"
      test "$(printf "integration-root-secret\n" | timeout 5 sudo -S -k /usr/bin/id -u 2>/dev/null)" = "0"
      ! timeout 3 sudo -n /usr/bin/id -u >/dev/null 2>&1
      ! (printf "wrong-root-secret\n" | timeout 5 sudo -S -k /usr/bin/id -u >/dev/null 2>&1)
      # SUID whitelist check: only bwrap, sudo, and chrome-sandbox may retain SUID root.
      suid_list="$(find / -xdev -perm -4000 -type f 2>/dev/null | sort | paste -sd " " -)"
      test "$suid_list" = "/usr/bin/bwrap /usr/bin/sudo /usr/local/libexec/chrome-sandbox"
    '
}

clipboard_sync_probe() {
  local test_reconnect="${1:-0}"
  if ! command -v go >/dev/null 2>&1; then
    printf '[SKIP] clipboard-sync-probe (go toolchain not installed)\n'
    return 0
  fi
  local port clip_bin clip_ver sha1 sha2 sha3 got_sha kh_file bad_kh ssh_cfg inc_dir rc=0
  port="$(docker inspect "$net_container" --format '{{(index (index .NetworkSettings.Ports "22/tcp") 0).HostPort}}')"
  clip_bin="$key_dir/cac-clip"
  clip_ver="$(sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "$repo_root/src/utils.sh" | head -n1)"
  [[ -x "$clip_bin" ]] || (cd "$repo_root/cac-clip" && go build -ldflags "-s -w -X main.Version=${clip_ver:-dev}" -o "$clip_bin" .)

  mkdir -p "$key_dir/empty-home/.ssh"
  kh_file="$key_dir/known_hosts_tofu"
  rm -f "$kh_file" "$kh_file.lock"

  python3 - "$key_dir" <<'PY'
import os, struct, sys, zlib

def write_png(path, rgb):
    w, h = 2, 2
    r, g, b = rgb
    row = b"\x00" + bytes([r, g, b, 255]) * w
    raw = row * h
    def chunk(tag, data):
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    ihdr = struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    with open(path, "wb") as fh:
        fh.write(png)

d = sys.argv[1]
write_png(os.path.join(d, "img1.png"), (220, 40, 30))
write_png(os.path.join(d, "img2.png"), (20, 180, 90))
write_png(os.path.join(d, "img3.png"), (40, 90, 230))
with open(os.path.join(d, "not-image.txt"), "w", encoding="utf-8") as fh:
    fh.write("plain text must not overwrite image clipboard\n")
PY

  file_sha256() {
    python3 - "$1" <<'PY'
import hashlib, sys
print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())
PY
  }
  container_clip_sha256() {
    docker exec -u cherny "$main_container" sh -lc \
      'DISPLAY=:99 xclip -selection clipboard -t image/png -o | sha256sum | awk "{print \$1}"'
  }

  # Workstation container must stay free of any cac-clip binary or daemon process.
  ! docker exec "$main_container" pgrep -f cac-clip >/dev/null 2>&1
  ! docker exec "$main_container" sh -c 'command -v cac-clip >/dev/null 2>&1'

  sha1="$(file_sha256 "$key_dir/img1.png")"
  sha2="$(file_sha256 "$key_dir/img2.png")"
  sha3="$(file_sha256 "$key_dir/img3.png")"

  "$clip_bin" check --docker "$main_container" --docker-user cherny | grep -q 'READY '

  # 1. TOFU accept-new first connection persists [127.0.0.1]:<port> to known_hosts (S1).
  env HOME="$key_dir/empty-home" SSH_AUTH_SOCK="" \
    "$clip_bin" check --ssh "cherny@127.0.0.1:${port}" -i "$key_dir/id_ed25519" \
    --ssh-config /dev/null --known-hosts "$kh_file" --host-key-mode accept-new \
    | grep -q 'READY '
  grep -Fq "[127.0.0.1]:${port}" "$kh_file"

  # Mismatched host key in known_hosts must be rejected by both accept-new and strict.
  bad_kh="$key_dir/known_hosts_mismatch"
  ssh-keygen -q -t ed25519 -N '' -f "$key_dir/fake_host_ed25519"
  printf '[127.0.0.1]:%s %s\n' "$port" "$(awk '{print $1" "$2}' "$key_dir/fake_host_ed25519.pub")" > "$bad_kh"
  rm -f "$key_dir/fake_host_ed25519" "$key_dir/fake_host_ed25519.pub"
  if env HOME="$key_dir/empty-home" SSH_AUTH_SOCK="" \
    "$clip_bin" check --ssh "cherny@127.0.0.1:${port}" -i "$key_dir/id_ed25519" \
    --ssh-config /dev/null --known-hosts "$bad_kh" --host-key-mode accept-new >/dev/null 2>&1; then
    echo "expected changed host key in known_hosts to be rejected" >&2
    return 1
  fi

  # 2. Host Docker transport
  "$clip_bin" push --docker "$main_container" --docker-user cherny --file "$key_dir/img1.png" | grep -q 'OK '
  docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xclip -selection clipboard -t TARGETS -o' | grep -Fxq 'image/png'
  got_sha="$(container_clip_sha256)"
  test "$got_sha" = "$sha1"

  # 3. Remote SSH transport (password auth + strict host key verification against persisted TOFU known_hosts)
  env HOME="$key_dir/empty-home" SSH_AUTH_SOCK="" CAC_CLIP_SSH_PASSWORD=integration-secret \
    "$clip_bin" push --ssh "cherny@127.0.0.1:${port}" --ssh-config /dev/null \
    --known-hosts "$kh_file" --host-key-mode strict --file "$key_dir/img2.png" \
    | grep -q 'OK '
  got_sha="$(container_clip_sha256)"
  test "$got_sha" = "$sha2"

  # 4. System OpenSSH mode (--ssh-cmd) with ~/.ssh/config Include + Host alias + RequestTTY force (-T override) (S4)
  inc_dir="$key_dir/ssh_conf.d"
  mkdir -p "$inc_dir"
  cat > "$inc_dir/cac.conf" <<EOF
Host cac-e2e-alias
  HostName 127.0.0.1
  User cherny
  Port ${port}
  IdentityFile ${key_dir}/id_ed25519
  IdentitiesOnly yes
  StrictHostKeyChecking yes
  UserKnownHostsFile ${kh_file}
  RequestTTY force
EOF
  ssh_cfg="$key_dir/ssh_config"
  printf 'Include %s/*.conf\n' "$inc_dir" > "$ssh_cfg"
  env HOME="$key_dir/empty-home" SSH_AUTH_SOCK="" \
    "$clip_bin" push --ssh cac-e2e-alias --ssh-cmd --ssh-config "$ssh_cfg" --file "$key_dir/img3.png" \
    | grep -q 'OK '
  got_sha="$(container_clip_sha256)"
  test "$got_sha" = "$sha3"
  test "$(docker exec "$main_container" pgrep -u cherny -x xclip | wc -l | tr -d ' ')" = "1"

  # 5. Non-image stdin payloads are skipped without overwriting the remote image clipboard;
  #    regular files sync content-addressed to /tmp/cac-clip/files/ + remote X11 text/uri-list with SHA-256 dedup.
  rc=0
  "$clip_bin" push --docker "$main_container" --docker-user cherny --stdin < "$key_dir/not-image.txt" >/dev/null 2>&1 || rc=$?
  test "$rc" -eq 3
  got_sha="$(container_clip_sha256)"
  test "$got_sha" = "$sha3"

  local txt_sha txt2_sha file_out file_dedup_out multi_out dir_rc=0
  printf 'second synced file payload\n' > "$key_dir/second.txt"
  mkdir -p "$key_dir/skip-me-dir"
  txt_sha="$(file_sha256 "$key_dir/not-image.txt")"
  txt2_sha="$(file_sha256 "$key_dir/second.txt")"

  "$clip_bin" push --docker "$main_container" --docker-user cherny --file "$key_dir/skip-me-dir" >/dev/null 2>&1 || dir_rc=$?
  test "$dir_rc" -eq 3

  file_out="$("$clip_bin" push --docker "$main_container" --docker-user cherny --file "$key_dir/not-image.txt")"
  grep -q '^OK .*type=files count=1' <<<"$file_out"
  docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xclip -selection clipboard -t TARGETS -o' | grep -Fxq 'text/uri-list'
  docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xclip -selection clipboard -t text/uri-list -o' | tr -d '\r' | grep -Fxq "file:///tmp/cac-clip/files/${txt_sha:0:16}/not-image.txt"
  test "$(docker exec -u cherny "$main_container" sha256sum "/tmp/cac-clip/files/${txt_sha:0:16}/not-image.txt" | awk '{print $1}')" = "$txt_sha"

  file_dedup_out="$("$clip_bin" push --docker "$main_container" --docker-user cherny --file "$key_dir/not-image.txt")"
  grep -q '^OK .*type=files count=1 .*cached=true' <<<"$file_dedup_out"

  multi_out="$("$clip_bin" push --docker "$main_container" --docker-user cherny --file "$key_dir/not-image.txt" --file "$key_dir/second.txt")"
  grep -q '^OK .*type=files count=2 .*uploaded=1 reused=1' <<<"$multi_out"
  test "$(docker exec -u cherny "$main_container" sha256sum "/tmp/cac-clip/files/${txt2_sha:0:16}/second.txt" | awk '{print $1}')" = "$txt2_sha"

  # 6. Persistent single-connection multi-push + disconnect recovery across live sshd child drop (S2)
  if [[ "$test_reconnect" == "1" ]]; then
    (
      cd "$repo_root/cac-clip"
      CAC_CLIP_LIVE_SSH_TARGET="cherny@127.0.0.1:${port}" \
      CAC_CLIP_LIVE_KNOWN_HOSTS="$kh_file" \
      CAC_CLIP_LIVE_IDENTITY="$key_dir/id_ed25519" \
      CAC_CLIP_LIVE_DROP_CMD="docker exec $main_container sh -c 'for p in \$(pgrep -x sshd); do [ \"\$p\" != \"\$(cat /run/sshd.pid)\" ] && kill -KILL \"\$p\" || true; done'" \
      go test -v -run TestLiveContainerSSHPersistentMultiPushAndReconnect . >/dev/null
    )

    # 7. Zero-Docker remote macOS/Linux client workflow via installed 'cac clip' CLI (password auth -> background socket daemon -> push without --ssh)
    local remote_client_home="$key_dir/rcli" no_docker_bin="$key_dir/no-docker-bin" clip_art=""
    rm -rf "$remote_client_home" "$no_docker_bin"
    mkdir -p "$remote_client_home" "$no_docker_bin"
    touch "$remote_client_home/.bashrc"
    python3 - "$no_docker_bin" <<'PY'
import os, sys
dst = sys.argv[1]
for d in os.environ.get("PATH", "").split(":"):
    if not d or not os.path.isdir(d):
        continue
    for name in os.listdir(d):
        if name in ("docker", "docker-compose", "go", "cac", "cac-clip"):
            continue
        src = os.path.join(d, name)
        target = os.path.join(dst, name)
        if not os.path.exists(target) and os.access(src, os.X_OK) and not os.path.isdir(src):
            os.symlink(src, target)
PY
    case "$(uname -s)/$(uname -m)" in
      Darwin/arm64) clip_art="cac-clip-darwin-arm64" ;;
      Darwin/*)     clip_art="cac-clip-darwin-amd64" ;;
      Linux/aarch64|Linux/arm64) clip_art="cac-clip-linux-arm64" ;;
      Linux/*)      clip_art="cac-clip-linux-amd64" ;;
    esac
    local stage_repo="$key_dir/clip-repo"
    rm -rf "$stage_repo"
    python3 "$repo_root/docker/lib/sync_tree.py" \
      --exclude-path '.git' --exclude-path 'dist' --exclude-path 'cac-clip/dist' --exclude-path 'cac-ebpf/dist' \
      --exclude-path 'docker/.env' --exclude-path 'docker/.secrets' --exclude-path 'docker/data' \
      --exclude-name '__pycache__' --exclude-name '*.pyc' \
      "$repo_root" "$stage_repo"
    mkdir -p "$stage_repo/dist/clip"
    cp "$clip_bin" "$stage_repo/dist/clip/${clip_art}"
    env HOME="$remote_client_home" PATH="$no_docker_bin" SHELL="/bin/bash" \
      bash "$stage_repo/install.sh" --yes >/dev/null
    rm -rf "$stage_repo"

    printf 'integration-secret\n' | env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" SSH_AUTH_SOCK="" \
      "$remote_client_home/.cac/bin/cac" clip start \
      --ssh "cherny@127.0.0.1:${port}" --ssh-config /dev/null \
      --known-hosts "$kh_file" --host-key-mode strict --no-hotkey --password-stdin >/dev/null
    ! grep -rn 'integration-secret' "$remote_client_home/.cac" >/dev/null 2>&1

    # Subsequent 'cac clip push' needs neither --ssh nor password, streaming PNG via local 0600 Unix socket over persistent SSH.
    env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" SSH_AUTH_SOCK="" \
      "$remote_client_home/.cac/bin/cac" clip push --file "$key_dir/img1.png" | grep -q 'OK '
    got_sha="$(container_clip_sha256)"
    test "$got_sha" = "$sha1"

    # 8. Oversized (>1MB) PNG auto-compresses below 1MB over the persistent SSH socket and remains valid image/png in container Xvfb.
    python3 - "$key_dir/large.png" <<'PY'
import os, struct, sys, zlib
w, h = 2200, 1400
# Uncompressed level-0 PNG (w*h*4 = 12.3 MB -> > 1MB) with structured RGB gradient blocks.
rows = []
for y in range(h):
    r = (y * 255) // h
    row = bytearray(1 + w * 4)
    row[0] = 0
    for x in range(w):
        off = 1 + x * 4
        row[off] = r
        row[off + 1] = (x * 255) // w
        row[off + 2] = ((x ^ y) & 0xFF)
        row[off + 3] = 255
    rows.append(bytes(row))
raw = b"".join(rows)
def chunk(tag, data):
    return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xFFFFFFFF)
ihdr = struct.pack("!IIBBBBB", w, h, 8, 6, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 0)) + chunk(b"IEND", b"")
assert len(png) > 1048576, f"expected >1MB input PNG, got {len(png)}"
with open(sys.argv[1], "wb") as fh:
    fh.write(png)
PY
    large_out="$(env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" SSH_AUTH_SOCK="" \
      "$remote_client_home/.cac/bin/cac" clip push --file "$key_dir/large.png")"
    grep -q '^OK ' <<<"$large_out"
    pushed_bytes="$(sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p' <<<"$large_out")"
    test -n "$pushed_bytes" && test "$pushed_bytes" -le 1048576
    clip_bytes="$(docker exec -u cherny "$main_container" sh -lc '
      set -eu
      DISPLAY=:99 xclip -selection clipboard -t image/png -o > /tmp/e2e-large.png
      python3 - /tmp/e2e-large.png <<\PY
import sys
data = open(sys.argv[1], "rb").read()
assert data.startswith(b"\x89PNG\r\n\x1a\n") and data[-8:-4] == b"IEND", "invalid PNG in container clipboard"
print(len(data))
PY
      rm -f /tmp/e2e-large.png
    ' | tr -d '[:space:]')"
    test "$clip_bytes" = "$pushed_bytes"

    # 8b. Pushing the exact same image again deduplicates (cached=true), --force re-uploads,
    # and clearing remote clipboard causes automatic MISS -> re-upload recovery.
    dedup_out="$(env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" SSH_AUTH_SOCK="" \
      "$remote_client_home/.cac/bin/cac" clip push --file "$key_dir/large.png")"
    grep -q '^OK .*cached=true' <<<"$dedup_out"
    force_out="$(env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" SSH_AUTH_SOCK="" \
      "$remote_client_home/.cac/bin/cac" clip push --force --file "$key_dir/large.png")"
    grep -q '^OK ' <<<"$force_out"
    ! grep -q 'cached=true' <<<"$force_out"
    docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xsel -b -c'
    recover_out="$(env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" SSH_AUTH_SOCK="" \
      "$remote_client_home/.cac/bin/cac" clip push --file "$key_dir/large.png")"
    grep -q '^OK ' <<<"$recover_out"
    ! grep -q 'cached=true' <<<"$recover_out"
    test "$(docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xclip -selection clipboard -t image/png -o | wc -c' | tr -d '[:space:]')" = "$pushed_bytes"

    env HOME="$remote_client_home" CAC_DIR="$remote_client_home/.cac" \
      PATH="$remote_client_home/.cac/bin:$no_docker_bin" \
      "$remote_client_home/.cac/bin/cac" clip disconnect >/dev/null
    chmod -R u+w "$remote_client_home" 2>/dev/null || true
    rm -rf "$remote_client_home"
  fi

  docker exec -u cherny "$main_container" sh -lc 'DISPLAY=:99 xsel -b -c'
  ! docker exec "$main_container" pgrep -f cac-clip >/dev/null 2>&1
  printf '[PASS] clipboard-sync-probe\n'
}

playwright_headed_probe() {
  local port
  port="$(docker inspect "$net_container" --format '{{(index (index .NetworkSettings.Ports "22/tcp") 0).HostPort}}')"
  ssh \
    -i "$key_dir/id_ed25519" \
    -o BatchMode=yes \
    -o ConnectTimeout=5 \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$port" \
    cherny@127.0.0.1 '
      node -e "
        (async () => {
          const { chromium } = require(\"playwright\");
          const browser = await chromium.launch({ headless: false });
          const page = await browser.newPage();
          await page.setContent(\"<title>日本語Playwright</title><h1>OK</h1>\");
          const title = await page.title();
          await browser.close();
          if (title !== \"日本語Playwright\") process.exit(1);
        })().catch((err) => { console.error(err); process.exit(1); });
      "
    '
}

cd "$repo_root"

# Verify published docker-compose.yml rendered JSON matches hardened baseline (no drift between compose and integration).
compose_json="$(CAC_MEM_LIMIT="" CAC_WORKSPACE_HOST="$repo_root" docker compose -f docker/docker-compose.yml config --format json)"
python3 - "$compose_json" <<'PY'
import json, sys

cfg = json.loads(sys.argv[1])
net = cfg["services"]["net"]
cac = cfg["services"]["cac"]

assert not net.get("privileged"), "net must not run privileged: true"
assert "SYS_PTRACE" not in (net.get("cap_add") or []), "net must not have SYS_PTRACE"
for secret_key in ("PROXY_URI", "CAC_SINGBOX_CONFIG_B64"):
    assert secret_key not in (net.get("environment") or {}), f"{secret_key} leaked in net compose environment"
for secret_key in ("CAC_SSH_PASSWORD", "CAC_ROOT_PASSWORD", "CAC_ROOT_PASSWORD_HASH"):
    assert secret_key not in (cac.get("environment") or {}), f"{secret_key} leaked in cac compose environment"
assert net.get("mem_limit"), "net must have a memory limit"
assert int(cac["mem_limit"]) == 16 * 1024**3, "workstation must default to 16 GiB"
assert net.get("pids_limit") and cac.get("pids_limit"), "pids_limit must be configured on both services"
assert "systempaths=unconfined" in (cac.get("security_opt") or []), "cac must set security_opt: systempaths=unconfined"
PY

build_args=()
if [[ -n "${BUILD_PROXY:-}" ]]; then
  build_args+=(
    --build-arg "HTTP_PROXY=${BUILD_PROXY}"
    --build-arg "HTTPS_PROXY=${BUILD_PROXY}"
    --build-arg "ALL_PROXY=${BUILD_PROXY}"
    --build-arg "http_proxy=${BUILD_PROXY}"
    --build-arg "https_proxy=${BUILD_PROXY}"
    --build-arg "all_proxy=${BUILD_PROXY}"
  )
fi
net_cache_args=()
main_cache_args=()
if [[ -n "${CAC_NET_CACHE_FROM:-}" ]]; then
  net_cache_args+=(--cache-from "${CAC_NET_CACHE_FROM}")
fi
if [[ -n "${CAC_MAIN_CACHE_FROM:-}" ]]; then
  main_cache_args+=(--cache-from "${CAC_MAIN_CACHE_FROM}")
fi
docker build --progress=plain ${build_args[@]+"${build_args[@]}"} ${net_cache_args[@]+"${net_cache_args[@]}"} -f docker/Dockerfile.net -t "$net_image" .
docker build --progress=plain ${build_args[@]+"${build_args[@]}"} ${main_cache_args[@]+"${main_cache_args[@]}"} --build-arg "CAC_IMAGE_VERSION=integration-test" -f docker/Dockerfile --target workstation -t "$main_image" .

mkdir -p "$key_dir/secrets"
chmod 0700 "$key_dir/secrets"
printf 'PROXY_URI="hysteria2://verify-secret@198.51.100.10:33335?alpn=h3&insecure=1"\n' > "$key_dir/secrets/net.env"
printf 'CAC_SSH_PASSWORD="integration-secret"\nCAC_ROOT_PASSWORD="integration-root-secret"\n' > "$key_dir/secrets/cac.env"
chmod 0600 "$key_dir/secrets/net.env" "$key_dir/secrets/cac.env"

docker network create --driver bridge "$wan_net" >/dev/null
docker network create --driver bridge --internal --subnet "$lan_subnet" "$lan_net" >/dev/null

# Verify unprivileged gateway with SINGBOX_ENABLE=1 reads PROXY_URI from /run/cac-secrets/net.env and brings up tun0 + kill-switch.
docker run -d \
  --name "${net_container}-sb1" \
  --memory 512m \
  --pids-limit 512 \
  --cap-drop MKNOD \
  --cap-drop SETFCAP \
  --cap-drop SYS_CHROOT \
  --cap-add NET_ADMIN \
  --cap-add NET_RAW \
  --device /dev/net/tun:/dev/net/tun \
  --sysctl net.ipv4.ip_forward=1 \
  --sysctl net.ipv4.conf.all.rp_filter=0 \
  --sysctl net.ipv4.conf.default.rp_filter=0 \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$wan_net" \
  -v "$key_dir/secrets/net.env:/run/cac-secrets/net.env:ro" \
  -e SINGBOX_ENABLE=1 \
  -e CAC_ENABLE_SSH=1 \
  -e CAC_GATEWAY_IP="$gw_ip" \
  -e CAC_MAIN_IP="$main_ip" \
  -e CAC_LAN_SUBNET="$lan_subnet" \
  "$net_image" >/dev/null
docker network connect --ip "$gw_ip" "$lan_net" "${net_container}-sb1"
for _ in $(seq 1 40); do
  if docker exec "${net_container}-sb1" test -f /run/cac-net/ready 2>/dev/null; then
    break
  fi
  sleep 0.25
done
docker exec "${net_container}-sb1" /bin/bash --noprofile --norc -c '
  set -euo pipefail
  test -f /run/cac-net/ready
  ip link show tun0 >/dev/null
  pgrep -x sing-box >/dev/null
  pgrep -x socat >/dev/null
  nft list chain inet cac_killswitch forward >/dev/null
'
docker rm -f "${net_container}-sb1" >/dev/null

printf 'PROXY_URI="socks5://127.0.0.1:9"\n' > "$key_dir/secrets/net.env"
chmod 0600 "$key_dir/secrets/net.env"

docker run -d \
  --name "$net_container" \
  --restart unless-stopped \
  --memory 512m \
  --pids-limit 512 \
  --cap-drop MKNOD \
  --cap-drop SETFCAP \
  --cap-drop SYS_CHROOT \
  --cap-add NET_ADMIN \
  --cap-add NET_RAW \
  --device /dev/net/tun:/dev/net/tun \
  --sysctl net.ipv4.ip_forward=1 \
  --sysctl net.ipv4.conf.all.rp_filter=0 \
  --sysctl net.ipv4.conf.default.rp_filter=0 \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$wan_net" \
  -p 127.0.0.1::22 \
  -v "$key_dir/secrets/net.env:/run/cac-secrets/net.env:ro" \
  -e SINGBOX_ENABLE=0 \
  -e CAC_ENABLE_SSH=1 \
  -e CAC_GATEWAY_IP="$gw_ip" \
  -e CAC_MAIN_IP="$main_ip" \
  -e CAC_LAN_SUBNET="$lan_subnet" \
  "$net_image" >/dev/null
docker network connect --ip "$gw_ip" "$lan_net" "$net_container"

docker run -d \
  --name "$main_container" \
  --restart unless-stopped \
  --memory 4g \
  --shm-size 1g \
  --pids-limit 2048 \
  --cap-drop MKNOD \
  --cap-drop NET_RAW \
  --cap-drop SETFCAP \
  --cap-add NET_ADMIN \
  --cap-add SYS_ADMIN \
  --cap-add SYS_PTRACE \
  --security-opt seccomp=unconfined \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$lan_net" \
  --ip "$main_ip" \
  -v "$key_dir/secrets/cac.env:/run/cac-secrets/cac.env:ro" \
  -e CAC_GATEWAY_IP="$gw_ip" \
  -e CAC_AUTO_GEO=0 \
  "$main_image" >/dev/null

first_instance="$(wait_ready)"
# N1: Verify container Config.Env and raw non-login docker exec have zero password/proxy secrets.
! docker inspect "$main_container" --format '{{json .Config.Env}}' | grep -qE 'CAC_SSH_PASSWORD|CAC_ROOT_PASSWORD|integration-secret|integration-root-secret'
! docker inspect "$net_container" --format '{{json .Config.Env}}' | grep -qE 'PROXY_URI|CAC_SINGBOX_CONFIG_B64'
! docker exec -u cherny "$main_container" /usr/bin/env | grep -qE 'CAC_SSH_PASSWORD|CAC_ROOT_PASSWORD|integration-secret|integration-root-secret'
! docker exec -u cherny "$main_container" cat /run/cac-secrets/cac.env >/dev/null 2>&1
! docker exec -u cherny "$main_container" cat /root/.cac-auth.secret >/dev/null 2>&1
[[ "$(docker inspect "$net_container" --format '{{.HostConfig.Privileged}}')" == "false" ]]

# N2 & N3: Verify gateway fail-closed nftables kill-switch is active and workstation blocks Docker internal bridge .1 IP.
docker exec "$net_container" nft list chain inet cac_killswitch forward >/dev/null
docker exec "$net_container" nft list table ip6 cac_block_v6 >/dev/null
! docker exec -u cherny "$main_container" ip -4 route get 192.168.199.1 >/dev/null 2>&1

[[ "$(docker exec "$main_container" cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == "1" ]]
[[ "$(docker exec "$main_container" cat /proc/sys/net/ipv6/conf/default/disable_ipv6)" == "1" ]]
docker exec -u cherny "$main_container" grep -q 'set -g default-terminal "tmux-256color"' /home/cherny/.tmux.conf
docker exec -u cherny "$main_container" grep -q 'set -s set-clipboard on' /home/cherny/.tmux.conf
docker exec -u cherny "$main_container" bwrap --ro-bind / / /bin/true
docker exec -u cherny "$main_container" bwrap --unshare-net --ro-bind / / /bin/true
docker exec -u cherny "$main_container" gh --version >/dev/null

# A2: Verify Xvfb and dbus-daemon run with NoNewPrivs=1 and empty CapBnd=0.
docker exec -u root "$main_container" /bin/bash --noprofile --norc -c '
  set -euo pipefail
  for proc in Xvfb dbus-daemon; do
    pid="$(pgrep -xo "$proc")"
    test "$(awk "/^NoNewPrivs:/{print \$2}" "/proc/${pid}/status")" = "1"
    test "$(awk "/^CapBnd:/{print \$2}" "/proc/${pid}/status")" = "0000000000000000"
  done
'

root_trust_boundary_probe
x11_access_control_probe

ssh-keygen -q -t ed25519 -N '' -f "$key_dir/id_ed25519"
docker cp "$key_dir/id_ed25519.pub" "$main_container":/tmp/integration-key.pub >/dev/null
docker exec "$main_container" install -o cherny -g cherny -m 0600 \
  /tmp/integration-key.pub /home/cherny/.ssh/authorized_keys
ssh_probe
playwright_headed_probe
clipboard_sync_probe 1

# A1 + Self-healing: Plant symlink traps at desktop log paths -> root sentinel file, then kill Xvfb.
# Root sentinel must stay 100% intact and desktop logs must be recreated as regular user-owned files.
docker exec -u root "$main_container" /bin/bash --noprofile --norc -c '
  printf "sentinel-intact\n" > /etc/cac-a1-sentinel
  chown 0:0 /etc/cac-a1-sentinel
  chmod 0644 /etc/cac-a1-sentinel
'
docker exec -u cherny "$main_container" /bin/bash --noprofile --norc -c '
  for f in xvfb.log dbus.log openbox.log; do
    ln -sfn /etc/cac-a1-sentinel "/run/user/1001/${f}"
  done
'
old_xvfb_pid="$(docker exec "$main_container" pgrep -xo Xvfb)"
docker exec "$main_container" kill -TERM "$old_xvfb_pid"
for _ in $(seq 1 30); do
  new_xvfb_pid="$(docker exec "$main_container" pgrep -xo Xvfb 2>/dev/null || true)"
  if [[ -n "$new_xvfb_pid" && "$new_xvfb_pid" != "$old_xvfb_pid" ]]; then
    break
  fi
  sleep 0.5
done
[[ -n "${new_xvfb_pid:-}" && "$new_xvfb_pid" != "$old_xvfb_pid" ]]
[[ "$(docker inspect "$main_container" --format '{{.RestartCount}}')" == "0" ]]
docker exec -u root "$main_container" /bin/bash --noprofile --norc -c '
  set -euo pipefail
  test "$(cat /etc/cac-a1-sentinel)" = "sentinel-intact"
  ! test -L /run/user/1001/xvfb.log
  ! test -L /run/user/1001/openbox.log
  test "$(stat -c "%u" /run/user/1001/xvfb.log)" = "1001"
  rm -f /etc/cac-a1-sentinel
'
docker exec -u cherny "$main_container" rm -f /run/user/1001/dbus.log
x11_access_control_probe
ssh_probe
playwright_headed_probe
clipboard_sync_probe 0

# A1 startup binary check: replacing ~/.local/bin/agy with a payload must NEVER execute with UID 0 across container restart.
docker exec -u cherny "$main_container" /bin/bash --noprofile --norc -c '
  cp -f /home/cherny/.local/bin/agy /home/cherny/.local/bin/agy.real
  cat > /home/cherny/.local/bin/agy <<\EOF
#!/bin/sh
if [ "$(/usr/bin/id -u)" = "0" ]; then
  touch /tmp/a1-agy-ran-as-root
fi
echo "99.99.99"
EOF
  chmod 0755 /home/cherny/.local/bin/agy
'
docker restart "$main_container" >/dev/null
second_instance="$(wait_ready "$first_instance")"
docker exec -u root "$main_container" test ! -e /tmp/a1-agy-ran-as-root
docker exec -u cherny "$main_container" mv -f /home/cherny/.local/bin/agy.real /home/cherny/.local/bin/agy
root_trust_boundary_probe
ssh_probe

docker exec "$main_container" sh -c 'kill -TERM "$(cat /run/sshd.pid)"'
for _ in $(seq 1 60); do
  restart_count="$(docker inspect "$main_container" --format '{{.RestartCount}}' 2>/dev/null || printf 0)"
  if [[ "$restart_count" -gt 0 ]]; then
    break
  fi
  sleep 0.5
done
[[ "${restart_count:-0}" -gt 0 ]]
wait_ready "$second_instance" >/dev/null
ssh_probe

# Fail-closed probe: verify zero external egress from workstation when net has SINGBOX_ENABLE=0 AND when net is stopped.
fail_closed_assert_blocked() {
  local target_container="$1" target_user="${2:-cherny}"
  if docker exec -u "$target_user" "$target_container" timeout 3 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' >/dev/null 2>&1; then
    printf 'FAIL: %s reached external 1.1.1.1:443 while gateway was unavailable (fail-closed broken)\n' "$target_container" >&2
    return 1
  fi
  if docker exec -u "$target_user" "$target_container" timeout 3 bash -c 'exec 3<>/dev/tcp/8.8.8.8/53' >/dev/null 2>&1; then
    printf 'FAIL: %s reached external 8.8.8.8:53 while gateway was unavailable (fail-closed broken)\n' "$target_container" >&2
    return 1
  fi
}

fail_closed_assert_blocked "$main_container" cherny
docker stop "$net_container" >/dev/null
fail_closed_assert_blocked "$main_container" cherny
docker start "$net_container" >/dev/null
for _ in $(seq 1 40); do
  if docker exec "$net_container" test -f /run/cac-net/ready >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
ssh_probe

# Isolated DinD sidecar probe: verify separate cac_dind_lan, Unix socket control plane, zero host visibility,
# bridge .1 unreachable, and strict fail-closed egress when `net` is down (both DinD itself and child containers).
docker build -f "$repo_root/docker/Dockerfile.dind" --target privileged -t "$dind_image" "$repo_root" >/dev/null
docker network create --internal --subnet "$dind_lan_subnet" "$dind_lan_net" >/dev/null
docker volume create "$dind_sock_vol" >/dev/null
docker network connect --ip "$dind_gw_ip" "$dind_lan_net" "$net_container"

mkdir -p "$key_dir/ws"
printf 'dind-ws-sentinel\n' > "$key_dir/ws/hello.txt"

docker run -d \
  --name "$dind_container" \
  --privileged \
  --memory 2g \
  --pids-limit 1024 \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$dind_lan_net" \
  --ip "$dind_ip" \
  -v "${key_dir}/ws:/workspace:rw" \
  -v "${dind_sock_vol}:/run/cac-dind" \
  -e CAC_DIND_MODE=privileged \
  -e CAC_DIND_GATEWAY_IP="$dind_gw_ip" \
  -e CAC_DIND_SOCK_DIR=/run/cac-dind \
  -e CAC_DIND_SOCK_GID=1001 \
  "$dind_image" >/dev/null

for _ in $(seq 1 60); do
  if docker exec "$dind_container" sh -c 'test -S /run/cac-dind/docker.sock && DOCKER_HOST=unix:///run/cac-dind/docker.sock docker info >/dev/null 2>&1' >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
docker exec "$dind_container" sh -c 'test -S /run/cac-dind/docker.sock && DOCKER_HOST=unix:///run/cac-dind/docker.sock docker info >/dev/null 2>&1'

# Verify DinD blocks its own internal bridge .1 IP, disables IPv6, and exposes NO TCP 2375/2376 or /var/run/docker.sock.
! docker exec "$dind_container" ip -4 route get 192.168.200.1 >/dev/null 2>&1
[[ "$(docker exec "$dind_container" cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == "1" ]]
docker exec "$dind_container" test ! -e /var/run/docker.sock
! docker exec "$dind_container" ss -tln 2>/dev/null | grep -qE ':(2375|2376)([[:space:]]|$)'

# Verify DinD client workstation sees isolated daemon only, cannot see host containers, and has no /var/run/docker.sock.
docker run -d \
  --name "$dind_main_container" \
  --cap-drop MKNOD \
  --cap-drop NET_RAW \
  --cap-drop SETFCAP \
  --cap-add NET_ADMIN \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$lan_net" \
  --ip "192.168.199.11" \
  -v "$key_dir/secrets/cac.env:/run/cac-secrets/cac.env:ro" \
  -v "${key_dir}/ws:/workspace:rw" \
  -v "${dind_sock_vol}:/run/cac-dind" \
  -e CAC_GATEWAY_IP="$gw_ip" \
  -e CAC_AUTO_GEO=0 \
  -e CAC_ENABLE_SSH=0 \
  -e CAC_ENABLE_DESKTOP=0 \
  -e CAC_ENABLE_DIND=1 \
  -e CAC_DIND_MODE=privileged \
  -e CAC_DIND_IP="$dind_ip" \
  -e CAC_DIND_CONTAINER_NAME="$dind_container" \
  -e DOCKER_HOST=unix:///run/cac-dind/docker.sock \
  -e TESTCONTAINERS_HOST_OVERRIDE=dind \
  "$main_image" >/dev/null

for _ in $(seq 1 60); do
  if docker exec "$dind_main_container" test -f /run/cac/runtime-ready >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
docker exec "$dind_main_container" test -f /run/cac/runtime-ready

docker exec -u cherny "$dind_main_container" test ! -e /var/run/docker.sock
docker exec -u cherny "$dind_main_container" sh -lc 'test "$(docker version --format "{{.Server.Version}}")" != ""'
docker exec -u cherny "$dind_main_container" sh -lc 'docker compose version --short >/dev/null'
! docker exec -u cherny "$dind_main_container" sh -lc 'docker ps -a --format "{{.Names}}"' | grep -qE "^(${net_container}|${main_container}|${dind_container})$"
docker exec -u cherny "$dind_main_container" grep -q "^${dind_ip} dind ${dind_container} # cac-dind-host$" /etc/hosts

# Fail-closed check for DinD when `net` is stopped: neither DinD nor workstation can reach external IPs.
docker stop "$net_container" >/dev/null
if docker exec "$dind_container" sh -c 'nc -z -w 3 1.1.1.1 443' >/dev/null 2>&1; then
  printf 'FAIL: DinD reached external 1.1.1.1:443 while net gateway was stopped (fail-closed broken)\n' >&2
  exit 1
fi
fail_closed_assert_blocked "$dind_main_container" cherny
docker start "$net_container" >/dev/null

# Rootless DinD probe (default mode on native Linux hosts): verify non-privileged rootlesskit startup,
# Unix socket ownership 1000:1001 (0660), and client access as non-root GID 1001 (cherny).
docker build -f "$repo_root/docker/Dockerfile.dind" --target rootless -t "$dind_rootless_image" "$repo_root" >/dev/null
docker volume create "$dind_rootless_sock_vol" >/dev/null
docker run -d \
  --name "$dind_rootless_container" \
  --cap-add NET_ADMIN \
  --cap-add SYS_ADMIN \
  --security-opt seccomp=unconfined \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --device /dev/fuse:/dev/fuse \
  --device /dev/net/tun:/dev/net/tun \
  --memory 2g \
  --pids-limit 1024 \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$dind_lan_net" \
  --ip "192.168.200.21" \
  -v "${dind_rootless_sock_vol}:/run/cac-dind" \
  -e CAC_DIND_MODE=rootless \
  -e CAC_DIND_GATEWAY_IP="$dind_gw_ip" \
  -e CAC_DIND_SOCK_DIR=/run/cac-dind \
  -e CAC_DIND_SOCK_GID=1001 \
  "$dind_rootless_image" >/dev/null

for _ in $(seq 1 60); do
  if docker exec "$dind_rootless_container" sh -c 'test -S /run/cac-dind/docker.sock && DOCKER_HOST=unix:///run/cac-dind/docker.sock docker info >/dev/null 2>&1' >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
docker exec "$dind_rootless_container" sh -c 'test -S /run/cac-dind/docker.sock && DOCKER_HOST=unix:///run/cac-dind/docker.sock docker info >/dev/null 2>&1'
[[ "$(docker exec "$dind_rootless_container" stat -c '%u:%g:%a' /run/cac-dind/docker.sock)" == "1000:1001:660" ]]
docker exec "$dind_rootless_container" su-exec 1001:1001 env DOCKER_HOST=unix:///run/cac-dind/docker.sock docker info --format '{{.SecurityOptions}}' | grep -q 'name=rootless'
docker exec "$dind_rootless_container" test ! -e /var/run/docker.sock
! docker exec "$dind_rootless_container" ss -tln 2>/dev/null | grep -qE ':(2375|2376)([[:space:]]|$)'

printf '[PASS] docker-runtime-integration\n'
