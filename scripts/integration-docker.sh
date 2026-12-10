#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
run_id="${PPID}-$$"
main_image="cac-docker-claude:integration-${run_id}"
net_image="cac-docker-claude-net:integration-${run_id}"
net_container="cac-int-net-${run_id}"
main_container="cac-int-main-${run_id}"
lan_net="cac-int-lan-${run_id}"
wan_net="cac-int-wan-${run_id}"
lan_subnet="192.168.199.0/24"
gw_ip="192.168.199.2"
main_ip="192.168.199.10"
key_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-integration-key.XXXXXX")"

cleanup() {
  local rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf '=== integration-docker.sh failed (rc=%s) ===\n' "$rc" >&2
    docker logs --tail 60 "$main_container" >&2 2>/dev/null || true
    docker logs --tail 40 "$net_container" >&2 2>/dev/null || true
  fi
  docker rm -f "$main_container" "$net_container" >/dev/null 2>&1 || true
  docker network rm "$lan_net" "$wan_net" >/dev/null 2>&1 || true
  docker image rm "$main_image" "$net_image" >/dev/null 2>&1 || true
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
      test "${PLAYWRIGHT_BROWSERS_PATH:-}" = "/ms-playwright"
      command -v playwright >/dev/null
      command -v codex >/dev/null
      codex --version >/dev/null
      test "$(type -aP agy | awk '\''!seen[$0]++'\'')" = "/home/cherny/.local/bin/agy"
      agy --version >/dev/null
      # Root/sudo hardening: passwordless sudo must fail fast without DNS errors; only configured root password works with zero caching.
      test -z "${CAC_ROOT_PASSWORD:-}${CAC_ROOT_PASSWORD_HASH:-}"
      ! cat /proc/1/environ >/dev/null 2>&1
      test "$(awk '\''/^CapEff:/{print $2}'\'' /proc/self/status)" = "0000000000000000"
      python3 -c "
bnd = int([l.split()[1] for l in open(\"/proc/self/status\") if l.startswith(\"CapBnd:\")][0], 16)
for bit, name in ((13, \"NET_RAW\"), (27, \"MKNOD\"), (31, \"SETFCAP\")):
    assert (bnd & (1 << bit)) == 0, f\"{name} still in CapBnd\"
"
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
docker build -q -f docker/Dockerfile.net -t "$net_image" . >/dev/null
docker build -q -f docker/Dockerfile -t "$main_image" . >/dev/null

docker network create --driver bridge "$wan_net" >/dev/null
docker network create --driver bridge --internal --subnet "$lan_subnet" "$lan_net" >/dev/null

docker run -d \
  --name "$net_container" \
  --restart unless-stopped \
  --privileged \
  --sysctl net.ipv4.ip_forward=1 \
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$wan_net" \
  -p 127.0.0.1::22 \
  -e SINGBOX_ENABLE=0 \
  -e PROXY_URI=socks5://127.0.0.1:9 \
  -e CAC_ENABLE_SSH=1 \
  -e CAC_GATEWAY_IP="$gw_ip" \
  -e CAC_MAIN_IP="$main_ip" \
  -e CAC_LAN_SUBNET="$lan_subnet" \
  "$net_image" >/dev/null
docker network connect --ip "$gw_ip" "$lan_net" "$net_container"

docker run -d \
  --name "$main_container" \
  --restart unless-stopped \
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
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \
  --sysctl net.ipv6.conf.lo.disable_ipv6=1 \
  --network "$lan_net" \
  --ip "$main_ip" \
  -e CAC_GATEWAY_IP="$gw_ip" \
  -e CAC_SSH_PASSWORD=integration-secret \
  -e CAC_ROOT_PASSWORD=integration-root-secret \
  "$main_image" >/dev/null

first_instance="$(wait_ready)"
[[ "$(docker exec "$main_container" cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == "1" ]]
[[ "$(docker exec "$main_container" cat /proc/sys/net/ipv6/conf/default/disable_ipv6)" == "1" ]]
docker exec -u cherny "$main_container" grep -q 'set -g default-terminal "tmux-256color"' /home/cherny/.tmux.conf
docker exec -u cherny "$main_container" grep -q 'set -s set-clipboard on' /home/cherny/.tmux.conf
docker exec -u cherny "$main_container" bwrap --ro-bind / / /bin/true

ssh-keygen -q -t ed25519 -N '' -f "$key_dir/id_ed25519"
docker cp "$key_dir/id_ed25519.pub" "$main_container":/tmp/integration-key.pub >/dev/null
docker exec "$main_container" install -o cherny -g cherny -m 0600 \
  /tmp/integration-key.pub /home/cherny/.ssh/authorized_keys
ssh_probe
playwright_headed_probe

# Killing Xvfb should self-heal in-place without restarting the container or breaking SSH.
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
ssh_probe
playwright_headed_probe

docker restart "$main_container" >/dev/null
second_instance="$(wait_ready "$first_instance")"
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

printf '[PASS] docker-runtime-integration\n'
