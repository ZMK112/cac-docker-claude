#!/usr/bin/env bash
set -euo pipefail

DEFAULT_REPO="ZMK112/cac-docker-claude"
REPO="${CAC_STABLE_REPO:-${CAC_RELEASE_REPO:-$DEFAULT_REPO}}"
VERIFY_PUBKEY="${CAC_VERIFY_PUBKEY:-}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cac-install-stable.XXXXXX")"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

log() { printf '[cac-install] %s\n' "$*" >&2; }
die() { printf '[cac-install] error: %s\n' "$*" >&2; exit 1; }

wait_with_progress() {
  local label="$1" pid="$2" interval="${CAC_INSTALL_PROGRESS_INTERVAL:-5}" elapsed=0 rc=0
  [[ "$interval" =~ ^[0-9]+$ && "$interval" -gt 0 ]] || interval=5
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    elapsed=$((elapsed + 1))
    if (( elapsed % interval == 0 )); then
      log "${label} still running (${elapsed}s)"
    fi
  done
  if wait "$pid"; then
    log "${label} complete"
    return 0
  else
    rc=$?
  fi
  log "${label} failed"
  return "$rc"
}

usage() {
  cat <<'EOF'
Usage: bash install-stable.sh [options]

Download and install the latest stable cac-docker-claude source release.

Options:
  --repo owner/repo       GitHub release repo (default: ZMK112/cac-docker-claude)
  --verify-pubkey <spec>  SSH signing public key (file path or inline key) to verify .sig assets
  --yes                   Non-interactive install (default)
  -h, --help              Show this help

Environment overrides:
  CAC_VERIFY_PUBKEY       Same as --verify-pubkey
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)
        shift
        [[ $# -gt 0 && -n "$1" ]] || die "--repo requires owner/repo"
        REPO="$1"
        shift
        ;;
      --repo=*)
        REPO="${1#--repo=}"
        [[ -n "$REPO" ]] || die "--repo requires owner/repo"
        shift
        ;;
      --verify-pubkey)
        shift
        [[ $# -gt 0 && -n "$1" ]] || die "--verify-pubkey requires a key path or public key"
        VERIFY_PUBKEY="$1"
        shift
        ;;
      --verify-pubkey=*)
        VERIFY_PUBKEY="${1#--verify-pubkey=}"
        [[ -n "$VERIFY_PUBKEY" ]] || die "--verify-pubkey requires a key path or public key"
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

curl_github() {
  local url="$1" output="$2" accept="$3" token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  [[ "$url" == https://* ]] || die "refusing non-HTTPS URL: ${url}"
  if [[ -z "$token" ]] && command -v gh >/dev/null 2>&1; then
    token="$(gh auth token 2>/dev/null || true)"
  fi
  local -a args=(--proto '=https' --tlsv1.2 -fsSL -H "Accept: ${accept}" -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "$token" ]]; then
    local escaped_tok="${token//\\/\\\\}"
    escaped_tok="${escaped_tok//\"/\\\"}"
    printf 'header = "Authorization: Bearer %s"\n' "$escaped_tok" | curl -K - "${args[@]}" -o "$output" "$url" \
      || die "failed to download ${url}; if private, run 'gh auth login' or set GH_TOKEN"
  else
    curl "${args[@]}" -o "$output" "$url" \
      || die "failed to download ${url}; if private, run 'gh auth login' or set GH_TOKEN"
  fi
}

latest_asset_info() {
  python3 - "$1" <<'PY'
import json, re, sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
if data.get("draft") or data.get("prerelease"):
    raise SystemExit("latest release is not stable")
SAFE_ZIP_RE = re.compile(r"cac-docker-claude-source-[A-Za-z0-9._-]+\.zip")
assets = data.get("assets") or []
zip_assets = [
    item for item in assets
    if SAFE_ZIP_RE.fullmatch(str(item.get("name", "")))
]
if not zip_assets:
    raise SystemExit("stable release has no cac-docker-claude source zip asset")

def safe_https_url(item):
    if not item:
        return ""
    u = str(item.get("url") or item.get("browser_download_url") or "")
    return u if u.startswith("https://") else ""

def _semver_key(item):
    name = str(item.get("name", ""))
    return (tuple(int(n) for n in re.findall(r"\d+", name)), name)

zip_asset = sorted(zip_assets, key=_semver_key)[-1]
expected_sha = str(zip_asset.get("name", ""))[:-4] + ".sha256"
sha_asset = next((item for item in assets if item.get("name") == expected_sha), None)
expected_sig = str(zip_asset.get("name", "")) + ".sig"
sig_asset = next((item for item in assets if item.get("name") == expected_sig), None)

print(str(data.get("tag_name") or "").replace("\n", ""))
print(str(zip_asset.get("name") or ""))
print(safe_https_url(zip_asset))
print(str(sha_asset.get("name")) if sha_asset else "")
print(safe_https_url(sha_asset))
print(str(sig_asset.get("name")) if sig_asset else "")
print(safe_https_url(sig_asset))
PY
}

verify_sha256_file() {
  local dir="$1" sha_file="$2" expected_name="${3:-}"
  python3 - "$dir" "$sha_file" "$expected_name" <<'PY'
import hashlib, os, re, sys

base, sha_name, expected_name = sys.argv[1:4]
with open(os.path.join(base, sha_name), "r", encoding="utf-8") as fh:
    lines = [line.strip() for line in fh if line.strip() and not line.lstrip().startswith("#")]
if not lines:
    raise SystemExit(1)

matched_expected = False
for line in lines:
    parts = line.split(None, 1)
    if len(parts) != 2:
        raise SystemExit(1)
    expected_hex, rel = parts[0].lower(), parts[1].lstrip("* ")
    if not re.fullmatch(r"[0-9a-f]{64}", expected_hex):
        raise SystemExit(1)
    if not rel or "/" in rel or "\\" in rel or rel in (".", ".."):
        raise SystemExit(1)
    if expected_name and rel != expected_name:
        continue
    target_path = os.path.join(base, rel)
    if not os.path.isfile(target_path):
        raise SystemExit(1)
    h = hashlib.sha256()
    with open(target_path, "rb") as target:
        for chunk in iter(lambda: target.read(65536), b""):
            h.update(chunk)
    if h.hexdigest().lower() != expected_hex:
        raise SystemExit(1)
    matched_expected = True

if expected_name and not matched_expected:
    raise SystemExit(1)
PY
}

verify_ssh_signature() {
  local artifact_path="$1" sig_path="$2" pubkey_spec="$3"
  local raw="" pub_line="" allowed_file="" rc=0
  command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is required for --verify-pubkey"
  if [[ -f "$pubkey_spec" ]]; then
    raw="$(grep -Ev '^[[:space:]]*(#|$)' "$pubkey_spec" | head -n1 || true)"
  else
    raw="$pubkey_spec"
  fi
  pub_line="$(python3 - "$raw" <<'PY'
import sys
fields = sys.argv[1].strip().split()
if len(fields) < 2 or not (fields[0].startswith("ssh-") or fields[0].startswith("ecdsa-") or fields[0].startswith("sk-")):
    raise SystemExit(1)
print(f"{fields[0]} {fields[1]}")
PY
)" || die "invalid SSH public key for signature verification"
  allowed_file="$TMP_DIR/allowed_signers"
  printf 'cac-release %s\n' "$pub_line" > "$allowed_file"
  ssh-keygen -Y verify -f "$allowed_file" -I "cac-release" -n "cac-release" -s "$sig_path" < "$artifact_path" >/dev/null 2>&1 || rc=$?
  rm -f "$allowed_file"
  return "$rc"
}

download_latest_stable() {
  local release_json="$TMP_DIR/release.json" info_file="$TMP_DIR/asset-info"
  local tag zip_name zip_url sha_name sha_url sig_name sig_url zip_path sha_path sig_path

  log "Fetching latest stable release from ${REPO}"
  curl_github "https://api.github.com/repos/${REPO}/releases/latest" "$release_json" "application/vnd.github+json"
  latest_asset_info "$release_json" > "$info_file" || die "latest release is not a usable stable source release"

  tag="$(sed -n '1p' "$info_file")"
  zip_name="$(sed -n '2p' "$info_file")"
  zip_url="$(sed -n '3p' "$info_file")"
  sha_name="$(sed -n '4p' "$info_file")"
  sha_url="$(sed -n '5p' "$info_file")"
  sig_name="$(sed -n '6p' "$info_file")"
  sig_url="$(sed -n '7p' "$info_file")"
  [[ -n "$tag" && -n "$zip_name" && -n "$zip_url" ]] || die "stable release metadata is incomplete"
  [[ -n "$sha_name" && -n "$sha_url" ]] || die "stable release ${tag} is missing required .sha256 checksum asset"
  if [[ -n "$VERIFY_PUBKEY" ]]; then
    [[ -n "$sig_name" && -n "$sig_url" ]] || die "stable release ${tag} is missing required .sig signature asset"
  fi

  if [[ "${CAC_FORCE_INSTALL:-0}" != "1" && ! -f "${HOME}/.cac/.install-state" && -f "${HOME}/.cac/source/src/utils.sh" && -f "${HOME}/.cac/bin/cac" && -x "${HOME}/.cac/bin/cac" ]]; then
    local installed_ver=""
    installed_ver="$(awk -F'"' '/^CAC_VERSION=/{print $2; exit}' "${HOME}/.cac/source/src/utils.sh" 2>/dev/null || true)"
    if [[ -n "$installed_ver" && "${tag#v}" == "${installed_ver#v}" && -f "${HOME}/.cac/bin/cac-clip" && -x "${HOME}/.cac/bin/cac-clip" ]]; then
      log "Already up to date (${tag}); set CAC_FORCE_INSTALL=1 to reinstall."
      printf '%s\n' "__CAC_ALREADY_CURRENT__"
      return 0
    fi
  fi

  zip_path="$TMP_DIR/$zip_name"
  log "Downloading ${zip_name} (${tag})"
  curl_github "$zip_url" "$zip_path" "application/octet-stream" &
  wait_with_progress "Downloading ${zip_name}" "$!"

  sha_path="$TMP_DIR/$sha_name"
  curl_github "$sha_url" "$sha_path" "application/octet-stream" &
  wait_with_progress "Downloading ${sha_name}" "$!"
  verify_sha256_file "$TMP_DIR" "$sha_name" "$zip_name" || die "checksum verification failed for ${zip_name}"
  log "Checksum OK"

  if [[ -n "$VERIFY_PUBKEY" ]]; then
    sig_path="$TMP_DIR/$sig_name"
    curl_github "$sig_url" "$sig_path" "application/octet-stream" &
    wait_with_progress "Downloading ${sig_name}" "$!"
    verify_ssh_signature "$zip_path" "$sig_path" "$VERIFY_PUBKEY" || die "signature verification failed for ${zip_name}"
    log "Signature OK"
  fi
  printf '%s\n' "$zip_path"
}

host_clip_artifact_name() {
  local raw_os raw_arch host_os host_arch
  raw_os="$(uname -s)"
  raw_arch="$(uname -m)"
  case "$raw_os" in
    Darwin) host_os="darwin" ;;
    Linux)  host_os="linux" ;;
    *) return 1 ;;
  esac
  case "$raw_arch" in
    x86_64|amd64)
      if [[ "$host_os" == "darwin" && "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
        host_arch="arm64"
      else
        host_arch="amd64"
      fi
      ;;
    arm64|aarch64) host_arch="arm64" ;;
    *) return 1 ;;
  esac
  printf 'cac-clip-%s-%s\n' "$host_os" "$host_arch"
}

stage_release_clip_binary() {
  local install_dir="$1" release_json="$TMP_DIR/release.json" clip_info="$TMP_DIR/clip-asset-info"
  local clip_dir="$TMP_DIR/clip-dl" art="" bin_url="" sha_url="" sig_url=""
  [[ -f "$release_json" ]] || return 0
  art="$(host_clip_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 0

  if ! python3 - "$release_json" "$art" > "$clip_info" <<'PY' 2>/dev/null
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
want = sys.argv[2]
assets = data.get("assets") or []
b = next((a for a in assets if a.get("name") == want), None)
if not b:
    raise SystemExit(1)
s = next((a for a in assets if a.get("name") == want + ".sha256"), None)
g = next((a for a in assets if a.get("name") == want + ".sig"), None)
print(b.get("url") or b.get("browser_download_url") or "")
print((s.get("url") or s.get("browser_download_url") or "") if s else "")
print((g.get("url") or g.get("browser_download_url") or "") if g else "")
PY
  then
    return 0
  fi

  bin_url="$(sed -n '1p' "$clip_info")"
  sha_url="$(sed -n '2p' "$clip_info")"
  sig_url="$(sed -n '3p' "$clip_info")"
  [[ -n "$bin_url" ]] || return 0
  [[ -n "$sha_url" ]] || die "stable release is missing required ${art}.sha256 checksum asset"
  if [[ -n "$VERIFY_PUBKEY" && -z "$sig_url" ]]; then
    die "stable release is missing required ${art}.sig signature asset"
  fi

  mkdir -p "$clip_dir"
  curl_github "$sha_url" "${clip_dir}/${art}.sha256" "application/octet-stream"
  local existing_clip="${HOME}/.cac/bin/cac-clip"
  if [[ -x "$existing_clip" ]] && python3 - "$existing_clip" "${clip_dir}/${art}.sha256" "$art" <<'PY' 2>/dev/null
import hashlib, sys
bin_path, sha_path, art = sys.argv[1:4]
expected = ""
with open(sha_path, "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[1].lstrip("* ") == art:
            expected = parts[0].lower()
            break
if not expected:
    raise SystemExit(1)
h = hashlib.sha256()
with open(bin_path, "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
raise SystemExit(0 if h.hexdigest().lower() == expected else 1)
PY
  then
    if [[ -n "$VERIFY_PUBKEY" ]]; then
      curl_github "$sig_url" "${clip_dir}/${art}.sig" "application/octet-stream"
      verify_ssh_signature "$existing_clip" "${clip_dir}/${art}.sig" "$VERIFY_PUBKEY" || die "signature verification failed for existing ${art}"
    fi
    log "Reusing existing ${art} (SHA-256 matches)"
    mkdir -p "${install_dir}/dist/clip"
    cp "$existing_clip" "${install_dir}/dist/clip/${art}"
    chmod 0755 "${install_dir}/dist/clip/${art}"
    return 0
  fi
  log "Downloading ${art}"
  curl_github "$bin_url" "${clip_dir}/${art}" "application/octet-stream"
  verify_sha256_file "$clip_dir" "${art}.sha256" "$art" || die "checksum verification failed for ${art}"
  if [[ -n "$VERIFY_PUBKEY" ]]; then
    curl_github "$sig_url" "${clip_dir}/${art}.sig" "application/octet-stream"
    verify_ssh_signature "${clip_dir}/${art}" "${clip_dir}/${art}.sig" "$VERIFY_PUBKEY" || die "signature verification failed for ${art}"
  fi

  mkdir -p "${install_dir}/dist/clip"
  cp "${clip_dir}/${art}" "${install_dir}/dist/clip/${art}"
  chmod 0755 "${install_dir}/dist/clip/${art}"
}

install_release_zip() {
  local zip_path="$1" unpack_dir="$TMP_DIR/unpack" install_file install_dir
  mkdir -p "$unpack_dir"
  log "Unpacking source release"
  unzip -q "$zip_path" -d "$unpack_dir" &
  wait_with_progress "Unpacking source release" "$!"

  install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print 2>/dev/null | LC_ALL=C sort | awk 'NR==1{print}')"
  [[ -n "$install_file" ]] || die "could not find install.sh in source release"
  install_dir="$(cd "$(dirname "$install_file")" && pwd -P)"

  stage_release_clip_binary "$install_dir"

  log "Installing from ${install_dir}"
  (cd "$install_dir" && bash install.sh --yes)
}

main() {
  parse_args "$@"
  check_supported_platform
  require_cmd curl
  require_cmd python3
  require_cmd unzip

  local zip_path
  zip_path="$(download_latest_stable)"
  if [[ "$zip_path" == "__CAC_ALREADY_CURRENT__" ]]; then
    return 0
  fi
  install_release_zip "$zip_path"
  log "Installed stable cac-docker-claude. Installer files were removed."
}

main "$@"
