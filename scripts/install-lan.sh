#!/usr/bin/env bash
# scripts/install-lan.sh — install cac-docker-claude from an authenticated SSH or HTTPS Git/Gitea repository
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P || true)"
if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/../src/utils.sh" ]]; then
  # Share identical checksum, SSH signature, and same-origin HTTPS download logic with cac update.
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/../src/utils.sh"
fi

DEFAULT_SSH_REPO="${CAC_LAN_SSH_REPO:-}"
DEFAULT_HTTPS_URL="${CAC_LAN_HTTPS_URL:-}"
DEFAULT_REF="main"

REPO="${CAC_LAN_REPO:-}"
REF="${CAC_LAN_REF:-$DEFAULT_REF}"
EXPECTED_SHA256="${CAC_LAN_SHA256:-}"
VERIFY_PUBKEY="${CAC_VERIFY_PUBKEY:-}"
CA_BUNDLE="${CAC_HTTPS_CA_BUNDLE:-}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cac-install-lan.XXXXXX")"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

log() { printf '[cac-install-lan] %s\n' "$*" >&2; }
die() { printf '[cac-install-lan] error: %s\n' "$*" >&2; exit 1; }

# Define shared verification/download primitives when invoked standalone (e.g. piped via git archive).
if ! declare -F _verify_sha256_file >/dev/null 2>&1; then
  _verify_sha256_file() {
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

  _verify_sha256_value() {
    local file_path="$1" expected_hex="$2"
    [[ -f "$file_path" && -n "$expected_hex" ]] || return 1
    python3 - "$file_path" "$expected_hex" <<'PY'
import hashlib, re, sys
path, raw_expected = sys.argv[1:3]
expected = raw_expected.strip().split()[0].lower()
if not re.fullmatch(r"[0-9a-f]{64}", expected):
    raise SystemExit(1)
h = hashlib.sha256()
with open(path, "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
if h.hexdigest().lower() != expected:
    raise SystemExit(1)
PY
  }

  _extract_ssh_pubkey_line() {
    local spec="$1" raw=""
    [[ -n "$spec" ]] || return 1
    if [[ -f "$spec" ]]; then
      raw="$(grep -Ev '^[[:space:]]*(#|$)' "$spec" | head -n1 || true)"
    else
      raw="$spec"
    fi
    python3 - "$raw" <<'PY'
import sys
fields = sys.argv[1].strip().split()
if len(fields) < 2 or not (fields[0].startswith("ssh-") or fields[0].startswith("ecdsa-") or fields[0].startswith("sk-")):
    raise SystemExit(1)
print(f"{fields[0]} {fields[1]}")
PY
  }

  _verify_ssh_signature() {
    local artifact_path="$1" sig_path="$2" pubkey_spec="$3" namespace="${4:-cac-release}"
    local pub_line="" allowed_file="" rc=0
    command -v ssh-keygen >/dev/null 2>&1 || return 1
    [[ -f "$artifact_path" && -s "$sig_path" && -n "$pubkey_spec" ]] || return 1
    pub_line="$(_extract_ssh_pubkey_line "$pubkey_spec")" || return 1
    allowed_file="$(mktemp "${TMPDIR:-/tmp}/cac-allowed-signers.XXXXXX")" || return 1
    printf '%s %s\n' "$namespace" "$pub_line" > "$allowed_file"
    ssh-keygen -Y verify \
      -f "$allowed_file" \
      -I "$namespace" \
      -n "$namespace" \
      -s "$sig_path" < "$artifact_path" >/dev/null 2>&1 || rc=$?
    rm -f "$allowed_file"
    return "$rc"
  }

  _verify_git_ref_signature() {
    local repo_dir="$1" ref_target="${2:-HEAD}" pubkey_spec="$3"
    local pub_line="" allowed_file="" obj_type="" rc=0
    [[ -d "$repo_dir" && -n "$pubkey_spec" ]] || return 1
    pub_line="$(_extract_ssh_pubkey_line "$pubkey_spec")" || return 1
    allowed_file="$(mktemp "${TMPDIR:-/tmp}/cac-git-signers.XXXXXX")" || return 1
    printf 'cac-release %s\n' "$pub_line" > "$allowed_file"
    obj_type="$(git -C "$repo_dir" cat-file -t "$ref_target" 2>/dev/null || true)"
    if [[ "$obj_type" == "tag" ]]; then
      git -C "$repo_dir" -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=${allowed_file}" verify-tag "$ref_target" >/dev/null 2>&1 || rc=$?
    else
      git -C "$repo_dir" -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=${allowed_file}" verify-commit "$ref_target" >/dev/null 2>&1 || rc=$?
    fi
    rm -f "$allowed_file"
    return "$rc"
  }

  _secure_https_download() {
    local url="$1" output="$2" token_header="${3:-}" ca_bundle="${4:-${CAC_HTTPS_CA_BUNDLE:-}}" same_origin_only="${5:-1}" expected_origin_url="${6:-}"
    CAC_HTTPS_AUTH_HEADER="${token_header:-${CAC_HTTPS_AUTH_HEADER:-}}" python3 - "$url" "$output" "$ca_bundle" "$same_origin_only" "$expected_origin_url" <<'PY'
import os, shutil, ssl, sys, urllib.error, urllib.parse, urllib.request

url, out_path, ca_bundle, same_origin_flag, expected_origin_url = sys.argv[1:6]
token_header = os.environ.get("CAC_HTTPS_AUTH_HEADER", "")
same_origin_only = same_origin_flag == "1"
parsed = urllib.parse.urlsplit(url)
if parsed.scheme.lower() != "https" or not parsed.netloc:
    sys.stderr.write(f"error: refusing insecure or invalid HTTPS URL: {url}\n")
    raise SystemExit(2)
request_origin = (parsed.scheme.lower(), parsed.netloc.lower())
if expected_origin_url:
    exp = urllib.parse.urlsplit(expected_origin_url)
    if exp.scheme.lower() != "https" or not exp.netloc:
        sys.stderr.write(f"error: refusing invalid expected HTTPS origin: {expected_origin_url}\n")
        raise SystemExit(2)
    authorized_origin = (exp.scheme.lower(), exp.netloc.lower())
else:
    authorized_origin = request_origin
if request_origin != authorized_origin:
    if same_origin_only or token_header:
        sys.stderr.write(
            f"error: refusing cross-origin HTTPS download from {request_origin[1]} (expected {authorized_origin[1]}): {url}\n"
        )
        raise SystemExit(2)

class ConstrainedHTTPSRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        abs_url = urllib.parse.urljoin(req.full_url, newurl)
        target = urllib.parse.urlsplit(abs_url)
        if target.scheme.lower() != "https" or not target.netloc:
            raise urllib.error.URLError(f"blocked redirect to non-HTTPS URL: {abs_url}")
        target_origin = (target.scheme.lower(), target.netloc.lower())
        has_auth = req.has_header("Authorization") or req.has_header("authorization")
        if target_origin != authorized_origin and (has_auth or same_origin_only):
            raise urllib.error.URLError(f"blocked cross-origin redirect from {authorized_origin[1]} to {target_origin[1]}")
        new_req = super().redirect_request(req, fp, code, msg, headers, abs_url)
        if new_req is not None and target_origin != authorized_origin:
            new_req.remove_header("Authorization")
            new_req.remove_header("authorization")
        return new_req

ctx = ssl.create_default_context(cafile=ca_bundle if ca_bundle else None)
ctx.check_hostname = True
ctx.verify_mode = ssl.CERT_REQUIRED
opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx), ConstrainedHTTPSRedirectHandler())
headers = {"User-Agent": "cac-install-lan/1.0"}
if token_header:
    k, sep, v = token_header.partition(":")
    if not sep:
        raise SystemExit(2)
    headers[k.strip()] = v.strip()
req = urllib.request.Request(url, headers=headers)
try:
    with opener.open(req, timeout=60) as resp, open(out_path, "wb") as out_fh:
        shutil.copyfileobj(resp, out_fh)
except Exception as exc:
    try:
        os.unlink(out_path)
    except OSError:
        pass
    sys.stderr.write(f"https download error ({url}): {exc}\n")
    raise SystemExit(1)
PY
  }
fi

usage() {
  cat <<'EOF'
Usage: bash install-lan.sh [options]

Download and install cac-docker-claude from an authenticated SSH or HTTPS Git/Gitea repository.
Plaintext HTTP sources are disabled by default to protect credentials and code integrity.

Options:
  --repo <url>            SSH or HTTPS repository URL
  --ref <ref>             Branch, tag, or commit to install (default: main)
  --sha256 <hex>          Expected SHA-256 digest of the downloaded release/archive
  --verify-pubkey <spec>  SSH signing public key (file path or inline key) to verify signature
  --ca-cert <pem>         Custom TLS CA bundle for internal HTTPS Gitea
  --yes                   Non-interactive install (default)
  -h, --help              Show this help

Environment overrides:
  CAC_LAN_REPO            Default repository URL (SSH or HTTPS)
  CAC_LAN_SSH_REPO        Optional SSH mirror URL
  CAC_LAN_HTTPS_URL       Optional verified HTTPS Gitea repository URL
  CAC_LAN_REF             Default branch, tag, or commit
  CAC_LAN_SHA256          Expected SHA-256 digest for archive downloads
  CAC_VERIFY_PUBKEY       SSH public key for detached .sig or signed Git tag/commit verification
  CAC_HTTPS_CA_BUNDLE     Custom TLS CA certificate bundle path for HTTPS
  GITEA_TOKEN             Optional access token for private HTTPS Gitea (never sent over HTTP or cross-origin)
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
      --sha256)
        shift
        [[ $# -gt 0 && -n "$1" ]] || die "--sha256 requires a 64-char hex digest"
        EXPECTED_SHA256="$1"
        shift
        ;;
      --sha256=*)
        EXPECTED_SHA256="${1#--sha256=}"
        [[ -n "$EXPECTED_SHA256" ]] || die "--sha256 requires a 64-char hex digest"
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
      --ca-cert)
        shift
        [[ $# -gt 0 && -n "$1" ]] || die "--ca-cert requires a PEM file path"
        CA_BUNDLE="$1"
        shift
        ;;
      --ca-cert=*)
        CA_BUNDLE="${1#--ca-cert=}"
        [[ -n "$CA_BUNDLE" ]] || die "--ca-cert requires a PEM file path"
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

reject_plaintext_http() {
  local candidate="$1" lower=""
  lower="$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    -*|http://*|git://*)
      die "insecure or invalid repository source (${candidate}); use SSH (ssh://...) or verified HTTPS (https://...)"
      ;;
  esac
}

validate_git_ref() {
  local ref="$1"
  if [[ -z "$ref" || "$ref" == -* || "$ref" == *$'\n'* || "$ref" == *$'\r'* ]]; then
    die "invalid git ref: ${ref}"
  fi
}

git_https_origin() {
  python3 - "$1" <<'PY'
import sys, urllib.parse
p = urllib.parse.urlsplit(sys.argv[1])
if p.scheme.lower() != "https" or not p.netloc:
    raise SystemExit(1)
print(f"https://{p.netloc}")
PY
}

run_git() {
  local repo_url="$1" lower_url=""
  shift
  reject_plaintext_http "$repo_url"
  lower_url="$(printf '%s' "$repo_url" | tr '[:upper:]' '[:lower:]')"
  local -a git_args=()
  local -a env_args=(GIT_TERMINAL_PROMPT=0)
  if [[ "$lower_url" == https://* ]]; then
    git_args+=(-c "http.sslVerify=true" -c "http.followRedirects=initial")
    [[ -n "$CA_BUNDLE" ]] && git_args+=(-c "http.sslCAInfo=${CA_BUNDLE}")
    if [[ -n "${GITEA_TOKEN:-}" ]]; then
      local origin
      origin="$(git_https_origin "$repo_url")" || die "invalid HTTPS repository URL: ${repo_url}"
      env_args+=(
        GIT_CONFIG_COUNT=1
        "GIT_CONFIG_KEY_0=http.${origin}/.extraHeader"
        "GIT_CONFIG_VALUE_0=Authorization: token ${GITEA_TOKEN}"
      )
    fi
  fi
  (
    [[ "${#env_args[@]}" -gt 0 ]] && export "${env_args[@]}"
    exec git ${git_args[@]+"${git_args[@]}"} "$@"
  )
}

gitea_https_endpoints() {
  local base_url="$1" ref="$2" has_token="0"
  [[ -n "${GITEA_TOKEN:-}" ]] && has_token="1"
  python3 - "$base_url" "$ref" "$has_token" <<'PY'
import sys
from urllib.parse import quote, urlsplit

raw_url, ref, has_token = sys.argv[1:4]
token = has_token == "1"
parts = urlsplit(raw_url.rstrip("/"))
if parts.scheme.lower() != "https" or not parts.netloc:
    raise SystemExit(1)
path = parts.path.strip("/")
if path.endswith(".git"):
    path = path[:-4]
origin = f"https://{parts.netloc}"
encoded_ref = quote(ref, safe="")
release_api = f"{origin}/api/v1/repos/{path}/releases/tags/{encoded_ref}"
api_archive = f"{origin}/api/v1/repos/{path}/archive/{encoded_ref}.tar.gz"
web_archive = f"{origin}/{path}/archive/{encoded_ref}.tar.gz"

print(f"RELEASE_API\t{release_api}")
if token:
    print(f"ARCHIVE\t{api_archive}")
    print(f"ARCHIVE\t{web_archive}")
else:
    print(f"ARCHIVE\t{web_archive}")
    print(f"ARCHIVE\t{api_archive}")
PY
}

verify_downloaded_archive() {
  local archive_path="$1" sha_sidecar="${2:-}" sig_sidecar="${3:-}"
  if [[ -n "$EXPECTED_SHA256" ]]; then
    if ! _verify_sha256_value "$archive_path" "$EXPECTED_SHA256"; then
      log "error: SHA-256 verification failed for ${archive_path}"
      return 2
    fi
    log "Checksum verified (--sha256)"
  elif [[ -n "$sha_sidecar" && -s "$sha_sidecar" ]]; then
    if ! _verify_sha256_file "$(dirname "$archive_path")" "$(basename "$sha_sidecar")" "$(basename "$archive_path")"; then
      log "error: SHA-256 sidecar verification failed"
      return 2
    fi
    log "Checksum verified (.sha256)"
  fi

  if [[ -n "$VERIFY_PUBKEY" ]]; then
    if [[ -z "$sig_sidecar" || ! -s "$sig_sidecar" ]]; then
      log "error: signature verification required (--verify-pubkey), but no .sig signature asset was available"
      return 2
    fi
    if ! _verify_ssh_signature "$archive_path" "$sig_sidecar" "$VERIFY_PUBKEY"; then
      log "error: SSH signature verification failed for ${archive_path}"
      return 2
    fi
    log "Signature verified (--verify-pubkey)"
  fi
}

host_clip_artifact_name() {
  local os="" arch=""
  case "$(uname -s 2>/dev/null || true)" in
    Darwin) os="darwin" ;;
    Linux)  os="linux" ;;
    *)      return 1 ;;
  esac
  case "$(uname -m 2>/dev/null || true)" in
    x86_64|amd64)
      if [[ "$os" == "darwin" ]] && [[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
        arch="arm64"
      else
        arch="amd64"
      fi
      ;;
    arm64|aarch64) arch="arm64" ;;
    *)             return 1 ;;
  esac
  printf 'cac-clip-%s-%s\n' "$os" "$arch"
}

stage_lan_release_clip_binary() {
  local rel_json="$1" src_root="$2" auth_header="${3:-}" origin_url="${4:-}"
  local art="" clip_info="${TMP_DIR}/lan-clip-info" clip_dl="${TMP_DIR}/lan-clip-dl"
  local bin_url="" sha_url="" sig_url=""
  [[ -f "$rel_json" && -d "$src_root" ]] || return 0
  art="$(host_clip_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 0

  if ! python3 - "$rel_json" "$art" > "$clip_info" <<'PY' 2>/dev/null
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
want = sys.argv[2]
assets = data.get("assets") or []
b = next((a for a in assets if a.get("name") == want), None)
if not b:
    raise SystemExit(1)
s = next((a for a in assets if a.get("name") == want + ".sha256"), None)
g = next((a for a in assets if a.get("name") == want + ".sig"), None)
print(b.get("browser_download_url") or b.get("url") or "")
print((s.get("browser_download_url") or s.get("url") or "") if s else "")
print((g.get("browser_download_url") or g.get("url") or "") if g else "")
PY
  then
    return 0
  fi

  bin_url="$(sed -n '1p' "$clip_info")"
  sha_url="$(sed -n '2p' "$clip_info")"
  sig_url="$(sed -n '3p' "$clip_info")"
  [[ -n "$bin_url" ]] || return 0
  if [[ -z "$sha_url" ]]; then
    log "error: LAN release is missing required ${art}.sha256 checksum asset"
    return 2
  fi
  if [[ -n "$VERIFY_PUBKEY" && -z "$sig_url" ]]; then
    log "error: LAN release is missing required ${art}.sig signature asset"
    return 2
  fi

  rm -rf "$clip_dl"
  mkdir -p "$clip_dl" || return 2
  _secure_https_download "$sha_url" "${clip_dl}/${art}.sha256" "$auth_header" "$CA_BUNDLE" "1" "$origin_url" || return 2
  log "Downloading LAN release asset: ${art}"
  _secure_https_download "$bin_url" "${clip_dl}/${art}" "$auth_header" "$CA_BUNDLE" "1" "$origin_url" || return 2
  _verify_sha256_file "$clip_dl" "${art}.sha256" "$art" || return 2
  if [[ -n "$VERIFY_PUBKEY" ]]; then
    _secure_https_download "$sig_url" "${clip_dl}/${art}.sig" "$auth_header" "$CA_BUNDLE" "1" "$origin_url" || return 2
    _verify_ssh_signature "${clip_dl}/${art}" "${clip_dl}/${art}.sig" "$VERIFY_PUBKEY" || return 2
  fi
  mkdir -p "${src_root}/dist/clip" || return 2
  cp "${clip_dl}/${art}" "${src_root}/dist/clip/${art}" || return 2
  chmod 0755 "${src_root}/dist/clip/${art}" || return 2
  return 0
}

fetch_via_https_release_or_archive() {
  local base_url="$1" unpack_dir="$2"
  reject_plaintext_http "$base_url"
  local auth_header=""
  [[ -n "${GITEA_TOKEN:-}" ]] && auth_header="Authorization: token ${GITEA_TOKEN}"

  local kind url rel_json="$TMP_DIR/gitea-release.json" info_file="$TMP_DIR/gitea-assets.txt"
  while IFS=$'\t' read -r kind url; do
    [[ -n "$url" ]] || continue
    if [[ "$kind" == "RELEASE_API" ]]; then
      rm -f "$rel_json" "$info_file"
      if _secure_https_download "$url" "$rel_json" "$auth_header" "$CA_BUNDLE" "1" "$base_url" 2>/dev/null; then
        if python3 - "$rel_json" > "$info_file" 2>/dev/null <<'PY'
import json, re, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
assets = data.get("assets") or []
zips = [a for a in assets if re.fullmatch(r"cac-docker-claude-source-[A-Za-z0-9._-]+\.zip", str(a.get("name", "")))]
if not zips:
    raise SystemExit(1)
def _semver_key(a):
    name = str(a.get("name", ""))
    return (tuple(int(n) for n in re.findall(r"\d+", name)), name)

z = sorted(zips, key=_semver_key)[-1]
name = str(z.get("name", ""))
sha = next((a for a in assets if a.get("name") == name[:-4] + ".sha256"), None)
sig = next((a for a in assets if a.get("name") == name + ".sig"), None)
print(name)
print(z.get("browser_download_url") or z.get("url") or "")
print(sha.get("name") if sha else "")
print((sha.get("browser_download_url") or sha.get("url") or "") if sha else "")
print(sig.get("name") if sig else "")
print((sig.get("browser_download_url") or sig.get("url") or "") if sig else "")
PY
        then
          local z_name z_url s_name s_url g_name g_url z_path s_path="" g_path="" install_file
          z_name="$(sed -n '1p' "$info_file")"
          z_url="$(sed -n '2p' "$info_file")"
          s_name="$(sed -n '3p' "$info_file")"
          s_url="$(sed -n '4p' "$info_file")"
          g_name="$(sed -n '5p' "$info_file")"
          g_url="$(sed -n '6p' "$info_file")"
          if [[ -n "$z_name" && -n "$z_url" ]]; then
            require_cmd unzip
            z_path="$TMP_DIR/$z_name"
            _secure_https_download "$z_url" "$z_path" "$auth_header" "$CA_BUNDLE" "1" "$base_url" || return 2
            if [[ -z "$s_name" || -z "$s_url" ]] && [[ -z "$EXPECTED_SHA256" ]]; then
              log "error: release ${REF} is missing required .sha256 checksum asset"
              return 2
            fi
            if [[ -n "$s_name" && -n "$s_url" ]]; then
              s_path="$TMP_DIR/$s_name"
              _secure_https_download "$s_url" "$s_path" "$auth_header" "$CA_BUNDLE" "1" "$base_url" || return 2
            fi
            if [[ -n "$g_name" && -n "$g_url" ]]; then
              g_path="$TMP_DIR/$g_name"
              _secure_https_download "$g_url" "$g_path" "$auth_header" "$CA_BUNDLE" "1" "$base_url" || return 2
            fi
            verify_downloaded_archive "$z_path" "$s_path" "$g_path" || return 2
            rm -rf "$unpack_dir"
            mkdir -p "$unpack_dir"
            unzip -q "$z_path" -d "$unpack_dir" || return 2
            install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print 2>/dev/null | LC_ALL=C sort | awk 'NR==1{print}' || true)"
            [[ -n "$install_file" ]] || return 2
            local src_root=""
            src_root="$(cd "$(dirname "$install_file")" && pwd -P)"
            stage_lan_release_clip_binary "$rel_json" "$src_root" "$auth_header" "$base_url" || return 2
            printf '%s\n' "$src_root"
            return 0
          fi
        fi
      fi
      continue
    fi

    local archive_path="$TMP_DIR/source.tar.gz" sig_path="$TMP_DIR/source.tar.gz.sig" install_file
    rm -rf "$unpack_dir" "$archive_path" "$sig_path"
    if _secure_https_download "$url" "$archive_path" "$auth_header" "$CA_BUNDLE" "1" "$base_url"; then
      if [[ -n "$VERIFY_PUBKEY" ]]; then
        if ! _secure_https_download "${url}.sig" "$sig_path" "$auth_header" "$CA_BUNDLE" "1" "$base_url" 2>/dev/null; then
          rm -f "$archive_path" "$sig_path"
          return 1
        fi
      fi
      verify_downloaded_archive "$archive_path" "" "$sig_path" || return 2
      mkdir -p "$unpack_dir"
      if tar -xzf "$archive_path" -C "$unpack_dir" 2>/dev/null; then
        install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print 2>/dev/null | LC_ALL=C sort | awk 'NR==1{print}' || true)"
        if [[ -n "$install_file" ]]; then
          (cd "$(dirname "$install_file")" && pwd -P)
          return 0
        fi
      fi
    fi
  done < <(gitea_https_endpoints "$base_url" "$REF")

  rm -rf "$unpack_dir"
  return 1
}

fetch_via_git_archive() {
  local repo_url="$1" src_dir="$2"
  reject_plaintext_http "$repo_url"
  validate_git_ref "$REF"
  # git archive cannot carry commit/tag signatures or match a tarball sha256; require clone when verifying.
  [[ -z "$VERIFY_PUBKEY" && -z "$EXPECTED_SHA256" ]] || return 1
  command -v git >/dev/null 2>&1 || return 1
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  if git archive --remote="$repo_url" "$REF" -- | tar -x -C "$src_dir" && [[ -f "${src_dir}/install.sh" ]]; then
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  return 1
}

fetch_via_git_clone() {
  local repo_url="$1" src_dir="$2"
  reject_plaintext_http "$repo_url"
  validate_git_ref "$REF"
  [[ -z "$EXPECTED_SHA256" ]] || die "--sha256 applies to release/archive downloads, not raw git clone (${repo_url})"
  require_cmd git
  rm -rf "$src_dir"
  mkdir -p "$(dirname "$src_dir")"

  local verify_target="HEAD" head_commit="" target_commit=""
  if run_git "$repo_url" clone --depth 1 --branch "$REF" -- "$repo_url" "$src_dir" 2>/dev/null; then
    if git -C "$src_dir" rev-parse --verify "refs/tags/${REF}" >/dev/null 2>&1; then
      verify_target="refs/tags/${REF}"
    fi
  else
    rm -rf "$src_dir"
    mkdir -p "$src_dir"
    git -C "$src_dir" init -q || return 1
    git -C "$src_dir" remote add -- origin "$repo_url" || return 1
    if run_git "$repo_url" -C "$src_dir" fetch --depth 1 origin "refs/tags/${REF}:refs/tags/${REF}" 2>/dev/null; then
      git -C "$src_dir" checkout -q "refs/tags/${REF}" -- || return 1
      verify_target="refs/tags/${REF}"
    elif run_git "$repo_url" -C "$src_dir" fetch --depth 1 origin "$REF" 2>/dev/null; then
      git -C "$src_dir" checkout -q FETCH_HEAD -- || return 1
      verify_target="FETCH_HEAD"
    else
      rm -rf "$src_dir"
      run_git "$repo_url" clone -- "$repo_url" "$src_dir" || return 1
      git -C "$src_dir" checkout -q "$REF" -- || return 1
      if git -C "$src_dir" rev-parse --verify "refs/tags/${REF}" >/dev/null 2>&1; then
        verify_target="refs/tags/${REF}"
      fi
    fi
  fi

  if [[ -n "$VERIFY_PUBKEY" ]]; then
    head_commit="$(git -C "$src_dir" rev-parse "HEAD^{commit}" 2>/dev/null || true)"
    target_commit="$(git -C "$src_dir" rev-parse "${verify_target}^{commit}" 2>/dev/null || true)"
    if [[ -z "$head_commit" || "$head_commit" != "$target_commit" ]]; then
      verify_target="HEAD"
    fi
    _verify_git_ref_signature "$src_dir" "$verify_target" "$VERIFY_PUBKEY" \
      || die "Git tag/commit signature verification failed for ${REF}"
    log "Git signature verified (${REF})"
  fi
  printf '%s\n' "$src_dir"
}

fetch_source_tree() {
  local src_dir="$TMP_DIR/src" resolved="" arc_rc=0

  if [[ -z "$REPO" ]]; then
    if [[ -n "$DEFAULT_HTTPS_URL" ]]; then
      reject_plaintext_http "$DEFAULT_HTTPS_URL"
      log "Trying verified Gitea HTTPS source: ${DEFAULT_HTTPS_URL} (${REF})"
      if resolved="$(fetch_via_https_release_or_archive "$DEFAULT_HTTPS_URL" "$src_dir")"; then
        printf '%s\n' "$resolved"
        return 0
      else
        arc_rc=$?
        [[ "$arc_rc" -eq 2 ]] && die "artifact verification failed for ${DEFAULT_HTTPS_URL} (${REF})"
      fi
      log "HTTPS archive unavailable"
    fi
    [[ -n "$DEFAULT_SSH_REPO" ]] || die "Provide --repo or configure CAC_LAN_REPO, CAC_LAN_HTTPS_URL or CAC_LAN_SSH_REPO"
    log "Fetching via verified Git SSH: ${DEFAULT_SSH_REPO} (${REF})"
    if resolved="$(fetch_via_git_archive "$DEFAULT_SSH_REPO" "$src_dir")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
    resolved="$(fetch_via_git_clone "$DEFAULT_SSH_REPO" "$src_dir")" \
      || die "failed to fetch from ${DEFAULT_SSH_REPO} (${REF})"
    printf '%s\n' "$resolved"
    return 0
  fi

  reject_plaintext_http "$REPO"
  log "Fetching ${REPO} (${REF})"
  local lower_repo=""
  lower_repo="$(printf '%s' "$REPO" | tr '[:upper:]' '[:lower:]')"
  case "$lower_repo" in
    https://*)
      if resolved="$(fetch_via_https_release_or_archive "$REPO" "$src_dir")"; then
        printf '%s\n' "$resolved"
        return 0
      else
        arc_rc=$?
        [[ "$arc_rc" -eq 2 ]] && die "artifact verification failed for ${REPO} (${REF})"
      fi
      resolved="$(fetch_via_git_clone "$REPO" "$src_dir")" || die "failed to fetch ${REPO} (${REF})"
      ;;
    *)
      if ! resolved="$(fetch_via_git_archive "$REPO" "$src_dir")"; then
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

  local src_dir
  src_dir="$(fetch_source_tree)"
  log "Installing from ${src_dir}"
  (cd "$src_dir" && bash install.sh --yes)
  log "Installed cac-docker-claude (${REF}). Temporary files were removed."
}

main "$@"
