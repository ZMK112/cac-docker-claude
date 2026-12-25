"""Low-latency upstream proxy DNS hijack probing and FakeIP (198.18.0.0/15) detection.

Pure Python standard-library implementation (zero third-party dependencies):
- Strictly probes TCP port 53 *through* the configured local/LAN SOCKS5 or HTTP proxy
  (never bypasses the proxy or dials WAN directly).
- Rejects FakeIP (198.18.0.0/15) and non-public/private/reserved answers so `boris-net`
  never switches to a port-53 responder whose answers would be dropped by `ip_is_private: reject`.
- Detects host transparent-proxy FakeIP (198.18.0.0/15) on `CAC_DIRECT_DNS_SERVER`.
"""

from __future__ import annotations

import argparse
import base64
import ipaddress
import json
import os
import secrets
import socket
import struct
import sys
import time
from typing import Any
from urllib.parse import urlsplit

from .protocols import ProxyConfig, parse as parse_proxy_uri
from .singbox import (
    LINK_LOCAL_V4_NET,
    TAILSCALE_CGNAT_NET as CGNAT_V4_NET,
    is_local_or_lan_proxy_host,
    is_local_smart_proxy_candidate,
)

DEFAULT_REMOTE_DNS_SERVER = "https://1.1.1.1/dns-query"
DEFAULT_HIJACK_DNS_SERVER = "tcp://1.1.1.1:53"
DEFAULT_PROXY_DNS_PROBE_DOMAIN = "one.one.one.one"
DEFAULT_FAKEIP_PROBE_DOMAIN = "example.com"
DEFAULT_AUTO_HIJACK_MAX_RTT_MS = 30.0
DEFAULT_PROBE_TIMEOUT_S = 1.5
VALID_PROXY_DNS_MODES: tuple[str, ...] = ("auto", "hijack", "doh")

FAKEIP_V4_NET = ipaddress.ip_network("198.18.0.0/15")


def is_fakeip_v4(addr: str) -> bool:
    """Return True if *addr* is an IPv4 address in RFC 2544 / Clash FakeIP 198.18.0.0/15."""
    try:
        ip = ipaddress.ip_address((addr or "").strip())
    except ValueError:
        return False
    return isinstance(ip, ipaddress.IPv4Address) and ip in FAKEIP_V4_NET


def is_valid_public_ipv4(addr: str) -> bool:
    """Return True if *addr* is a globally routable public IPv4 (never FakeIP/private/CGNAT/link-local)."""
    try:
        ip = ipaddress.ip_address((addr or "").strip())
    except ValueError:
        return False
    if not isinstance(ip, ipaddress.IPv4Address):
        return False
    if ip in FAKEIP_V4_NET or ip in CGNAT_V4_NET or ip in LINK_LOCAL_V4_NET:
        return False
    return bool(
        ip.is_global
        and not ip.is_private
        and not ip.is_loopback
        and not ip.is_link_local
        and not ip.is_multicast
        and not ip.is_reserved
        and not ip.is_unspecified
    )


def sanitize_dns_display(server: str) -> str:
    """Return a credential-free display string for a DNS server spec."""
    raw = (server or "").strip()
    if not raw:
        return ""
    if "://" not in raw:
        return raw
    parsed = urlsplit(raw)
    host = parsed.hostname or ""
    if ":" in host and not host.startswith("["):
        host = f"[{host}]"
    port_part = f":{parsed.port}" if parsed.port is not None else ""
    path_part = parsed.path if parsed.scheme.lower() in {"https", "h3"} and parsed.path else ""
    return f"{parsed.scheme.lower()}://{host}{port_part}{path_part}"


# ---------------------------------------------------------------------------
# Minimal RFC 1035 DNS wire codec (A record query/response)
# ---------------------------------------------------------------------------

def build_dns_a_query(domain: str, txid: int | None = None) -> tuple[int, bytes]:
    clean = (domain or "").strip().rstrip(".")
    if not clean:
        raise ValueError("DNS query domain cannot be empty")
    qid = secrets.randbits(16) if txid is None else (int(txid) & 0xFFFF)
    header = struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 0)
    qname_parts: list[bytes] = []
    for label in clean.split("."):
        encoded = label.encode("ascii")
        if not (1 <= len(encoded) <= 63):
            raise ValueError(f"Invalid DNS label length in {domain!r}")
        qname_parts.append(bytes([len(encoded)]) + encoded)
    qname = b"".join(qname_parts) + b"\x00"
    question = qname + struct.pack("!HH", 1, 1)  # QTYPE=A, QCLASS=IN
    return qid, header + question


def _skip_dns_name(packet: bytes, offset: int) -> int:
    length = len(packet)
    seen = 0
    while offset < length:
        if seen > 128:
            raise ValueError("DNS name compression loop or excessive labels")
        seen += 1
        b = packet[offset]
        if b == 0:
            return offset + 1
        if (b & 0xC0) == 0xC0:
            if offset + 1 >= length:
                raise ValueError("Truncated DNS compression pointer")
            return offset + 2
        if (b & 0xC0) != 0:
            raise ValueError(f"Unsupported DNS label byte: 0x{b:02x}")
        offset += 1 + b
        if offset > length:
            raise ValueError("Truncated DNS label")
    raise ValueError("Unterminated DNS name")


def parse_dns_a_response(packet: bytes, expected_txid: int) -> tuple[int, list[str]]:
    if len(packet) < 12:
        raise ValueError("Truncated DNS response header")
    txid, flags, qdcount, ancount, _nscount, _arcount = struct.unpack("!HHHHHH", packet[:12])
    if txid != (expected_txid & 0xFFFF):
        raise ValueError(f"DNS TXID mismatch: got 0x{txid:04x}, expected 0x{expected_txid:04x}")
    if (flags & 0x8000) == 0:
        raise ValueError("DNS packet is not a response (QR=0)")
    rcode = flags & 0x000F
    offset = 12
    for _ in range(qdcount):
        offset = _skip_dns_name(packet, offset)
        if offset + 4 > len(packet):
            raise ValueError("Truncated DNS question section")
        offset += 4

    ips: list[str] = []
    for _ in range(ancount):
        offset = _skip_dns_name(packet, offset)
        if offset + 10 > len(packet):
            raise ValueError("Truncated DNS answer RR header")
        rtype, rclass, _ttl, rdlength = struct.unpack("!HHIH", packet[offset : offset + 10])
        offset += 10
        if offset + rdlength > len(packet):
            raise ValueError("Truncated DNS answer RDATA")
        rdata = packet[offset : offset + rdlength]
        offset += rdlength
        if rtype == 1 and rclass == 1 and rdlength == 4:
            ip_str = socket.inet_ntoa(rdata)
            if ip_str not in ips:
                ips.append(ip_str)
    return rcode, ips


# ---------------------------------------------------------------------------
# Strict-via-proxy TCP-53 tunnel helpers (SOCKS5 RFC 1928/1929 + HTTP CONNECT)
# ---------------------------------------------------------------------------

def _remaining(deadline: float) -> float:
    rem = deadline - time.monotonic()
    if rem <= 0:
        raise TimeoutError("DNS probe timed out")
    return rem


def _recv_exact(sock: socket.socket, n: int, deadline: float, prefix: bytes = b"") -> tuple[bytes, bytes]:
    buf = bytearray(prefix)
    while len(buf) < n:
        sock.settimeout(_remaining(deadline))
        chunk = sock.recv(max(4096, n - len(buf)))
        if not chunk:
            raise EOFError("Connection closed before receiving full payload")
        buf.extend(chunk)
    return bytes(buf[:n]), bytes(buf[n:])


def _dial_via_socks5(
    proxy: ProxyConfig,
    target_ip: str,
    target_port: int,
    deadline: float,
) -> tuple[socket.socket, bytes]:
    sock = socket.create_connection((proxy.server, proxy.port), timeout=_remaining(deadline))
    try:
        sock.settimeout(_remaining(deadline))
        has_auth = bool(proxy.username or proxy.password)
        methods = b"\x00\x02" if has_auth else b"\x00"
        sock.sendall(bytes([0x05, len(methods)]) + methods)
        hdr, extra = _recv_exact(sock, 2, deadline)
        if hdr[0] != 0x05:
            raise ValueError(f"Unexpected SOCKS version: {hdr[0]}")
        method = hdr[1]
        if method == 0x02:
            if not has_auth:
                raise ValueError("SOCKS5 proxy requested authentication")
            u_bytes = proxy.username.encode("utf-8")
            p_bytes = proxy.password.encode("utf-8")
            if len(u_bytes) > 255 or len(p_bytes) > 255:
                raise ValueError("SOCKS5 credentials exceed 255-byte RFC 1929 limit")
            sock.sendall(b"\x01" + bytes([len(u_bytes)]) + u_bytes + bytes([len(p_bytes)]) + p_bytes)
            auth_rep, extra = _recv_exact(sock, 2, deadline, extra)
            if auth_rep[1] != 0x00:
                raise PermissionError("SOCKS5 authentication rejected")
        elif method != 0x00:
            raise ValueError(f"SOCKS5 proxy rejected auth methods (0x{method:02x})")

        ip_obj = ipaddress.ip_address(target_ip)
        if isinstance(ip_obj, ipaddress.IPv4Address):
            req = b"\x05\x01\x00\x01" + ip_obj.packed + struct.pack("!H", target_port)
        else:
            req = b"\x05\x01\x00\x04" + ip_obj.packed + struct.pack("!H", target_port)
        sock.sendall(req)

        rep_head, extra = _recv_exact(sock, 4, deadline, extra)
        if rep_head[0] != 0x05 or rep_head[1] != 0x00:
            raise OSError(f"SOCKS5 CONNECT failed (REP=0x{rep_head[1]:02x})")
        atyp = rep_head[3]
        if atyp == 0x01:
            _, extra = _recv_exact(sock, 6, deadline, extra)
        elif atyp == 0x04:
            _, extra = _recv_exact(sock, 18, deadline, extra)
        elif atyp == 0x03:
            alen_b, extra = _recv_exact(sock, 1, deadline, extra)
            _, extra = _recv_exact(sock, alen_b[0] + 2, deadline, extra)
        else:
            raise ValueError(f"Unsupported SOCKS5 reply ATYP=0x{atyp:02x}")
        return sock, extra
    except Exception:
        sock.close()
        raise


def _dial_via_http_connect(
    proxy: ProxyConfig,
    target_ip: str,
    target_port: int,
    deadline: float,
) -> tuple[socket.socket, bytes]:
    sock = socket.create_connection((proxy.server, proxy.port), timeout=_remaining(deadline))
    try:
        sock.settimeout(_remaining(deadline))
        host_fmt = f"[{target_ip}]" if ":" in target_ip else target_ip
        authority = f"{host_fmt}:{target_port}"
        lines = [
            f"CONNECT {authority} HTTP/1.1",
            f"Host: {authority}",
        ]
        if proxy.username or proxy.password:
            token = base64.b64encode(f"{proxy.username}:{proxy.password}".encode("utf-8")).decode("ascii")
            lines.append(f"Proxy-Authorization: Basic {token}")
        payload = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")
        sock.sendall(payload)

        buf = bytearray()
        while b"\r\n\r\n" not in buf:
            if len(buf) > 8192:
                raise ValueError("HTTP proxy CONNECT response header too large")
            sock.settimeout(_remaining(deadline))
            chunk = sock.recv(4096)
            if not chunk:
                raise EOFError("HTTP proxy closed connection before CONNECT response")
            buf.extend(chunk)
        sep = buf.index(b"\r\n\r\n")
        head_bytes = bytes(buf[:sep])
        extra = bytes(buf[sep + 4 :])
        status_line = head_bytes.split(b"\r\n", 1)[0].decode("iso-8859-1", errors="replace")
        parts = status_line.split(None, 2)
        if len(parts) < 2 or not parts[0].upper().startswith("HTTP/") or parts[1] != "200":
            code = parts[1] if len(parts) >= 2 else "invalid"
            raise OSError(f"HTTP CONNECT rejected (status={code})")
        return sock, extra
    except Exception:
        sock.close()
        raise


def query_dns_tcp_via_proxy(
    proxy: ProxyConfig,
    dns_ip: str,
    dns_port: int,
    domain: str,
    *,
    timeout: float = DEFAULT_PROBE_TIMEOUT_S,
) -> tuple[list[str], float]:
    """Send a single DNS-over-TCP A query strictly through *proxy* and return (ipv4_list, rtt_ms)."""
    if proxy.type not in {"socks5", "http"} or proxy.tls:
        raise ValueError(f"Unsupported proxy type for TCP-53 probe: {proxy.type}")
    t0 = time.monotonic()
    deadline = t0 + max(0.1, float(timeout))
    if proxy.type == "socks5":
        sock, extra = _dial_via_socks5(proxy, dns_ip, dns_port, deadline)
    else:
        sock, extra = _dial_via_http_connect(proxy, dns_ip, dns_port, deadline)
    try:
        txid, query = build_dns_a_query(domain)
        sock.settimeout(_remaining(deadline))
        sock.sendall(struct.pack("!H", len(query)) + query)
        len_bytes, extra = _recv_exact(sock, 2, deadline, extra)
        msg_len = struct.unpack("!H", len_bytes)[0]
        if msg_len < 12 or msg_len > 65535:
            raise ValueError(f"Invalid TCP DNS response length: {msg_len}")
        resp, _ = _recv_exact(sock, msg_len, deadline, extra)
        rtt_ms = (time.monotonic() - t0) * 1000.0
        rcode, ips = parse_dns_a_response(resp, txid)
        if rcode != 0:
            raise ValueError(f"DNS RCODE={rcode}")
        return ips, rtt_ms
    finally:
        sock.close()


def _parse_tcp_dns_target(server_spec: str) -> tuple[str, int]:
    raw = (server_spec or "").strip() or DEFAULT_HIJACK_DNS_SERVER
    url = raw if "://" in raw else f"tcp://{raw}"
    parsed = urlsplit(url)
    if parsed.scheme.lower() != "tcp":
        raise ValueError(f"Hijack DNS server must use tcp:// scheme, got: {raw!r}")
    host = (parsed.hostname or "").strip()
    if not host:
        raise ValueError(f"Missing host in hijack DNS server: {raw!r}")
    ipaddress.ip_address(host)
    port = parsed.port if parsed.port is not None else 53
    if not (1 <= port <= 65535):
        raise ValueError(f"Invalid port in hijack DNS server: {port}")
    return host, port


def probe_proxy_dns_hijack(
    proxy: ProxyConfig,
    *,
    hijack_server: str = DEFAULT_HIJACK_DNS_SERVER,
    mode: str = "auto",
    probe_domain: str = DEFAULT_PROXY_DNS_PROBE_DOMAIN,
    timeout: float = DEFAULT_PROBE_TIMEOUT_S,
    auto_max_rtt_ms: float = DEFAULT_AUTO_HIJACK_MAX_RTT_MS,
) -> dict[str, Any]:
    """Verify whether *proxy* safely handles TCP-53 DNS hijack without FakeIP or WAN-tunnel fallback."""
    try:
        dns_ip, dns_port = _parse_tcp_dns_target(hijack_server)
    except ValueError as exc:
        return {"ok": False, "fakeip": False, "probe_ms": None, "ips": [], "reason": str(exc)}

    def _validate_ips(ips: list[str]) -> tuple[bool, bool, str]:
        if not ips:
            return False, False, "upstream port 53 returned empty A record list"
        fake_ips = [ip for ip in ips if is_fakeip_v4(ip)]
        if fake_ips:
            return False, True, f"upstream port 53 returned FakeIP ({fake_ips[0]})"
        bad_ips = [ip for ip in ips if not is_valid_public_ipv4(ip)]
        if bad_ips:
            return False, False, f"upstream port 53 returned non-public IP ({bad_ips[0]})"
        return True, False, ""

    try:
        ips1, rtt1_ms = query_dns_tcp_via_proxy(proxy, dns_ip, dns_port, probe_domain, timeout=timeout)
    except Exception as exc:
        return {
            "ok": False,
            "fakeip": False,
            "probe_ms": None,
            "ips": [],
            "reason": f"upstream port 53 probe failed ({type(exc).__name__}: {exc})",
        }

    ok1, fake1, reason1 = _validate_ips(ips1)
    if not ok1:
        return {
            "ok": False,
            "fakeip": fake1,
            "probe_ms": round(rtt1_ms, 1),
            "ips": ips1,
            "reason": reason1,
        }

    if mode == "hijack":
        return {
            "ok": True,
            "fakeip": False,
            "probe_ms": round(rtt1_ms, 1),
            "ips": ips1,
            "reason": "",
        }

    # In auto mode, issue a second query for the same domain to confirm local hijack/cache
    # rather than a dumb proxy forwarding cleartext TCP:53 across the WAN.
    try:
        ips2, rtt2_ms = query_dns_tcp_via_proxy(
            proxy, dns_ip, dns_port, probe_domain, timeout=min(float(timeout), 1.0)
        )
    except Exception as exc:
        return {
            "ok": False,
            "fakeip": False,
            "probe_ms": round(rtt1_ms, 1),
            "ips": ips1,
            "reason": f"upstream port 53 second probe failed ({type(exc).__name__}: {exc})",
        }

    ok2, fake2, reason2 = _validate_ips(ips2)
    if not ok2:
        return {
            "ok": False,
            "fakeip": fake2,
            "probe_ms": round(rtt2_ms, 1),
            "ips": ips2,
            "reason": reason2,
        }

    if rtt2_ms > float(auto_max_rtt_ms):
        return {
            "ok": False,
            "fakeip": False,
            "probe_ms": round(rtt2_ms, 1),
            "ips": ips2,
            "reason": (
                f"upstream port 53 cached RTT {rtt2_ms:.1f}ms > {float(auto_max_rtt_ms):.0f}ms "
                "(no local DNS hijack/cache detected)"
            ),
        }

    return {
        "ok": True,
        "fakeip": False,
        "probe_ms": round(rtt2_ms, 1),
        "ips": ips2,
        "reason": "",
    }


# ---------------------------------------------------------------------------
# Direct-DNS FakeIP (198.18.0.0/15) detection
# ---------------------------------------------------------------------------

def query_dns_udp_direct(server_ip: str, port: int, domain: str, *, timeout: float = 0.5) -> list[str]:
    txid, query = build_dns_a_query(domain)
    ip_obj = ipaddress.ip_address(server_ip)
    fam = socket.AF_INET6 if isinstance(ip_obj, ipaddress.IPv6Address) else socket.AF_INET
    sock = socket.socket(fam, socket.SOCK_DGRAM)
    try:
        sock.settimeout(max(0.1, float(timeout)))
        sock.sendto(query, (server_ip, port))
        resp, _ = sock.recvfrom(4096)
        rcode, ips = parse_dns_a_response(resp, txid)
        if rcode != 0:
            raise ValueError(f"DNS RCODE={rcode}")
        return ips
    finally:
        sock.close()


def query_dns_tcp_direct(server_ip: str, port: int, domain: str, *, timeout: float = 0.8) -> list[str]:
    deadline = time.monotonic() + max(0.1, float(timeout))
    sock = socket.create_connection((server_ip, port), timeout=_remaining(deadline))
    try:
        txid, query = build_dns_a_query(domain)
        sock.settimeout(_remaining(deadline))
        sock.sendall(struct.pack("!H", len(query)) + query)
        len_bytes, extra = _recv_exact(sock, 2, deadline)
        msg_len = struct.unpack("!H", len_bytes)[0]
        if msg_len < 12 or msg_len > 65535:
            raise ValueError(f"Invalid TCP DNS response length: {msg_len}")
        resp, _ = _recv_exact(sock, msg_len, deadline, extra)
        rcode, ips = parse_dns_a_response(resp, txid)
        if rcode != 0:
            raise ValueError(f"DNS RCODE={rcode}")
        return ips
    finally:
        sock.close()


def _parse_direct_dns_spec(raw_server: str) -> tuple[str, str, int]:
    raw = (raw_server or "").strip() or "127.0.0.11"
    if raw.lower() == "local":
        return "udp", "127.0.0.11", 53
    if "://" in raw:
        url = raw
    else:
        try:
            ip = ipaddress.ip_address(raw)
            url = f"udp://[{ip}]" if isinstance(ip, ipaddress.IPv6Address) else f"udp://{ip}"
        except ValueError:
            url = f"udp://{raw}"
    parsed = urlsplit(url)
    scheme = parsed.scheme.lower()
    default_ports = {"udp": 53, "tcp": 53, "tls": 853, "quic": 853, "https": 443, "h3": 443}
    host = (parsed.hostname or "").strip()
    port = parsed.port if parsed.port is not None else default_ports.get(scheme, 53)
    return scheme, host, port


def _is_ip_literal(host: str) -> bool:
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        return False


def probe_direct_dns_fakeip(
    direct_dns_server: str,
    *,
    bootstrap_dns_server: str = "",
    probe_domains: list[str] | None = None,
    timeout: float = 0.5,
    use_system_resolver: bool = False,
) -> dict[str, Any]:
    """Detect whether *direct_dns_server* (or its bootstrap resolver) returns 198.18.0.0/15 FakeIP."""
    scheme, host, port = _parse_direct_dns_spec(direct_dns_server)
    domains = [d.strip().rstrip(".") for d in (probe_domains or [DEFAULT_FAKEIP_PROBE_DOMAIN]) if d.strip()]
    if not domains:
        domains = [DEFAULT_FAKEIP_PROBE_DOMAIN]

    if scheme in {"https", "h3", "tls", "quic"}:
        if _is_ip_literal(host):
            return {
                "checked": False,
                "fakeip": False,
                "bootstrap_fakeip": False,
                "domain": "",
                "ips": [],
                "fake_ips": [],
                "reason": "",
            }
        # Domain-based encrypted DoH/DoT relies on bootstrap-dns (typically 127.0.0.11);
        # check whether resolving the DoH hostname itself hits host FakeIP.
        bs = (bootstrap_dns_server or "").strip()
        if not bs and not use_system_resolver:
            return {
                "checked": False,
                "fakeip": False,
                "bootstrap_fakeip": False,
                "domain": host,
                "ips": [],
                "fake_ips": [],
                "reason": "",
            }
        ips: list[str] = []
        try:
            if use_system_resolver and not bs:
                infos = socket.getaddrinfo(host, None, socket.AF_INET, socket.SOCK_STREAM)
                ips = list(dict.fromkeys(str(item[4][0]) for item in infos))
            else:
                bs_scheme, bs_host, bs_port = _parse_direct_dns_spec(bs or "127.0.0.11")
                if _is_ip_literal(bs_host):
                    if bs_scheme == "tcp":
                        ips = query_dns_tcp_direct(bs_host, bs_port, host, timeout=timeout)
                    else:
                        ips = query_dns_udp_direct(bs_host, bs_port, host, timeout=timeout)
        except Exception:
            return {
                "checked": False,
                "fakeip": False,
                "bootstrap_fakeip": False,
                "domain": host,
                "ips": [],
                "fake_ips": [],
                "reason": "",
            }
        fake_ips = [ip for ip in ips if is_fakeip_v4(ip)]
        if fake_ips:
            return {
                "checked": True,
                "fakeip": True,
                "bootstrap_fakeip": True,
                "domain": host,
                "ips": ips,
                "fake_ips": fake_ips,
                "reason": (
                    f"bootstrap DNS resolved direct-dns host {host} to FakeIP {fake_ips[0]}; "
                    "use an IP-literal DoH URL such as https://223.5.5.5/dns-query"
                ),
            }
        return {
            "checked": True,
            "fakeip": False,
            "bootstrap_fakeip": False,
            "domain": host,
            "ips": ips,
            "fake_ips": [],
            "reason": "",
        }

    # Plain UDP/TCP direct-dns (or host-side system resolver check before gateway starts)
    last_ips: list[str] = []
    last_domain = domains[0]
    checked_any = False
    for dom in domains:
        last_domain = dom
        ips = []
        try:
            if use_system_resolver:
                infos = socket.getaddrinfo(dom, None, socket.AF_INET, socket.SOCK_STREAM)
                ips = list(dict.fromkeys(str(item[4][0]) for item in infos))
                checked_any = True
            elif _is_ip_literal(host):
                if scheme == "tcp":
                    ips = query_dns_tcp_direct(host, port, dom, timeout=timeout)
                else:
                    ips = query_dns_udp_direct(host, port, dom, timeout=timeout)
                checked_any = True
        except Exception:
            continue
        last_ips = ips
        fake_ips = [ip for ip in ips if is_fakeip_v4(ip)]
        if fake_ips:
            src = "system resolver" if use_system_resolver else f"{host}:{port}"
            return {
                "checked": True,
                "fakeip": True,
                "bootstrap_fakeip": False,
                "domain": dom,
                "ips": ips,
                "fake_ips": fake_ips,
                "reason": f"direct-dns ({src}) returned FakeIP {fake_ips[0]} for {dom}",
            }

    return {
        "checked": checked_any,
        "fakeip": False,
        "bootstrap_fakeip": False,
        "domain": last_domain,
        "ips": last_ips,
        "fake_ips": [],
        "reason": "",
    }


def _cli() -> int:
    parser = argparse.ArgumentParser(prog="dns_probe")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_val = sub.add_parser("validate-dns")
    p_val.add_argument("server")
    p_val.add_argument("--tag", default="direct-dns")
    p_val.add_argument("--detour", default="")

    p_fake = sub.add_parser("check-fakeip")
    p_fake.add_argument("--direct-dns", default="127.0.0.11")
    p_fake.add_argument("--bootstrap-dns", default="")
    p_fake.add_argument("--domain", action="append", default=[])
    p_fake.add_argument("--timeout", type=float, default=0.5)
    p_fake.add_argument("--host-resolver", action="store_true")

    sub.add_parser("is-local-proxy")

    args = parser.parse_args()
    if args.cmd == "validate-dns":
        from .singbox import dns_server, is_ip_address

        try:
            entry = dns_server(args.tag, args.server, args.detour or None)
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        srv_type = str(entry.get("type") or "")
        if args.tag == "direct-dns" and srv_type == "local":
            print("Direct DNS server cannot be 'local' (use an explicit IP or DoH URL, or 'reset')", file=sys.stderr)
            return 1
        host = str(entry.get("server") or "")
        is_ip = "1" if host and is_ip_address(host) else "0"
        print(f"{srv_type}|{host}|{entry.get('server_port', '')}|{is_ip}")
        return 0

    if args.cmd == "check-fakeip":
        res = probe_direct_dns_fakeip(
            args.direct_dns,
            bootstrap_dns_server=args.bootstrap_dns,
            probe_domains=args.domain or None,
            timeout=args.timeout,
            use_system_resolver=args.host_resolver,
        )
        print(json.dumps(res, ensure_ascii=False))
        return 0

    if args.cmd == "is-local-proxy":
        uri = os.environ.get("PROXY_URI", "").strip()
        if not uri:
            return 1
        try:
            cfg = parse_proxy_uri(uri)
        except Exception:
            return 1
        return 0 if is_local_smart_proxy_candidate(cfg) else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(_cli())
