# Documentation

Index of documentation for `cac-docker-claude`.

## Core Guides

- [Project Overview & Usage (`README.md`)](../README.md) — Architecture, installation, common commands, proxy modes, security hardening, SSH, virtual desktop, and release guide.
- [Clipboard Sync Subproject (`cac-clip/README.md`)](../cac-clip/README.md) — Standalone cross-platform hotkey-triggered image clipboard sync over SSH and `docker exec`.
- [Project Notes (`CLAUDE.md`)](../CLAUDE.md) — Architecture invariants and repository conventions for contributors and coding agents.

## Audit Reports (`docs/audits/`)

- [Security Code Audit — v0.2.5 (`SECURITY_REVIEW.md`)](audits/SECURITY_REVIEW.md) — Security audit covering agent boundaries, gateway/credentials, identity diagnostics, and memory/resource isolation.
- [Code & Clipboard Audit — v0.2.3 (`CODEX_REVIEW.md`)](audits/CODEX_REVIEW.md) — Code audit covering installation/update flows, runtime config, and SSH image clipboard sync.
