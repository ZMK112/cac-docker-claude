# cac-docker-claude

[![Latest release](https://img.shields.io/github/v/release/ZMK112/cac-docker-claude?sort=semver)](https://github.com/ZMK112/cac-docker-claude/releases/latest)
[![License](https://img.shields.io/github/license/ZMK112/cac-docker-claude)](LICENSE)
[![Docker Compose](https://img.shields.io/badge/Docker%20Compose-required-2496ED)](https://docs.docker.com/compose/)
[![sing-box](https://img.shields.io/badge/network-sing--box%20TUN-00A3FF)](https://sing-box.sagernet.org/)

Hard-isolated dual-container Docker runtime for Claude Code workspaces.

`cac-docker-claude` separates the proxy/routing layer (`net` gateway container) from the Claude Code workstation (`cac` main container) across distinct PID and network namespaces joined only by an `internal: true` Docker LAN. Inside the workstation container, Claude Code sees an ordinary Linux desktop behind a normal LAN router — with zero `sing-box` binaries or processes, zero `tun0` interfaces, zero `/dev/net/tun`, and zero proxy environment variables.

中文：`cac-docker-claude` 采用「代理网关容器 (`net`) + 干净主容器 (`cac`)」双容器硬隔离架构。所有 `sing-box`、TUN 网卡、代理配置、Mihomo 链与 DNS 劫持完全隔离在网关容器内；主容器仅接入 `internal: true` 的隔离内网（物理防直连泄漏），内部表现为一台接在普通路由器后面的真实 Linux 环境，零 `tun0`、零 `sing-box` 进程与文件、零代理环境变量。

## Architecture

```text
[Internet / Proxy Exit]
          ▲
          │ (URI / Mihomo chain via sing-box TUN)
┌─────────┴─────────────────────────────────────────────────────────────┐
│ net (gateway container — Dockerfile.net)                              │
│ - Owns sing-box, tun0, /dev/net/tun, PROXY_URI, kill-switch           │
│ - Serves LAN DNS on 192.168.188.2:53 & DinD DNS on 192.168.189.2:53   │
│ - Publishes host SSH (0.0.0.0:2222) -> main:22                        │
└───────────────┬───────────────────────────────────┬───────────────────┘
                │ internal: true cac_lan            │ internal: true cac_dind_lan
                │ (192.168.188.0/24)                │ (192.168.189.0/24, default on)
                ▼                                   ▼
┌────────────────────────────────────┐  ┌──────────────────────────────────┐
│ cac (workstation — Dockerfile)     │  │ dind (isolated sidecar, default) │
│ - eth0 192.168.188.10 -> gw .188.2 │  │ - 192.168.189.20 -> gw .189.2    │
│ - No tun0 / sing-box / proxy env   │  │ - Dedicated dockerd (no host     │
│ - Virtual desktop (:99, Playwright)│  │   docker.sock, /workspace only)  │
│ - Claude + Codex + agy + Docker CLI├──┘   Unix socket /run/cac-dind      │
└────────────────────────────────────┘  └──────────────────────────────────┘
```

## Platform Support

- **macOS**: Apple Silicon (`arm64`, including Rosetta shells) → `linux/arm64`; Intel (`x86_64`) → `linux/amd64`.
- **Linux**: `x86_64` → `linux/amd64` (Linux defaults to `linux/amd64`).
- Host platform detection runs automatically on `install.sh`, `setup`, `create`, `start`, `check`, and `status`. Both workstation and gateway images are verified against the target architecture and automatically rebuilt or re-pulled if mismatched. Override explicitly with `CAC_DOCKER_PLATFORM=linux/amd64|linux/arm64` when cross-building.

## Requirements

- Supported host: macOS or Linux (`x86_64`).
- Docker with Docker Compose v2 (v2.24.4+ recommended; required for `CAC_ENABLE_SSH=0` and `ipv6.disable=1` Linux hosts).
- `bash`, `curl`, `python3`, `rsync`, `unzip` on the host.
- A Docker host that can run `/dev/net/tun` inside the gateway container.
- A working proxy URI or a Mihomo YAML file.

## Install

Install the latest stable release from GitHub (`ZMK112/cac-docker-claude`):

If the repository is **private** (authenticated with `gh` CLI):

```bash
gh release download -R ZMK112/cac-docker-claude -p install-stable.sh -O - | bash
```

Or on a Linux server with `GH_TOKEN` (no `gh` CLI required):

```bash
GH_TOKEN=<your_token> bash -c 'curl -fsSL -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github.raw" https://api.github.com/repos/ZMK112/cac-docker-claude/contents/scripts/install-stable.sh | bash'
```

If the repository is **public**:

```bash
curl -fsSL https://github.com/ZMK112/cac-docker-claude/releases/latest/download/install-stable.sh | bash
```

For a private Gitea mirror, set the SSH URL locally. Replace the example with your own remote. The CLI also reads the first line of `~/.cac/lan-ssh-repo` when `CAC_LAN_SSH_REPO` is unset. Verify the server host key before installing.

```bash
export CAC_LAN_SSH_REPO=ssh://git@gitea.example.org/team/project.git
git archive --remote="$CAC_LAN_SSH_REPO" main scripts/install-lan.sh | tar -xO | bash
```

Or via verified HTTPS (when internal Gitea serves TLS; supports `--ca-cert`, `--sha256`, and `--verify-pubkey`, and never sends `GITEA_TOKEN` over plaintext HTTP or cross-origin redirects):

```bash
GITEA_TOKEN=<your_token> CAC_HTTPS_CA_BUNDLE=/path/to/lan-ca.pem bash scripts/install-lan.sh --repo https://gitea.example.org/team/project --ref v0.2.47
```

Pin a specific tag/branch or verify release SSH signature on LAN by appending `| bash -s -- --ref v0.2.47 --verify-pubkey /path/to/release_ed25519.pub`.

Or install from a local checkout:

```bash
bash install.sh
```

Install layout:

```text
~/.cac/source/       Full source tree (cac, src/, docker/)
~/.cac/docker     -> ~/.cac/source/docker
~/.cac/bin/cac    -> ~/.cac/source/cac
```

Existing Docker state is preserved across reinstalls and updates:

```text
~/.cac/docker/.env
~/.cac/docker/data/
~/.cac/docker/mounts.json
~/.cac/docker/docker-compose.mounts.yml
```

## Quick Start

```bash
cac docker setup
cac docker create
cac docker start
cac docker enter
cac docker check
```

Update to the latest stable release (GitHub Release) or from internal Gitea (`--lan`), and migrate older installations:

```bash
cac update             # GitHub Releases (latest stable, verified .sha256)
cac update --lan       # Internal Gitea over verified SSH (2222) or HTTPS
cac migrate --dry-run  # Preview legacy layout / .env / container upgrades
cac migrate            # Back up config, migrate legacy .env/secrets/layout, recreate stack & verify
cac migrate --lan      # Update CLI from internal Gitea first, then run full migration
```

## Common Commands

| Command | Description | 中文说明 |
| --- | --- | --- |
| `cac docker setup` | Interactive setup for proxy, SSH, shell, and data path. | 交互式配置代理、SSH、Shell 和数据目录。 |
| `cac docker create` | Build or pull both workstation and gateway images. | 构建或拉取主容器与网关容器镜像。 |
| `CAC_DOCKER_REBUILD=1 cac docker create` | Force local image rebuilds. | 强制重新本地构建镜像。 |
| `cac docker rebuild` | Force rebuild, recreate containers when needed, then offer old-image cleanup. | 强制重建并在完成后询问是否清理旧镜像。 |
| `BUILD_PROXY` in `docker/.env` | Set a proxy reachable from the builder if Claude Code downloads stall. Progress reports show temporary disk usage every 30 seconds. | Claude Code 下载缓慢时，请配置构建环境可访问的代理。安装期间每 30 秒显示临时目录占用。 |
| `cac docker start` | Start gateway + workstation; no-op if already running. | 启动双容器栈；已运行时直接返回状态。 |
| `cac docker stop` | Stop containers without deleting data. | 停止容器，不删除数据。 |
| `cac docker restart [net]` | Restart stack & remount `/workspace`, or pass `net` to restart ONLY the gateway without stopping the workstation. | 重启栈并重挂 `/workspace`；加 `net` 只重启网关容器，主容器不断会话自动重连。 |
| `cac docker net proxy --stdin` | Read one URI or YAML path from stdin. Interactive input is hidden. Use this for credentials to keep them out of shell history and command arguments. | 从标准输入读取一行代理链接或 YAML 路径，交互输入不回显。含密码的链接建议用此方式，避免进入命令历史和进程参数。 |
| `cac docker net <restart\|proxy\|dns\|status\|logs>` | Hot-restart ONLY the network gateway (auto-reloading Mihomo YAML), switch proxy URI/YAML or remote DNS mode (`auto`/`hijack`/`doh`/`<url>`) on the fly, or inspect gateway TUN/DNS/kill-switch/logs without stopping the main container. | 独立管理/热重启网络网关容器（支持 `net restart`、`net proxy <代理\|YAML>`、`net dns <auto\|hijack\|doh\|URL>`、`net status` 与 `net logs`），主容器不断会话。 |
| `cac docker dind <on\|off\|status\|logs\|prune>` | Manage isolated Docker-in-Docker sidecar (enabled by default: `privileged` on macOS VM, `rootless` on native Linux; dedicated `cac_dind_lan` + Unix socket volume, `/workspace`-only mount, zero host `docker.sock`). | 管理隔离 Docker-in-Docker 侧车容器（默认开启：macOS 为 `privileged`，原生 Linux 为 `rootless`；独立 `cac_dind_lan` 内网与专用 Unix socket 卷、仅挂 `/workspace`，不暴露宿主机 `docker.sock`）。 |
| `cac docker cpp <on\|off\|status>` | Toggle the optional pinned C++ development toolchain image (`GCC 13.3.0`, `CMake 4.3.5`, `Ninja 1.11.1`, `Conan 2.32.0`, `clangd`/`clang-format`/`clang-tidy 19.1.1`, `gdb 15.1`, `perf 6.8.x`, `Valgrind 3.22.0`, `hyperfine 1.18.0`, `heaptrack 1.5.0`, `strace 6.8`, `nvim 0.12.7`, etc.; off by default). | 按需开启/关闭可选 C++ 开发工具链镜像（含固定版本 `GCC 13.3.0`、`CMake 4.3.5`、`Ninja 1.11.1`、`Conan 2.32.0`、`clangd`/`clang-format`/`clang-tidy 19.1.1`、`gdb 15.1`、`perf 6.8.x`、`Valgrind 3.22.0`、`hyperfine 1.18.0`、`heaptrack 1.5.0`、`strace 6.8`、`nvim 0.12.7` 等，默认关闭）。 |
| `cac docker enter` | Open a shell inside the clean workstation container. | 进入干净主容器 Shell。 |
| `cac docker root [cmd]` | Open a root shell or run an admin command inside the workstation from the host. | 从宿主机以 root 进入主容器或执行管理命令（如 `apt-get`）。 |
| `cac docker check [--quick] [--verbose]` | Verify gateway TUN, active DNS mode & FakeIP checks, workstation `[ISOL]` cleanliness, `[DESK]` virtual desktop/clipboard, `[SUDO]` password protection, DNS, per-phase `[HTTP]`/`[EXIT]` latency (`dns`/`tcp`/`tls`/`ttfb`), `[YTP]` YouTube Premium region availability, single `claude`, SSH, and traces. | 诊断网关 TUN、DNS 模式与 FakeIP 冲突检测、主容器 `[ISOL]` 无代理痕迹、`[DESK]` 虚拟桌面/剪贴板、`[SUDO]` 密码保护、DNS、分阶段耗时（`dns`/`tcp`/`tls`/`ttfb`）、出口 IP、`[YTP]` YouTube Premium 地区可用性、单路径 `claude` 与 SSH。 |
| `cac docker stats [--watch] [--alerts]` | Show CPU, memory, I/O and PID counts for this stack. | 查看当前项目容器资源，添加 `--watch` 持续监测。 |
| `cac docker disk` | Show Docker host storage totals. | 查看 Docker 主机磁盘占用。 |
| `cac docker clean [--dry-run]` | Preview unused release tags. Keep the newest two per repository and images referenced by containers. | 默认只预览，保留每个仓库最新两个正式版本及容器引用的镜像。 |
| `cac docker clean --cache` | Show Docker host totals and the shared cache policy. | 显示整个 Docker 主机的缓存策略和占用。 |
| `cac docker status` | Show platform, images, gateway/main state, clipboard sync, mounts, SSH, and ports. | 查看平台、镜像、双容器状态、剪贴板同步、挂载、SSH 与端口。 |
| `cac clip` / `cac docker clip` | Manage host or remote-SSH image & file clipboard sync without requiring local Docker (`connect`/`start`/`stop`/`push`/`check`/`status`/`build`). | 管理宿主机或远程 SSH 客户端图片与文件剪贴板同步（无需本机安装 Docker，支持 `connect`/`start`/`stop`/`push`/`check`/`status`/`build`）。 |
| `cac docker logs [main\|net\|dind]` | Follow workstation (default), gateway (`net`), or DinD (`dind`) logs. | 跟随主容器、网关容器（`net`）或 DinD（`dind`）日志。 |
| `cac docker mount` | Manage extra host-directory mounts (`add` / `ls` / `rm`). | 管理额外挂载目录。 |
| `cac docker direct` | Manage domain keywords and direct DNS server (`add` / `ls` / `rm` / `dns`). | 管理直连域名关键词与直连 DNS（含 FakeIP 冲突检测与一键切换 DoH）。 |
| `cac docker port` | Forward a localhost port to the workstation container (`<port>` / `list` / `stop`). | 把本机端口转发到主容器。 |
| `cac update [--lan]` / `cac docker update` | Update from GitHub Release or internal Gitea (`--lan`) with rollback on failure. | 从 GitHub Release 或内网 Gitea（`--lan`）原子更新，失败自动回滚。 |
| `cac migrate [--dry-run] [--update\|--lan]` | Audit and migrate older `v0.1.x` / `v0.2.x` layouts, `.env`, `.secrets`, and containers with automatic config backup while preserving `data/`. | 一键检测并迁移旧版（`v0.1.x` / 旧 `v0.2.x`）安装目录、`.env`、`.secrets` 与容器栈（自动备份配置并保留 `data/` 登录态，支持 `--dry-run` 预览与 `--lan` 联更迁移）。 |
| `cac docker destroy [--purge-dind-data]` | Remove containers, networks, and local images (preserves DinD persistent data volumes by default; pass `--purge-dind-data` to inspect and delete them after separate confirmation). | 删除容器、网络和本地镜像（默认保留 DinD 持久化数据卷；如需一并清除请加 `--purge-dind-data` 并经单独确认）。 |

## Proxy Modes

`cac docker setup` accepts a proxy URI or a Mihomo YAML file path:

```text
socks5h://127.0.0.1:7890
http://127.0.0.1:7890
host:port:user:password
socks://...
ss://...
vmess://...
vless://...
trojan://...
hysteria2://...   (or hy2://...)
/path/to/config.yaml
```

Loopback addresses (`127.0.0.1` / `localhost`) are rewritten to `host.docker.internal` automatically (mapped via `extra_hosts: host-gateway` inside the `net` gateway). On Linux hosts, ensure the host proxy listens on `0.0.0.0` (or the Docker bridge interface) so `host.docker.internal` can reach it.

### Low-Latency Local/LAN Proxy DNS (`CAC_PROXY_DNS_MODE`)

When `PROXY_URI` points to a local/LAN smart proxy (`host.docker.internal` or RFC1918 `socks5`/`http` with `port 53 -> hijack-dns`), the gateway defaults to `CAC_PROXY_DNS_MODE=auto`: at startup it probes `tcp://1.1.1.1:53` **strictly through the upstream proxy** (`detour: "proxy"`, zero direct WAN leak), rejects FakeIP (`198.18.0.0/15`) or slow/non-hijacked responses, and automatically switches to `tcp://1.1.1.1:53` via proxy when local DNS hijack + cache is confirmed (falling back seamlessly to `https://1.1.1.1/dns-query` for bare/remote proxies). Container `/etc/resolv.conf` uses `options ndots:0 timeout:2 attempts:2` to avoid 5-second stalls during upstream node reloads.

```bash
cac docker net dns status        # inspect active gateway DNS mode & probe/fallback status
cac docker net dns auto          # auto-detect local/LAN port-53 hijack (default)
cac docker net dns hijack        # force port-53 hijack via proxy (still falls back on FakeIP/error)
cac docker net dns doh           # force remote DoH (https://1.1.1.1/dns-query) via proxy
```

### Direct Domains (EAA / Internal) & FakeIP Guard

Manage domains that bypass the proxy and resolve via direct DNS (`127.0.0.11` on the gateway by default). If the host runs a transparent FakeIP proxy (e.g. Clash Verge / Mihomo TUN returning `198.18.0.0/15`), `cac docker direct add`, gateway startup, and `cac docker check` detect the conflict and recommend switching direct DNS to an IP-literal DoH server (strictly scoped to direct keywords; non-direct domains still resolve 100% via proxy):

```bash
cac docker direct add akamai-access.com timeresearch rockbund
cac docker direct dns https://223.5.5.5/dns-query
cac docker direct ls
cac docker direct rm timeresearch
```

Proxy and direct-domain config changes only recreate the `net` gateway container (`cac docker restart net`). During the brief gateway restart, the workstation stays on the `internal: true` LAN (fail-closed, zero direct leak) while keeping `claude` and `tmux` sessions alive, then reconnects automatically via gratuitous ARP once the new gateway is up.

By default, standard private LAN (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) and Tailscale (`100.64.0.0/10`) CIDRs route directly via `CAC_ALLOW_LAN_CIDRS` across both URI and Mihomo YAML modes, while cloud metadata / link-local (`169.254.0.0/16` and Alibaba Cloud IMDS `100.100.100.200/32`) remain rejected. Override `CAC_ALLOW_LAN_CIDRS` in `~/.cac/docker/.env` (or set it to `""` to block all private LANs).

IPv6 is disabled on `all`/`default`/`lo` in both containers, on both Compose networks, and blocked via `nftables` on the gateway; QUIC (UDP/443) and STUN/WebRTC probing ports are rejected, and a gateway forward-chain kill-switch prevents any direct `LAN -> WAN` bypass.

## Security Hardening

- **Password-protected `root` / `sudo` & isolated root shell environment**: Passwordless `sudo` (`NOPASSWD:ALL`) is disabled so in-container agents cannot escalate privileges. Interactive `sudo` / `sudo -i` prompts for the container `root` password (`Defaults rootpw`, `Defaults timestamp_timeout=0`, never cached and never exposed in container env). Root login shells load only root-owned `/etc/cac/root.env` (never user dotfiles or `~/.cac-env`), user home initialization executes with dropped runtime-user privileges, and Compose healthchecks run non-login `--noprofile --norc` checks.
- **Private X11 `XAUTHORITY`**: `Xvfb` enforces cookie authentication (`-auth /run/user/<uid>/Xauthority`, `-nolisten tcp`, no `-ac`) so other local UIDs cannot snoop or overwrite the X11 clipboard.
- **Minimal SUID/SGID surface**: Unnecessary SUID/SGID bits (`su`, `mount`, `umount`, `passwd`, etc.) are stripped at build time; only `bwrap`, `chrome-sandbox`, and `sudo` retain SUID root (plus SGID `shadow` on `/usr/sbin/unix_chkpwd` for PAM password verification).
- **Memory limits**: The workstation defaults to 16 GiB (`CAC_MEM_LIMIT=16g`), the gateway to 512 MiB (`CAC_NET_MEM_LIMIT=512m`), and optional DinD to 4 GiB (`CAC_DIND_MEM_LIMIT=4g`). These are ceilings, not reservations. To override them, edit `~/.cac/docker/.env` and run `cac docker restart` from your workspace.
- **Capability & PID limits**: Workstation drops `MKNOD`, `NET_RAW`, and `SETFCAP`, and sets `pids_limit: 2048` (`CAC_PIDS_LIMIT`). It sets `security_opt: systempaths=unconfined` so Linux kernel `fs_fully_visible()` allows non-root unprivileged `user+pid+mount-proc` sandboxes (such as `agy` auto mode), while the runtime user remains non-root (`CapEff=0`) with root-only kernel `/proc/sys*` and `/proc/sysrq-trigger` protections intact. On native Ubuntu 24.04+ Linux hosts with `kernel.apparmor_restrict_unprivileged_userns=1` (which blocks both `rootless` DinD and in-container `agy` auto mode), persist the override on the host (`echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-cac-userns.conf && sudo sysctl -p /etc/sysctl.d/99-cac-userns.conf`) — `install.sh`, `cac docker start/restart`, `cac docker dind on`, and `cac migrate` detect this automatically.
- **Host mount guardrails**: `cac docker start`, `restart`, and `mount add` refuse to mount `/` or `$HOME` (or sensitive paths like `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.cac`, `/etc`) into the container unless explicitly overridden with `CAC_ALLOW_UNSAFE_WORKSPACE=1` / `CAC_ALLOW_UNSAFE_MOUNT=1`.

## SSH Access

External SSH binds on the `net` gateway (`0.0.0.0:2222` by default) and forwards over the isolated LAN to the workstation container's `sshd`:

```bash
ssh -p 2222 cherny@HOST_IP
```

Restrict SSH to the local machine by setting `CAC_HOST_SSH_BIND=127.0.0.1` in `~/.cac/docker/.env`.

## Virtual Desktop & Browser Runtime

The workstation container runs an internal virtual X11 desktop (`Xvfb` on `DISPLAY=:99`, `1920x1080x24`, `-nolisten tcp`) with `Openbox`, a persistent user `D-Bus` session (`XDG_RUNTIME_DIR=/run/user/<uid>`), `xclip`/`xsel`/`xdotool`, Japanese/CJK & Emoji fonts (`fonts-noto-cjk`, `fonts-noto-color-emoji`), and preinstalled **Playwright + Chromium** (`PLAYWRIGHT_BROWSERS_PATH=/ms-playwright`, `NODE_PATH=/usr/local/lib/node_modules`, `shm_size: 2g`) so headed or headless browsers work immediately without being shadowed by `/home` mounts. No VNC/noVNC port is exposed. Set `CAC_ENABLE_DESKTOP=0` in `~/.cac/docker/.env` if you want to disable the virtual desktop.

### Image & File Clipboard Sync (`cac-clip`)

Because terminal SSH paste transfers text only (while agents and desktop apps inside the container read screenshots/images and copied files from the container's X11 clipboard), the standalone [`cac-clip/`](cac-clip/README.md) subproject provides zero-polling, hotkey-triggered **image & file** clipboard sync (`0%` idle CPU, zero extra exposed ports, zero background daemons added inside the container):

- **Host machine (automatic)**: On desktop macOS/Linux hosts, `cac docker start` automatically launches `~/.cac/bin/cac-clip` (default hotkey: **`Ctrl+Option+V`** on macOS, **`Ctrl+Alt+V`** on Linux) using `docker exec`, and `cac docker stop` stops it automatically. Customize via `CAC_CLIP_HOTKEY` or disable via `CAC_CLIP_AUTOSTART=0`. Manage manually with `cac clip <status|start|stop|push|build|logs>`.
- **Remote macOS / Linux clients (`cac` CLI — no local Docker required)**: Install `cac` with the standard one-line installer (skipping `cac docker ...`), then manage remote clipboard sync purely via `cac clip` (`cac` automatically manages/verifies `~/.cac/bin/cac-clip` and remembers the SSH target in `~/.cac/clip.env`):
  ```bash
  # Remember remote SSH target & start background hotkey sync (prompts once for SSH password if needed)
  cac clip start --ssh cherny@HOST_IP:2222

  # Later commands need no --ssh flag:
  cac clip push      # push current clipboard image or file(s) once via command
  cac clip status    # inspect daemon, target, remote dir, and hotkey
  cac clip stop      # stop background hotkey sync
  ```
- **Remote Windows clients (standalone single-file `.exe`)**: Download `cac-clip-windows-amd64.exe` (or `arm64`) from Releases and run:
  ```powershell
  .\cac-clip-windows-amd64.exe --ssh cherny@HOST_IP:2222
  ```
  Copy/screenshot an image or copy file(s) locally, press **`Ctrl+Option+V`** (macOS) or **`Ctrl+Alt+V`** (Windows/Linux; customizable via `--hotkey`, or run `cac clip push`), then paste inside the container. Single image files sync as `image/png` (auto-compressed above **`1MB`**, configurable via `--compress-threshold` / `CAC_CLIP_COMPRESS_THRESHOLD`); non-image or multiple regular files upload content-addressed to `/tmp/cac-clip/files/` (`--remote-dir` / `CAC_CLIP_REMOTE_DIR`, skipping directories) and set remote X11 `text/uri-list` without modifying the local clipboard. Already-synced images and files are deduplicated via SHA-256 verification and never re-uploaded unless `--force` is passed; plain-text clipboards are ignored cleanly.

## zsh and tmux

Default `~/.tmux.conf` is initialized automatically with `tmux-256color`, OSC52 clipboard (`set-clipboard on`), mouse support, `C-a` prefix, `%`/`"` and `|`/`-` splits, `h`/`u` pane hide/restore, vim-style resize, vi copy mode, top pane borders (`pane_id | pane_current_command`), and a compact status bar. Selecting `zsh` in `cac docker setup` also enables Oh My Zsh (`agnoster`), `zsh-autosuggestions`, `zsh-syntax-highlighting`, tmux/Claude shortcuts (`tl`, `tll`, `tn`, `tk`, `ta`, `tt`, `tkw`, `cc`), `CLAUDE_CODE_SHELL=/usr/bin/bash`, `AGY_CLI_AUTO_COMPACT_OVERRIDE=500K`, CMake/ccache defaults, and preserves user edits across restarts.

To configure Antigravity CLI (`agy`) execution mode and routine permission rules safely (with backup and JSON merge into `~/.gemini/antigravity-cli/settings.json`), run `bash scripts/setup-agy-permissions.sh --dry-run` (or omit `--dry-run` to apply; see `--help` for options).

## Documentation

- [Documentation Index](docs/README.md)
- [Isolated DinD Sidecar Design](docs/design/DIND_ISOLATION.md)
- [SOCKS5 Gateway Performance Plan](docs/design/SOCKS5_GATEWAY_PERFORMANCE.md)
- [`cac-clip` Image & File Clipboard Sync](cac-clip/README.md)
- Audit Reports: [v0.2.31 Code & Runtime Audit](docs/audits/CODE_REVIEW_v0.2.31.md) · [SOCKS5 Gateway Design Audit](docs/audits/SOCKS5_GATEWAY_DESIGN_REVIEW.md) · [v0.2.22 Code Audit](docs/audits/CODE_REVIEW_v0.2.22.md) · [DinD Design Audit](docs/audits/DIND_DESIGN_REVIEW.md) · [v0.2.5 Security Audit](docs/audits/SECURITY_REVIEW.md) · [v0.2.3 Code Audit](docs/audits/CODEX_REVIEW.md)

## Maintenance and performance

`cac docker stats --alerts` exits 2 when a required service (workstation, gateway, or enabled DinD) is missing or a container is stopped, unhealthy, has at least three recorded restarts, or reaches 95% CPU, 85% memory or 512 PIDs. Add `--watch` for repeated checks at ten-second intervals. CPU is measured per core. Use `lazydocker` for interactive host management. For a browser log viewer, use an existing authenticated Dozzle instance. CAC does not start a log service or grant it Docker socket access.

`cac docker status` reports local Claude configuration and credential file presence for the runtime user. Run `cac docker check` with the updated workstation image to see the CLI's login status under `AUTH`. This informational check is skipped by `--quick` and does not require a login to pass.

`cac docker start` checks readiness even for running containers. Compose probes default to 10 seconds for the workstation and gateway and 15 seconds for DinD. Set `CAC_MAIN_HEALTH_INTERVAL`, `CAC_NET_HEALTH_INTERVAL` and `CAC_DIND_HEALTH_INTERVAL` independently in `docker/.env`. The gateway supervisor still checks firewall rules every two seconds. Under Compose, `/run/cac-net/status.json` points to a tmpfs snapshot. Its `updated_at` records initialization. Use the health check for liveness.

Startup checks count new restarts of the same container during the wait. After three new restarts they stop early and report the failure. Restart, rebuild and migration can recover the previous healthy image IDs and workspace if the snapshot is complete, DinD mode is compatible and those images are still available. Recovery uses current settings, preserves data and returns failure to the caller. Keep configuration backups for incompatible changes.

`cac docker clean` previews unused CAC release tags. Add `--apply` to remove eligible tags. The separate **`cac docker clean --cache --apply` affects all projects on the Docker host** and prunes builder cache unused for at least 14 days. The preview shows host totals, so actual reclaimed bytes may differ. Neither mode removes containers or volumes.

Playwright downloads run in an independent Ubuntu stage with a locked BuildKit cache per architecture and Playwright version. A cold build still downloads Chromium. Keep BuildKit caches for routine builds. Local CAC builds also export Chromium under `~/.cac/cache/seeds/<arch>-playwright/<version>`. This directory is trusted like the existing agent cache. Use `--no-seed-cache` to bypass host seeds. A first build or a new browser version can download Chromium again.

On macOS, install developer tools with `brew install shellcheck hadolint hyperfine dive trivy syft gitleaks bats-core lazydocker`. Run these commands in the checkout.

```bash
bash scripts/lint.sh
bats tests/maintenance.bats
image=$(docker inspect --format '{{.Config.Image}}' boris-main)
python3 scripts/benchmark.py --image "$image" --output dist/baseline.json
# After changes, update the image reference to match the new build.
image=$(docker inspect --format '{{.Config.Image}}' boris-main)
python3 scripts/benchmark.py --image "$image" --baseline dist/baseline.json
dive "$image" --json dist/layers.json
bash scripts/audit-image.sh "$image" # local CycloneDX SBOM and Trivy findings in dist/
```

ShellCheck and Hadolint run on the host. Hadolint errors block release preparation and warnings remain visible. Compare benchmarks on the same idle host. The script samples CLI startup 12 times after two warmups and flags median increases exceeding both 25% and 5 ms, or image size growth over 5%. Omit `--image` for a CLI-only baseline.

## Release

Use a clean checkout with Git, Go, Python 3, Docker, ShellCheck, Hadolint, Bats, Gitleaks, ZIP utilities and `shasum`. Set `CAC_TEST_IMAGE` to a local CAC workstation image if the current C++ release image is unavailable. The test container runs on an internal network without the host Docker socket.

```bash
tag=$(awk -F'"' '/^CAC_VERSION=/{split($2,v,/[.]/); printf "v%d.%d.%d",v[1],v[2],v[3]+1}' src/utils.sh)
bash scripts/release.sh "$tag"           # preview the next patch release
bash scripts/release.sh "$tag" --prepare # test and build locally in dist/
```

Use a GitHub noreply address for the release author and committer. The release script checks local identifiers in staged sources and assets before publication and rechecks the assets on resume. Store additional private strings such as exit IPs in `~/.cac/release-private-values`, one per line (at least five characters). Keep this file private and outside the checkout.

Review `docs/release-notes.md` and all local commits before running `--publish`. Each configured origin push URL receives main and the tag atomically. Both refs are verified on every destination before publishing to GitHub. Check `git remote get-url --push --all origin` for the expected GitHub and Gitea destinations. A partial push can leave servers out of sync until you resume. It rebuilds the assets, verifies SHA-256 digests on a draft and then marks it latest. After a failed push or interrupted upload, keep the release commit, local tag, `dist/<tag>/` and adjacent manifest intact. Run `bash scripts/release.sh "$tag" --resume` to retry and upload missing files. A digest mismatch requires manual inspection. Add `--deploy` to install locally, rebuild the stack and run diagnostics. Deployment disconnects existing sessions. GitHub Actions remain manual.

Build a source release asset:

```bash
PKG_VERSION=v0.2.47 bash scripts/package-source.sh
```

Upload `dist/cac-docker-claude-source-v0.2.47.zip`, `dist/cac-docker-claude-source-v0.2.47.sha256`, and `scripts/install-stable.sh` to the GitHub release.
