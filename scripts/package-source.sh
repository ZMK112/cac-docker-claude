#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"
PKG_VERSION="${PKG_VERSION:-$(git -C "${ROOT_DIR}" describe --tags --always)}"
PKG_NAME="${PKG_NAME:-cac-docker-claude-source-${PKG_VERSION}}"
TMP_DIR="$(mktemp -d)"
PKG_ROOT="${TMP_DIR}/${PKG_NAME}"
ZIP_PATH="${OUT_DIR}/${PKG_NAME}.zip"
SHA_PATH="${OUT_DIR}/${PKG_NAME}.sha256"
SIG_PATH="${ZIP_PATH}.sig"

cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

cd "$ROOT_DIR"
chmod +x "${ROOT_DIR}/cac"

echo "Collecting full source tree ..."
if command -v rsync >/dev/null 2>&1; then
  rsync -a \
    --exclude '.git/' \
    --exclude '.cac/' \
    --exclude '.cac-dist/' \
    --exclude 'cac-clip/dist/' \
    --exclude 'cac-clip/cac-clip' \
    --exclude 'cac-clip/cac-clip.exe' \
    --exclude 'cac-ebpf/dist/' \
    --exclude 'cac-ebpf/cac-ebpf' \
    --exclude 'dist/' \
    --exclude 'release/' \
    --exclude 'tmp/' \
    --exclude 'docker/.env' \
    --exclude 'docker/.secrets/' \
    --exclude 'docker/mounts.json' \
    --exclude 'docker/docker-compose.mounts.yml' \
    --exclude 'docker/data/' \
    --exclude '__pycache__/' \
    --exclude '*.pyc' \
    --exclude '*.pyo' \
    --exclude '.DS_Store' \
    "${ROOT_DIR}/" "${PKG_ROOT}/"
else
  python3 "${ROOT_DIR}/docker/lib/sync_tree.py" \
    --exclude-path '.git' \
    --exclude-path '.cac' \
    --exclude-path '.cac-dist' \
    --exclude-path 'cac-clip/dist' \
    --exclude-path 'cac-clip/cac-clip' \
    --exclude-path 'cac-clip/cac-clip.exe' \
    --exclude-path 'cac-ebpf/dist' \
    --exclude-path 'cac-ebpf/cac-ebpf' \
    --exclude-path 'dist' \
    --exclude-path 'release' \
    --exclude-path 'tmp' \
    --exclude-path 'docker/.env' \
    --exclude-path 'docker/.secrets' \
    --exclude-path 'docker/mounts.json' \
    --exclude-path 'docker/docker-compose.mounts.yml' \
    --exclude-path 'docker/data' \
    --exclude-name '__pycache__' \
    --exclude-name '*.pyc' \
    --exclude-name '*.pyo' \
    --exclude-name '.DS_Store' \
    "${ROOT_DIR}" "${PKG_ROOT}"
fi

echo "Creating source zip archive ..."
rm -f "$ZIP_PATH" "$SHA_PATH" "$SIG_PATH"
if command -v zip >/dev/null 2>&1; then
  (cd "$TMP_DIR" && zip -qry "$ZIP_PATH" "$PKG_NAME")
else
  python3 - "$TMP_DIR" "$PKG_NAME" "$ZIP_PATH" <<'PY'
import os, stat, sys, zipfile

tmp_dir, pkg_name, zip_path = sys.argv[1:4]
base = os.path.join(tmp_dir, pkg_name)
with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for root, dirs, files in os.walk(base, followlinks=False):
        dirs.sort()
        files.sort()
        for name in dirs + files:
            full = os.path.join(root, name)
            rel = os.path.relpath(full, tmp_dir).replace(os.sep, "/")
            if os.path.islink(full):
                zi = zipfile.ZipInfo(rel)
                zi.create_system = 3
                zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                zf.writestr(zi, os.readlink(full))
            elif os.path.isfile(full):
                zf.write(full, rel)
PY
fi

echo "Writing checksum ..."
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && sha256sum "$(basename "$ZIP_PATH")" > "$(basename "$SHA_PATH")")
elif command -v shasum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && shasum -a 256 "$(basename "$ZIP_PATH")" > "$(basename "$SHA_PATH")")
else
  python3 - "$ZIP_PATH" "$SHA_PATH" <<'PY'
import hashlib, os, sys
zip_path, sha_path = sys.argv[1:3]
h = hashlib.sha256()
with open(zip_path, "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
with open(sha_path, "w", encoding="utf-8") as fh:
    fh.write(f"{h.hexdigest()}  {os.path.basename(zip_path)}\n")
PY
fi

if [[ -n "${CAC_SIGNING_KEY:-}" ]]; then
  command -v ssh-keygen >/dev/null 2>&1 || { echo "error: ssh-keygen is required when CAC_SIGNING_KEY is set" >&2; exit 1; }
  [[ -f "$CAC_SIGNING_KEY" ]] || { echo "error: CAC_SIGNING_KEY not found: $CAC_SIGNING_KEY" >&2; exit 1; }
  echo "Signing release archive ..."
  ssh-keygen -q -Y sign -f "$CAC_SIGNING_KEY" -n "cac-release" "$ZIP_PATH"
  [[ -s "$SIG_PATH" ]] || { echo "error: expected signature file was not created: $SIG_PATH" >&2; exit 1; }
fi

echo "Created:"
echo "  $ZIP_PATH"
echo "  $SHA_PATH"
[[ -s "$SIG_PATH" ]] && echo "  $SIG_PATH" || true
