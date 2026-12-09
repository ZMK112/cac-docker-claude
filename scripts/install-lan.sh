#!/usr/bin/env bash
# scripts/install-lan.sh — install cac-docker-claude from an internal Git / Gitea repository
set -euo pipefail

DEFAULT_REPO="git@192.168.31.173:zmk/cac-sandbox.git"
DEFAULT_REF="main"
REPO="${CAC_LAN_REPO:-$DEFAULT_REPO}"
REF="${CAC_LAN_REF:-$DEFAULT_REF}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cac-install-lan.XXXXXX")"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

log() { printf '[cac-install-lan] %s\n' "$*" >&2; }
die() { printf '[cac-install-lan] error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: bash install-lan.sh [options]

Download and install cac-docker-claude from an internal Git / Gitea repository.

Options:
  --repo <url>    Git repository URL (default: git@192.168.31.173:zmk/cac-sandbox.git)
  --ref <ref>     Branch, tag, or commit to install (default: main)
  --yes           Non-interactive install (default)
  -h, --help      Show this help

Environment overrides:
  CAC_LAN_REPO    Default repository URL
  CAC_LAN_REF     Default branch, tag, or commit
  GITEA_TOKEN     Optional bearer/access token for private HTTP(S) repositories
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)
        shift
        [[ $# -gt 0 && -n "$1" ]] || die "--repo requires a repository URL"
        REPO="$1"
        shift
        ;;
      --repo=*)
        REPO="${1#--repo=}"
        [[ -n "$REPO" ]] || die "--repo requires a repository URL"
        shift
        ;;
      --ref|--branch|--tag)
        shift
        [[ $# -gt 0 && -n "$1" ]] || die "--ref requires a branch, tag, or commit"
        REF="$1"
        shift
        ;;
      --ref=*|--branch=*|--tag=*)
        REF="${1#*=}"
        [[ -n "$REF" ]] || die "--ref requires a branch, tag, or commit"
        shift
        ;;
      --yes|--skip-identity|--force-identity|--no-build)
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

check_supported_platform() {
  local raw_os raw_arch
  raw_os="$(uname -s)"
  raw_arch="$(uname -m)"
  case "$raw_os" in
    Darwin|Linux) ;;
    *) die "unsupported host OS: ${raw_os} (supported: macOS, Linux)" ;;
  esac
  case "$raw_arch" in
    x86_64|amd64|arm64|aarch64) ;;
    *) die "unsupported host architecture: ${raw_arch}" ;;
  esac
}

run_git() {
  if [[ -n "${GITEA_TOKEN:-}" && ( "$REPO" == http://* || "$REPO" == https://* ) ]]; then
    git -c "http.extraHeader=Authorization: token ${GITEA_TOKEN}" "$@"
  else
    git "$@"
  fi
}

fetch_via_archive() {
  local src_dir="$1"
  mkdir -p "$src_dir"
  if git archive --remote="$REPO" "$REF" | tar -x -C "$src_dir" && [[ -f "${src_dir}/install.sh" ]]; then
    return 0
  fi
  rm -rf "$src_dir"
  return 1
}

fetch_via_clone() {
  local src_dir="$1"
  mkdir -p "$(dirname "$src_dir")"
  if run_git clone --depth 1 --branch "$REF" "$REPO" "$src_dir" 2>/dev/null; then
    return 0
  fi
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  git -C "$src_dir" init -q
  git -C "$src_dir" remote add origin "$REPO"
  if run_git -C "$src_dir" fetch --depth 1 origin "$REF" 2>/dev/null; then
    git -C "$src_dir" checkout -q FETCH_HEAD
    return 0
  fi
  rm -rf "$src_dir"
  run_git clone "$REPO" "$src_dir"
  git -C "$src_dir" checkout -q "$REF"
}

fetch_source_tree() {
  local src_dir="$TMP_DIR/src"
  log "Fetching ${REPO} (${REF})"

  case "$REPO" in
    http://*|https://*)
      fetch_via_clone "$src_dir" || die "failed to clone ${REPO} (${REF})"
      ;;
    *)
      if ! fetch_via_archive "$src_dir"; then
        log "git archive unavailable; falling back to shallow git clone"
        fetch_via_clone "$src_dir" || die "failed to fetch ${REPO} (${REF})"
      fi
      ;;
  esac

  [[ -f "${src_dir}/install.sh" ]] || die "fetched source does not contain install.sh"
  printf '%s\n' "$src_dir"
}

main() {
  parse_args "$@"
  check_supported_platform
  require_cmd git
  require_cmd tar
  require_cmd python3
  require_cmd rsync

  local src_dir
  src_dir="$(fetch_source_tree)"
  log "Installing from ${src_dir}"
  (cd "$src_dir" && bash install.sh --yes)
  log "Installed cac-docker-claude from ${REPO} (${REF}). Temporary files were removed."
}

main "$@"
