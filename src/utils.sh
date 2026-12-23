# ── utils: shared constants, colors, checksum, progress, timers ─────────

# shellcheck disable=SC2034  # referenced across sourced src/*.sh modules
CAC_VERSION="0.2.42"
_CAC_DEFAULT_IMAGE_REGISTRY="${CAC_IMAGE_REGISTRY:-ghcr.io/zmk112}"
_CAC_DEFAULT_IMAGE_REGISTRY="${_CAC_DEFAULT_IMAGE_REGISTRY%/}"
# shellcheck disable=SC2034
CAC_DOCKER_IMAGE_REPO="${CAC_DOCKER_IMAGE_REPO:-${_CAC_DEFAULT_IMAGE_REGISTRY}/cac-docker-claude}"
# shellcheck disable=SC2034
CAC_NET_IMAGE_REPO="${CAC_NET_IMAGE_REPO:-${_CAC_DEFAULT_IMAGE_REGISTRY}/cac-docker-claude-net}"
# shellcheck disable=SC2034
CAC_DIND_IMAGE_REPO="${CAC_DIND_IMAGE_REPO:-${_CAC_DEFAULT_IMAGE_REGISTRY}/cac-docker-claude-dind}"
# shellcheck disable=SC2034
CAC_DIND_ROOTLESS_IMAGE_REPO="${CAC_DIND_ROOTLESS_IMAGE_REPO:-${_CAC_DEFAULT_IMAGE_REGISTRY}/cac-docker-claude-dind-rootless}"
# shellcheck disable=SC2034
CAC_CPP_IMAGE_REPO="${CAC_CPP_IMAGE_REPO:-${_CAC_DEFAULT_IMAGE_REGISTRY}/cac-docker-claude-cpp}"
# shellcheck disable=SC2034
_CAC_CALLER_SET_IMAGE_TAG=0
[[ -n "${CAC_DOCKER_IMAGE_TAG:-}" ]] && _CAC_CALLER_SET_IMAGE_TAG=1
# shellcheck disable=SC2034
CAC_DOCKER_IMAGE_TAG="${CAC_DOCKER_IMAGE_TAG:-v0.2.42}"

_die()        { printf '%s %s\n' "$(_red "error:")" "$*" >&2; exit 1; }
_bold()       { printf '\033[1m%s\033[0m' "$*"; }
_green()      { printf '\033[32m%s\033[0m' "$*"; }
_red()        { printf '\033[31m%s\033[0m' "$*"; }
_yellow()     { printf '\033[33m%s\033[0m' "$*"; }
_cyan()       { printf '\033[36m%s\033[0m' "$*"; }
_dim()        { printf '\033[2m%s\033[0m' "$*"; }
_green_bold() { printf '\033[1;32m%s\033[0m' "$*"; }

_verify_sha256_file() {
  local dir="$1" sha_file="$2" expected_name="${3:-}"
  python3 - "$dir" "$sha_file" "$expected_name" <<'PY'
import hashlib, os, re, sys

base, sha_name, expected_name = sys.argv[1:4]
sha_path = os.path.join(base, sha_name)
with open(sha_path, "r", encoding="utf-8") as fh:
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
    # Refuse absolute paths or directory traversal inside .sha256 sidecars.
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
import os
import shutil
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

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
            raise urllib.error.URLError(
                f"blocked cross-origin redirect from {authorized_origin[1]} to {target_origin[1]}"
            )
        new_req = super().redirect_request(req, fp, code, msg, headers, abs_url)
        if new_req is not None and target_origin != authorized_origin:
            new_req.remove_header("Authorization")
            new_req.remove_header("authorization")
        return new_req


ctx = ssl.create_default_context(cafile=ca_bundle if ca_bundle else None)
ctx.check_hostname = True
ctx.verify_mode = ssl.CERT_REQUIRED

opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ctx),
    ConstrainedHTTPSRedirectHandler(),
)

headers = {"User-Agent": "cac-updater/1.0"}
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
  else
    rc=$?
  fi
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

_cac_host_clip_artifact_name() {
  local host_os host_arch
  host_os="$(_cac_host_os 2>/dev/null || true)"
  host_arch="$(_cac_host_arch 2>/dev/null || true)"
  [[ -n "$host_os" && -n "$host_arch" ]] || return 1
  case "$host_os" in
    macos) printf 'cac-clip-darwin-%s\n' "$host_arch" ;;
    linux) printf 'cac-clip-linux-%s\n' "$host_arch" ;;
    *) return 1 ;;
  esac
}
