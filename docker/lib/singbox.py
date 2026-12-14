"""Generate sing-box JSON configuration from ProxyConfig + environment parameters."""

from __future__ import annotations

import ipaddress
import json
import os
import sys
from typing import Any
from urllib.parse import urlparse

from .protocols import ProxyConfig

LINK_LOCAL_V4_NET = ipaddress.ip_network("169.254.0.0/16")
LINK_LOCAL_V6_NET = ipaddress.ip_network("fe80::/10")

DEFAULT_ALLOW_PRIVATE_CIDRS: tuple[str, ...] = (
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "100.64.0.0/10",
)

# Sentinel passed by docker-compose.yml when CAC_ALLOW_LAN_CIDRS is unset on the host,
# allowing net-entrypoint/config.py to distinguish "unset (use defaults & keep safe baked-in CIDRs)"
# from explicit empty CAC_ALLOW_LAN_CIDRS="" (block all private LANs).
UNSET_ALLOW_LAN_SENTINEL = "__CAC_UNSET__"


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
        "dns": dns_section(dns_server, direct_dns_server, direct_domain_keywords),
        "inbounds": inbounds,
        "outbounds": [build_outbound(proxy), {"type": "direct", "tag": "direct"}],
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


def dns_server(tag: str, server: str, detour: str | None) -> dict[str, Any]:
    if server == "local":
        return {"type": "local", "tag": tag}

    parsed = urlparse(server if "://" in server else f"udp://{server}")
    server_type = parsed.scheme.lower()
    if server_type not in {"udp", "tcp", "tls", "quic", "https", "h3"}:
        raise ValueError(f"Unsupported DNS server scheme: {server_type}")

    default_ports = {"udp": 53, "tcp": 53, "tls": 853, "quic": 853, "https": 443, "h3": 443}
    host = parsed.hostname or ""
    item: dict[str, Any] = {
        "type": server_type,
        "tag": tag,
        "server": host,
        "server_port": parsed.port or default_ports[server_type],
    }
    if server_type in {"https", "h3"}:
        item["path"] = parsed.path or "/dns-query"
    if host and tag != "direct-dns" and not is_ip_address(host):
        item["domain_resolver"] = "direct-dns"
    if detour:
        item["detour"] = detour
    return item


def dns_section(
    server: str,
    direct_server: str,
    direct_domain_keywords: list[str],
    *,
    final_policy: str = "proxy",
    internal_domains: list[str] | None = None,
) -> dict[str, Any]:
    servers = [
        dns_server("direct-dns", direct_server, None),
        dns_server("remote-dns", server, final_policy),
    ]
    dns: dict[str, Any] = {
        "servers": servers,
        "final": "remote-dns",
        "strategy": "ipv4_only",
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
    }


def is_forbidden_direct_cidr(net: ipaddress.IPv4Network | ipaddress.IPv6Network) -> bool:
    """Return True if *net* overlaps link-local metadata space or matches all traffic (/0)."""
    if net.prefixlen == 0:
        return True
    if isinstance(net, ipaddress.IPv4Network):
        return net.overlaps(LINK_LOCAL_V4_NET)
    return net.overlaps(LINK_LOCAL_V6_NET)


def _normalize_cidrs(cidrs: list[str] | None, *, strict_forbidden: bool = True) -> list[str]:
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
        norm = str(net)
        if norm not in seen:
            seen.add(norm)
            result.append(norm)
    return result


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
        {"action": "sniff"},
        {"protocol": "dns", "action": "hijack-dns"},
        # Reject QUIC/HTTP3 (forces clean TCP HTTPS over proxy) and STUN/WebRTC probing ports.
        {"network": "udp", "port": [443, 3478, 3479, 5349, 19302], "action": "reject"},
    ])
    if allow_private_cidrs is None:
        allowed_cidrs = _normalize_cidrs(list(DEFAULT_ALLOW_PRIVATE_CIDRS))
    else:
        allowed_cidrs = _normalize_cidrs(allow_private_cidrs)
    if dind_ip:
        dind_cidr = str(ipaddress.ip_network(f"{dind_ip.strip()}/32", strict=False))
        if dind_cidr not in allowed_cidrs:
            allowed_cidrs.append(dind_cidr)
    if allowed_cidrs:
        rules.append({"ip_cidr": allowed_cidrs, "outbound": "direct"})
    # Reject unapproved private/link-local (e.g. 169.254.0.0/16 metadata) targets by default.
    rules.append({"ip_is_private": True, "action": "reject"})
    if direct_domain_keywords:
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


def apply_transport(out: dict[str, Any], p: ProxyConfig) -> None:
    transport = p.extra.get("transport", "tcp")
    if not transport or transport == "tcp":
        return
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
        if isinstance(headers, dict) and headers:
            outbound_transport["headers"] = {str(k): str(v) for k, v in headers.items()}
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
            outbound_transport["headers"] = {str(k): str(v) for k, v in headers.items()}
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
) -> dict[str, Any]:
    builder = _OUTBOUND_BUILDERS.get(proxy.type)
    if not builder:
        raise ValueError(f"Unsupported proxy type for sing-box: {proxy.type}")
    out = builder(proxy, tag)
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
    return {
        "type": "shadowsocks",
        "tag": tag,
        "server": p.server,
        "server_port": p.port,
        "method": p.method,
        "password": p.password,
    }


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
) -> None:
    """Normalize a pre-rendered (base64 Mihomo) sing-box JSON config for gateway use.

    Ensures LAN/DinD DNS inbounds, TUN route exclusions, safe direct-CIDR allowlisting
    (revoking stale baked-in CIDRs when CAC_ALLOW_LAN_CIDRS is explicitly overridden),
    link-local metadata (169.254.0.0/16) stripping, localhost route-bypass removal,
    and strict placement of ip_is_private: reject BEFORE any domain_keyword rule.
    """
    with open(path, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    inbounds = cfg.setdefault("inbounds", [])
    for ib in inbounds:
        if ib.get("type") == "tun":
            excludes = list(ib.get("route_exclude_address") or [])
            if lan_subnet and lan_subnet not in excludes:
                excludes.append(lan_subnet)
            if dind_enabled and dind_lan_subnet and dind_lan_subnet not in excludes:
                excludes.append(dind_lan_subnet)
            ib["route_exclude_address"] = excludes

    if gateway_ip and not any(ib.get("tag") == "dns-in" for ib in inbounds):
        inbounds.append(dns_inbound(gateway_ip, tag="dns-in"))

    if (
        dind_enabled
        and dind_gateway_ip
        and dind_gateway_ip != gateway_ip
        and not any(ib.get("tag") == "dns-in-dind" for ib in inbounds)
    ):
        inbounds.append(dns_inbound(dind_gateway_ip, tag="dns-in-dind"))

    route = cfg.setdefault("route", {})
    rules = list(route.get("rules") or [])
    if gateway_ip and not any(
        r.get("inbound") == "dns-in"
        or (isinstance(r.get("inbound"), list) and "dns-in" in r.get("inbound"))
        for r in rules
    ):
        rules.insert(0, {"inbound": "dns-in", "action": "hijack-dns"})
    if dind_enabled and dind_gateway_ip and dind_gateway_ip != gateway_ip:
        if not any(
            r.get("inbound") == "dns-in-dind"
            or (isinstance(r.get("inbound"), list) and "dns-in-dind" in r.get("inbound"))
            for r in rules
        ):
            rules.insert(1, {"inbound": "dns-in-dind", "action": "hijack-dns"})

    direct_tags = {
        str(o.get("tag"))
        for o in cfg.get("outbounds", [])
        if isinstance(o, dict) and o.get("type") == "direct" and o.get("tag")
    }
    direct_tag = next(
        (str(o.get("tag")) for o in cfg.get("outbounds", []) if isinstance(o, dict) and o.get("type") == "direct" and o.get("tag")),
        "direct",
    )
    direct_tags.update({"direct", "internal-direct"})

    if allow_lan_cidrs_raw == UNSET_ALLOW_LAN_SENTINEL:
        allow_lan_cidrs_raw = None
    explicit_override = allow_lan_cidrs_raw is not None
    if explicit_override:
        raw_parts = [p.strip() for p in (allow_lan_cidrs_raw or "").split(",") if p.strip()]
    else:
        raw_parts = list(DEFAULT_ALLOW_PRIVATE_CIDRS)

    allow_cidrs = _normalize_cidrs(raw_parts, strict_forbidden=False)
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

    filtered_rules: list[dict[str, Any]] = []
    existing_direct_cidrs: set[str] = set()
    for r in rules:
        if not isinstance(r, dict):
            continue
        outbound = r.get("outbound")
        is_direct_rule = outbound in direct_tags

        # Never allow unscoped localhost direct route rules to bypass proxy for arbitrary public IPs.
        if is_direct_rule and "domain" in r and not r.get("ip_is_private"):
            doms = r["domain"] if isinstance(r["domain"], list) else [r["domain"]]
            kept_doms = [d for d in doms if not _is_localhost_domain(str(d))]
            if not kept_doms:
                continue
            r = dict(r)
            r["domain"] = kept_doms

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
                if is_forbidden_direct_cidr(net):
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

        if r.get("ip_is_private") is True and is_direct_rule and "domain" not in r:
            continue

        filtered_rules.append(r)

    # Ensure ip_is_private: reject exists AND precedes any domain_keyword direct rule.
    reject_idx = next(
        (i for i, r in enumerate(filtered_rules) if r.get("ip_is_private") is True and r.get("action") == "reject"),
        None,
    )
    first_kw_idx = next(
        (i for i, r in enumerate(filtered_rules) if "domain_keyword" in r and r.get("outbound") in direct_tags),
        len(filtered_rules),
    )
    if reject_idx is None:
        filtered_rules.insert(first_kw_idx, {"ip_is_private": True, "action": "reject"})
        reject_idx = first_kw_idx
    elif reject_idx > first_kw_idx:
        reject_rule = filtered_rules.pop(reject_idx)
        filtered_rules.insert(first_kw_idx, reject_rule)
        reject_idx = first_kw_idx

    missing_allow = [c for c in allow_cidrs if c not in existing_direct_cidrs]
    if missing_allow:
        filtered_rules.insert(reject_idx, {"ip_cidr": missing_allow, "outbound": direct_tag})

    route["rules"] = filtered_rules

    with open(path, "w", encoding="utf-8") as fh:
        json.dump(cfg, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
