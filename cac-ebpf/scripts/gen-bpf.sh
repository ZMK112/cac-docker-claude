#!/usr/bin/env bash
# Regenerate bpf2go Go bindings and embedded BPF ELF object from bpf/sockmap_redirect.c.
# Uses stable Linux UAPI headers only (no BTF / vmlinux.h required).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P || pwd -P)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd -P)"

command -v go >/dev/null 2>&1 || { echo "error: go is required" >&2; exit 1; }
command -v clang >/dev/null 2>&1 || { echo "error: clang is required to compile BPF C" >&2; exit 1; }

cd "$PROJECT_DIR"
go generate ./internal/relay
echo "BPF bytecode regenerated successfully in cac-ebpf/internal/relay/."
