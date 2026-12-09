# ── utils: shared constants, colors, checksum, progress, timers ─────────

# shellcheck disable=SC2034  # referenced across sourced src/*.sh modules
CAC_VERSION="0.2.0"
# shellcheck disable=SC2034
CAC_DOCKER_IMAGE_REPO="${CAC_DOCKER_IMAGE_REPO:-ghcr.io/zmk112/cac-docker-claude}"
# shellcheck disable=SC2034
CAC_NET_IMAGE_REPO="${CAC_NET_IMAGE_REPO:-ghcr.io/zmk112/cac-docker-claude-net}"
# shellcheck disable=SC2034
CAC_DOCKER_IMAGE_TAG="${CAC_DOCKER_IMAGE_TAG:-v0.2.0}"

_die()        { printf '%b\n' "$(_red "error:") $*" >&2; exit 1; }
_bold()       { printf '\033[1m%s\033[0m' "$*"; }
_green()      { printf '\033[32m%s\033[0m' "$*"; }
_red()        { printf '\033[31m%s\033[0m' "$*"; }
_yellow()     { printf '\033[33m%s\033[0m' "$*"; }
_cyan()       { printf '\033[36m%s\033[0m' "$*"; }
_dim()        { printf '\033[2m%s\033[0m' "$*"; }
_green_bold() { printf '\033[1;32m%s\033[0m' "$*"; }

_verify_sha256_file() {
  local dir="$1" sha_file="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$dir" && sha256sum -c "$sha_file") >/dev/null
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$dir" && shasum -a 256 -c "$sha_file") >/dev/null
  else
    python3 - "$dir" "$sha_file" <<'PY'
import hashlib, os, sys
base, sha_name = sys.argv[1:3]
with open(os.path.join(base, sha_name), "r", encoding="utf-8") as fh:
    lines = [line.strip() for line in fh if line.strip()]
for line in lines:
    parts = line.split(None, 1)
    if len(parts) != 2:
        raise SystemExit(1)
    expected, rel = parts[0].lower(), parts[1].lstrip("* ")
    h = hashlib.sha256()
    with open(os.path.join(base, rel), "rb") as target:
        for chunk in iter(lambda: target.read(65536), b""):
            h.update(chunk)
    if h.hexdigest().lower() != expected:
        raise SystemExit(1)
PY
  fi
}

_timer_now() {
  local ns
  ns="$(date +%s%N 2>/dev/null || true)"
  if [[ "$ns" =~ ^[0-9]+$ && ${#ns} -gt 10 ]]; then
    printf '%s\n' "$ns"
  else
    date +%s
  fi
}

_timer_start() { _TIMER_START="$(_timer_now)"; }

_timer_elapsed() {
  local now
  now="$(_timer_now)"
  if [[ "$now" =~ ^[0-9]+$ && "${_TIMER_START:-}" =~ ^[0-9]+$ && ${#now} -gt 10 && ${#_TIMER_START} -gt 10 ]]; then
    local ms=$(( (now - _TIMER_START) / 1000000 ))
    if [[ $ms -ge 1000 ]]; then
      printf '%d.%ds' $((ms / 1000)) $(( (ms % 1000) / 100 ))
    else
      printf '%dms' "$ms"
    fi
  else
    local start_s="${_TIMER_START:-$now}" now_s="$now"
    [[ ${#start_s} -gt 10 ]] && start_s="${start_s:0:${#start_s}-9}"
    [[ ${#now_s} -gt 10 ]] && now_s="${now_s:0:${#now_s}-9}"
    printf '%ds' $(( now_s - start_s ))
  fi
}

_wait_with_progress() {
  local label="$1" pid="$2" interval="${CAC_PROGRESS_INTERVAL:-${CAC_INSTALL_PROGRESS_INTERVAL:-5}}" elapsed=0 rc=0
  [[ "$interval" =~ ^[0-9]+$ && "$interval" -gt 0 ]] || interval=5

  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    elapsed=$((elapsed + 1))
    if (( elapsed % interval == 0 )); then
      echo "$(_cyan "  ${label} still running (${elapsed}s)")" >&2
    fi
  done

  if wait "$pid"; then
    echo "$(_green "✓ ${label}")" >&2
    return 0
  fi
  rc=$?
  echo "$(_red "✗ ${label}")" >&2
  return "$rc"
}

_normalize_release_version() {
  printf '%s\n' "${1#v}"
}

_cac_uname_s() { uname -s; }
_cac_uname_m() { uname -m; }
_cac_macos_rosetta() { sysctl -n sysctl.proc_translated 2>/dev/null || printf '0\n'; }

_cac_host_os() {
  case "$(_cac_uname_s)" in
    Darwin) printf 'macos\n' ;;
    Linux)  printf 'linux\n' ;;
    *)
      printf '%b\n' "$(_red "error:") unsupported host OS: $(_cac_uname_s) (supported: macOS, Linux)" >&2
      return 1
      ;;
  esac
}

_cac_host_arch() {
  local os arch
  os="$(_cac_host_os)" || return 1
  arch="$(_cac_uname_m)"
  case "$arch" in
    x86_64|amd64)
      if [[ "$os" == "macos" && "$(_cac_macos_rosetta)" == "1" ]]; then
        printf 'arm64\n'
      else
        printf 'amd64\n'
      fi
      ;;
    arm64|aarch64)
      printf 'arm64\n'
      ;;
    *)
      printf '%b\n' "$(_red "error:") unsupported host architecture: ${arch} (supported: x86_64/amd64, arm64/aarch64)" >&2
      return 1
      ;;
  esac
}

_cac_validate_docker_platform() {
  case "${1:-}" in
    linux/amd64|linux/arm64) return 0 ;;
    *)
      printf '%b\n' "$(_red "error:") unsupported Docker platform: ${1:-<empty>} (expected linux/amd64 or linux/arm64)" >&2
      return 1
      ;;
  esac
}

_cac_docker_platform() {
  if [[ -n "${CAC_DOCKER_PLATFORM:-}" ]]; then
    _cac_validate_docker_platform "$CAC_DOCKER_PLATFORM" || return 1
    printf '%s\n' "$CAC_DOCKER_PLATFORM"
    return 0
  fi

  local os arch
  os="$(_cac_host_os)" || return 1
  arch="$(_cac_host_arch)" || return 1

  if [[ "$os" == "linux" ]]; then
    if [[ "$arch" != "amd64" ]]; then
      printf '%b\n' "$(_yellow "warning:") Linux hosts default to x86_64 image (linux/amd64); set CAC_DOCKER_PLATFORM=linux/arm64 to override" >&2
    fi
    printf 'linux/amd64\n'
    return 0
  fi

  case "$arch" in
    arm64) printf 'linux/arm64\n' ;;
    amd64) printf 'linux/amd64\n' ;;
  esac
}
