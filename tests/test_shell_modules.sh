#!/usr/bin/env bash
# Unified entrypoint for modular shell regression test suites under tests/shell/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SUITE_DIR="${SCRIPT_DIR}/shell"

ALL_SUITES=(
  "01_config.sh"
  "02_lifecycle.sh"
  "03_mounts_runtime.sh"
  "04_migrate_install.sh"
  "05_clipboard.sh"
)

usage() {
  cat <<'EOF'
Usage: bash tests/test_shell_modules.sh [options]

Options:
  --list               List available test groups
  --group <name>       Run only matching group (repeatable; e.g. config, lifecycle,
                       mounts_runtime, migrate_install, clipboard, or full filename)
  --serial             Run groups serially (default; preserves readable failure output)
  --parallel           Run independent groups in parallel and aggregate logs/exit codes
  -h, --help           Show this help
EOF
}

mode="serial"
[[ "${CAC_SHELL_TESTS_PARALLEL:-0}" == "1" ]] && mode="parallel"
selected=()

resolve_suite() {
  local want="$1" s="" short=""
  for s in "${ALL_SUITES[@]}"; do
    short="${s#??_}"
    short="${short%.sh}"
    if [[ "$want" == "$s" || "$want" == "${s%.sh}" || "$want" == "$short" ]]; then
      printf '%s\n' "$s"
      return 0
    fi
  done
  return 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      for s in "${ALL_SUITES[@]}"; do
        printf '%s\t%s\n' "${s%.sh}" "${SUITE_DIR}/${s}"
      done
      exit 0
      ;;
    --group)
      if [[ $# -lt 2 ]]; then
        echo "error: --group requires a value" >&2
        exit 2
      fi
      if resolved="$(resolve_suite "$2")"; then
        selected+=("$resolved")
      else
        echo "error: unknown test group: $2" >&2
        usage >&2
        exit 2
      fi
      shift 2
      ;;
    --group=*)
      want="${1#--group=}"
      if resolved="$(resolve_suite "$want")"; then
        selected+=("$resolved")
      else
        echo "error: unknown test group: $want" >&2
        usage >&2
        exit 2
      fi
      shift
      ;;
    --serial) mode="serial"; shift ;;
    --parallel) mode="parallel"; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if (( ${#selected[@]} == 0 )); then
  selected=("${ALL_SUITES[@]}")
fi

run_serial() {
  local s="" t0=0 dt=0
  for s in "${selected[@]}"; do
    t0=$SECONDS
    bash "${SUITE_DIR}/${s}"
    dt=$((SECONDS - t0))
    printf '[PASS] shell-suite %s (%ss)\n' "${s%.sh}" "$dt"
  done
}

run_parallel() {
  local log_dir="" s="" idx=0 rc=0 failed=0 t0=$SECONDS
  local -a pids=() logs=() names=()
  log_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-shell-parallel.XXXXXX")"
  trap 'rm -rf "${log_dir:-}"' EXIT

  for s in "${selected[@]}"; do
    local lf="${log_dir}/${s%.sh}.log"
    names+=("${s%.sh}")
    logs+=("$lf")
    bash "${SUITE_DIR}/${s}" >"$lf" 2>&1 &
    pids+=("$!")
  done

  for idx in "${!pids[@]}"; do
    rc=0
    wait "${pids[$idx]}" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      printf '[PASS] shell-suite %s\n' "${names[$idx]}"
    else
      printf '[FAIL] shell-suite %s (rc=%s)\n' "${names[$idx]}" "$rc" >&2
      cat "${logs[$idx]}" >&2
      failed=1
    fi
  done

  rm -rf "$log_dir"
  trap - EXIT
  printf '[INFO] shell-suites parallel wall=%ss (groups=%s)\n' "$((SECONDS - t0))" "${#selected[@]}"
  return "$failed"
}

if [[ "$mode" == "parallel" && "${#selected[@]}" -gt 1 ]]; then
  run_parallel
else
  run_serial
fi
