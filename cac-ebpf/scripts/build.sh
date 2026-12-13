#!/usr/bin/env bash
# Build Linux amd64/arm64 single-file executables for cac-ebpf.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P || pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
REPO_ROOT="$(cd "${PROJECT_DIR}/.." && pwd -P)"
OUT_DIR="${OUT_DIR:-${PROJECT_DIR}/dist}"
HOST_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host-only) HOST_ONLY=1; shift ;;
    --out-dir)
      shift
      OUT_DIR="${1:-}"
      [[ -n "$OUT_DIR" ]] || { echo "error: --out-dir requires a path" >&2; exit 1; }
      shift
      ;;
    --out-dir=*) OUT_DIR="${1#--out-dir=}"; shift ;;
    -h|--help)
      cat <<'EOF'
Usage: bash cac-ebpf/scripts/build.sh [options]

Options:
  --host-only         Build only the current host architecture binary (Linux)
  --out-dir <path>    Output directory (default: cac-ebpf/dist)
  -h, --help          Show this help
EOF
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

command -v go >/dev/null 2>&1 || { echo "error: go toolchain is required to build cac-ebpf" >&2; exit 1; }

resolve_version() {
  if [[ -n "${VERSION:-}" ]]; then
    printf '%s\n' "$VERSION"
    return 0
  fi
  if [[ -f "${REPO_ROOT}/src/utils.sh" ]]; then
    local v=""
    v="$(sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "${REPO_ROOT}/src/utils.sh" | head -n1)"
    if [[ -n "$v" ]]; then
      printf '%s\n' "$v"
      return 0
    fi
  fi
  if git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$PROJECT_DIR" describe --tags --always 2>/dev/null || printf 'dev\n'
    return 0
  fi
  printf 'dev\n'
}

write_sha256() {
  local dir="$1" name="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$dir" && sha256sum "$name" > "${name}.sha256")
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$dir" && shasum -a 256 "$name" > "${name}.sha256")
  else
    python3 - "$dir" "$name" <<'PY'
import hashlib, os, sys
base, fname = sys.argv[1:3]
h = hashlib.sha256()
with open(os.path.join(base, fname), "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
with open(os.path.join(base, f"{fname}.sha256"), "w", encoding="utf-8") as fh:
    fh.write(f"{h.hexdigest()}  {fname}\n")
PY
  fi
}

build_target() {
  local goarch="$1" out_name="$2"
  echo "Building ${out_name} (linux/${goarch}, CGO=0) ..."
  (
    cd "$PROJECT_DIR"
    CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" \
      go build -trimpath -ldflags "-s -w -X main.Version=${BUILD_VERSION}" \
      -o "${OUT_DIR}/${out_name}" ./cmd/cac-ebpf
  )
  write_sha256 "$OUT_DIR" "$out_name"
}

BUILD_VERSION="$(resolve_version)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"
HOST_ARCH="$(uname -m)"

if [[ "$HOST_ONLY" -eq 1 ]]; then
  case "$HOST_ARCH" in
    x86_64|amd64) build_target amd64 "cac-ebpf-linux-amd64" ;;
    arm64|aarch64) build_target arm64 "cac-ebpf-linux-arm64" ;;
    *) echo "error: unsupported host arch: $HOST_ARCH" >&2; exit 1 ;;
  esac
  exit 0
fi

build_target amd64 "cac-ebpf-linux-amd64"
build_target arm64 "cac-ebpf-linux-arm64"

echo "Artifacts written to ${OUT_DIR}:"
ls -lh "${OUT_DIR}"/cac-ebpf-*
