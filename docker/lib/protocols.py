"""Parse proxy URIs (share links and compact formats) into a unified ProxyConfig."""

from __future__ import annotations

import base64
import json
from dataclasses import dataclass, field
from urllib.parse import parse_qs, unquote, urlparse


@dataclass
class ProxyConfig:
    type: str  # socks5 / vmess / vless / trojan / shadowsocks
    server: str
    port: int
    username: str = ""
    password: str = ""
    uuid: str = ""
    alter_id: int = 0
    security: str = ""
    method: str = ""
    tls: bool = False
    sni: str = ""
    extra: dict = field(default_factory=dict)


def parse(uri: str) -> ProxyConfig:
    """Auto-detect format and parse into ProxyConfig."""
    uri = uri.strip()
    if "://" in uri:
        scheme = uri.split("://", 1)[0].lower()
        parsers = {
            "http": _parse_http,
            "https": _parse_http,
            "socks": _parse_socks,
            "socks5": _parse_socks5,
            "socks5h": _parse_socks5,
            "ss": _parse_ss,
            "vmess": _parse_vmess,
            "vless": _parse_vless,
            "trojan": _parse_trojan,
        }
        parser = parsers.get(scheme)
        if not parser:
            raise ValueError(f"Unsupported protocol: {scheme}")
        return parser(uri)
    return _parse_compact(uri)


def _strip_brackets(host: str) -> str:
    if host.startswith("[") and host.endswith("]"):
        return host[1:-1]
    return host


def _split_host_port(raw: str) -> tuple[str, int]:
    hostport = raw.split("?", 1)[0].rstrip("/")
    if hostport.startswith("["):
        end = hostport.find("]")
        if end == -1:
            raise ValueError(f"Invalid IPv6 host:port: {raw}")
        host = hostport[1:end]
        rest = hostport[end + 1:]
        if not rest.startswith(":"):
            raise ValueError(f"Missing port in host:port: {raw}")
        return host, int(rest[1:])
    host, port_str = hostport.rsplit(":", 1)
    return _strip_brackets(host), int(port_str)


# ---------------------------------------------------------------------------
# Compact format: ip:port or ip:port:user:pass
# ---------------------------------------------------------------------------

def _parse_compact(uri: str) -> ProxyConfig:
    parts = uri.split(":", 3)
    if len(parts) == 2:
        return ProxyConfig(type="socks5", server=parts[0], port=int(parts[1]))
    if len(parts) == 4:
        return ProxyConfig(
            type="socks5",
            server=parts[0],
            port=int(parts[1]),
            username=parts[2],
            password=parts[3],
        )
    raise ValueError(
        f"Invalid compact format (expect ip:port or ip:port:user:pass): {uri}"
    )


def _parse_socks5(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    return ProxyConfig(
        type="socks5",
        server=parsed.hostname or "",
        port=parsed.port or 1080,
        username=unquote(parsed.username or ""),
        password=unquote(parsed.password or ""),
    )


def _try_b64decode_userinfo(s: str) -> str:
    if ":" in s or "%" in s:
        return unquote(s)
    try:
        decoded = _b64decode(s)
        if ":" in decoded:
            return decoded
    except Exception:
        pass
    return unquote(s)


def _parse_socks(uri: str) -> ProxyConfig:
    uri = uri.split("#", 1)[0]
    body = uri[len("socks://"):].split("?", 1)[0].rstrip("/")

    if "@" in body:
        userinfo, hostport = body.rsplit("@", 1)
        decoded = _try_b64decode_userinfo(userinfo)
    elif ":" in body and not body.startswith("[") and body.rsplit(":", 1)[1].isdigit():
        decoded = ""
        hostport = body
    elif body.startswith("[") and "]:" in body:
        decoded = ""
        hostport = body
    else:
        decoded = _b64decode(body)
        if "@" in decoded:
            userinfo, hostport = decoded.rsplit("@", 1)
            decoded = userinfo
        else:
            hostport = decoded
            decoded = ""

    if ":" in decoded:
        username, password = decoded.split(":", 1)
    else:
        username, password = decoded, ""

    host, port = _split_host_port(hostport)
    return ProxyConfig(
        type="socks5",
        server=host,
        port=port,
        username=username,
        password=password,
    )


def _parse_http(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    return ProxyConfig(
        type="http",
        server=parsed.hostname or "",
        port=parsed.port or (443 if parsed.scheme == "https" else 80),
        username=unquote(parsed.username or ""),
        password=unquote(parsed.password or ""),
        tls=parsed.scheme == "https",
        sni=parsed.hostname or "",
    )


# ---------------------------------------------------------------------------
# ss://  (Shadowsocks)
# Formats:
#   ss://BASE64(method:password)@host:port#tag
#   ss://BASE64(method:password@host:port)#tag
# ---------------------------------------------------------------------------

def _b64decode(s: str) -> str:
    s = s.strip().replace("-", "+").replace("_", "/")
    s += "=" * (-len(s) % 4)
    return base64.b64decode(s, validate=True).decode()


def _first_param(params: dict[str, list[str]], *names: str) -> str:
    for name in names:
        value = params.get(name, [""])[0]
        if value:
            return value
    return ""


def _bool_param(params: dict[str, list[str]], *names: str) -> bool:
    return _first_param(params, *names).lower() in {"1", "true", "yes"}


def _parse_ss(uri: str) -> ProxyConfig:
    uri = uri.split("#", 1)[0]  # strip fragment/tag
    body = uri[len("ss://"):].split("?", 1)[0].rstrip("/")

    # Try format: BASE64(method:password)@host:port
    if "@" in body:
        userinfo, hostport = body.rsplit("@", 1)
        decoded = _try_b64decode_userinfo(userinfo)
        method, password = decoded.split(":", 1)
        host, port = _split_host_port(hostport)
    else:
        # Entire body is base64: method:password@host:port
        decoded = _b64decode(body)
        userinfo, hostport = decoded.rsplit("@", 1)
        method, password = userinfo.split(":", 1)
        host, port = _split_host_port(hostport)

    return ProxyConfig(
        type="shadowsocks",
        server=host,
        port=port,
        password=password,
        method=method,
    )


# ---------------------------------------------------------------------------
# vmess://  (V2Ray)
# Format: vmess://BASE64(json)
# ---------------------------------------------------------------------------

def _parse_vmess(uri: str) -> ProxyConfig:
    body = uri[len("vmess://"):].split("#", 1)[0].strip()
    data = json.loads(_b64decode(body))
    raw_aid = data.get("aid", 0)
    alter_id = int(raw_aid) if str(raw_aid).strip() else 0
    sni = str(data.get("sni") or data.get("host") or "")
    transport = str(data.get("net") or "tcp").lower()
    if transport == "h2":
        transport = "http"
    return ProxyConfig(
        type="vmess",
        server=str(data.get("add", "")),
        port=int(data.get("port", 0)),
        uuid=str(data.get("id", "")),
        alter_id=alter_id,
        security=str(data.get("scy") or "auto"),
        tls=str(data.get("tls", "")).lower() == "tls",
        sni=sni,
        extra={
            "transport": transport,
            "host": str(data.get("host") or ""),
            "path": str(data.get("path") or ""),
            "service_name": str(data.get("path") or "") if transport == "grpc" else "",
        },
    )


# ---------------------------------------------------------------------------
# vless://  uuid@host:port?params#tag
# ---------------------------------------------------------------------------

def _parse_vless(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    params = parse_qs(parsed.query)
    host = _first_param(params, "host", "authority")
    sni = _first_param(params, "sni", "servername", "serverName") or host
    transport = (_first_param(params, "type", "network") or "tcp").lower()
    if transport == "h2":
        transport = "http"
    security_mode = (_first_param(params, "security") or "none").lower()

    return ProxyConfig(
        type="vless",
        server=parsed.hostname or "",
        port=parsed.port or 443,
        uuid=parsed.username or "",
        tls=security_mode in ("tls", "reality"),
        sni=sni,
        extra={
            "flow": _first_param(params, "flow"),
            "security": security_mode,
            "transport": transport,
            "host": host,
            "path": _first_param(params, "path"),
            "service_name": _first_param(
                params,
                "serviceName",
                "service_name",
                "grpc-service-name",
                "grpcServiceName",
            ),
            "pbk": _first_param(params, "pbk", "public-key", "publicKey"),
            "sid": _first_param(params, "sid", "short-id", "shortId"),
            "fp": _first_param(params, "fp", "fingerprint", "client-fingerprint"),
            "insecure": _bool_param(params, "allowInsecure", "insecure", "skip-cert-verify"),
        },
    )


# ---------------------------------------------------------------------------
# trojan://  password@host:port?params#tag
# ---------------------------------------------------------------------------

def _parse_trojan(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    params = parse_qs(parsed.query)
    raw_password = ""
    if "@" in parsed.netloc:
        raw_password = unquote(parsed.netloc.rsplit("@", 1)[0])
    else:
        raw_password = unquote(parsed.username or "")
    host = _first_param(params, "host", "authority")
    sni = _first_param(params, "sni", "peer", "servername", "serverName") or parsed.hostname or ""
    transport = (_first_param(params, "type", "network") or "tcp").lower()
    if transport == "h2":
        transport = "http"

    return ProxyConfig(
        type="trojan",
        server=parsed.hostname or "",
        port=parsed.port or 443,
        password=raw_password,
        tls=params.get("security", ["tls"])[0].lower() != "none",
        sni=sni,
        extra={
            "transport": transport,
            "host": host,
            "path": _first_param(params, "path"),
            "service_name": _first_param(
                params,
                "serviceName",
                "service_name",
                "grpc-service-name",
                "grpcServiceName",
            ),
            "fp": _first_param(params, "fp", "fingerprint", "client-fingerprint"),
            "insecure": _bool_param(params, "allowInsecure", "insecure", "skip-cert-verify"),
        },
    )
