#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
shellcheck -s bash -S warning scripts/{lint,release,audit-image}.sh src/cmd_docker{,_setup,_lifecycle,_net,_diag,_runtime,_runtime_images,_runtime_compose,_runtime_ready,_clip,_clip_install,_clip_daemon,_migrate}.sh docker/entrypoint.sh docker/entrypoint.d/{10_user_init,20_runtime_env,30_desktop_supervise}.sh docker/cac-check
python3 scripts/check-shell-vars.py
hadolint --failure-threshold error docker/Dockerfile{,.dind,.net}
