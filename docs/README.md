# Documentation

Index of documentation for `cac-docker-claude`.

## Core Guides

- [Project Overview & Usage (`README.md`)](../README.md) — Architecture, installation, common commands, proxy modes, security hardening, SSH, virtual desktop, and release guide.
- [Clipboard Sync Subproject (`cac-clip/README.md`)](../cac-clip/README.md) — Standalone cross-platform hotkey-triggered image clipboard sync over SSH and `docker exec`.
- [eBPF SOCKS5 Accelerator Subproject (`cac-ebpf/README.md`)](../cac-ebpf/README.md) — Standalone Go + `cilium/ebpf` transparent IPv4 SOCKS5 forwarder (`copy` / `splice(2)` / `sockmap` modes) with target anti-loop guard, RFC 1929 support, and minimal custom seccomp profile.
- [Project Notes (`CLAUDE.md`)](../CLAUDE.md) — Architecture invariants and repository conventions for contributors and coding agents.
- [Antigravity CLI Permission Helper (`scripts/setup-agy-permissions.sh`)](../scripts/setup-agy-permissions.sh) — Safely merges `agy` execution mode (`auto`/`accept-edits`) and routine allow/ask/deny permission rules into `~/.gemini/antigravity-cli/settings.json` with backup and `--dry-run` support.

## Design Docs (`docs/design/`)

- [Performance and Maintainability Plan](design/PERFORMANCE_AND_MAINTAINABILITY.md) — Proposed CLI benchmarks, Docker query reductions, Shell modularization, and gateway monitoring.
- [Isolated Docker-in-Docker Sidecar (`DIND_ISOLATION.md`)](design/DIND_ISOLATION.md) — Architecture, threat model, dual-mode (`privileged` / `rootless`) security boundaries, networking, CLI, and rollout plan for safe Docker usage by in-container agents.
- [SOCKS5 Gateway Forwarding Optimization (`SOCKS5_GATEWAY_PERFORMANCE.md`)](design/SOCKS5_GATEWAY_PERFORMANCE.md) — Dual-track (zero-privilege `sing-box`/QoS tuning + Go `copy`/`splice(2)`/`cilium/ebpf sockmap` prototype) development plan, security gates, and rollout criteria (v2).

## Audit Reports (`docs/audits/`)

- [Container Verification & Design Review — v0.2.31](audits/CODE_REVIEW_v0.2.31.md) — Runtime checks, upgrade and cache bugs, and DinD and gateway design differences.
- [SOCKS5 Gateway Design Audit (`SOCKS5_GATEWAY_DESIGN_REVIEW.md`)](audits/SOCKS5_GATEWAY_DESIGN_REVIEW.md) — Architectural, kernel (`sockmap`), and security review of the v1 SOCKS5 gateway optimization plan (findings incorporated into v2).
- [DinD Design Security Audit (`DIND_DESIGN_REVIEW.md`)](audits/DIND_DESIGN_REVIEW.md) — Codex architectural and security review of the isolated DinD sidecar design (findings incorporated into v2).
- [Security Code Audit — v0.2.5 (`SECURITY_REVIEW.md`)](audits/SECURITY_REVIEW.md) — Security audit covering agent boundaries, gateway/credentials, identity diagnostics, and memory/resource isolation.
- [Code & Clipboard Audit — v0.2.3 (`CODEX_REVIEW.md`)](audits/CODEX_REVIEW.md) — Code audit covering installation/update flows, runtime config, and SSH image clipboard sync.
