"""Parse proxy URIs (share links and compact formats) into a unified ProxyConfig."""

from __future__ import annotations

import base64
import ipaddress
import json
import re
from dataclasses import dataclass, field
from urllib.parse import parse_qs, unquote, urlparse


@dataclass
class ProxyConfig:
    type: str  # socks5 / http / shadowsocks / vmess / vless / trojan / hysteria2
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


_SCHEME_PREFIX_RE = re.compile(r"^([A-Za-z][A-Za-z0-9+.-]*)://")


def parse(uri: str) -> ProxyConfig:
    """Auto-detect format and parse into ProxyConfig."""
    uri = uri.strip()
    m = _SCHEME_PREFIX_RE.match(uri)
    if m:
        scheme = m.group(1).lower()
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
            "hysteria2": _parse_hysteria2,
            "hy2": _parse_hysteria2,
        }
        parser = parsers.get(scheme)
        if not parser:
            raise ValueError(f"Unsupported protocol: {scheme[:24]}")
        cfg = parser(uri)
    else:
        cfg = _parse_compact(uri)
    if not (cfg.server or "").strip():
        raise ValueError("Proxy server host is missing")
    if not (1 <= cfg.port <= 65535):
        raise ValueError(f"Port out of range (1-65535): {cfg.port}")
    return cfg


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
        return host, _parse_port_number(rest[1:])
    host, port_str = hostport.rsplit(":", 1)
    return _strip_brackets(host), _parse_port_number(port_str)


# ---------------------------------------------------------------------------
# Compact format: ip:port or ip:port:user:pass
# ---------------------------------------------------------------------------

def _parse_compact(uri: str) -> ProxyConfig:
    if uri.startswith("["):
        end = uri.find("]")
        if end == -1:
            raise ValueError(f"Invalid IPv6 compact format: {uri}")
        server = uri[1:end].strip()
        if not server:
            raise ValueError("Missing IPv6 host in compact format")
        rest = uri[end + 1:]
        if not rest.startswith(":"):
            raise ValueError(
                "Invalid compact format (expect [ipv6]:port or [ipv6]:port:user:pass)"
            )
        tail = rest[1:].split(":", 2)
        if len(tail) == 1:
            return ProxyConfig(type="socks5", server=server, port=_parse_port_number(tail[0]))
        if len(tail) == 3:
            return ProxyConfig(
                type="socks5",
                server=server,
                port=_parse_port_number(tail[0]),
                username=tail[1],
                password=tail[2],
            )
        raise ValueError(
            "Invalid compact format (expect [ipv6]:port or [ipv6]:port:user:pass)"
        )
    try:
        ipaddress.ip_address(uri)
    except ValueError:
        pass
    else:
        raise ValueError(
            "Invalid compact format (IPv6 must be bracketed: [ipv6]:port or [ipv6]:port:user:pass)"
        )
    parts = uri.split(":", 3)
    if len(parts) == 2:
        if not parts[0]:
            raise ValueError("Missing host in compact format")
        return ProxyConfig(type="socks5", server=parts[0], port=_parse_port_number(parts[1]))
    if len(parts) == 4:
        if not parts[0]:
            raise ValueError("Missing host in compact format")
        return ProxyConfig(
            type="socks5",
            server=parts[0],
            port=_parse_port_number(parts[1]),
            username=parts[2],
            password=parts[3],
        )
    raise ValueError(
        "Invalid compact format (expect ip:port or ip:port:user:pass)"
    )


def _extract_urlparse_port(parsed, default_port: int) -> int:
    port = parsed.port
    if port is None:
        return default_port
    if not (1 <= port <= 65535):
        raise ValueError(f"Port out of range (1-65535): {port}")
    return port


def _parse_socks5(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    return ProxyConfig(
        type="socks5",
        server=parsed.hostname or "",
        port=_extract_urlparse_port(parsed, 1080),
        username=unquote(parsed.username or ""),
        password=unquote(parsed.password or ""),
    )


def _try_b64decode_userinfo(s: str) -> str:
    if ":" in s:
        return unquote(s)
    unquoted = unquote(s)
    if ":" in unquoted:
        return unquoted
    try:
        decoded = _b64decode(unquoted)
        if ":" in decoded:
            return decoded
    except Exception:
        pass
    return unquoted


def _parse_socks(uri: str) -> ProxyConfig:
    uri = uri.split("#", 1)[0]
    body = uri[len("socks://"):].split("?", 1)[0].rstrip("/")

    if "@" in body:
        userinfo, hostport = body.rsplit("@", 1)
        if ":" in userinfo:
            raw_u, raw_p = userinfo.split(":", 1)
            username, password = unquote(raw_u), unquote(raw_p)
        else:
            decoded = _try_b64decode_userinfo(userinfo)
            if ":" in decoded:
                username, password = decoded.split(":", 1)
            else:
                username, password = decoded, ""
    elif ":" in body and not body.startswith("[") and body.rsplit(":", 1)[1].isdigit():
        username, password = "", ""
        hostport = body
    elif body.startswith("[") and "]:" in body:
        username, password = "", ""
        hostport = body
    else:
        decoded = _b64decode(body)
        if "@" in decoded:
            userinfo, hostport = decoded.rsplit("@", 1)
            if ":" in userinfo:
                username, password = userinfo.split(":", 1)
            else:
                username, password = userinfo, ""
        else:
            hostport = decoded
            username, password = "", ""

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
        port=_extract_urlparse_port(parsed, 443 if parsed.scheme == "https" else 80),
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


def _split_csv_params(params: dict[str, list[str]], *names: str) -> list[str]:
    items: list[str] = []
    seen: set[str] = set()
    for name in names:
        for raw in params.get(name, []):
            for part in raw.split(","):
                val = part.strip()
                if val and val not in seen:
                    seen.add(val)
                    items.append(val)
    return items


def _parse_ss(uri: str) -> ProxyConfig:
    uri = uri.split("#", 1)[0]  # strip fragment/tag
    rest = uri[len("ss://"):]
    extra: dict = {}
    if "?" in rest:
        body, query = rest.split("?", 1)
        params = parse_qs(query)
        raw_plugin = _first_param(params, "plugin")
        if raw_plugin:
            if ";" in raw_plugin:
                pname, popts = raw_plugin.split(";", 1)
                extra["plugin"] = pname.strip()
                if popts.strip():
                    extra["plugin_opts"] = popts.strip()
            else:
                extra["plugin"] = raw_plugin.strip()
    else:
        body = rest
    body = body.rstrip("/")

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
        extra=extra,
    )


# ---------------------------------------------------------------------------
# vmess://  (V2Ray)
# Format: vmess://BASE64(json)
# ---------------------------------------------------------------------------

def _extract_ws_early_data(raw_path: str) -> tuple[str, int]:
    """Strip standard `?ed=N` query param from a WebSocket path and return (clean_path, max_early_data).

    Preserves raw_path verbatim when no valid `ed=N` parameter is present so unrelated
    query strings (including empty segments) are never mutated.
    """
    if not raw_path or "?" not in raw_path:
        return raw_path, 0
    base, query = raw_path.split("?", 1)
    ed_val = 0
    found_ed = False
    kept_parts: list[str] = []
    for part in query.split("&"):
        k, sep, v = part.partition("=")
        if k == "ed" and sep and v.isdigit() and int(v) > 0:
            ed_val = int(v)
            found_ed = True
        else:
            kept_parts.append(part)
    if not found_ed:
        return raw_path, 0
    clean_path = f"{base}?{'&'.join(kept_parts)}" if any(kept_parts) else base
    return clean_path, ed_val


def _parse_vmess(uri: str) -> ProxyConfig:
    body = uri[len("vmess://"):].split("#", 1)[0].strip()
    data = json.loads(_b64decode(body))
    if not isinstance(data, dict):
        raise ValueError("Invalid vmess JSON payload (expected object)")
    raw_aid = data.get("aid", 0)
    alter_id = int(raw_aid) if raw_aid is not None and str(raw_aid).strip() else 0
    raw_port = "" if data.get("port") is None else str(data.get("port")).strip()
    if not raw_port:
        raise ValueError("Missing port in vmess URI")
    port = _parse_port_number(raw_port)
    raw_server = _strip_brackets("" if data.get("add") is None else str(data.get("add")).strip())
    if not raw_server:
        raise ValueError("Missing server in vmess URI")
    sni = str(data.get("sni") or data.get("host") or "")
    transport = str(data.get("net") or "tcp").strip().lower()
    if transport == "h2":
        transport = "http"
    elif transport in {"raw", "none"}:
        transport = "tcp"
    raw_tls = data.get("tls")
    tls_enabled = raw_tls is True or str(raw_tls or "").strip().lower() in {"tls", "true", "1", "yes"}
    raw_alpn_val = data.get("alpn")
    if isinstance(raw_alpn_val, list):
        alpn = [str(p).strip() for p in raw_alpn_val if p is not None and str(p).strip()]
    else:
        raw_alpn = str(raw_alpn_val or "").strip()
        alpn = [p.strip() for p in raw_alpn.split(",") if p.strip()] if raw_alpn else []
    raw_path = str(data.get("path") or "")
    ws_ed = 0
    if transport == "ws":
        raw_path, ws_ed = _extract_ws_early_data(raw_path)
    extra: dict = {
        "transport": transport,
        "host": str(data.get("host") or ""),
        "path": raw_path,
        "service_name": str(data.get("path") or "") if transport == "grpc" else "",
        "fp": str(data.get("fp") or ""),
        "insecure": str(data.get("allowInsecure") or data.get("skip-cert-verify") or "").strip().lower() in {"1", "true", "yes"},
    }
    if ws_ed > 0:
        extra["max_early_data"] = ws_ed
    if alpn:
        extra["alpn"] = alpn
    return ProxyConfig(
        type="vmess",
        server=raw_server,
        port=port,
        uuid="" if data.get("id") is None else str(data.get("id")),
        alter_id=alter_id,
        security=str(data.get("scy") or "auto"),
        tls=tls_enabled,
        sni=sni,
        extra=extra,
    )


# ---------------------------------------------------------------------------
# vless://  uuid@host:port?params#tag
# ---------------------------------------------------------------------------

def _parse_vless(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    params = parse_qs(parsed.query)
    host = _first_param(params, "host", "authority")
    security_mode = (_first_param(params, "security") or "none").lower()
    sni = _first_param(params, "sni", "servername", "serverName") or host or (parsed.hostname or "" if security_mode == "tls" else "")
    transport = (_first_param(params, "type", "network") or "tcp").strip().lower()
    if transport == "h2":
        transport = "http"
    elif transport in {"raw", "none"}:
        transport = "tcp"
    alpn = _split_csv_params(params, "alpn")
    vless_path = _first_param(params, "path")
    vless_ws_ed = 0
    if transport == "ws":
        vless_path, vless_ws_ed = _extract_ws_early_data(vless_path)
    extra: dict = {
        "flow": _first_param(params, "flow"),
        "security": security_mode,
        "transport": transport,
        "host": host,
        "path": vless_path,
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
    }
    if vless_ws_ed > 0:
        extra["max_early_data"] = vless_ws_ed
    if alpn:
        extra["alpn"] = alpn

    return ProxyConfig(
        type="vless",
        server=parsed.hostname or "",
        port=_extract_urlparse_port(parsed, 443),
        uuid=unquote(parsed.username or ""),
        tls=security_mode in ("tls", "reality"),
        sni=sni,
        extra=extra,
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
    transport = (_first_param(params, "type", "network") or "tcp").strip().lower()
    if transport == "h2":
        transport = "http"
    elif transport in {"raw", "none"}:
        transport = "tcp"
    alpn = _split_csv_params(params, "alpn")
    trojan_path = _first_param(params, "path")
    trojan_ws_ed = 0
    if transport == "ws":
        trojan_path, trojan_ws_ed = _extract_ws_early_data(trojan_path)
    extra: dict = {
        "transport": transport,
        "host": host,
        "path": trojan_path,
        "service_name": _first_param(
            params,
            "serviceName",
            "service_name",
            "grpc-service-name",
            "grpcServiceName",
        ),
        "fp": _first_param(params, "fp", "fingerprint", "client-fingerprint"),
        "insecure": _bool_param(params, "allowInsecure", "insecure", "skip-cert-verify"),
    }
    if trojan_ws_ed > 0:
        extra["max_early_data"] = trojan_ws_ed
    if alpn:
        extra["alpn"] = alpn

    return ProxyConfig(
        type="trojan",
        server=parsed.hostname or "",
        port=_extract_urlparse_port(parsed, 443),
        password=raw_password,
        tls=params.get("security", ["tls"])[0].lower() != "none",
        sni=sni,
        extra=extra,
    )


# ---------------------------------------------------------------------------
# hysteria2:// / hy2://  [auth@]host[:port]/?params#tag
# ---------------------------------------------------------------------------

def _parse_port_number(raw: str) -> int:
    port = int(raw.strip())
    if not (1 <= port <= 65535):
        raise ValueError(f"Port out of range (1-65535): {raw}")
    return port


def normalize_hy2_ports(primary_spec: str, extra_ports_spec: str = "") -> tuple[int, list[str]]:
    """Parse Hysteria2 single port and/or port-hopping ranges.

    Returns (primary_port, singbox_server_ports) where singbox_server_ports is empty
    for single-port configurations or a list of 'start:end' strings for port hopping.
    """
    primary_spec = primary_spec.strip()
    extra_ports_spec = extra_ports_spec.strip()

    def parse_ranges(spec: str) -> list[tuple[int, int]]:
        ranges: list[tuple[int, int]] = []
        for token in spec.split(","):
            item = token.strip()
            if not item:
                continue
            sep = "-" if "-" in item else (":" if ":" in item else "")
            if sep:
                left, right = item.split(sep, 1)
                start, end = _parse_port_number(left), _parse_port_number(right)
                if start > end:
                    raise ValueError(f"Invalid Hysteria2 port range (start > end): {item}")
                ranges.append((start, end))
            else:
                p = _parse_port_number(item)
                ranges.append((p, p))
        if not ranges:
            raise ValueError(f"Empty Hysteria2 port specification: {spec}")
        return ranges

    if extra_ports_spec:
        hop_ranges = parse_ranges(extra_ports_spec)
        if primary_spec and "," not in primary_spec and "-" not in primary_spec and ":" not in primary_spec:
            primary_port = _parse_port_number(primary_spec)
        elif primary_spec:
            primary_ranges = parse_ranges(primary_spec)
            primary_port = primary_ranges[0][0]
        else:
            primary_port = hop_ranges[0][0]
        return primary_port, [f"{s}:{e}" for s, e in hop_ranges]

    if not primary_spec:
        return 443, []

    if "," in primary_spec or "-" in primary_spec or ":" in primary_spec:
        hop_ranges = parse_ranges(primary_spec)
        if len(hop_ranges) == 1 and hop_ranges[0][0] == hop_ranges[0][1]:
            return hop_ranges[0][0], []
        return hop_ranges[0][0], [f"{s}:{e}" for s, e in hop_ranges]

    return _parse_port_number(primary_spec), []


def parse_mbps_value(raw: object) -> int:
    if raw is None:
        return 0
    if isinstance(raw, bool):
        raise ValueError(f"Invalid bandwidth value: {raw}")
    if isinstance(raw, int):
        if raw < 0:
            raise ValueError(f"Negative bandwidth value: {raw}")
        return raw
    text = str(raw).strip().lower()
    if not text or text == "0":
        return 0
    num_chars: list[str] = []
    idx = 0
    while idx < len(text) and (text[idx].isdigit() or text[idx] == "."):
        num_chars.append(text[idx])
        idx += 1
    if not num_chars:
        raise ValueError(f"Invalid bandwidth value: {raw}")
    value = float("".join(num_chars))
    if value <= 0:
        return 0
    unit = text[idx:].strip()
    if unit in {"", "m", "mb", "mbps", "mb/s", "mbit", "mbit/s"}:
        return max(1, int(value))
    if unit in {"g", "gb", "gbps", "gb/s", "gbit", "gbit/s"}:
        return max(1, int(value * 1000))
    if unit in {"k", "kb", "kbps", "kb/s", "kbit", "kbit/s"}:
        return max(1, int(value / 1000))
    raise ValueError(f"Unsupported bandwidth unit in value: {raw}")


def normalize_hop_interval(raw: object) -> str:
    if raw is None or isinstance(raw, bool):
        return ""
    text = str(raw).strip()
    if not text:
        return ""
    if text.isdigit():
        secs = int(text)
        return f"{secs}s" if secs > 0 else ""
    if re.fullmatch(r"(?:\d+(?:\.\d+)?(?:ms|s|m|h))+", text) and any(ch in "123456789" for ch in text):
        return text
    raise ValueError(f"Invalid Hysteria2 hop interval: {raw}")


def _split_hy2_host_and_ports(hostport: str) -> tuple[str, str]:
    cleaned = hostport.rstrip("/")
    if cleaned.startswith("["):
        end = cleaned.find("]")
        if end == -1:
            raise ValueError(f"Invalid IPv6 host in Hysteria2 URI: {hostport}")
        host = cleaned[1:end]
        rest = cleaned[end + 1:]
        if not rest:
            return host, ""
        if not rest.startswith(":"):
            raise ValueError(f"Invalid host:port in Hysteria2 URI: {hostport}")
        return host, rest[1:]
    if ":" in cleaned:
        host, port_spec = cleaned.split(":", 1)
        return _strip_brackets(host), port_spec
    return _strip_brackets(cleaned), ""


def _parse_hysteria2(uri: str) -> ProxyConfig:
    parsed = urlparse(uri)
    params = parse_qs(parsed.query)
    if "@" in parsed.netloc:
        raw_auth, hostport = parsed.netloc.rsplit("@", 1)
        password = unquote(raw_auth)
    else:
        hostport = parsed.netloc
        password = ""
    if not password:
        password = _first_param(params, "auth", "password")

    host, port_spec = _split_hy2_host_and_ports(hostport)
    if not host:
        raise ValueError("Missing server host in Hysteria2 URI")

    mport_spec = ",".join(_split_csv_params(params, "mport", "ports"))
    port, server_ports = normalize_hy2_ports(port_spec, mport_spec)
    sni = _first_param(params, "sni", "peer", "servername", "serverName") or host
    alpn = _split_csv_params(params, "alpn")
    insecure = _bool_param(params, "insecure", "allowInsecure", "skip-cert-verify")

    obfs = _first_param(params, "obfs").strip().lower()
    if obfs in {"", "none"}:
        obfs = ""
    elif obfs != "salamander":
        raise ValueError(f"Unsupported Hysteria2 obfs type: {obfs}")
    obfs_password = _first_param(params, "obfs-password", "obfs_password", "obfsParam")
    if obfs == "salamander" and not obfs_password:
        raise ValueError("Hysteria2 salamander obfs requires obfs-password")

    up_mbps = parse_mbps_value(_first_param(params, "upmbps", "up_mbps", "up"))
    down_mbps = parse_mbps_value(_first_param(params, "downmbps", "down_mbps", "down"))
    hop_interval = normalize_hop_interval(
        _first_param(params, "hop_interval", "hop-interval", "mportHopInt")
    )
    raw_pin = _first_param(params, "pinSHA256", "pin_sha256", "pin-sha256")
    pin_sha256 = raw_pin.replace(":", "").replace("-", "").strip().lower() if raw_pin else ""

    extra: dict[str, object] = {
        "insecure": insecure,
    }
    if alpn:
        extra["alpn"] = alpn
    if server_ports:
        extra["server_ports"] = server_ports
    if hop_interval:
        extra["hop_interval"] = hop_interval
    if obfs:
        extra["obfs"] = obfs
        extra["obfs_password"] = obfs_password
    if up_mbps > 0:
        extra["up_mbps"] = up_mbps
    if down_mbps > 0:
        extra["down_mbps"] = down_mbps
    if pin_sha256:
        extra["pin_sha256"] = pin_sha256

    return ProxyConfig(
        type="hysteria2",
        server=host,
        port=port,
        password=password,
        tls=True,
        sni=sni,
        extra=extra,
    )
