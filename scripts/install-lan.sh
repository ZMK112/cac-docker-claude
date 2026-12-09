#!/usr/bin/env bash
# scripts/install-lan.sh — install cac-docker-claude from an internal Gitea / Git repository
set -euo pipefail

DEFAULT_HTTP_URL="http://192.168.31.173:3300/zmk/cac-sandbox"
DEFAULT_SSH_REPO="ssh://git@192.168.31.173:2222/zmk/cac-sandbox.git"
DEFAULT_REF="main"

REPO="${CAC_LAN_REPO:-}"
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

Download and install cac-docker-claude from an internal Gitea / Git repository.

Options:
  --repo <url>    HTTP(S) or SSH repository URL
                  (default: http://192.168.31.173:3300/zmk/cac-sandbox,
                   with SSH fallback to ssh://git@192.168.31.173:2222/zmk/cac-sandbox.git)
  --ref <ref>     Branch, tag, or commit to install (default: main)
  --yes           Non-interactive install (default)
  -h, --help      Show this help

Environment overrides:
  CAC_LAN_REPO    Default repository URL (HTTP(S) or SSH)
  CAC_LAN_REF     Default branch, tag, or commit
  GITEA_TOKEN     Optional access token for private Gitea HTTP(S) repositories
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
  local repo_url="$1"
  shift
  if [[ -n "${GITEA_TOKEN:-}" && ( "$repo_url" == http://* || "$repo_url" == https://* ) ]]; then
    git -c "http.extraHeader=Authorization: token ${GITEA_TOKEN}" "$@"
  else
    git "$@"
  fi
}

gitea_archive_urls() {
  local base_url="$1" ref="$2"
  python3 - "$base_url" "$ref" "${GITEA_TOKEN:-}" <<'PY'
import sys
from urllib.parse import quote, urlsplit

raw_url, ref, token = sys.argv[1:4]
parts = urlsplit(raw_url.rstrip("/"))
path = parts.path.strip("/")
if path.endswith(".git"):
    path = path[:-4]
origin = f"{parts.scheme}://{parts.netloc}"
encoded_ref = quote(ref, safe="/")
web_url = f"{origin}/{path}/archive/{encoded_ref}.tar.gz"
api_url = f"{origin}/api/v1/repos/{path}/archive/{encoded_ref}.tar.gz"

if token:
    print(api_url)
    print(web_url)
else:
    print(web_url)
    print(api_url)
PY
}

curl_http_archive() {
  local url="$1" output="$2"
  if [[ -n "${GITEA_TOKEN:-}" ]]; then
    curl -fsSL --connect-timeout 3 --max-time 60 \
      -H "Authorization: token ${GITEA_TOKEN}" \
      -o "$output" "$url" 2>/dev/null
  else
    curl -fsSL --connect-timeout 3 --max-time 60 \
      -o "$output" "$url" 2>/dev/null
  fi
}

fetch_via_http_archive() {
  local base_url="$1" unpack_dir="$2" archive_path="$TMP_DIR/source.tar.gz"
  local url install_file
  command -v curl >/dev/null 2>&1 || return 1

  while IFS= read -r url; do
    [[ -n "$url" ]] || continue
    rm -rf "$unpack_dir" "$archive_path"
    mkdir -p "$unpack_dir"
    if curl_http_archive "$url" "$archive_path" && tar -xzf "$archive_path" -C "$unpack_dir" 2>/dev/null; then
      install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print -quit 2>/dev/null || true)"
      if [[ -n "$install_file" ]]; then
        (cd "$(dirname "$install_file")" && pwd -P)
        return 0
      fi
    fi
  done < <(gitea_archive_urls "$base_url" "$REF")

  rm -rf "$unpack_dir" "$archive_path"
  return 1
}

fetch_via_git_archive() {
  local repo_url="$1" src_dir="$2"
  command -v git >/dev/null 2>&1 || return 1
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  if git archive --remote="$repo_url" "$REF" | tar -x -C "$src_dir" && [[ -f "${src_dir}/install.sh" ]]; then
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  return 1
}

fetch_via_git_clone() {
  local repo_url="$1" src_dir="$2"
  require_cmd git
  rm -rf "$src_dir"
  mkdir -p "$(dirname "$src_dir")"
  if run_git "$repo_url" clone --depth 1 --branch "$REF" "$repo_url" "$src_dir" 2>/dev/null; then
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  git -C "$src_dir" init -q || return 1
  git -C "$src_dir" remote add origin "$repo_url" || return 1
  if run_git "$repo_url" -C "$src_dir" fetch --depth 1 origin "$REF" 2>/dev/null; then
    git -C "$src_dir" checkout -q FETCH_HEAD || return 1
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  run_git "$repo_url" clone "$repo_url" "$src_dir" || return 1
  git -C "$src_dir" checkout -q "$REF" || return 1
  printf '%s\n' "$src_dir"
}

fetch_source_tree() {
  local src_dir="$TMP_DIR/src" resolved=""

  if [[ -z "$REPO" ]]; then
    log "Trying Gitea HTTP archive: ${DEFAULT_HTTP_URL} (${REF})"
    if resolved="$(fetch_via_http_archive "$DEFAULT_HTTP_URL" "$src_dir")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
    log "HTTP archive unavailable (private repo without GITEA_TOKEN or unreachable); falling back to SSH: ${DEFAULT_SSH_REPO}"
    if resolved="$(fetch_via_git_archive "$DEFAULT_SSH_REPO" "$src_dir")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
    resolved="$(fetch_via_git_clone "$DEFAULT_SSH_REPO" "$src_dir")" || die "failed to fetch from ${DEFAULT_HTTP_URL} or ${DEFAULT_SSH_REPO} (${REF})"
    printf '%s\n' "$resolved"
    return 0
  fi

  log "Fetching ${REPO} (${REF})"
  case "$REPO" in
    http://*|https://*)
      if resolved="$(fetch_via_http_archive "$REPO" "$src_dir")"; then
        printf '%s\n' "$resolved"
        return 0
      fi
      resolved="$(fetch_via_git_clone "$REPO" "$src_dir")" || die "failed to fetch ${REPO} (${REF})"
      ;;
    *)
      if ! resolved="$(fetch_via_git_archive "$REPO" "$src_dir")"; then
        log "git archive unavailable; falling back to git clone"
        resolved="$(fetch_via_git_clone "$REPO" "$src_dir")" || die "failed to fetch ${REPO} (${REF})"
      fi
      ;;
  esac

  [[ -f "${resolved}/install.sh" ]] || die "fetched source does not contain install.sh"
  printf '%s\n' "$resolved"
}

main() {
  parse_args "$@"
  check_supported_platform
  require_cmd tar
  require_cmd python3
  require_cmd rsync

  local src_dir
  src_dir="$(fetch_source_tree)"
  log "Installing from ${src_dir}"
  (cd "$src_dir" && bash install.sh --yes)
  log "Installed cac-docker-claude (${REF}). Temporary files were removed."
}

main "$@"
