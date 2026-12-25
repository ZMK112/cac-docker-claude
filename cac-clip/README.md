# `cac-clip`

Standalone, hotkey-triggered clipboard synchronization over SSH or `docker exec` for remote Linux X11 / `Xvfb` environments (such as `cac-docker-claude`) and remote **macOS desktops**.

## Why?

When using terminal AI agents (`claude`, `codex`, `agy`) over SSH, terminal paste works for text but cannot transfer copied screenshots/images—agents read `image/png` from the container/server's X11 clipboard (`DISPLAY=:99`). You can also push plain text, screenshots, and Finder files one-way from macOS or Windows to a remote Mac's active foreground clipboard over standard SSH without Apple ID / Universal Clipboard or extra ports.

`cac-clip`:
- **Images & adaptive compression**: Normalizes screenshots, copied images (macOS PNG/TIFF, Windows `PNG`/`CF_DIB`, Linux X11/Wayland), and (for Linux targets) single copied image files to `image/png`, automatically compressing PNGs exceeding **`1MB`** (`--compress-threshold 1MB` / `CAC_CLIP_COMPRESS_THRESHOLD`, set `0` to disable).
- **File clipboard sync**:
  - **Linux X11 targets**: Uploads regular files content-addressed to `--remote-dir` (default `/tmp/cac-clip/files/<sha256[:16]>/<name>`, up to `--max-file-bytes 50MB`, 64 files / 256 MiB per batch) and sets remote X11 `CLIPBOARD` to RFC 2483 `text/uri-list`. Single image files convert to `image/png`. Plain text is ignored.
  - **Remote macOS targets (`--target-os macos`)**: Pushes plain UTF-8 text (up to `1MB`, opt-out via `--no-text`), PNG screenshots, and regular files (including single image files preserved as original bytes/extensions for Finder paste) via a fixed length-framed SSH receiver (`~/.cac/bin/cac-clip receive --stdio`) writing to `NSPasteboard.general` in the active unlocked foreground user session. Received files live in `~/Library/Application Support/cac-clip/inbox/<batch-id>/` (`0700`/`0600`) with 24h / 1 GiB opportunistic GC and isolated CoW clone/copy cache reuse.
- **Zero polling, zero idle CPU**: Uses OS-native global hotkey events (`Ctrl+Option+V` on macOS, `Ctrl+Alt+V` on Windows/Linux; customizable).
- **Hardened SSH transport**: Enforces fail-closed TOFU `known_hosts` persistence (`--known-hosts`, `--host-key-mode accept-new|strict`), bounded handshake and channel deadlines with clean cancellation, and `--ssh-cmd` native OpenSSH mode (`ssh -T -- <alias>`) preserving `Include`, `Match`, `ProxyJump`, `IdentityAgent`, and `HostKeyAlias`.
- **Single-file binary**: Runs natively on Windows (`amd64`/`arm64`), Linux (`amd64`/`arm64`), and macOS (`arm64`/`amd64`).

## Standalone release for remote Mac desktops

For the standalone `cac-clip-v0.2.48` release, download the matching binary and its `.sha256` file on each machine. On the receiving Mac, use the following commands in the download directory. Back up any existing helper first. The CAC v0.2.47 wrapper manages its own helper version and may replace this binary, so use the standalone client for Mac targets until you upgrade the wrapper.

```bash
set -e
arch=$(uname -m)
case "$arch" in arm64) arch=arm64 ;; x86_64) arch=amd64 ;; *) exit 1 ;; esac
bin="cac-clip-darwin-$arch"
shasum -a 256 -c "$bin.sha256"
mkdir -p "$HOME/.cac/bin"
install -m 0755 "$bin" "$HOME/.cac/bin/cac-clip"
"$HOME/.cac/bin/cac-clip" receive --probe
```

On a sending Mac, verify the downloaded binary in the same way and run it directly. Use the SSH port of the Mac host, typically 22.

```bash
chmod +x "$bin"
"./$bin" check --ssh dev@mac-mini.local:22 --target-os macos
"./$bin" push --ssh dev@mac-mini.local:22 --target-os macos
```

For hotkey mode, omit `push`. Windows examples are below. To rebuild this standalone version from the tagged sources, run `VERSION=0.2.48 bash cac-clip/scripts/build.sh` from the repository root.

## Quick Start

### 1. Remote macOS / Linux Client (via `cac` CLI — no local Docker required)

```bash
# Remote Linux container / Xvfb over SSH:
cac clip start --ssh cherny@192.0.2.100:2222

# Remote macOS desktop host over SSH (install verified Darwin cac-clip to ~/.cac/bin/cac-clip on the target Mac first):
cac clip check --ssh dev@mac-mini.local:22 --target-os macos
cac clip start --ssh dev@mac-mini.local:22 --target-os macos

# Subsequent commands automatically reuse the saved target (and active daemon socket):
cac clip push
cac clip status
cac clip stop
```

If macOS SSH sessions cannot reach the foreground Aqua pasteboard directly (Path A returns `SESSION_UNAVAILABLE`), install the user-scoped GUI LaunchAgent inside the logged-in desktop session on the target Mac (Path B):

```bash
~/.cac/bin/cac-clip receiver install
~/.cac/bin/cac-clip receiver status
# Rollback:
~/.cac/bin/cac-clip receiver uninstall
```

> Note: System clipboard sync services (such as Universal Clipboard or third-party clipboard managers) on the remote Mac may copy or retain pasted data independently.

### 2. Remote Windows Client (or standalone binary on any OS)

```powershell
# Connect to remote Linux Xvfb over SSH:
cac-clip-windows-amd64.exe --ssh cherny@192.0.2.100:2222

# Connect to remote macOS desktop over SSH:
cac-clip-windows-amd64.exe check --ssh dev@mac-mini.local:22 --target-os macos
cac-clip-windows-amd64.exe --ssh dev@mac-mini.local:22 --target-os macos

# One-shot push (supports --file and --no-text):
cac-clip-windows-amd64.exe push --ssh dev@mac-mini.local:22 --target-os macos
cac-clip-windows-amd64.exe push --ssh cherny@192.0.2.100:2222 --file report.pdf --file data.csv
```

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
