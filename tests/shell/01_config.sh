#!/usr/bin/env bash
# Config, dotenv, proxy, platform, image resolution, and C++ tests
# shellcheck disable=SC2034,SC2154  # shared fixtures & sourced src globals live in _common.sh
set -euo pipefail
_cac_test_suite_name="01_config"
# shellcheck source=./_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_common.sh"

# 0. Core dotenv roundtrip and Compose file assembly smoke checks.
(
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

)

# Reloads remove deleted file-owned values, including exports, but retain caller overrides.
(
  _dk_env_file="$tmp_dir/docker/reload.env"
  unset CAC_MEM_LIMIT CAC_PIDS_LIMIT CAC_ENABLE_SSH
  export CAC_SHM_SIZE=3g
  printf 'CAC_MEM_LIMIT=6g\nCAC_PIDS_LIMIT=123\nCAC_SHM_SIZE=1g\n' > "$_dk_env_file"
  _dk_load_env
  [[ "$CAC_MEM_LIMIT" == 6g && "$CAC_SHM_SIZE" == 3g ]]
  printf 'CAC_ENABLE_SSH=1\n' > "$_dk_env_file"
  _dk_load_env
  [[ -z "${CAC_MEM_LIMIT+x}${CAC_PIDS_LIMIT+x}" && "$CAC_SHM_SIZE" == 3g ]]
  bash -c '[[ -z "${CAC_MEM_LIMIT+x}" && "$CAC_SHM_SIZE" == 3g ]]'
  mv "$_dk_env_file" "$_dk_env_file.old"
  _dk_load_env
  [[ -z "${CAC_ENABLE_SSH+x}" && "$CAC_SHM_SIZE" == 3g ]]
)

(
  profile="$tmp_dir/claude-state/home/test"
  mkdir -p "$profile/.cac"
  [[ "$(_dk_claude_state_summary "$tmp_dir/claude-state" test)" == *"config=absent, credentials file=absent"* ]]
  mkdir "$profile/.claude"
  [[ "$(_dk_claude_state_summary "$tmp_dir/claude-state" test)" == *"config=present, credentials file=absent"* ]]
  printf '{}' > "$profile/.claude/.credentials.json"
  [[ "$(_dk_claude_state_summary "$tmp_dir/claude-state" test)" == *"credentials file=present, login not checked"* ]]
)

# 1. _dk_refresh_build_mode must not create missing .env and must respect explicit 0.
(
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

)

# 2. _dk_load_env preserves caller CLI overrides; _dk_delete_env_keys unsets shell vars.
(
  _dk_env_file="$tmp_dir/load-env-2/.env"
  mkdir -p "$tmp_dir/load-env-2/lib"
  cp "$repo_root/docker/lib/dotenv.py" "$tmp_dir/load-env-2/lib/dotenv.py"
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
)

# 3. _dk_prompt_value writes warnings to stderr only and exits cleanly on EOF.
(
  prompt_err="$tmp_dir/prompt.err"
  prompt_val="$(printf '\nmy-value\n' | _dk_prompt_value "Proxy URI" "" 1 2>"$prompt_err")"
  [[ "$prompt_val" == "my-value" ]]
  grep -q "Proxy URI is required" "$prompt_err"
  if _dk_prompt_value "Proxy URI" "" 1 </dev/null >/dev/null 2>&1; then
    echo "expected EOF to return non-zero" >&2
    exit 1
  fi

)

# 4. _dk_proxy_uri_for_host_probe supports compact host:port:user:pass and rewrites host.docker.internal.
(
  _docker_dir() { printf '%s\n' "$repo_root/docker"; }
  probe_url="$(_dk_proxy_uri_for_host_probe "1.2.3.4:1080:alice:p@ss:1")"
  [[ "$probe_url" == "socks5h://alice:p%40ss%3A1@1.2.3.4:1080" ]]
  probe_local="$(_dk_proxy_uri_for_host_probe "socks5h://host.docker.internal:7890")"
  [[ "$probe_local" == "socks5h://127.0.0.1:7890" ]]
  [[ "$(_dk_normalize_proxy_uri "socks5h://127.0.0.1:7890")" == "socks5h://host.docker.internal:7890" ]]

)

# 7. _docker_dir does not hijack unrelated ~/docker when running from ~/.cac-dist.
(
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

)

# 9. _timer_elapsed survives non-numeric nanoseconds.
(
  _TIMER_START="1700000000"
  elapsed_out="$(_timer_elapsed)"
  [[ "$elapsed_out" =~ ^[0-9]+(\.[0-9]+)?(ms|s)$ ]]

)

# 12. Clearing all direct domain keywords via CLI keeps explicit empty value instead of restoring defaults.
(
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

)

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
  ! grep -q 'chmod -R u+rwX,g+rwX' "${entrypoint_files[@]}"
  grep -q 'append_runtime_export HOSTNAME "\$CAC_HOSTNAME"' "$repo_root/docker/entrypoint.sh"
  grep -q 'CAC_FAKE_USER' "$repo_root/docker/entrypoint.sh"
  grep -q 'CAC_AGENT_CACHE_BUST' "$repo_root/src/cmd_docker_runtime_images.sh"
  grep -q 'helper_listen_port=18080' "$repo_root/src/cmd_docker_ports.sh"
  grep -q 'systempaths=unconfined' "$repo_root/docker/docker-compose.yml"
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
  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$prune_home" <<'PY'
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
  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$prune_old_active" <<'PY'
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
  grep -q 'https://ipinfo.io/json' "$repo_root/docker/entrypoint.d/20_runtime_env.sh"
  grep -q 'https://ipinfo.io/json' "$repo_root/docker/cac-check"
  grep -q 'https://ipinfo.io/ip' "$repo_root/docker/cac-check"
  grep -q 'curl -4 -sf' "$repo_root/docker/cac-check"
  grep -q 'fs.realpathSync("/sys/class/net/eth0/address")' "$repo_root/docker/cac-check"
  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$repo_root/docker/cac-check" <<'PY'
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
  python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$benv_dir" <<'PY'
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
    fn_zsh="$(python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" <<'PY'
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
    python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" "$shim_script" <<'PY'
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
    fns_23="$(python3 - "$repo_root/docker/entrypoint.d/20_runtime_env.sh" <<'PY'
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

# 62. Unified dotenv & clip KV cache isolation, parse-failure retry, subshell-free warming, and Bash 3.2 safety.
(
  set -euo pipefail
  t62="$tmp_dir/unified-kv-62"
  mkdir -p "$t62/docker/lib" "$t62/cac" "$t62/bin"
  cp "$repo_root/docker/lib/dotenv.py" "$t62/docker/lib/dotenv.py"
  real_py="$(command -v python3)"
  parse_log="$t62/parses.log"
  cat > "$t62/bin/python3" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *dotenv.py) printf 'parse\\n' >> "$parse_log"; break ;;
  esac
done
exec "$real_py" "\$@"
EOF
  chmod +x "$t62/bin/python3"

  # (a) Alternating .env and clip.env reads never cross-contaminate and parse once each.
  (
    export PATH="$t62/bin:$PATH"
    export CAC_DIR="$t62/cac"
    _dk_env_file="$t62/docker/.env"
    clip_file="$t62/cac/clip.env"
    printf 'SHARED_KEY=from_docker_env\nCAC_SSH_PORT=2222\n' > "$_dk_env_file"
    printf 'SHARED_KEY=from_clip_env\nCAC_CLIP_MODE=ssh\nCAC_CLIP_SSH=alice@10.0.0.1:2222\nCAC_CLIP_HOTKEY=ctrl+alt+v\n' > "$clip_file"

    _dk_env_cache_clear
    _dk_clip_conf_cache_clear
    : > "$parse_log"

    _dk_env_cache_ensure "$_dk_env_file"
    _dk_clip_conf_cache_ensure "$clip_file"
    [[ "$(wc -l < "$parse_log" | tr -d '[:space:]')" == "2" ]]

    v_env="" v_clip=""
    for _ in 1 2 3 4 5; do
      _dk_read_env_into SHARED_KEY v_env
      _dk_clip_conf_get_into SHARED_KEY v_clip
      [[ "$v_env" == "from_docker_env" ]]
      [[ "$v_clip" == "from_clip_env" ]]
    done
    # Zero additional parses during alternating reads
    [[ "$(wc -l < "$parse_log" | tr -d '[:space:]')" == "2" ]]
    # Verify _dk_clip_dotenv_tool_cache_val persisted in parent shell
    [[ -n "$_dk_clip_dotenv_tool_cache_val" ]]

    # (b) Parse failure clears stale cache and recovers cleanly once file is fixed
    printf 'BROKEN="unterminated\n' > "$clip_file"
    if _dk_clip_conf_cache_ensure "$clip_file" 2>/dev/null; then
      echo "FAIL: corrupt clip.env should fail parse" >&2
      exit 1
    fi
    _dk_clip_conf_get_into SHARED_KEY v_clip
    [[ -z "$v_clip" ]]
    printf 'SHARED_KEY=recovered_clip\n' > "$clip_file"
    _dk_clip_conf_get_into SHARED_KEY v_clip
    [[ "$v_clip" == "recovered_clip" ]]

    printf 'BROKEN="unterminated\n' > "$_dk_env_file"
    if _dk_env_cache_ensure "$_dk_env_file" 2>/dev/null; then
      echo "FAIL: corrupt .env should fail parse" >&2
      exit 1
    fi
    ! _dk_has_env SHARED_KEY 2>/dev/null
    printf 'SHARED_KEY=recovered_env\n' > "$_dk_env_file"
    _dk_read_env_into SHARED_KEY v_env
    [[ "$v_env" == "recovered_env" ]]
  )

  # (c) Standalone sourcing of cmd_docker_common.sh + cmd_docker_clip.sh works without sourcing cmd_docker_env.sh
  bash -euo pipefail -c '
    export CAC_ROOT="$1" CAC_DIR="$2/cac"
    source "$1/src/utils.sh"
    source "$1/src/cmd_docker_common.sh"
    source "$1/src/cmd_docker_clip.sh"
    printf "CAC_CLIP_HOTKEY=ctrl+alt+p\n" > "$CAC_DIR/clip.env"
    [[ "$(_dk_clip_conf_get CAC_CLIP_HOTKEY)" == "ctrl+alt+p" ]]
  ' _ "$repo_root" "$t62"

  # (d) Bash 3.2 compatibility guard on cmd_docker_env.sh and cmd_docker_clip*.sh
  ! grep -En 'declare[[:space:]]+-A|mapfile|readarray|\$\{[A-Za-z_][A-Za-z0-9_]*,,|\$\{[A-Za-z_][A-Za-z0-9_]*\^\^' \
    "$repo_root/src/cmd_docker_env.sh" "$repo_root/src/cmd_docker_clip.sh" \
    "$repo_root/src/cmd_docker_clip_install.sh" "$repo_root/src/cmd_docker_clip_daemon.sh" \
    "$repo_root/src/cmd_docker_net.sh" "$repo_root/src/cmd_docker_setup.sh" "$repo_root/src/cmd_docker_diag.sh"
)

# 63. `cac docker net dns` & `cac docker direct dns` subcommands + FakeIP warning + check --verbose help.
(
  t63="$tmp_dir/dns_cli"
  mkdir -p "$t63/docker/lib"
  cp "$repo_root/docker/docker-compose.yml" "$repo_root/docker/docker-compose.no-ipv6-sysctls.yml" "$t63/docker/"
  cp "$repo_root/docker/lib/dotenv.py" "$t63/docker/lib/dotenv.py"
  cat > "$t63/docker/.env" <<'EOF'
PROXY_URI=socks5h://host.docker.internal:17891
CAC_PROXY_CONFIG_KIND=uri
CAC_CONTAINER_NAME=cac-dns-cli-missing
CAC_NET_CONTAINER_NAME=cac-dns-net-missing
EOF

  export CAC_DOCKER_DIR="$t63/docker"
  export CAC_ROOT="$repo_root"
  export CAC_DOCKER_BUILD_LOCAL=0
  export CAC_SKIP_FAKEIP_PROBE=1

  # (a) `cac docker net dns` mode switches + validation
  "$repo_root/cac" docker net dns hijack >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get CAC_PROXY_DNS_MODE)" == "hijack" ]]
  ! python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get DNS_SERVER >/dev/null 2>&1

  "$repo_root/cac" docker net dns doh >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get CAC_PROXY_DNS_MODE)" == "doh" ]]

  "$repo_root/cac" docker net dns https://dns.google/dns-query >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get DNS_SERVER)" == "https://dns.google/dns-query" ]]

  "$repo_root/cac" docker net dns auto >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get CAC_PROXY_DNS_MODE)" == "auto" ]]
  ! python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get DNS_SERVER >/dev/null 2>&1

  # Refuses local or query-string DoH for remote-dns
  ! "$repo_root/cac" docker net dns local >/dev/null 2>&1
  ! "$repo_root/cac" docker net dns "https://dns.example/dns-query?foo=1" >/dev/null 2>&1

  # (b) `cac docker direct dns` sets DoH, resets cleanly, and rejects local
  "$repo_root/cac" docker direct dns https://223.5.5.5/dns-query >/dev/null
  [[ "$(python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get CAC_DIRECT_DNS_SERVER)" == "https://223.5.5.5/dns-query" ]]
  ! "$repo_root/cac" docker direct dns local >/dev/null 2>&1
  "$repo_root/cac" docker direct dns reset >/dev/null
  ! python3 "$repo_root/docker/lib/dotenv.py" "$t63/docker/.env" get CAC_DIRECT_DNS_SERVER >/dev/null 2>&1

  # (c) FakeIP notice triggers actionable warning when probe reports 198.18.0.0/15
  fakeip_out="$(
    CAC_SKIP_FAKEIP_PROBE=0 bash -euo pipefail -c '
      export CAC_ROOT="$1" CAC_DOCKER_DIR="$2"
      source "$1/src/utils.sh"
      source "$1/src/cmd_docker_common.sh"
      source "$1/src/cmd_docker_env.sh"
      source "$1/src/cmd_docker_setup.sh"
      _dk_probe_direct_dns_fakeip_tsv() { printf "1\t0\tdirect-dns (127.0.0.11:53) returned FakeIP 198.18.0.42 for example.com\n"; }
      rc=0
      _dk_direct_check_fakeip_notice "127.0.0.11" 0 || rc=$?
      [[ "$rc" -eq 2 ]]
    ' _ "$repo_root" "$t63/docker" 2>&1
  )"
  grep -q 'FakeIP (198.18.0.0/15) detected' <<<"$fakeip_out"
  grep -q 'cac docker direct dns https://223.5.5.5/dns-query' <<<"$fakeip_out"

  # (d) `cac docker check --help` exposes --verbose|-v
  "$repo_root/cac" docker check --help | grep -q -- '--verbose|-v'
)
