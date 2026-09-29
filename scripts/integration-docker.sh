#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
run_id="${PPID}-$$"
main_image="cac-docker-claude:integration-${run_id}"
bridge_image="cac-docker-claude-proxy-bridge:integration-${run_id}"
socket_image="cac-docker-claude-socket-proxy:integration-${run_id}"
container_name="cac-integration-${run_id}"
socket_container="${container_name}-socket"
key_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-integration-key.XXXXXX")"

cleanup() {
  docker rm -f "$container_name" >/dev/null 2>&1 || true
  docker rm -f "$socket_container" >/dev/null 2>&1 || true
  docker image rm "$main_image" "$bridge_image" "$socket_image" >/dev/null 2>&1 || true
  rm -rf "$key_dir"
}
trap cleanup EXIT

wait_ready() {
  local previous_instance="${1:-}" instance=""
  for _ in $(seq 1 60); do
    if docker exec "$container_name" sh -c \
      'test -f /run/cac/runtime-ready && test "$(cat /run/cac/runtime-ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)"' \
      >/dev/null 2>&1
    then
      instance="$(docker exec "$container_name" cat /run/cac/runtime-ready)"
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
  port="$(docker inspect "$container_name" --format '{{(index (index .NetworkSettings.Ports "22/tcp") 0).HostPort}}')"
  ssh \
    -i "$key_dir/id_ed25519" \
    -o BatchMode=yes \
    -o ConnectTimeout=5 \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -p "$port" \
    cherny@127.0.0.1 'test -f /run/cac/runtime-ready'
}

cd "$repo_root"
docker build -q -f docker/Dockerfile -t "$main_image" . >/dev/null
docker build -q -f docker/Dockerfile.proxy-bridge -t "$bridge_image" . >/dev/null
docker build -q -f docker/Dockerfile.socket-proxy -t "$socket_image" docker >/dev/null
docker image inspect "$socket_image" --format '{{json .Config.Entrypoint}}' | grep -q 'CAC_DOCKER_PROXY_ALLOWED_RANGE'
docker run -d --name "$socket_container" \
  -e CAC_DOCKER_PROXY_ALLOWED_RANGE=127.0.0.1:255.255.255.255 \
  "$socket_image" >/dev/null
sleep 0.5
[[ "$(docker inspect "$socket_container" --format '{{.State.Running}}')" == "true" ]]
docker rm -f "$socket_container" >/dev/null

docker run --rm --entrypoint sh \
  -e PROXY_URI=socks5://host.docker.internal:17890 \
  -e CAC_CHILD_PROXY_BRIDGE_USER=bridge \
  -e CAC_CHILD_PROXY_BRIDGE_PASSWORD=integration-secret \
  "$bridge_image" \
  -c 'python3 -m ccimage.bridge >/tmp/bridge.json && sing-box check -c /tmp/bridge.json && { timeout 2 sing-box run -c /tmp/bridge.json; test "$?" = 124; }'

docker run -d \
  --name "$container_name" \
  --restart unless-stopped \
  -p 127.0.0.1::22 \
  -e SINGBOX_ENABLE=0 \
  -e PROXY_URI=socks5://127.0.0.1:9 \
  -e CAC_SSH_PASSWORD=integration-secret \
  "$main_image" >/dev/null

first_instance="$(wait_ready)"
[[ "$(docker exec "$container_name" cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == "1" ]]
[[ "$(docker exec "$container_name" cat /proc/sys/net/ipv6/conf/default/disable_ipv6)" == "1" ]]
ssh-keygen -q -t ed25519 -N '' -f "$key_dir/id_ed25519"
docker cp "$key_dir/id_ed25519.pub" "$container_name":/tmp/integration-key.pub >/dev/null
docker exec "$container_name" install -o cherny -g cherny -m 0600 \
  /tmp/integration-key.pub /home/cherny/.ssh/authorized_keys
ssh_probe

docker restart "$container_name" >/dev/null
second_instance="$(wait_ready "$first_instance")"
ssh_probe

docker exec "$container_name" sh -c 'kill -TERM "$(cat /run/sshd.pid)"'
for _ in $(seq 1 60); do
  restart_count="$(docker inspect "$container_name" --format '{{.RestartCount}}' 2>/dev/null || printf 0)"
  if [[ "$restart_count" -gt 0 ]]; then
    break
  fi
  sleep 0.5
done
[[ "${restart_count:-0}" -gt 0 ]]
wait_ready "$second_instance" >/dev/null
ssh_probe

printf '[PASS] docker-runtime-integration\n'
