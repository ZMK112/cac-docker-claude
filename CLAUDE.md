# Project Notes

This repository is the Docker-only split of the original cac project.

- Keep `cac docker ...` command compatibility.
- Dual-container hard-isolated architecture:
  - `net` gateway container (`Dockerfile.net`) exclusively owns `sing-box`, `/dev/net/tun`, `PROXY_URI`, DNS hijack, and external SSH forwarding.
  - `cac` workstation container (multi-stage `Dockerfile`, Ubuntu 24.04 base with `workstation` and optional C++ `workstation-cpp` targets toggled via `cac docker cpp on|off`, isolated agent seed stages with `~/.cac/cache/seeds/<arch>` local seed-cache reuse, and optional isolated DinD sidecar via `Dockerfile.dind` + `cac docker dind on|off`) attaches ONLY to an `internal: true` LAN network with zero `sing-box`, zero `tun0`, zero `/dev/net/tun`, and zero proxy env vars; runs an in-container virtual desktop (`Xvfb :99` + `Openbox` + user `D-Bus` + `xclip`/`xsel`, no VNC port exposed) with preinstalled Claude Code, OpenAI Codex CLI (`@openai/codex`), Antigravity CLI (`agy`), Playwright + Chromium (`/ms-playwright`), and Japanese CJK fonts; disables passwordless `sudo` (uses password-protected `root` via `Defaults rootpw` + `timestamp_timeout=0`, or locked root with host `cac docker root`), strips extra SUID/SGID binaries, drops `MKNOD`/`NET_RAW`/`SETFCAP`, caps PIDs (`pids_limit`), and blocks unsafe host mounts (`/`, `$HOME`, `~/.ssh`, `~/.cac`, etc.).
- Platform support: macOS (`arm64` → `linux/arm64`, Intel `x86_64` → `linux/amd64`) and Linux (`x86_64` → `linux/amd64`, or `CAC_DOCKER_PLATFORM=linux/arm64` on ARM64 Linux hosts).
- `./cac` is a thin launcher that directly sources `src/*.sh` (no build/concatenation step).
- Stable release assets use `cac-docker-claude-source-<version>.zip`.
- The installer keeps full source under `~/.cac/source` so Docker images can build locally.
- Standalone `cac-clip/` top-level Go subproject provides cross-platform (Windows/Linux/macOS), hotkey-triggered, image-only clipboard sync into the workstation's X11 clipboard (`Xvfb :99` via `xclip`) over `docker exec` (host autostart managed by `src/cmd_docker_clip.sh` strictly under `~/.cac/`) or persistent SSH, with zero new exposed ports and zero background daemons inside the container.
- Standalone `cac-ebpf/` top-level Go + `cilium/ebpf` subproject provides the Line 2 transparent IPv4 SOCKS5 forwarding accelerator with switchable `copy` (C0), `splice(2)` (C1), and UAPI-only `SOCKHASH`/`SK_SKB stream_verdict` (D) modes, mandatory target deny-list/anti-loop guard, RFC 1928/1929 state machine, `0600` secret-file/FD hygiene, and a minimal custom seccomp profile (`cac-ebpf/seccomp-sockmap.json`) without relaxing the default `net` gateway's zero-privilege security baseline.
