#!/usr/bin/env python3
"""CCImage config entry point.

Read PROXY_URI from environment, generate sing-box JSON to stdout.
"""

from __future__ import annotations

import ipaddress
import json
import os
import socket
import sys
import tempfile
from typing import Any

from .dns_probe import (
    DEFAULT_AUTO_HIJACK_MAX_RTT_MS,
    DEFAULT_HIJACK_DNS_SERVER,
    DEFAULT_PROBE_TIMEOUT_S,
    DEFAULT_REMOTE_DNS_SERVER,
    VALID_PROXY_DNS_MODES,
    is_local_smart_proxy_candidate,
    probe_direct_dns_fakeip,
    probe_proxy_dns_hijack,
    sanitize_dns_display,
)
from .protocols import ProxyConfig, parse
from .singbox import (
    DEFAULT_ALLOW_PRIVATE_CIDRS,
    UNSET_ALLOW_LAN_SENTINEL,
    UNSET_DIRECT_KEYWORDS_SENTINEL,
    render_json,
)


DEFAULT_DIRECT_DOMAIN_KEYWORDS = ""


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


def _parse_float_env(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        val = float(raw)
    except ValueError:
        return default
    return val if val > 0 else default


def resolve_remote_dns(
    proxy: ProxyConfig,
    *,
    raw_server: str = "",
    configured_dns: str = "",
    mode: str = "auto",
    hijack_server: str = DEFAULT_HIJACK_DNS_SERVER,
    probe_enabled: bool = False,
    probe_timeout_s: float = DEFAULT_PROBE_TIMEOUT_S,
    auto_max_rtt_ms: float = DEFAULT_AUTO_HIJACK_MAX_RTT_MS,
) -> tuple[str, dict[str, Any]]:
    """Determine effective remote-dns server and non-secret metadata without weakening detour=proxy."""
    norm_mode = (mode or "auto").strip().lower() or "auto"
    if norm_mode not in VALID_PROXY_DNS_MODES:
        raise ValueError(
            f"Invalid CAC_PROXY_DNS_MODE={mode!r} (expected one of: {', '.join(VALID_PROXY_DNS_MODES)})"
        )

    clean_dns = (configured_dns or "").strip()
    clean_hijack = (hijack_server or "").strip() or DEFAULT_HIJACK_DNS_SERVER
    is_custom_dns = bool(clean_dns) and clean_dns != DEFAULT_REMOTE_DNS_SERVER

    # Preserve any explicit custom DNS_SERVER unless the user explicitly forced hijack mode.
    if is_custom_dns and norm_mode != "hijack":
        return clean_dns, {
            "remote_dns_configured_mode": norm_mode,
            "remote_dns_mode": "custom",
            "remote_dns_server": sanitize_dns_display(clean_dns),
            "remote_dns_fallback_reason": "",
            "remote_dns_probe_ms": "",
        }

    if norm_mode == "doh":
        effective = clean_dns or DEFAULT_REMOTE_DNS_SERVER
        return effective, {
            "remote_dns_configured_mode": "doh",
            "remote_dns_mode": "doh",
            "remote_dns_server": sanitize_dns_display(effective),
            "remote_dns_fallback_reason": "",
            "remote_dns_probe_ms": "",
        }

    is_local_candidate = is_local_smart_proxy_candidate(proxy, raw_server=raw_server)
    if not is_local_candidate:
        if norm_mode == "auto":
            return DEFAULT_REMOTE_DNS_SERVER, {
                "remote_dns_configured_mode": "auto",
                "remote_dns_mode": "doh",
                "remote_dns_server": sanitize_dns_display(DEFAULT_REMOTE_DNS_SERVER),
                "remote_dns_fallback_reason": "",
                "remote_dns_probe_ms": "",
            }
        # Explicit hijack mode on a remote or non-SOCKS5/HTTP proxy:
        if proxy.type not in {"socks5", "http"} or proxy.tls:
            return DEFAULT_REMOTE_DNS_SERVER, {
                "remote_dns_configured_mode": "hijack",
                "remote_dns_mode": "doh",
                "remote_dns_server": sanitize_dns_display(DEFAULT_REMOTE_DNS_SERVER),
                "remote_dns_fallback_reason": f"hijack mode requires plaintext socks5/http proxy (got {proxy.type})",
                "remote_dns_probe_ms": "",
            }

    if not probe_enabled:
        if norm_mode == "hijack":
            return clean_hijack, {
                "remote_dns_configured_mode": "hijack",
                "remote_dns_mode": "hijack",
                "remote_dns_server": sanitize_dns_display(clean_hijack),
                "remote_dns_fallback_reason": "",
                "remote_dns_probe_ms": "",
            }
        return DEFAULT_REMOTE_DNS_SERVER, {
            "remote_dns_configured_mode": "auto",
            "remote_dns_mode": "doh",
            "remote_dns_server": sanitize_dns_display(DEFAULT_REMOTE_DNS_SERVER),
            "remote_dns_fallback_reason": "",
            "remote_dns_probe_ms": "",
        }

    probe = probe_proxy_dns_hijack(
        proxy,
        hijack_server=clean_hijack,
        mode=norm_mode,
        timeout=probe_timeout_s,
        auto_max_rtt_ms=auto_max_rtt_ms,
    )
    probe_ms_str = "" if probe.get("probe_ms") is None else f"{probe['probe_ms']}"
    if probe.get("ok"):
        return clean_hijack, {
            "remote_dns_configured_mode": norm_mode,
            "remote_dns_mode": "hijack",
            "remote_dns_server": sanitize_dns_display(clean_hijack),
            "remote_dns_fallback_reason": "",
            "remote_dns_probe_ms": probe_ms_str,
        }

    return DEFAULT_REMOTE_DNS_SERVER, {
        "remote_dns_configured_mode": norm_mode,
        "remote_dns_mode": "doh",
        "remote_dns_server": sanitize_dns_display(DEFAULT_REMOTE_DNS_SERVER),
        "remote_dns_fallback_reason": str(probe.get("reason") or "upstream port 53 probe failed"),
        "remote_dns_probe_ms": probe_ms_str,
    }


def _write_dns_meta(path: str, meta: dict[str, Any]) -> None:
    target = (path or "").strip()
    if not target:
        return
    parent = os.path.dirname(os.path.abspath(target))
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".dns-meta.", dir=parent)
    try:
        os.fchmod(fd, 0o644)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(meta, fh, ensure_ascii=False, sort_keys=True)
            fh.write("\n")
        os.replace(tmp_path, target)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def main() -> None:
    uri = os.environ.get("PROXY_URI", "").strip()
    if not uri:
        print("Error: PROXY_URI is required.", file=sys.stderr)
        sys.exit(1)

    proxy = parse(uri)
    raw_server = proxy.server
    proxy.server = resolve_local_proxy_host(proxy.server)
    configured_dns = os.environ.get("DNS_SERVER", "").strip()
    dns_mode = os.environ.get("CAC_PROXY_DNS_MODE", "auto").strip() or "auto"
    hijack_dns = os.environ.get("CAC_PROXY_DNS_HIJACK_SERVER", "").strip() or DEFAULT_HIJACK_DNS_SERVER
    probe_enabled = os.environ.get("CAC_PROXY_DNS_PROBE", "0").strip() == "1"
    probe_timeout_s = _parse_float_env("CAC_PROXY_DNS_PROBE_TIMEOUT", DEFAULT_PROBE_TIMEOUT_S)
    auto_max_rtt_ms = _parse_float_env("CAC_PROXY_DNS_AUTO_MAX_RTT_MS", DEFAULT_AUTO_HIJACK_MAX_RTT_MS)

    dns, dns_meta = resolve_remote_dns(
        proxy,
        raw_server=raw_server,
        configured_dns=configured_dns,
        mode=dns_mode,
        hijack_server=hijack_dns,
        probe_enabled=probe_enabled,
        probe_timeout_s=probe_timeout_s,
        auto_max_rtt_ms=auto_max_rtt_ms,
    )

    direct_dns = os.environ.get("CAC_DIRECT_DNS_SERVER", "").strip() or "127.0.0.11"
    bootstrap_dns = os.environ.get("CAC_BOOTSTRAP_DNS_SERVER", "").strip() or "127.0.0.11"
    raw_env_direct_keywords = os.environ.get("CAC_DIRECT_DOMAIN_KEYWORDS")
    if raw_env_direct_keywords is not None and raw_env_direct_keywords != UNSET_DIRECT_KEYWORDS_SENTINEL:
        raw_direct_keywords = raw_env_direct_keywords
    else:
        raw_direct_keywords = DEFAULT_DIRECT_DOMAIN_KEYWORDS
    direct_keywords = split_csv(raw_direct_keywords)

    direct_fakeip = False
    direct_fakeip_detail = ""
    if probe_enabled and direct_keywords:
        fakeip_res = probe_direct_dns_fakeip(
            direct_dns,
            bootstrap_dns_server=bootstrap_dns,
            timeout=0.5,
        )
        if fakeip_res.get("fakeip"):
            direct_fakeip = True
            direct_fakeip_detail = str(fakeip_res.get("reason") or "direct-dns returned 198.18.0.0/15 FakeIP")

    dns_meta.update({
        "direct_dns_server": sanitize_dns_display(direct_dns),
        "direct_dns_fakeip": direct_fakeip,
        "direct_dns_fakeip_detail": direct_fakeip_detail,
    })

    meta_out = os.environ.get("CAC_DNS_META_OUT", "").strip()
    if meta_out:
        _write_dns_meta(meta_out, dns_meta)

    if probe_enabled:
        mode_lbl = dns_meta["remote_dns_mode"]
        cfg_lbl = dns_meta["remote_dns_configured_mode"]
        srv_lbl = dns_meta["remote_dns_server"]
        pms = dns_meta["remote_dns_probe_ms"]
        fb = dns_meta["remote_dns_fallback_reason"]
        if mode_lbl == "hijack":
            extra = f"; probe={pms}ms" if pms else ""
            print(
                f"Gateway remote DNS: {cfg_lbl} -> hijack ({srv_lbl} via proxy{extra})",
                file=sys.stderr,
            )
        elif fb:
            print(
                f"Gateway remote DNS: {cfg_lbl} -> doh ({srv_lbl} via proxy; fallback: {fb})",
                file=sys.stderr,
            )
        if direct_fakeip:
            print(
                f"Warning: {direct_fakeip_detail}; direct domain keywords will fail under ip_is_private: reject. "
                "Fix: cac docker direct dns https://223.5.5.5/dns-query",
                file=sys.stderr,
            )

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
        raw_proxy_server=raw_server,
    ))


if __name__ == "__main__":
    main()
