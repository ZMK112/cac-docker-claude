# ── cac clip — binary installation, download verification & build ──────────────────────────
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

_dk_clip_source_dir() {
  local base candidate="" docker_dir=""
  base="$(_dk_clip_base_dir)"
  for candidate in \
    "${CAC_CLIP_SOURCE_DIR:-}" \
    "${CAC_ROOT:-}/cac-clip" \
    "${base}/source/cac-clip" \
    "$HOME/.cac/source/cac-clip"
  do
    if [[ -n "$candidate" && -f "${candidate}/go.mod" ]]; then
      (cd "$candidate" && pwd -P)
      return 0
    fi
  done
  docker_dir="$(_docker_dir 2>/dev/null || true)"
  if [[ -n "$docker_dir" && -f "${docker_dir%/docker}/cac-clip/go.mod" ]]; then
    (cd "${docker_dir%/docker}/cac-clip" && pwd -P)
    return 0
  fi
  return 1
}

_dk_clip_host_artifact_name() {
  _cac_host_clip_artifact_name
}

_dk_clip_install_binary_atomic() {
  local src_bin="$1" dst_bin="$2" tmp_bin=""
  [[ -f "$src_bin" ]] || return 1
  mkdir -p "$(dirname "$dst_bin")" || return 1
  tmp_bin="${dst_bin}.tmp.$$"
  if cp "$src_bin" "$tmp_bin" && chmod 0755 "$tmp_bin" && env -u CAC_CLIP_COMPRESS_THRESHOLD -u CAC_CLIP_REMOTE_DIR -u CAC_CLIP_MAX_FILE_BYTES -u CAC_CLIP_TARGET_OS -u CAC_CLIP_NO_TEXT -u CAC_CLIP_MAX_TEXT_BYTES "$tmp_bin" version --short >/dev/null 2>&1 && mv -f "$tmp_bin" "$dst_bin"; then
    return 0
  fi
  rm -f "$tmp_bin"
  return 1
}

_dk_clip_prebuilt_path() {
  local base art="" clip_src="" candidate=""
  base="$(_dk_clip_base_dir)"
  art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 1
  clip_src="$(_dk_clip_source_dir 2>/dev/null || true)"
  for candidate in \
    "${CAC_ROOT:-}/dist/clip/${art}" \
    "${base}/source/dist/clip/${art}" \
    "${clip_src:+${clip_src}/dist/${art}}"
  do
    if [[ -n "$candidate" && -s "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

_dk_clip_parse_release_asset_urls() {
  local release_json="$1" art="$2" prefer_browser="${3:-0}"
  python3 - "$release_json" "$art" "$prefer_browser" <<'PY' 2>/dev/null
import json, sys

path, want, prefer_browser = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

assets = data.get("assets") or []

def pick_url(asset):
    if not asset:
        return ""
    if prefer_browser:
        return str(asset.get("browser_download_url") or asset.get("url") or "")
    return str(asset.get("url") or asset.get("browser_download_url") or "")

bin_asset = next((a for a in assets if a.get("name") == want), None)
if not bin_asset:
    raise SystemExit(1)
sha_asset = next((a for a in assets if a.get("name") == want + ".sha256"), None)
sig_asset = next((a for a in assets if a.get("name") == want + ".sig"), None)

print(pick_url(bin_asset))
print(pick_url(sha_asset))
print(pick_url(sig_asset))
PY
}

_dk_clip_verify_and_install_downloaded() {
  local dl_dir="$1" art="$2" bin_path="$3" has_sig="$4" verify_pubkey="$5"
  local bin_dl="${dl_dir}/${art}" sha_dl="${dl_dir}/${art}.sha256" sig_dl="${dl_dir}/${art}.sig"

  [[ -s "$bin_dl" && -s "$sha_dl" ]] || return 1
  _verify_sha256_file "$dl_dir" "${art}.sha256" "$art" || return 2

  if [[ -n "$verify_pubkey" ]]; then
    [[ "$has_sig" == "1" && -s "$sig_dl" ]] || return 2
    _verify_ssh_signature "$bin_dl" "$sig_dl" "$verify_pubkey" || return 2
  fi

  _dk_clip_install_binary_atomic "$bin_dl" "$bin_path" || return 2
}

_dk_clip_download_from_lan_https() {
  local bin_path="$1" art="$2" verify_pubkey="$3"
  local base_url="${CAC_LAN_HTTPS_URL:-}" ca_bundle="${CAC_HTTPS_CA_BUNDLE:-}" auth_header=""
  [[ -n "$base_url" && "$base_url" == https://* ]] || return 1
  declare -F _secure_https_download >/dev/null 2>&1 || return 1
  [[ -n "${GITEA_TOKEN:-}" ]] && auth_header="Authorization: token ${GITEA_TOKEN}"

  local dl_dir="" rel_json="" info_file="" api_url="" tag="v${CAC_VERSION#v}"
  dl_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-clip-lan.XXXXXX")" || return 1
  rel_json="${dl_dir}/release.json"
  info_file="${dl_dir}/urls.txt"

  api_url="$(python3 - "$base_url" "$tag" <<'PY' 2>/dev/null || true
import sys
from urllib.parse import quote, urlsplit
p = urlsplit(sys.argv[1].rstrip("/"))
if p.scheme.lower() != "https" or not p.netloc:
    raise SystemExit(1)
path = p.path.strip("/")
if path.endswith(".git"):
    path = path[:-4]
print(f"https://{p.netloc}/api/v1/repos/{path}/releases/tags/{quote(sys.argv[2], safe='')}")
PY
)"
  if [[ -z "$api_url" ]] || ! _secure_https_download "$api_url" "$rel_json" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
    rm -rf "$dl_dir"
    return 1
  fi

  if ! _dk_clip_parse_release_asset_urls "$rel_json" "$art" "1" > "$info_file"; then
    rm -rf "$dl_dir"
    return 1
  fi

  local bin_url sha_url sig_url has_sig=0
  bin_url="$(sed -n '1p' "$info_file")"
  sha_url="$(sed -n '2p' "$info_file")"
  sig_url="$(sed -n '3p' "$info_file")"
  if [[ -z "$bin_url" || -z "$sha_url" ]]; then
    rm -rf "$dl_dir"
    return 1
  fi

  if ! _secure_https_download "$bin_url" "${dl_dir}/${art}" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null \
    || ! _secure_https_download "$sha_url" "${dl_dir}/${art}.sha256" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
    rm -rf "$dl_dir"
    return 1
  fi
  if [[ -n "$verify_pubkey" ]]; then
    if [[ -z "$sig_url" ]] || ! _secure_https_download "$sig_url" "${dl_dir}/${art}.sig" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
      rm -rf "$dl_dir"
      return 1
    fi
    has_sig=1
  fi

  local verify_rc=0
  if _dk_clip_verify_and_install_downloaded "$dl_dir" "$art" "$bin_path" "$has_sig" "$verify_pubkey"; then
    rm -rf "$dl_dir"
    return 0
  else
    verify_rc=$?
  fi
  rm -rf "$dl_dir"
  if [[ "$verify_rc" -eq 2 ]]; then
    return 2
  fi
  return 1
}

_dk_clip_download_release_binary() {
  local bin_path="$1" quiet="${2:-0}" art="" repo="" dl_dir="" release_json="" info_file=""
  local verify_pubkey="${CAC_VERIFY_PUBKEY:-}" tag="v${CAC_VERSION#v}" endpoint=""
  art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 1

  if [[ "${CAC_UPDATE_SOURCE:-}" == "lan" || -n "${CAC_LAN_HTTPS_URL:-}" ]]; then
    local lan_rc=0
    if _dk_clip_download_from_lan_https "$bin_path" "$art" "$verify_pubkey"; then
      return 0
    else
      lan_rc=$?
    fi
    # Fail closed on LAN checksum/signature/binary verification failure (rc=2) or explicit LAN-only mode.
    if [[ "$lan_rc" -eq 2 || "${CAC_UPDATE_SOURCE:-}" == "lan" ]]; then
      return 1
    fi
  fi

  declare -F _self_curl_github >/dev/null 2>&1 || return 1
  repo="${CAC_STABLE_REPO:-${CAC_RELEASE_REPO:-ZMK112/cac-docker-claude}}"
  dl_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-clip-rel.XXXXXX")" || return 1
  release_json="${dl_dir}/release.json"
  info_file="${dl_dir}/urls.txt"

  [[ "$quiet" != "1" ]] && _info "Downloading verified clipboard helper (\033[1m${art}\033[0m)..."

  for endpoint in \
    "https://api.github.com/repos/${repo}/releases/tags/${tag}" \
    "https://api.github.com/repos/${repo}/releases/latest"
  do
    rm -f "$release_json" "$info_file" "${dl_dir}/${art}" "${dl_dir}/${art}.sha256" "${dl_dir}/${art}.sig"
    if ! _self_curl_github "$endpoint" "$release_json" "application/vnd.github+json" >/dev/null 2>&1; then
      continue
    fi
    if ! _dk_clip_parse_release_asset_urls "$release_json" "$art" "0" > "$info_file"; then
      continue
    fi
    local bin_url sha_url sig_url has_sig=0
    bin_url="$(sed -n '1p' "$info_file")"
    sha_url="$(sed -n '2p' "$info_file")"
    sig_url="$(sed -n '3p' "$info_file")"
    [[ -n "$bin_url" && -n "$sha_url" ]] || continue

    _self_curl_github "$bin_url" "${dl_dir}/${art}" "application/octet-stream" >/dev/null 2>&1 || continue
    _self_curl_github "$sha_url" "${dl_dir}/${art}.sha256" "application/octet-stream" >/dev/null 2>&1 || continue
    if [[ -n "$verify_pubkey" ]]; then
      [[ -n "$sig_url" ]] || continue
      _self_curl_github "$sig_url" "${dl_dir}/${art}.sig" "application/octet-stream" >/dev/null 2>&1 || continue
      has_sig=1
    fi

    local verify_rc=0
    if _dk_clip_verify_and_install_downloaded "$dl_dir" "$art" "$bin_path" "$has_sig" "$verify_pubkey"; then
      rm -rf "$dl_dir"
      return 0
    else
      verify_rc=$?
      # Fail closed on checksum/signature/binary verification failure rather than falling through to releases/latest.
      if [[ "$verify_rc" -eq 2 ]]; then
        rm -rf "$dl_dir"
        return 1
      fi
    fi
  done

  rm -rf "$dl_dir"
  return 1
}

_dk_clip_ensure_binary() {
  local quiet="${1:-0}" bin_path="" prebuilt="" prebuilt_ver="" cur_ver="" clip_src="" tmp_bin=""
  local abs_bin_dir="" raw_os="" raw_arch="" build_os="" build_arch="" build_cgo=""
  bin_path="$(_dk_clip_bin_path)"
  mkdir -p "$(dirname "$bin_path")"

  if prebuilt="$(_dk_clip_prebuilt_path 2>/dev/null)"; then
    prebuilt_ver="$("$prebuilt" version --short 2>/dev/null || true)"
    # Only install a prebuilt artifact if it validates and matches CAC_VERSION (prevents stale
    # binaries left in excluded dist/ directories from downgrading ~/.cac/bin/cac-clip).
    if [[ -n "$prebuilt_ver" && ( -z "${CAC_VERSION:-}" || "$prebuilt_ver" == "${CAC_VERSION:-}" ) ]]; then
      if [[ ! -x "$bin_path" ]] || ! cmp -s "$prebuilt" "$bin_path"; then
        if ! _dk_clip_install_binary_atomic "$prebuilt" "$bin_path"; then
          [[ "$quiet" != "1" ]] && _err "Prebuilt cac-clip binary failed validation: ${prebuilt}"
          return 1
        fi
      fi
      return 0
    fi
  fi

  if [[ -x "$bin_path" ]]; then
    cur_ver="$("$bin_path" version --short 2>/dev/null || true)"
    if [[ -n "$cur_ver" && "$cur_ver" == "${CAC_VERSION:-}" ]]; then
      return 0
    fi
  fi

  if clip_src="$(_dk_clip_source_dir 2>/dev/null)" && command -v go >/dev/null 2>&1; then
    [[ "$quiet" != "1" ]] && _info "Building clipboard helper (\033[1mcac-clip\033[0m)..."
    abs_bin_dir="$(cd "$(dirname "$bin_path")" && pwd -P)"
    tmp_bin="${abs_bin_dir}/.$(basename "$bin_path").tmp.$$"
    raw_os="$(uname -s)"
    raw_arch="$(uname -m)"
    case "$raw_os" in
      Darwin) build_os="darwin"; build_cgo="1" ;;
      Linux)  build_os="linux";  build_cgo="0" ;;
      *)      build_os="";       build_cgo="${CGO_ENABLED:-0}" ;;
    esac
    case "$raw_arch" in
      x86_64|amd64)
        if [[ "$build_os" == "darwin" && "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
          build_arch="arm64"
        else
          build_arch="amd64"
        fi
        ;;
      arm64|aarch64) build_arch="arm64" ;;
      *) build_arch="" ;;
    esac
    if (
      cd "$clip_src"
      if [[ -n "$build_os" && -n "$build_arch" ]]; then
        CGO_ENABLED="$build_cgo" GOOS="$build_os" GOARCH="$build_arch" \
          go build -trimpath -ldflags "-s -w -X main.Version=${CAC_VERSION:-dev}" -o "$tmp_bin" .
      else
        go build -trimpath -ldflags "-s -w -X main.Version=${CAC_VERSION:-dev}" -o "$tmp_bin" .
      fi
    ) >/dev/null 2>&1; then
      chmod 0755 "$tmp_bin"
      if "$tmp_bin" version --short >/dev/null 2>&1; then
        mv -f "$tmp_bin" "$bin_path"
        return 0
      fi
    fi
    rm -f "$tmp_bin"
  fi

  if [[ "${CAC_CLIP_DOWNLOAD:-1}" == "1" ]] && _dk_clip_download_release_binary "$bin_path" "$quiet"; then
    return 0
  fi

  if [[ -x "$bin_path" ]] && "$bin_path" version --short >/dev/null 2>&1; then
    return 0
  fi

  [[ "$quiet" != "1" ]] && _err "cac-clip binary is unavailable; ensure GitHub/LAN release access (gh auth / GH_TOKEN) or install Go 1.22+ and run 'cac clip build'"
  return 1
}

_dk_clip_cmd_build() {
  local clip_src="" build_all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) build_all=1; shift ;;
      *) _err "Usage: cac clip build [--all]"; return 1 ;;
    esac
  done
  clip_src="$(_dk_clip_source_dir)" || {
    _err "Cannot find cac-clip/ source tree"
    return 1
  }
  command -v go >/dev/null 2>&1 || {
    _err "Go toolchain is required to build cac-clip"
    return 1
  }
  if [[ "$build_all" -eq 1 ]]; then
    bash "${clip_src}/scripts/build.sh"
  else
    bash "${clip_src}/scripts/build.sh" --host-only
    local art="" bin_path="" tmp_bin=""
    art="$(_dk_clip_host_artifact_name 2>/dev/null || true)"
    bin_path="$(_dk_clip_bin_path)"
    if [[ -n "$art" && -f "${clip_src}/dist/${art}" ]]; then
      _dk_clip_install_binary_atomic "${clip_src}/dist/${art}" "$bin_path" || {
        _err "Built cac-clip binary failed validation: ${clip_src}/dist/${art}"
        return 1
      }
      _ok "Installed host binary: ${bin_path}"
    fi
  fi
}
