# `cac-ebpf`

Standalone Go + `cilium/ebpf` transparent SOCKS5 forwarding accelerator subproject for `cac-docker-claude` (Line 2 of [SOCKS5_GATEWAY_PERFORMANCE.md](../docs/design/SOCKS5_GATEWAY_PERFORMANCE.md)).

> **Scope & Isolation**: Like `cac-clip/`, `cac-ebpf/` is an independent top-level Go module. It does **not** alter the default `net` gateway container's zero-privilege security baseline (`NET_ADMIN` + `NET_RAW` + default seccomp, no `privileged: true`, no `seccomp:unconfined`). `sockmap` mode is strictly opt-in and ships with a minimal custom seccomp profile ([seccomp-sockmap.json](seccomp-sockmap.json)).

## Forwarding Modes

All three engines share the exact same TPROXY/REDIRECT listener, target deny-list / anti-loop guard, and RFC 1928 / RFC 1929 SOCKS5 client state machine so benchmark comparisons isolate pure data-plane differences:

| Mode | Flag | Mechanism | Privileges Required |
|---|---|---|---|
| **C0** | `--mode copy` | Explicit user-space buffered `Read`/`Write` (splice disabled) | `CAP_NET_ADMIN` (for TPROXY) |
| **C1** | `--mode splice` | Zero-privilege Linux `splice(2)` with Go runtime pooled pipes | `CAP_NET_ADMIN` (for TPROXY) |
| **D** | `--mode sockmap` | `cilium/ebpf` `BPF_MAP_TYPE_SOCKHASH` + `SK_SKB stream_verdict` | `CAP_NET_ADMIN` + `CAP_BPF` + [seccomp-sockmap.json](seccomp-sockmap.json) |

**Protocol boundary**: Only plaintext IPv4 TCP over upstream SOCKS5 (`ip:port[:user:pass]`, `socks5[h]://`, `socks://`) is accelerated. Encrypted proxy protocols (`ss`, `vmess`, `vless`, `trojan`, `hysteria2`, Mihomo chains) remain handled by `sing-box`.

## Security & Correctness Guarantees

- **Credential hygiene**: Never accepts proxy secrets on CLI flags or plain env vars; reads `PROXY_URI` strictly from a `0600` file (`--secrets-file /run/cac-secrets/net.env`) or inherited FD (`--secrets-fd`), scrubs RFC 1929 auth buffers, and redacts logs.
- **Target deny-list & anti-loop guard**: Unconditionally refuses gateway own NIC IPs, `127.0.0.0/8`, `0.0.0.0/8`, multicast/broadcast, `169.254.0.0/16` (cloud metadata / link-local), disallowed RFC1918/CGNAT ranges, and the upstream SOCKS5 server's own `IP:Port`.
- **Preflight routing conflict check**: Detects collisions with `table inet sing-box`, SSH bypass marks (`0x1022` / table `100`), and `sing-box` marks (`0x2023` / `0x2024` / table `2022`).
- **eBPF `sockmap` hardening (§2.4)**:
  - Stable Linux UAPI only (`struct __sk_buff` + `BPF_MAP_TYPE_SOCKHASH`, no BTF/`vmlinux.h`/CO-RE dependency, Linux ≥ 5.13).
  - Keys sockets by kernel-unique 64-bit `SO_COOKIE` (immune to FD reuse aliasing and 4-tuple NAT ambiguity).
  - Drains coalesced SOCKS5 reply bytes and bounded pre-arrived client bytes (`ClientHello`) before attach; runs post-attach `FIONREAD` TOCTOU verification with deterministic fallback to C1 `splice(2)`.
  - Half-close (`EPOLLRDHUP`) waits for `sk_psock` quiescence (`FIONREAD == 0` + BPF `last_redirect_ns`) before detaching and calling `CloseWrite()`, draining any residual tail bytes first.
  - Never returns `SK_DROP` on redirect error; deletes peer entry and returns `SK_PASS` in stream order so userspace cleanly falls back or closes without corrupting TCP streams.
  - Uses `SyscallConn().Control()` exclusively (never `TCPConn.File()`).

## Build & Test

```bash
cd cac-ebpf

# Run unit & fault-injection tests (copy + splice; sockmap runs automatically if CAP_BPF is present)
go test -v -race ./...

# Cross-compile linux/amd64 and linux/arm64 static binaries (no clang required; BPF ELF is precompiled)
bash scripts/build.sh

# Regenerate embedded BPF ELF bytecode from bpf/sockmap_redirect.c (requires clang + llvm)
bash scripts/gen-bpf.sh
```

## Probe Kernel Support

```bash
./dist/cac-ebpf-linux-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') --check-kernel
```

Outputs are written to `cac-ebpf/dist/` with `.sha256` checksums.
