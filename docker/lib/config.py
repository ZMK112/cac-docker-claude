#!/usr/bin/env python3
"""CCImage config entry point.

Read PROXY_URI from environment, generate sing-box JSON to stdout.
"""

from __future__ import annotations

import ipaddress
import os
import socket
import sys

from .protocols import parse
from .singbox import (
    DEFAULT_ALLOW_PRIVATE_CIDRS,
    UNSET_ALLOW_LAN_SENTINEL,
    UNSET_DIRECT_KEYWORDS_SENTINEL,
    render_json,
)


DEFAULT_DIRECT_DOMAIN_KEYWORDS = "akamai-access.com,timeresearch,rockbund"


def split_csv(raw: str) -> list[str]:
    result: list[str] = []
    for item in raw.split(","):
        item = item.strip()
        if item:
            result.append(item)
    return result


def _is_in_etc_hosts(hostname: str) -> bool:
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


def resolve_local_proxy_host(server: str) -> str:
    """Resolve /etc/hosts-only local aliases (like host.docker.internal) to IPv4.

    External domains are left intact so sing-box resolves them dynamically via
    domain_resolver (direct-dns).
    """
    host = (server or "").strip()
    if not host:
        return host
    try:
        ipaddress.ip_address(host)
        return host
    except ValueError:
        pass
    if _is_in_etc_hosts(host):
        try:
            return socket.gethostbyname(host)
        except OSError:
            return host
    return host


def main() -> None:
    uri = os.environ.get("PROXY_URI", "").strip()
    if not uri:
        print("Error: PROXY_URI is required.", file=sys.stderr)
        sys.exit(1)

    proxy = parse(uri)
    proxy.server = resolve_local_proxy_host(proxy.server)
    dns = os.environ.get("DNS_SERVER", "https://1.1.1.1/dns-query")
    direct_dns = os.environ.get("CAC_DIRECT_DNS_SERVER", "").strip() or "127.0.0.11"
    bootstrap_dns = os.environ.get("CAC_BOOTSTRAP_DNS_SERVER", "").strip() or "127.0.0.11"
    raw_env_direct_keywords = os.environ.get("CAC_DIRECT_DOMAIN_KEYWORDS")
    if raw_env_direct_keywords is not None and raw_env_direct_keywords != UNSET_DIRECT_KEYWORDS_SENTINEL:
        raw_direct_keywords = raw_env_direct_keywords
    else:
        raw_direct_keywords = DEFAULT_DIRECT_DOMAIN_KEYWORDS
    direct_keywords = split_csv(raw_direct_keywords)
    tun_addr = os.environ.get("TUN_ADDRESS", "198.18.0.1/30")
    tun_mtu = int(os.environ.get("TUN_MTU", "9000"))
    gateway_listen_ip = os.environ.get("CAC_GATEWAY_IP", "").strip()
    lan_subnet = os.environ.get("CAC_LAN_SUBNET", "").strip()
    dind_enabled = os.environ.get("CAC_ENABLE_DIND", "0").strip() == "1"
    dind_gateway_ip = os.environ.get("CAC_DIND_GATEWAY_IP", "").strip() if dind_enabled else ""
    dind_lan_subnet = os.environ.get("CAC_DIND_LAN_SUBNET", "").strip() if dind_enabled else ""
    dind_ip = os.environ.get("CAC_DIND_IP", "").strip() if dind_enabled else ""
    raw_env_allow_lan = os.environ.get("CAC_ALLOW_LAN_CIDRS")
    if raw_env_allow_lan is not None and raw_env_allow_lan != UNSET_ALLOW_LAN_SENTINEL:
        raw_allow_lan_cidrs = raw_env_allow_lan
    else:
        raw_allow_lan_cidrs = ",".join(DEFAULT_ALLOW_PRIVATE_CIDRS)
    allow_private_cidrs = split_csv(raw_allow_lan_cidrs)
    print(render_json(
        proxy,
        dns_server=dns,
        direct_dns_server=direct_dns,
        direct_domain_keywords=direct_keywords,
        tun_address=tun_addr,
        tun_mtu=tun_mtu,
        gateway_listen_ip=gateway_listen_ip,
        lan_subnet=lan_subnet,
        allow_private_cidrs=allow_private_cidrs,
        dind_gateway_listen_ip=dind_gateway_ip,
        dind_lan_subnet=dind_lan_subnet,
        dind_ip=dind_ip,
        bootstrap_dns_server=bootstrap_dns,
    ))


if __name__ == "__main__":
    main()
