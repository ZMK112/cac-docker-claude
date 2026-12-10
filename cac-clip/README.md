# `cac-clip`

Standalone, hotkey-triggered **image-only** clipboard synchronization over SSH or `docker exec` for remote Linux X11 / `Xvfb` environments (such as `cac-docker-claude`).

## Why?

When using terminal AI agents (`claude`, `codex`, `agy`) over SSH, terminal paste works for text but cannot transfer copied screenshots/images—agents read `image/png` from the container/server's X11 clipboard (`DISPLAY=:99`).

`cac-clip`:
- **Image-only & adaptive compression**: Normalizes screenshots / copied images (macOS PNG/TIFF, Windows `PNG`/`CF_DIB`, Linux X11/Wayland) to `image/png`, and automatically compresses PNGs exceeding **`1MB`** (`--compress-threshold 1MB` / `CAC_CLIP_COMPRESS_THRESHOLD`, set `0` to disable) before transfer. Non-image clipboards (text/files) are ignored cleanly.
- **Zero polling, zero idle CPU**: Uses OS-native global hotkey events (`Ctrl+Option+V` on macOS, `Ctrl+Alt+V` on Windows/Linux; customizable).
- **No remote daemon needed**: Enforces payload size, PNG dimension/trailer/SHA-256 integrity, and X11 `XAUTHORITY` on the remote target, writes directly via standard `xclip`, and verifies X11 selection readback before returning a unique `OK <display> <bytes> <sha256>` receipt—zero background daemon processes added to the container/server, zero extra exposed ports.
- **Hardened SSH transport**: Enforces fail-closed TOFU `known_hosts` persistence (`--known-hosts`, `--host-key-mode accept-new|strict`), bounded handshake and channel deadlines with clean cancellation, and `--ssh-cmd` native OpenSSH mode (`ssh -T -- <alias>`) preserving `Include`, `Match`, `ProxyJump`, `IdentityAgent`, and `HostKeyAlias`.
- **Single-file binary**: Runs natively on Windows (`amd64`/`arm64`), Linux (`amd64`/`arm64`), and macOS (`arm64`/`amd64`).

## Quick Start

### 1. Remote macOS / Linux Client (via `cac` CLI — no local Docker required)

On macOS and Linux clients, you can install `cac` directly (without installing Docker or running `cac docker`) and manage remote clipboard sync via `cac clip`:

```bash
# Save remote target & start background hotkey daemon (prompts once for SSH password if needed)
cac clip start --ssh cherny@192.168.31.100:2222

# Or run background persistent SSH session without grabbing a global hotkey
cac clip start --ssh cherny@192.168.31.100:2222 --no-hotkey

# Subsequent commands automatically reuse the saved target (and active daemon socket):
cac clip push
cac clip status
cac clip stop
```

### 2. Remote Windows Client (or standalone binary on any OS)

```powershell
# Connect via SSH (reads ~/.ssh/config aliases, ssh-agent, keys, or prompts once for password)
cac-clip-windows-amd64.exe --ssh cherny@192.168.31.100:2222

# Custom hotkey
cac-clip-windows-amd64.exe --ssh cherny@192.168.31.100:2222 --hotkey ctrl+alt+shift+v

# Check connectivity and remote xclip/X11 display
cac-clip-windows-amd64.exe check --ssh cherny@192.168.31.100:2222

# One-shot image push
cac-clip-windows-amd64.exe push --ssh cherny@192.168.31.100:2222
```

Workflow:
1. Screenshot or copy an image locally.
2. Press **`Ctrl+Option+V`** (macOS) or **`Ctrl+Alt+V`** (Windows / Linux).
3. Press **`Ctrl+V`** in your SSH terminal agent (`claude` / `codex` / `agy`) to paste the image.

### Local Docker Host Mode

```bash
cac-clip --docker boris-main --docker-user cherny
```

## Build From Source

```bash
cd cac-clip
go test -v ./...
bash scripts/build.sh --host-only   # current platform
bash scripts/build.sh               # Linux + Windows (+ macOS on Darwin)
```

Outputs are written to `cac-clip/dist/` with `.sha256` checksums.
