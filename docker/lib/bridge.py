#!/usr/bin/env python3
"""Proxy-bridge config entry point.

Turn an arbitrary PROXY_URI supported by sing-box into a local authenticated
mixed inbound that child containers can consume via standard HTTP/SOCKS URLs.
"""

from __future__ import annotations

import os
import sys

from .config import DEFAULT_DIRECT_DOMAIN_KEYWORDS, resolve_local_proxy_host, split_csv
from .protocols import parse
from .singbox import render_proxy_bridge_json


def main() -> None:
    uri = os.environ.get("PROXY_URI", "").strip()
    if not uri:
        print("Error: PROXY_URI is required.", file=sys.stderr)
        sys.exit(1)

    username = os.environ.get("CAC_CHILD_PROXY_BRIDGE_USER", "").strip()
    password = os.environ.get("CAC_CHILD_PROXY_BRIDGE_PASSWORD", "").strip()
    if not username or not password:
        print("Error: bridge auth credentials are required.", file=sys.stderr)
        sys.exit(1)

    listen_address = os.environ.get("CAC_CHILD_PROXY_BRIDGE_LISTEN", "0.0.0.0").strip() or "0.0.0.0"
    listen_port = int(os.environ.get("CAC_CHILD_PROXY_BRIDGE_PORT", "17891"))
    direct_dns_server = (
        os.environ.get("CAC_CHILD_PROXY_BRIDGE_DNS_SERVER", "").strip()
        or os.environ.get("CAC_DIRECT_DNS_SERVER", "").strip()
        or "127.0.0.11"
    )
    if "CAC_DIRECT_DOMAIN_KEYWORDS" in os.environ:
        raw_direct_keywords = os.environ["CAC_DIRECT_DOMAIN_KEYWORDS"]
    else:
        raw_direct_keywords = DEFAULT_DIRECT_DOMAIN_KEYWORDS
    direct_domain_keywords = split_csv(raw_direct_keywords)

    proxy = parse(uri)
    proxy.server = resolve_local_proxy_host(proxy.server)
    print(
        render_proxy_bridge_json(
            proxy,
            listen_address=listen_address,
            listen_port=listen_port,
            username=username,
            password=password,
            direct_dns_server=direct_dns_server,
            direct_domain_keywords=direct_domain_keywords,
        )
    )


if __name__ == "__main__":
    main()
