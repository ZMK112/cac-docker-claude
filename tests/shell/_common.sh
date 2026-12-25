#!/usr/bin/env bash
# Shared bootstrap for modular shell regression test suites.
# shellcheck shell=bash
set -euo pipefail
set -E

_cac_test_suite_name="${_cac_test_suite_name:-$(basename "${BASH_SOURCE[1]:-$0}" .sh)}"

_test_on_err() {
  local rc=$?
  printf '=== %s failed at line %s (rc=%s): %s ===\n' "$_cac_test_suite_name" "${BASH_LINENO[0]}" "$rc" "${BASH_COMMAND}" >&2
}
trap _test_on_err ERR

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck disable=SC2034
entrypoint_files=(
  "$repo_root/docker/entrypoint.sh"
  "$repo_root/docker/entrypoint.d/10_user_init.sh"
  "$repo_root/docker/entrypoint.d/20_runtime_env.sh"
  "$repo_root/docker/entrypoint.d/30_desktop_supervise.sh"
)
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-shell-${_cac_test_suite_name}.XXXXXX")"
trap 'chmod -R u+w "$tmp_dir" 2>/dev/null || true; rm -rf "$tmp_dir"' EXIT
mkdir -p "$tmp_dir/fake-proc-ipv6"
export CAC_HOST_IPV6_PROC_DIR="$tmp_dir/fake-proc-ipv6"

# shellcheck source=../../src/utils.sh
source "$repo_root/src/utils.sh"
# shellcheck source=../../src/cmd_docker_common.sh
source "$repo_root/src/cmd_docker_common.sh"
# shellcheck source=../../src/cmd_docker_env.sh
source "$repo_root/src/cmd_docker_env.sh"
# shellcheck source=../../src/cmd_docker_runtime.sh
source "$repo_root/src/cmd_docker_runtime.sh"
# shellcheck source=../../src/cmd_docker_ports.sh
source "$repo_root/src/cmd_docker_ports.sh"
# shellcheck source=../../src/cmd_docker_clip.sh
source "$repo_root/src/cmd_docker_clip.sh"
# shellcheck source=../../src/cmd_docker_dind.sh
source "$repo_root/src/cmd_docker_dind.sh"
# shellcheck source=../../src/cmd_docker_cpp.sh
source "$repo_root/src/cmd_docker_cpp.sh"
# shellcheck source=../../src/cmd_docker_migrate.sh
source "$repo_root/src/cmd_docker_migrate.sh"
# shellcheck source=../../src/cmd_docker.sh
source "$repo_root/src/cmd_docker.sh"

copy_tree_for_test() {
  local src="$1" dst="$2"
  shift 2
  if command -v rsync >/dev/null 2>&1; then
    rsync -a "$@" "$src/" "$dst/"
  else
    python3 - "$src" "$dst" "$@" <<'PY'
import os, shutil, sys
src, dst = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
excl_dirs, excl_files = set(), set()
i = 3
while i < len(sys.argv):
    if sys.argv[i] == "--exclude" and i + 1 < len(sys.argv):
        pat = sys.argv[i + 1]
        if pat.endswith("/"):
            excl_dirs.add(pat.rstrip("/"))
        else:
            excl_files.add(pat)
        i += 2
    else:
        i += 1
os.makedirs(dst, exist_ok=True)
for root, dirs, files in os.walk(src, topdown=True, followlinks=False):
    rel = os.path.relpath(root, src).replace(os.sep, "/")
    rel = "" if rel == "." else rel
    kept = []
    for d in dirs:
        r = f"{rel}/{d}" if rel else d
        if r in excl_dirs:
            continue
        sd, dd = os.path.join(root, d), os.path.join(dst, r)
        if os.path.islink(sd):
            os.symlink(os.readlink(sd), dd)
        else:
            os.makedirs(dd, exist_ok=True)
            kept.append(d)
    dirs[:] = kept
    for f in files:
        r = f"{rel}/{f}" if rel else f
        if r in excl_files:
            continue
        sf, df = os.path.join(root, f), os.path.join(dst, r)
        os.makedirs(os.path.dirname(df), exist_ok=True)
        if os.path.islink(sf):
            os.symlink(os.readlink(sf), df)
        else:
            shutil.copy2(sf, df)
PY
  fi
}
