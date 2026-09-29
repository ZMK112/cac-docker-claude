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
