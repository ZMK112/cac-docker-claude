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
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
PKG_ROOT="${TMP_DIR}/${PKG_NAME}"
ZIP_PATH="${OUT_DIR}/${PKG_NAME}.zip"
SHA_PATH="${OUT_DIR}/${PKG_NAME}.sha256"
SIG_PATH="${ZIP_PATH}.sig"

cd "$ROOT_DIR"

echo "Collecting source tree ..."
mkdir -p "$PKG_ROOT"

# Discover any custom CAC_DATA or CAC_DOCKER_SECRETS_DIR configured in docker/.env or environment
# so neither tracked-file mode nor non-git fallback can ever package runtime data or secrets.
DYNAMIC_EXCLUDES_FILE="${TMP_DIR}/dynamic-excludes.txt"
python3 - "$ROOT_DIR" "$DYNAMIC_EXCLUDES_FILE" <<'PY'
import os, sys
from pathlib import Path

root_dir = os.path.realpath(sys.argv[1])
out_path = sys.argv[2]
docker_dir = os.path.realpath(os.path.join(root_dir, "docker"))
env_file = os.path.join(docker_dir, ".env")

env_vals = {}
if os.path.isfile(env_file):
    sys.path.insert(0, docker_dir)
    try:
        from lib.dotenv import parse
        env_vals = dict(parse(Path(env_file)))
    except Exception:
        pass

rel_excludes = []
for key in ("CAC_DATA", "CAC_DOCKER_SECRETS_DIR"):
    candidates = []
    if os.environ.get(key):
        candidates.append(os.environ[key])
    if env_vals.get(key):
        candidates.append(env_vals[key])
    for raw in candidates:
        raw = raw.strip()
        if not raw:
            continue
        resolved = os.path.realpath(raw if os.path.isabs(raw) else os.path.join(docker_dir, raw))
        prefix = root_dir.rstrip(os.sep) + os.sep
        if resolved.startswith(prefix):
            rel = resolved[len(prefix):].replace(os.sep, "/").strip("/")
            if rel and rel not in rel_excludes:
                rel_excludes.append(rel)

if os.path.isdir(docker_dir):
    for entry in sorted(os.listdir(docker_dir)):
        if entry.startswith(".env") and entry != ".env.example":
            rel = f"docker/{entry}"
            if rel not in rel_excludes:
                rel_excludes.append(rel)

with open(out_path, "w", encoding="utf-8") as fh:
    for item in rel_excludes:
        fh.write(item + "\n")
PY

if [[ -n "${CAC_PACKAGE_GIT_REF:-}" ]] && git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "$ROOT_DIR" archive --format=tar "$CAC_PACKAGE_GIT_REF" | tar -xf - -C "$PKG_ROOT"
elif git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  # Primary whitelist path: copy ONLY Git-tracked files so untracked local runtime data,
  # custom CAC_DATA/CAC_DOCKER_SECRETS_DIR paths, lock files, and build outputs are never packaged.
  python3 - "$ROOT_DIR" "$PKG_ROOT" "$DYNAMIC_EXCLUDES_FILE" <<'PY'
import os, shutil, stat, subprocess, sys

root_dir, pkg_root, dyn_path = sys.argv[1:4]
dyn_excludes = set()
if os.path.isfile(dyn_path):
    with open(dyn_path, "r", encoding="utf-8") as fh:
        dyn_excludes = {line.strip().strip("/") for line in fh if line.strip()}

static_excludes = {
    ".git", ".cac", ".cac-dist", "dist", "release", "tmp",
    "cac-clip/dist", "cac-clip/cac-clip", "cac-clip/cac-clip.exe",
    "cac-ebpf/dist", "cac-ebpf/cac-ebpf",
    "docker/.env", "docker/.secrets", "docker/mounts.json",
    "docker/docker-compose.mounts.yml", "docker/data",
}
all_excludes = static_excludes | dyn_excludes

def is_excluded(rel: str) -> bool:
    rel = rel.strip("/")
    parts = rel.split("/")
    if any(p == "__pycache__" or p == ".DS_Store" or p.endswith((".pyc", ".pyo")) for p in parts):
        return True
    if rel.startswith("docker/.env") and rel != "docker/.env.example":
        return True
    for ex in all_excludes:
        if rel == ex or rel.startswith(ex + "/"):
            return True
    return False

raw = subprocess.check_output(["git", "-C", root_dir, "ls-files", "-z"])
for entry in raw.split(b"\x00"):
    if not entry:
        continue
    rel = entry.decode("utf-8")
    if is_excluded(rel):
        continue
    src = os.path.join(root_dir, rel)
    if not os.path.lexists(src):
        continue
    dst = os.path.join(pkg_root, rel)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    st = os.lstat(src)
    if stat.S_ISLNK(st.st_mode):
        os.symlink(os.readlink(src), dst)
    elif stat.S_ISREG(st.st_mode):
        shutil.copy2(src, dst)
PY
else
  # Non-Git fallback: copy working tree with static + dynamically discovered runtime exclusions.
  declare -a RSYNC_DYN_EXCLUDES=()
  declare -a PY_DYN_EXCLUDES=()
  while IFS= read -r dyn_rel; do
    [[ -n "$dyn_rel" ]] || continue
    RSYNC_DYN_EXCLUDES+=("--exclude=/${dyn_rel}" "--exclude=/${dyn_rel}/")
    PY_DYN_EXCLUDES+=(--exclude-path "$dyn_rel")
  done < "$DYNAMIC_EXCLUDES_FILE"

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
      --include '/docker/.env.example' \
      --exclude '/docker/.env' \
      --exclude '/docker/.env.*' \
      --exclude '/docker/.secrets/' \
      --exclude '/docker/mounts.json' \
      --exclude '/docker/docker-compose.mounts.yml' \
      --exclude '/docker/data/' \
      --exclude '__pycache__/' \
      --exclude '*.pyc' \
      --exclude '*.pyo' \
      --exclude '.DS_Store' \
      ${RSYNC_DYN_EXCLUDES[@]+"${RSYNC_DYN_EXCLUDES[@]}"} \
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
      --exclude-path 'docker/.env.lock' \
      --exclude-path 'docker/.secrets' \
      --exclude-path 'docker/mounts.json' \
      --exclude-path 'docker/docker-compose.mounts.yml' \
      --exclude-path 'docker/data' \
      --exclude-name '__pycache__' \
      --exclude-name '*.pyc' \
      --exclude-name '*.pyo' \
      --exclude-name '.DS_Store' \
      ${PY_DYN_EXCLUDES[@]+"${PY_DYN_EXCLUDES[@]}"} \
      "${ROOT_DIR}" "${PKG_ROOT}"
  fi
fi

[[ -f "${PKG_ROOT}/cac" ]] && chmod +x "${PKG_ROOT}/cac"

# Mandatory fail-closed manifest audit before archiving: reject any runtime/secret file.
python3 - "$PKG_ROOT" "$DYNAMIC_EXCLUDES_FILE" <<'PY'
import os, sys

pkg_root, dyn_path = sys.argv[1:3]
dyn_excludes = set()
if os.path.isfile(dyn_path):
    with open(dyn_path, "r", encoding="utf-8") as fh:
        dyn_excludes = {line.strip().strip("/") for line in fh if line.strip()}

forbidden_prefixes = {
    ".git", ".cac", ".cac-dist", "dist", "release", "tmp",
    "docker/.secrets", "docker/data", "docker/mounts.json",
    "docker/docker-compose.mounts.yml",
} | dyn_excludes

violations = []
for root, dirs, files in os.walk(pkg_root, followlinks=False):
    rel_dir = os.path.relpath(root, pkg_root).replace(os.sep, "/")
    if rel_dir == ".":
        rel_dir = ""
    for name in dirs + files:
        rel = f"{rel_dir}/{name}" if rel_dir else name
        if rel.startswith("docker/.env") and rel != "docker/.env.example":
            violations.append(rel)
            continue
        for fp in forbidden_prefixes:
            if rel == fp or rel.startswith(fp + "/"):
                violations.append(rel)
                break

if violations:
    print("error: refusing to package forbidden runtime/secret paths:", file=sys.stderr)
    for v in sorted(set(violations))[:20]:
        print(f"  - {v}", file=sys.stderr)
    raise SystemExit(1)
PY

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
