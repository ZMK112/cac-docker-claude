#!/usr/bin/env bash
# Build cross-platform single-file executables for cac-clip.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P || pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
REPO_ROOT="$(cd "${PROJECT_DIR}/.." && pwd -P)"
OUT_DIR="${OUT_DIR:-${PROJECT_DIR}/dist}"
HOST_ONLY=0
DARWIN_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host-only) HOST_ONLY=1; shift ;;
    --darwin-only) DARWIN_ONLY=1; shift ;;
    --out-dir)
      shift
      OUT_DIR="${1:-}"
      [[ -n "$OUT_DIR" ]] || { echo "error: --out-dir requires a path" >&2; exit 1; }
      shift
      ;;
    --out-dir=*) OUT_DIR="${1#--out-dir=}"; shift ;;
    -h|--help)
      cat <<'EOF'
Usage: bash cac-clip/scripts/build.sh [options]

Options:
  --host-only         Build only the current host platform binary
  --darwin-only       Build only macOS arm64 and amd64 binaries (on macOS)
  --out-dir <path>    Output directory (default: cac-clip/dist)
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

command -v go >/dev/null 2>&1 || { echo "error: go toolchain is required to build cac-clip" >&2; exit 1; }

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
  local goos="$1" goarch="$2" cgo="$3" out_name="$4"
  echo "Building ${out_name} (${goos}/${goarch}, CGO=${cgo}) ..."
  (
    cd "$PROJECT_DIR"
    CGO_ENABLED="$cgo" GOOS="$goos" GOARCH="$goarch" \
      go build -trimpath -ldflags "-s -w -X main.Version=${BUILD_VERSION}" \
      -o "${OUT_DIR}/${out_name}" .
  )
  write_sha256 "$OUT_DIR" "$out_name"
}

BUILD_VERSION="$(resolve_version)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"
HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"

if [[ "$HOST_ONLY" -eq 1 ]]; then
  case "$HOST_OS" in
    Darwin)
      if [[ "$HOST_ARCH" == "arm64" ]] || [[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
        build_target darwin arm64 1 "cac-clip-darwin-arm64"
      else
        build_target darwin amd64 1 "cac-clip-darwin-amd64"
      fi
      ;;
    Linux)
      case "$HOST_ARCH" in
        x86_64|amd64) if [[ "$DARWIN_ONLY" -eq 1 ]]; then
  if [[ "$HOST_OS" != "Darwin" ]]; then
    echo "error: --darwin-only requires macOS" >&2
    exit 1
  fi
  build_target darwin arm64 1 "cac-clip-darwin-arm64"
  build_target darwin amd64 1 "cac-clip-darwin-amd64"
  exit 0
fi

build_target linux amd64 0 "cac-clip-linux-amd64" ;;
        arm64|aarch64) build_target linux arm64 0 "cac-clip-linux-arm64" ;;
        *) echo "error: unsupported host arch: $HOST_ARCH" >&2; exit 1 ;;
      esac
      ;;
    *)
      echo "error: unsupported host OS for build.sh: $HOST_OS" >&2
      exit 1
      ;;
  esac
  exit 0
fi

if [[ "$DARWIN_ONLY" -eq 1 ]]; then
  if [[ "$HOST_OS" != "Darwin" ]]; then
    echo "error: --darwin-only requires macOS" >&2
    exit 1
  fi
  build_target darwin arm64 1 "cac-clip-darwin-arm64"
  build_target darwin amd64 1 "cac-clip-darwin-amd64"
  exit 0
fi

build_target linux amd64 0 "cac-clip-linux-amd64"
build_target linux arm64 0 "cac-clip-linux-arm64"
build_target windows amd64 0 "cac-clip-windows-amd64.exe"
build_target windows arm64 0 "cac-clip-windows-arm64.exe"

if [[ "$HOST_OS" == "Darwin" ]]; then
  build_target darwin arm64 1 "cac-clip-darwin-arm64"
  build_target darwin amd64 1 "cac-clip-darwin-amd64"
else
  echo "Skipping darwin builds on non-macOS host (${HOST_OS})."
fi

echo "Artifacts written to ${OUT_DIR}:"
ls -lh "${OUT_DIR}"/cac-clip-*
