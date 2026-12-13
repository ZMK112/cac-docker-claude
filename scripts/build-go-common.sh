#!/usr/bin/env bash
# Shared build helpers for Go subprojects (cac-clip, cac-ebpf).
# Sourced by <subproject>/scripts/build.sh with REPO_ROOT and PROJECT_DIR set.

resolve_version() {
  if [[ -n "${VERSION:-}" ]]; then
    printf '%s\n' "$VERSION"
    return 0
  fi
  if [[ -n "${REPO_ROOT:-}" && -f "${REPO_ROOT}/src/utils.sh" ]]; then
    local v=""
    v="$(sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "${REPO_ROOT}/src/utils.sh" | head -n1)"
    if [[ -n "$v" ]]; then
      printf '%s\n' "$v"
      return 0
    fi
  fi
  if [[ -n "${PROJECT_DIR:-}" ]] && git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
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
