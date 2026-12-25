"""Generate sing-box JSON configuration from ProxyConfig + environment parameters."""

from __future__ import annotations

import ipaddress
import json
import os
import socket
import sys
from typing import Any
from urllib.parse import urlsplit

from .protocols import ProxyConfig

LINK_LOCAL_V4_NET = ipaddress.ip_network("169.254.0.0/16")
LINK_LOCAL_V6_NET = ipaddress.ip_network("fe80::/10")
V4_MAPPED_LINK_LOCAL_V6_NET = ipaddress.ip_network("::ffff:169.254.0.0/112")
V4_MAPPED_ALIBABA_IMDS_V6_NET = ipaddress.ip_network("::ffff:100.100.100.200/128")
ALIBABA_IMDS_V4_ADDR = ipaddress.ip_address("100.100.100.200")
TAILSCALE_CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
LOCAL_HOST_ALIASES: frozenset[str] = frozenset({"localhost", "host.docker.internal"})
ALLOWED_INTERNAL_V4_NETS: tuple[ipaddress.IPv4Network, ...] = (
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    TAILSCALE_CGNAT_NET,
    ipaddress.ip_network("127.0.0.0/8"),
)
ALLOWED_INTERNAL_V6_NETS: tuple[ipaddress.IPv6Network, ...] = (
    ipaddress.ip_network("fc00::/7"),
    ipaddress.ip_network("::1/128"),
)
ALIBABA_IMDS_CIDR = "100.100.100.200/32"
IMDS_REJECT_CIDRS: tuple[str, ...] = (
    "169.254.0.0/16",
    "fe80::/10",
    ALIBABA_IMDS_CIDR,
    "::ffff:169.254.0.0/112",
    "::ffff:100.100.100.200/128",
)

DEFAULT_ALLOW_PRIVATE_CIDRS: tuple[str, ...] = (
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "100.64.0.0/10",
)

# Sentinel passed by docker-compose.yml when an override var (CAC_ALLOW_LAN_CIDRS /
# CAC_DIRECT_DOMAIN_KEYWORDS) is unset on the host, allowing net-entrypoint/config.py to
# distinguish "unset (use defaults & keep safe baked-in rules)" from explicit empty "" (revoke all).
UNSET_ENV_SENTINEL = "__CAC_UNSET__"
UNSET_ALLOW_LAN_SENTINEL = UNSET_ENV_SENTINEL
UNSET_DIRECT_KEYWORDS_SENTINEL = UNSET_ENV_SENTINEL


def render(
    proxy: ProxyConfig,
    *,
    dns_server: str,
    direct_dns_server: str,
    direct_domain_keywords: list[str],
    tun_address: str,
    tun_mtu: int,
    gateway_listen_ip: str = "",
    lan_subnet: str = "",
    allow_private_cidrs: list[str] | None = None,
    dind_gateway_listen_ip: str = "",
    dind_lan_subnet: str = "",
    dind_ip: str = "",
    bootstrap_dns_server: str = "127.0.0.11",
    raw_proxy_server: str = "",
) -> dict[str, Any]:
    """Build a complete sing-box TUN (+ optional LAN DNS gateway) config dict."""
    extra_excludes = [dind_lan_subnet] if dind_lan_subnet else []
    inbounds = [tun_inbound(tun_address, tun_mtu, lan_subnet=lan_subnet, extra_exclude_cidrs=extra_excludes)]
    dns_inbound_tags: list[str] = []
    if gateway_listen_ip:
        inbounds.append(dns_inbound(gateway_listen_ip, tag="dns-in"))
        dns_inbound_tags.append("dns-in")
    if dind_gateway_listen_ip and dind_gateway_listen_ip != gateway_listen_ip:
        inbounds.append(dns_inbound(dind_gateway_listen_ip, tag="dns-in-dind"))
        dns_inbound_tags.append("dns-in-dind")
    return {
        "log": {"level": "warn"},
        "dns": dns_section(
            dns_server,
            direct_dns_server,
            direct_domain_keywords,
            bootstrap_dns_server=bootstrap_dns_server,
        ),
        "inbounds": inbounds,
        "outbounds": [build_outbound(proxy, raw_server=raw_proxy_server), {"type": "direct", "tag": "direct"}],
        "route": _route_section(
            direct_domain_keywords,
            has_dns_inbound=bool(dns_inbound_tags),
            dns_inbound_tags=dns_inbound_tags,
            allow_private_cidrs=allow_private_cidrs,
            dind_ip=dind_ip,
        ),
    }


def render_json(proxy: ProxyConfig, **kwargs: Any) -> str:
    return json.dumps(render(proxy, **kwargs), indent=2)


def is_ip_address(value: str) -> bool:
    try:
        ipaddress.ip_address(value)
        return True
    except ValueError:
        return False


def _is_local_lan_proxy_ip(host: str) -> bool:
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv4Address):
        if ip == ALIBABA_IMDS_V4_ADDR or ip in LINK_LOCAL_V4_NET or ip.is_unspecified:
            return False
        return any(ip in net for net in ALLOWED_INTERNAL_V4_NETS)
    if ip in LINK_LOCAL_V6_NET or ip.is_unspecified:
        return False
    if ip.ipv4_mapped is not None:
        return _is_local_lan_proxy_ip(str(ip.ipv4_mapped))
    return any(ip in net for net in ALLOWED_INTERNAL_V6_NETS)


def is_local_or_lan_proxy_host(raw_host: str, resolved_host: str = "") -> bool:
    """Return True if proxy host is a local alias (localhost / host.docker.internal) or safe local/LAN IP."""
    for candidate in (raw_host, resolved_host):
        host = (candidate or "").strip().rstrip(".").lower()
        if not host:
            continue
        if host in LOCAL_HOST_ALIASES:
            return True
        if _is_local_lan_proxy_ip(host):
            return True
    return False


def is_local_smart_proxy_candidate(proxy: ProxyConfig, *, raw_server: str = "") -> bool:
    """Return True if *proxy* is a plaintext local/LAN SOCKS5 or HTTP proxy suitable for port-53 hijack."""
    if proxy.type not in {"socks5", "http"}:
        return False
    if proxy.tls:
        return False
    return is_local_or_lan_proxy_host(raw_server or proxy.server, proxy.server)


def dns_server(
    tag: str,
    server: str,
    detour: str | None,
    *,
    domain_resolver: str | None = None,
) -> dict[str, Any]:
    raw_server = (server or "").strip()
    if not raw_server:
        raise ValueError(f"DNS server for {tag!r} cannot be empty")
    if raw_server.lower() == "local":
        if detour:
            raise ValueError(
                f"DNS server 'local' cannot be used for {tag!r} with detour={detour!r} "
                "(would bypass proxy or self-loop on /etc/resolv.conf)"
            )
        return {"type": "local", "tag": tag}

    if "://" in raw_server:
        raw_url = raw_server
    elif is_ip_address(raw_server):
        raw_url = f"udp://[{raw_server}]" if ":" in raw_server else f"udp://{raw_server}"
    else:
        raw_url = f"udp://{raw_server}"

    parsed = urlsplit(raw_url)
    server_type = parsed.scheme.lower()
    if server_type not in {"udp", "tcp", "tls", "quic", "https", "h3"}:
        raise ValueError(f"Unsupported DNS server scheme: {server_type}")

    default_ports = {"udp": 53, "tcp": 53, "tls": 853, "quic": 853, "https": 443, "h3": 443}
    host = (parsed.hostname or "").strip()
    if not host:
        raise ValueError(f"DNS server missing host: {raw_server!r}")
    try:
        port = parsed.port if parsed.port is not None else default_ports[server_type]
    except ValueError as exc:
        raise ValueError(f"Invalid DNS server port in {raw_server!r}: {exc}") from exc
    if not (1 <= port <= 65535):
        raise ValueError(f"DNS server port out of range (1-65535): {port}")

    item: dict[str, Any] = {
        "type": server_type,
        "tag": tag,
        "server": host,
        "server_port": port,
    }
    if server_type in {"https", "h3"}:
        if parsed.query or parsed.fragment:
            raise ValueError(
                f"DoH DNS server URL must not contain query parameters or fragments "
                f"(sing-box {server_type!r} path encodes '?' literally): {raw_server!r}"
            )
        item["path"] = parsed.path or "/dns-query"
    elif parsed.query or parsed.fragment:
        raise ValueError(f"DNS server URL must not contain query parameters or fragments: {raw_server!r}")
    if host and not is_ip_address(host):
        if domain_resolver:
            item["domain_resolver"] = domain_resolver
        elif tag != "direct-dns":
            item["domain_resolver"] = "direct-dns"
    if detour:
        item["detour"] = detour
    return item


def _bootstrap_dns_entry(bootstrap_dns_server: str) -> dict[str, Any]:
    raw = (bootstrap_dns_server or "").strip() or "127.0.0.11"
    entry = dns_server("bootstrap-dns", raw, None)
    host = str(entry.get("server") or "").strip()
    if entry.get("type") == "local" or not host or not is_ip_address(host):
        raise ValueError(f"Bootstrap DNS server must be a literal IP address, got: {raw!r}")
    return entry


def dns_section(
    server: str,
    direct_server: str,
    direct_domain_keywords: list[str],
    *,
    final_policy: str = "proxy",
    internal_domains: list[str] | None = None,
    bootstrap_dns_server: str = "127.0.0.11",
) -> dict[str, Any]:
    direct_srv = dns_server("direct-dns", direct_server, None)
    servers: list[dict[str, Any]] = []
    direct_host = str(direct_srv.get("server") or "").strip()
    if direct_host and not is_ip_address(direct_host):
        servers.append(_bootstrap_dns_entry(bootstrap_dns_server))
        direct_srv["domain_resolver"] = "bootstrap-dns"
    servers.append(direct_srv)
    servers.append(dns_server("remote-dns", server, final_policy))
    dns: dict[str, Any] = {
        "servers": servers,
        "final": "remote-dns",
        "strategy": "ipv4_only",
        "cache_capacity": 4096,
    }
    rules: list[dict[str, Any]] = []
    if internal_domains:
        rules.append({"domain": internal_domains, "server": "direct-dns"})
    if direct_domain_keywords:
        rules.append({"domain_keyword": direct_domain_keywords, "server": "direct-dns"})
    if rules:
        dns["rules"] = rules
    return dns


def tun_inbound(
    address: str,
    mtu: int,
    *,
    lan_subnet: str = "",
    extra_exclude_cidrs: list[str] | None = None,
) -> dict[str, Any]:
    inbound: dict[str, Any] = {
        "type": "tun",
        "tag": "tun-in",
        "interface_name": "tun0",
        "address": [address],
        "mtu": mtu,
        "auto_route": True,
        "strict_route": True,
        "stack": "system",
        "auto_redirect": True,
        "udp_timeout": "60s",
    }
    excludes: list[str] = []
    for raw in ([lan_subnet] if lan_subnet else []) + list(extra_exclude_cidrs or []):
        val = (raw or "").strip()
        if val and val not in excludes:
            excludes.append(val)
    if excludes:
        inbound["route_exclude_address"] = excludes
    return inbound


def dns_inbound(listen_ip: str, port: int = 53, *, tag: str = "dns-in") -> dict[str, Any]:
    return {
        "type": "direct",
        "tag": tag,
        "listen": listen_ip,
        "listen_port": port,
        "udp_timeout": "30s",
    }


def is_forbidden_direct_cidr(net: ipaddress.IPv4Network | ipaddress.IPv6Network) -> bool:
    """Return True if *net* overlaps link-local/IMDS metadata space or matches all traffic (/0)."""
    if net.prefixlen == 0:
        return True
    if isinstance(net, ipaddress.IPv4Network):
        return net.overlaps(LINK_LOCAL_V4_NET)
    return (
        net.overlaps(LINK_LOCAL_V6_NET)
        or net.overlaps(V4_MAPPED_LINK_LOCAL_V6_NET)
        or net.overlaps(V4_MAPPED_ALIBABA_IMDS_V6_NET)
    )


def is_internal_direct_cidr(net: ipaddress.IPv4Network | ipaddress.IPv6Network) -> bool:
    """Return True if *net* is strictly within allowed internal direct ranges (RFC1918/CGNAT/loopback/ULA)."""
    if is_forbidden_direct_cidr(net) or net.is_unspecified:
        return False
    if isinstance(net, ipaddress.IPv4Network):
        return any(net.subnet_of(allowed) for allowed in ALLOWED_INTERNAL_V4_NETS)
    return any(net.subnet_of(allowed) for allowed in ALLOWED_INTERNAL_V6_NETS)


def _normalize_cidrs(
    cidrs: list[str] | None,
    *,
    strict_forbidden: bool = True,
    require_internal: bool = True,
) -> list[str]:
    result: list[str] = []
    seen: set[str] = set()
    for raw in cidrs or []:
        text = str(raw).strip()
        if not text:
            continue
        net = ipaddress.ip_network(text, strict=False)
        if is_forbidden_direct_cidr(net):
            if strict_forbidden:
                raise ValueError(f"Refusing forbidden direct CIDR (link-local/wildcard): {text}")
            continue
        if require_internal and not is_internal_direct_cidr(net):
            if strict_forbidden:
                raise ValueError(f"Refusing non-internal direct CIDR: {text}")
            continue
        norm = str(net)
        if norm not in seen:
            seen.add(norm)
            result.append(norm)
    return result


UDP_QUIC_STUN_REJECT_RULE: dict[str, Any] = {
    "network": "udp",
    "port": [443, 3478, 3479, 5349, 19302],
    "action": "reject",
}
DNS_SNIFF_RULES: tuple[dict[str, Any], ...] = (
    {"network": "udp", "action": "sniff", "sniffer": ["dns"], "timeout": "50ms"},
    {"network": "tcp", "port": 53, "action": "sniff", "sniffer": ["dns"], "timeout": "50ms"},
)
DOMAIN_SNIFF_RULE: dict[str, Any] = {
    "network": "tcp",
    "action": "sniff",
    "sniffer": ["http", "tls"],
    "timeout": "100ms",
}


def _route_section(
    direct_domain_keywords: list[str],
    *,
    has_dns_inbound: bool = False,
    dns_inbound_tags: list[str] | None = None,
    allow_private_cidrs: list[str] | None = None,
    dind_ip: str = "",
) -> dict[str, Any]:
    rules: list[dict[str, Any]] = []
    tags = list(dns_inbound_tags or (["dns-in"] if has_dns_inbound else []))
    if len(tags) == 1:
        rules.append({"inbound": tags[0], "action": "hijack-dns"})
    elif len(tags) > 1:
        rules.append({"inbound": tags, "action": "hijack-dns"})
    rules.extend([
        # Reject QUIC/HTTP3 (forces clean TCP HTTPS over proxy) and STUN/WebRTC probing ports
        # BEFORE sniffing so rejected UDP traffic incurs zero sniff overhead.
        dict(UDP_QUIC_STUN_REJECT_RULE),
        *[dict(r) for r in DNS_SNIFF_RULES],
        {"protocol": "dns", "action": "hijack-dns"},
    ])
    if allow_private_cidrs is None:
        allowed_cidrs = _normalize_cidrs(list(DEFAULT_ALLOW_PRIVATE_CIDRS))
    else:
        allowed_cidrs = _normalize_cidrs(allow_private_cidrs)
    if dind_ip:
        dind_cidr = str(ipaddress.ip_network(f"{dind_ip.strip()}/32", strict=False))
        if dind_cidr not in allowed_cidrs:
            allowed_cidrs.append(dind_cidr)
    # Block cloud metadata / link-local ranges (AWS/GCP/Azure 169.254.0.0/16, fe80::/10,
    # Alibaba Cloud IMDS 100.100.100.200/32, and IPv4-mapped IPv6 forms) before any allow rule.
    rules.append({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
    if allowed_cidrs:
        rules.append({"ip_cidr": allowed_cidrs, "outbound": "direct"})
    # Reject unapproved private/link-local (e.g. 169.254.0.0/16 metadata) targets by default.
    rules.append({"ip_is_private": True, "action": "reject"})
    if direct_domain_keywords:
        # Sniff HTTP/TLS strictly after ip_is_private: reject so LAN/private/SSH traffic never pays
        # sniff buffering or server-first timeout stalls.
        rules.append(dict(DOMAIN_SNIFF_RULE))
        rules.append({"domain_keyword": direct_domain_keywords, "outbound": "direct"})
    return {
        "rules": rules,
        "final": "proxy",
        "auto_detect_interface": True,
        "default_domain_resolver": "direct-dns",
    }


def apply_tls(out: dict[str, Any], p: ProxyConfig) -> None:
    if not p.tls:
        return
    if p.extra.get("pin_sha256"):
        if os.environ.get("CAC_ALLOW_UNVERIFIED_HY2_PIN", "").strip() == "1":
            print(
                "Warning: Hysteria2 pinSHA256 is ignored because CAC_ALLOW_UNVERIFIED_HY2_PIN=1 is set.",
                file=sys.stderr,
            )
        else:
            raise ValueError(
                "Hysteria2 pinSHA256 certificate pinning is not supported by sing-box; "
                "refusing silent downgrade to unverified TLS "
                "(remove pinSHA256 or set CAC_ALLOW_UNVERIFIED_HY2_PIN=1 to opt out explicitly)"
            )
    tls: dict[str, Any] = {"enabled": True}
    if p.sni:
        tls["server_name"] = p.sni
    if p.extra.get("insecure"):
        tls["insecure"] = True
    alpn = p.extra.get("alpn")
    if isinstance(alpn, list) and alpn:
        tls["alpn"] = [str(item) for item in alpn if str(item)]
    fp = p.extra.get("fp", "")
    if fp:
        tls["utls"] = {"enabled": True, "fingerprint": fp}
    if p.extra.get("security") == "reality":
        pbk = p.extra.get("pbk", "")
        sid = p.extra.get("sid", "")
        reality: dict[str, Any] = {"enabled": True}
        if pbk:
            reality["public_key"] = pbk
        if sid:
            reality["short_id"] = sid
        tls["reality"] = reality
        if "utls" not in tls:
            tls["utls"] = {"enabled": True, "fingerprint": "chrome"}
    out["tls"] = tls


SUPPORTED_TRANSPORTS: frozenset[str] = frozenset({"http", "ws", "quic", "grpc", "httpupgrade"})


def apply_transport(out: dict[str, Any], p: ProxyConfig) -> None:
    transport = str(p.extra.get("transport", "tcp") or "tcp").strip().lower()
    if not transport or transport in {"tcp", "raw", "none"}:
        return
    if transport not in SUPPORTED_TRANSPORTS:
        raise ValueError(f"Unsupported sing-box transport: {transport}")
    outbound_transport: dict[str, Any] = {"type": transport}
    host = p.extra.get("host", "")
    hosts = p.extra.get("hosts")
    path = p.extra.get("path", "")
    headers = p.extra.get("headers")

    if transport == "grpc":
        service_name = p.extra.get("service_name", "")
        if service_name:
            outbound_transport["service_name"] = service_name
    elif transport == "ws":
        if path:
            outbound_transport["path"] = path
        max_early_data = p.extra.get("max_early_data")
        if max_early_data is not None:
            try:
                ed_int = int(max_early_data)
            except (TypeError, ValueError):
                ed_int = 0
            if ed_int > 0:
                outbound_transport["max_early_data"] = ed_int
                ed_hdr = str(p.extra.get("early_data_header_name") or "Sec-WebSocket-Protocol").strip()
                if ed_hdr:
                    outbound_transport["early_data_header_name"] = ed_hdr
        if isinstance(headers, dict) and headers:
            norm_headers: dict[str, Any] = {}
            for k, v in headers.items():
                if isinstance(v, list):
                    vals = [str(x) for x in v if x is not None]
                    if len(vals) == 1:
                        norm_headers[str(k)] = vals[0]
                    elif vals:
                        norm_headers[str(k)] = vals
                elif v is not None:
                    norm_headers[str(k)] = str(v)
            if norm_headers:
                outbound_transport["headers"] = norm_headers
        elif host:
            outbound_transport["headers"] = {"Host": host}
    elif transport == "http":
        if isinstance(hosts, list) and hosts:
            outbound_transport["host"] = [str(x) for x in hosts]
        elif host:
            outbound_transport["host"] = [host]
        if path:
            outbound_transport["path"] = path
        if isinstance(headers, dict) and headers:
            norm_headers: dict[str, Any] = {}
            for k, v in headers.items():
                if isinstance(v, list):
                    vals = [str(x) for x in v if x is not None]
                    if len(vals) == 1:
                        norm_headers[str(k)] = vals[0]
                    elif vals:
                        norm_headers[str(k)] = vals
                elif v is not None:
                    norm_headers[str(k)] = str(v)
            if norm_headers:
                outbound_transport["headers"] = norm_headers
    elif transport == "httpupgrade":
        if host:
            outbound_transport["host"] = host
        if path:
            outbound_transport["path"] = path
    out["transport"] = outbound_transport


def build_outbound(
    proxy: ProxyConfig,
    *,
    tag: str = "proxy",
    detour: str | None = None,
    raw_server: str = "",
) -> dict[str, Any]:
    builder = _OUTBOUND_BUILDERS.get(proxy.type)
    if not builder:
        raise ValueError(f"Unsupported proxy type for sing-box: {proxy.type}")
    out = builder(proxy, tag)
    if "connect_timeout" not in out:
        env_timeout = os.environ.get("CAC_OUTBOUND_CONNECT_TIMEOUT", "").strip()
        if env_timeout:
            out["connect_timeout"] = env_timeout
        elif not detour and is_local_smart_proxy_candidate(proxy, raw_server=raw_server):
            out["connect_timeout"] = "2s"
        else:
            out["connect_timeout"] = "5s"
    if proxy.type != "hysteria2" and (
        bool(proxy.extra.get("tfo")) or os.environ.get("CAC_OUTBOUND_TFO", "").strip() == "1"
    ):
        out["tcp_fast_open"] = True
    if detour:
        out["detour"] = detour
    elif proxy.server and not is_ip_address(proxy.server):
        out["domain_resolver"] = "direct-dns"
    return out


def _outbound_socks5(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "socks",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
        "version": "5",
    }
    if p.username:
        out["username"] = p.username
    if p.password:
        out["password"] = p.password
    return out


def _outbound_shadowsocks(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "shadowsocks",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
        "method": p.method,
        "password": p.password,
    }
    if p.extra.get("plugin"):
        out["plugin"] = str(p.extra["plugin"])
    if p.extra.get("plugin_opts"):
        out["plugin_opts"] = str(p.extra["plugin_opts"])
    return out


def _outbound_http(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "http",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
    }
    if p.username:
        out["username"] = p.username
    if p.password:
        out["password"] = p.password
    apply_tls(out, p)
    return out


def _outbound_vmess(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "vmess",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
        "uuid": p.uuid,
        "alter_id": p.alter_id,
        "security": p.security or "auto",
    }
    apply_tls(out, p)
    apply_transport(out, p)
    return out


def _outbound_vless(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "vless",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
        "uuid": p.uuid,
    }
    flow = p.extra.get("flow", "")
    if flow:
        out["flow"] = flow
    apply_tls(out, p)
    apply_transport(out, p)
    return out


def _outbound_trojan(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "trojan",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
        "password": p.password,
    }
    apply_tls(out, p)
    apply_transport(out, p)
    return out


def _outbound_hysteria2(p: ProxyConfig, tag: str) -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "hysteria2",
        "tag": tag,
        "server": p.server,
    }
    server_ports = p.extra.get("server_ports")
    if isinstance(server_ports, list) and server_ports:
        out["server_ports"] = [str(item) for item in server_ports]
        hop_interval = str(p.extra.get("hop_interval") or "").strip()
        if hop_interval:
            out["hop_interval"] = hop_interval
    else:
        out["server_port"] = p.port
    if p.password:
        out["password"] = p.password
    up_mbps = int(p.extra.get("up_mbps") or 0)
    down_mbps = int(p.extra.get("down_mbps") or 0)
    if up_mbps > 0:
        out["up_mbps"] = up_mbps
    if down_mbps > 0:
        out["down_mbps"] = down_mbps
    obfs = str(p.extra.get("obfs") or "").strip().lower()
    if obfs and obfs != "none":
        out["obfs"] = {
            "type": obfs,
            "password": str(p.extra.get("obfs_password") or ""),
        }
    apply_tls(out, p)
    return out


_OUTBOUND_BUILDERS: dict[str, Any] = {
    "socks5": _outbound_socks5,
    "http": _outbound_http,
    "shadowsocks": _outbound_shadowsocks,
    "vmess": _outbound_vmess,
    "vless": _outbound_vless,
    "trojan": _outbound_trojan,
    "hysteria2": _outbound_hysteria2,
}


def _is_localhost_domain(domain: str) -> bool:
    norm = str(domain or "").rstrip(".").lower()
    return norm == "localhost" or norm.endswith(".localhost")


def _is_etc_hosts_alias(hostname: str) -> bool:
    target = hostname.strip().lower()
    if not target:
        return False
    if target in {"localhost", "host.docker.internal"}:
        return True
    try:
        with open("/etc/hosts", "r", encoding="utf-8") as fh:
            for line in fh:
                if "# cac-pinned-proxy" in line:
                    continue
                line = line.split("#", 1)[0].strip()
                if not line:
                    continue
                parts = line.split()
                if len(parts) >= 2 and any(alias.lower() == target for alias in parts[1:]):
                    return True
    except OSError:
        return False
    return False


def _resolve_etc_hosts_server(server: str) -> str:
    host = (server or "").strip()
    if not host or is_ip_address(host) or not _is_etc_hosts_alias(host):
        return host
    try:
        infos = socket.getaddrinfo(host, None, socket.AF_INET, socket.SOCK_STREAM)
        if infos:
            return str(infos[0][4][0])
    except OSError:
        pass
    return host


def patch_gateway_config(
    path: str,
    *,
    gateway_ip: str,
    lan_subnet: str,
    dind_enabled: bool = False,
    dind_gateway_ip: str = "",
    dind_lan_subnet: str = "",
    dind_ip: str = "",
    allow_lan_cidrs_raw: str | None = None,
    direct_domain_keywords_raw: str | None = None,
    direct_dns_server: str = "",
    bootstrap_dns_server: str = "",
    tun_address: str = "",
) -> None:
    """Normalize a pre-rendered (base64 Mihomo) sing-box JSON config for gateway use.

    Ensures LAN/DinD DNS inbounds, TUN route exclusions, safe direct-CIDR allowlisting
    (revoking stale baked-in CIDRs when CAC_ALLOW_LAN_CIDRS is explicitly overridden),
    direct domain keyword synchronization (revoking stale baked-in keywords when
    CAC_DIRECT_DOMAIN_KEYWORDS is explicitly overridden), link-local/cloud metadata
    stripping, localhost route-bypass removal, /etc/hosts local proxy alias resolution,
    direct-dns override alignment, and strict placement of ip_is_private: reject BEFORE
    any domain_keyword rule.
    """
    with open(path, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    # Resolve /etc/hosts-only local proxy server aliases (e.g. host.docker.internal) to IPv4
    # so native Linux Docker's 127.0.0.11 DNS does not return NXDOMAIN.
    outbounds = cfg.setdefault("outbounds", [])
    for out in outbounds:
        if isinstance(out, dict) and isinstance(out.get("server"), str) and out["server"].strip():
            resolved = _resolve_etc_hosts_server(out["server"])
            if resolved != out["server"]:
                out["server"] = resolved
                if is_ip_address(resolved):
                    out.pop("domain_resolver", None)

    # Align direct-dns server with pre-TUN DNS / CAC_DIRECT_DNS_SERVER (avoiding `local` self-loop).
    clean_direct_dns = (direct_dns_server or "").strip()
    fallback_bootstrap_ip = (bootstrap_dns_server or "").strip() or "127.0.0.11"
    dns_cfg = cfg.get("dns")
    if isinstance(dns_cfg, dict) and isinstance(dns_cfg.get("servers"), list):
        for srv in dns_cfg["servers"]:
            if (
                isinstance(srv, dict)
                and srv.get("tag") != "direct-dns"
                and str(srv.get("type") or "").strip().lower() == "local"
            ):
                raise ValueError(
                    f"Refusing non-direct-dns server {srv.get('tag')!r} with type=local "
                    "(would bypass proxy or self-loop)"
                )
        existing_direct_idx = next(
            (
                idx
                for idx, srv in enumerate(dns_cfg["servers"])
                if isinstance(srv, dict) and srv.get("tag") == "direct-dns"
            ),
            None,
        )
        existing_direct = dns_cfg["servers"][existing_direct_idx] if existing_direct_idx is not None else None
        existing_direct_is_local = (
            isinstance(existing_direct, dict)
            and str(existing_direct.get("type") or "").strip().lower() == "local"
        )
        if clean_direct_dns and clean_direct_dns.lower() != "local":
            new_srv = dns_server("direct-dns", clean_direct_dns, None)
            if existing_direct_idx is not None:
                dns_cfg["servers"][existing_direct_idx] = new_srv
            else:
                dns_cfg["servers"].insert(0, new_srv)
        elif existing_direct is None or existing_direct_is_local:
            # Replace missing or `type=local` direct-dns so overwriting /etc/resolv.conf with
            # TUN_DNS never self-loops, while preserving custom baked servers (e.g. DoH).
            safe_srv = dns_server("direct-dns", fallback_bootstrap_ip, None)
            if existing_direct_idx is not None:
                dns_cfg["servers"][existing_direct_idx] = safe_srv
            else:
                dns_cfg["servers"].insert(0, safe_srv)
        # If direct-dns uses a domain hostname (e.g. https://dns.alidns.com/dns-query),
        # ensure an IP bootstrap-dns resolver exists so default_domain_resolver=direct-dns cannot deadlock.
        direct_srv = next(
            (srv for srv in dns_cfg["servers"] if isinstance(srv, dict) and srv.get("tag") == "direct-dns"),
            None,
        )
        direct_host = str(direct_srv.get("server") or "").strip() if isinstance(direct_srv, dict) else ""
        if isinstance(direct_srv, dict) and direct_host and not is_ip_address(direct_host):
            bootstrap_srv = _bootstrap_dns_entry(fallback_bootstrap_ip)
            replaced_bs = False
            for idx, srv in enumerate(dns_cfg["servers"]):
                if isinstance(srv, dict) and srv.get("tag") == "bootstrap-dns":
                    dns_cfg["servers"][idx] = bootstrap_srv
                    replaced_bs = True
                    break
            if not replaced_bs:
                dns_cfg["servers"].insert(0, bootstrap_srv)
            direct_srv["domain_resolver"] = "bootstrap-dns"

    clean_tun_addr = (tun_address or "").strip()
    if clean_tun_addr:
        tun_iface = ipaddress.ip_interface(clean_tun_addr)
        if tun_iface.version != 4:
            raise ValueError(f"Expected IPv4 TUN_ADDRESS CIDR, got: {clean_tun_addr!r}")

    inbounds = cfg.setdefault("inbounds", [])
    for ib in inbounds:
        if ib.get("type") == "tun":
            if clean_tun_addr:
                raw_addrs = ib.get("address") or []
                if isinstance(raw_addrs, str):
                    raw_addrs = [raw_addrs]
                new_addrs: list[str] = []
                replaced_v4 = False
                for item in raw_addrs:
                    text = str(item).strip()
                    if not text:
                        continue
                    try:
                        parsed_if = ipaddress.ip_interface(text)
                    except ValueError:
                        new_addrs.append(text)
                        continue
                    if parsed_if.version == 4:
                        if not replaced_v4:
                            new_addrs.append(clean_tun_addr)
                            replaced_v4 = True
                    else:
                        new_addrs.append(text)
                if not replaced_v4:
                    new_addrs.insert(0, clean_tun_addr)
                ib["address"] = new_addrs
            excludes = list(ib.get("route_exclude_address") or [])
            if lan_subnet and lan_subnet not in excludes:
                excludes.append(lan_subnet)
            if dind_enabled and dind_lan_subnet and dind_lan_subnet not in excludes:
                excludes.append(dind_lan_subnet)
            ib["route_exclude_address"] = excludes

    want_dind_dns = bool(dind_enabled and dind_gateway_ip and dind_gateway_ip != gateway_ip)
    if gateway_ip:
        existing_dns = next((ib for ib in inbounds if isinstance(ib, dict) and ib.get("tag") == "dns-in"), None)
        if existing_dns is not None:
            existing_dns["listen"] = gateway_ip
            existing_dns["listen_port"] = 53
        else:
            inbounds.append(dns_inbound(gateway_ip, tag="dns-in"))

    if want_dind_dns:
        existing_dind_dns = next((ib for ib in inbounds if isinstance(ib, dict) and ib.get("tag") == "dns-in-dind"), None)
        if existing_dind_dns is not None:
            existing_dind_dns["listen"] = dind_gateway_ip
            existing_dind_dns["listen_port"] = 53
        else:
            inbounds.append(dns_inbound(dind_gateway_ip, tag="dns-in-dind"))
    else:
        inbounds[:] = [ib for ib in inbounds if not (isinstance(ib, dict) and ib.get("tag") == "dns-in-dind")]

    route = cfg.setdefault("route", {})
    rules = list(route.get("rules") or [])
    if not want_dind_dns:
        cleaned_rules = []
        for r in rules:
            if not isinstance(r, dict):
                cleaned_rules.append(r)
                continue
            ib_val = r.get("inbound")
            if ib_val == "dns-in-dind":
                continue
            if isinstance(ib_val, list) and "dns-in-dind" in ib_val:
                remaining = [x for x in ib_val if x != "dns-in-dind"]
                if not remaining:
                    continue
                r = dict(r)
                r["inbound"] = remaining[0] if len(remaining) == 1 else remaining
            cleaned_rules.append(r)
        rules = cleaned_rules

    if gateway_ip and not any(
        isinstance(r, dict)
        and (
            r.get("inbound") == "dns-in"
            or (isinstance(r.get("inbound"), list) and "dns-in" in r.get("inbound"))
        )
        for r in rules
    ):
        rules.insert(0, {"inbound": "dns-in", "action": "hijack-dns"})
    if want_dind_dns:
        if not any(
            isinstance(r, dict)
            and (
                r.get("inbound") == "dns-in-dind"
                or (isinstance(r.get("inbound"), list) and "dns-in-dind" in r.get("inbound"))
            )
            for r in rules
        ):
            rules.insert(1, {"inbound": "dns-in-dind", "action": "hijack-dns"})

    direct_tags = {
        str(o.get("tag"))
        for o in outbounds
        if isinstance(o, dict) and o.get("type") == "direct" and o.get("tag")
    }
    direct_tag = next(
        (str(o.get("tag")) for o in outbounds if isinstance(o, dict) and o.get("type") == "direct" and o.get("tag")),
        "",
    )
    if not direct_tag:
        direct_tag = "direct"
        outbounds.append({"type": "direct", "tag": direct_tag})
    direct_tags.update({"direct", "internal-direct", direct_tag})

    def _is_unconditional_private_reject(rule: Any) -> bool:
        return (
            isinstance(rule, dict)
            and rule.get("ip_is_private") is True
            and rule.get("action") == "reject"
            and set(rule.keys()) <= {"ip_is_private", "action", "method"}
        )

    if allow_lan_cidrs_raw == UNSET_ALLOW_LAN_SENTINEL:
        allow_lan_cidrs_raw = None
    explicit_override = allow_lan_cidrs_raw is not None
    if direct_domain_keywords_raw == UNSET_DIRECT_KEYWORDS_SENTINEL:
        direct_domain_keywords_raw = None
    explicit_keywords_override = direct_domain_keywords_raw is not None
    override_keywords: list[str] = []
    if explicit_keywords_override:
        seen_kw: set[str] = set()
        for raw_kw in (direct_domain_keywords_raw or "").split(","):
            kw = raw_kw.strip()
            if kw and kw not in seen_kw:
                seen_kw.add(kw)
                override_keywords.append(kw)
    # Preserve baked-in private-CIDR policy on configs that already declare an unconditional
    # `ip_is_private: reject` rule (e.g. Mihomo configs built with --no-default-lan or
    # --no-default-internal), rather than fail-open re-enabling all RFC1918 + CGNAT CIDRs.
    had_explicit_private_reject = any(_is_unconditional_private_reject(r) for r in rules)
    if explicit_override:
        raw_parts = [p.strip() for p in (allow_lan_cidrs_raw or "").split(",") if p.strip()]
    elif had_explicit_private_reject:
        raw_parts = []
    else:
        raw_parts = list(DEFAULT_ALLOW_PRIVATE_CIDRS)

    allow_cidrs = _normalize_cidrs(raw_parts, strict_forbidden=explicit_override, require_internal=True)
    if dind_enabled and dind_ip:
        dind_cidr = str(ipaddress.ip_network(f"{dind_ip.strip()}/32", strict=False))
        if dind_cidr not in allow_cidrs:
            allow_cidrs.append(dind_cidr)

    excluded_subnets: set[str] = set()
    for raw_sub in (lan_subnet, dind_lan_subnet if dind_enabled else ""):
        if raw_sub and raw_sub.strip():
            try:
                excluded_subnets.add(str(ipaddress.ip_network(raw_sub.strip(), strict=False)))
            except ValueError:
                pass

    if explicit_keywords_override and isinstance(dns_cfg, dict):
        dns_matcher_keys = (
            "domain",
            "domain_suffix",
            "domain_regex",
            "geosite",
            "rule_set",
            "query_type",
            "ip_cidr",
            "source_ip_cidr",
            "inbound",
            "outbound",
            "clash_mode",
            "ip_is_private",
        )
        dns_rules = list(dns_cfg.get("rules") or [])
        cleaned_dns_rules: list[dict[str, Any]] = []
        for dr in dns_rules:
            if not isinstance(dr, dict):
                continue
            if dr.get("server") == "direct-dns" and "domain_keyword" in dr:
                dr = dict(dr)
                dr.pop("domain_keyword", None)
                if not any(k in dr for k in dns_matcher_keys):
                    continue
            cleaned_dns_rules.append(dr)
        if override_keywords:
            cleaned_dns_rules.append({"domain_keyword": override_keywords, "server": "direct-dns"})
        if cleaned_dns_rules:
            dns_cfg["rules"] = cleaned_dns_rules
        else:
            dns_cfg.pop("rules", None)

    filtered_rules: list[dict[str, Any]] = []
    existing_direct_cidrs: set[str] = set()
    for r in rules:
        if not isinstance(r, dict):
            continue
        outbound = r.get("outbound")
        is_direct_rule = outbound in direct_tags

        if explicit_keywords_override and is_direct_rule and "domain_keyword" in r:
            r = dict(r)
            r.pop("domain_keyword", None)
            if not any(k in r for k in ("domain", "domain_suffix", "domain_regex", "ip_cidr")):
                continue

        # Never allow unscoped localhost direct route rules to bypass proxy for arbitrary public IPs.
        if is_direct_rule and not r.get("ip_is_private") and ("domain" in r or "domain_suffix" in r):
            r = dict(r)
            dropped_all_dom = False
            for dom_key in ("domain", "domain_suffix"):
                if dom_key in r:
                    doms = r[dom_key] if isinstance(r[dom_key], list) else [r[dom_key]]
                    kept_doms = [d for d in doms if not _is_localhost_domain(str(d))]
                    if kept_doms:
                        r[dom_key] = kept_doms
                    else:
                        r.pop(dom_key, None)
                        dropped_all_dom = True
            if dropped_all_dom and not any(k in r for k in ("domain", "domain_suffix", "domain_keyword", "domain_regex", "ip_cidr")):
                continue

        if is_direct_rule and "ip_cidr" in r:
            # When CAC_ALLOW_LAN_CIDRS is explicitly set, replace all baked-in direct ip_cidr rules.
            if explicit_override:
                continue
            raw_cidrs = r["ip_cidr"] if isinstance(r["ip_cidr"], list) else [r["ip_cidr"]]
            kept: list[str] = []
            for item in raw_cidrs:
                try:
                    net = ipaddress.ip_network(str(item).strip(), strict=False)
                except ValueError:
                    continue
                if not is_internal_direct_cidr(net):
                    continue
                norm = str(net)
                if norm in excluded_subnets:
                    continue
                if norm not in kept:
                    kept.append(norm)
            if not kept:
                continue
            r = dict(r)
            r["ip_cidr"] = kept
            existing_direct_cidrs.update(kept)

        # Never allow ip_is_private direct rules (including legacy sniff-spoofable
        # domain + ip_is_private -> internal-direct rules) to bypass the IP CIDR allowlist.
        if r.get("ip_is_private") is True and is_direct_rule:
            continue

        filtered_rules.append(r)

    domain_rule_keys = ("domain", "domain_suffix", "domain_keyword", "domain_regex")

    def _is_pure_domain_direct(rule: dict[str, Any]) -> bool:
        return (
            rule.get("outbound") in direct_tags
            and any(k in rule for k in domain_rule_keys)
            and "ip_cidr" not in rule
        )

    # Ensure unconditional ip_is_private: reject exists AND precedes ALL pure domain-matching
    # direct rules (domain, domain_suffix, domain_keyword, domain_regex) while remaining AFTER
    # approved direct ip_cidr rules.
    reject_idx = next(
        (i for i, r in enumerate(filtered_rules) if _is_unconditional_private_reject(r)),
        None,
    )
    if reject_idx is None:
        last_direct_cidr_idx = max(
            (i for i, r in enumerate(filtered_rules) if r.get("outbound") in direct_tags and "ip_cidr" in r),
            default=-1,
        )
        if last_direct_cidr_idx >= 0:
            reject_idx = last_direct_cidr_idx + 1
        else:
            reject_idx = next(
                (i for i, r in enumerate(filtered_rules) if _is_pure_domain_direct(r)),
                len(filtered_rules),
            )
        filtered_rules.insert(reject_idx, {"ip_is_private": True, "action": "reject"})

    # Relocate any pure domain-matching direct rules that preceded ip_is_private: reject so
    # sniffed TLS SNI / HTTP Host headers can never bypass private-LAN blocking.
    pre_reject_domain_direct: list[dict[str, Any]] = []
    reordered: list[dict[str, Any]] = []
    for i, r in enumerate(filtered_rules):
        if i < reject_idx and _is_pure_domain_direct(r):
            pre_reject_domain_direct.append(r)
        else:
            reordered.append(r)
    reject_idx -= len(pre_reject_domain_direct)
    if pre_reject_domain_direct:
        reordered[reject_idx + 1 : reject_idx + 1] = pre_reject_domain_direct
    filtered_rules = reordered

    if explicit_keywords_override and override_keywords:
        # Append direct domain_keyword rule at the end so it NEVER shadows Mihomo policy
        # or user REJECT rules (matching mihomo.py build_config ordering).
        filtered_rules.append({"domain_keyword": override_keywords, "outbound": direct_tag})

    # Scope route sniffing cleanly while preserving custom port-specific sniff rules and
    # ensuring every sniff-dependent domain rule (including pre-private domain REJECT/proxy
    # policies in custom/legacy baked configs) sits AFTER domain sniffing:
    # 1) Preamble: UDP QUIC/STUN reject -> scoped DNS sniff (UDP + TCP/53, 50ms) -> hijack-dns.
    # 2) Domain sniff: only strip our own generated/unscoped sniffers (never custom port-specific
    #    sniffers); place DOMAIN_SNIFF_RULE after ip_is_private: reject when all domain rules follow
    #    it, or immediately before the earliest pre-private domain rule when one exists.
    needs_domain_sniff = any(
        isinstance(r, dict) and any(k in r for k in domain_rule_keys)
        for r in filtered_rules
    )

    def _is_generated_sniff_rule(rule: Any) -> bool:
        if not isinstance(rule, dict) or rule.get("action") != "sniff":
            return False
        keys = set(rule.keys())
        # Legacy catch-all {"action": "sniff"} or {"action": "sniff", "timeout": ...}
        if keys <= {"action", "timeout"}:
            return True
        # Exact match for our managed DNS or domain sniff rules (possibly with tuned timeout).
        if rule in DNS_SNIFF_RULES or rule == DOMAIN_SNIFF_RULE:
            return True
        if keys <= {"action", "sniffer", "network", "port", "timeout"}:
            sniffer = rule.get("sniffer")
            port = rule.get("port")
            if sniffer == ["dns"] and (port is None or port == 53):
                return True
            if sniffer == ["http", "tls"] and port is None and rule.get("network") == "tcp":
                return True
        return False

    filtered_rules = [r for r in filtered_rules if not _is_generated_sniff_rule(r)]
    dns_hijack_idx = next(
        (i for i, r in enumerate(filtered_rules) if isinstance(r, dict) and r.get("protocol") == "dns" and r.get("action") == "hijack-dns"),
        None,
    )
    udp_reject_idx = next(
        (i for i, r in enumerate(filtered_rules) if isinstance(r, dict) and r.get("action") == "reject" and r.get("network") == "udp"),
        None,
    )
    if dns_hijack_idx is not None and udp_reject_idx is not None and udp_reject_idx > dns_hijack_idx:
        udp_rule = filtered_rules.pop(udp_reject_idx)
        filtered_rules.insert(dns_hijack_idx, udp_rule)
        dns_hijack_idx += 1
    if dns_hijack_idx is not None:
        filtered_rules[dns_hijack_idx:dns_hijack_idx] = [dict(r) for r in DNS_SNIFF_RULES]

    reject_idx = next(
        (i for i, r in enumerate(filtered_rules) if _is_unconditional_private_reject(r)),
        len(filtered_rules),
    )
    missing_allow = [c for c in allow_cidrs if c not in existing_direct_cidrs]
    if missing_allow:
        filtered_rules.insert(reject_idx, {"ip_cidr": missing_allow, "outbound": direct_tag})
        reject_idx += 1
    if needs_domain_sniff:
        earliest_pre_private_domain_idx = next(
            (
                i
                for i, r in enumerate(filtered_rules[:reject_idx])
                if isinstance(r, dict) and any(k in r for k in domain_rule_keys)
            ),
            None,
        )
        if earliest_pre_private_domain_idx is not None:
            filtered_rules.insert(earliest_pre_private_domain_idx, dict(DOMAIN_SNIFF_RULE))
        elif reject_idx < len(filtered_rules):
            filtered_rules.insert(reject_idx + 1, dict(DOMAIN_SNIFF_RULE))

    # Ensure cloud IMDS & link-local ranges (169.254.0.0/16, fe80::/10, 100.100.100.200/32,
    # and IPv4-mapped IPv6 forms) are rejected immediately after the sniff/hijack-dns/UDP-reject
    # preamble and BEFORE ALL routing rules (including Mihomo pre_internal_rules, direct CIDRs,
    # and unconditional private-IP reject).
    imds_rule = {"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"}
    legacy_imds_rule = {"ip_cidr": [ALIBABA_IMDS_CIDR], "action": "reject"}
    filtered_rules = [r for r in filtered_rules if r != imds_rule and r != legacy_imds_rule]

    def _is_preamble_rule(rule: dict[str, Any]) -> bool:
        action = rule.get("action")
        if action in {"hijack-dns", "sniff"}:
            return True
        if action == "reject" and rule.get("network") == "udp":
            return True
        return False

    preamble_end = 0
    while preamble_end < len(filtered_rules) and _is_preamble_rule(filtered_rules[preamble_end]):
        preamble_end += 1
    filtered_rules.insert(preamble_end, imds_rule)

    # Post-patch fail-closed security order check: IMDS reject precedes all routing rules, and
    # no pure domain-matching direct rule may precede unconditional ip_is_private: reject.
    final_reject_idx = next(
        (i for i, r in enumerate(filtered_rules) if _is_unconditional_private_reject(r)),
        None,
    )
    if final_reject_idx is None:
        raise ValueError("patched sing-box config is missing unconditional ip_is_private reject rule")
    for idx, rule in enumerate(filtered_rules):
        if idx < preamble_end and ("outbound" in rule or rule.get("ip_is_private") is True):
            raise ValueError("patched sing-box config has routing rule ahead of IMDS reject")
        if idx < final_reject_idx and _is_pure_domain_direct(rule):
            raise ValueError("patched sing-box config has pure domain direct rule ahead of ip_is_private reject")

    route["rules"] = filtered_rules

    with open(path, "w", encoding="utf-8") as fh:
        json.dump(cfg, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
