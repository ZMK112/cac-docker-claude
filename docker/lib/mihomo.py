#!/usr/bin/env python3
"""Convert a Mihomo proxy chain YAML into sing-box TUN JSON.

Reuses the shared sing-box outbound/DNS/TUN builders from singbox.py so
URI mode and Mihomo YAML chain mode stay aligned on sing-box 1.12 semantics.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import math
import re
import sys
from pathlib import Path
from typing import Any

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from lib.protocols import (  # type: ignore[no-redef]
        ProxyConfig,
        _extract_ws_early_data,
        normalize_hop_interval,
        normalize_hy2_ports,
        parse_mbps_value,
    )
    from lib.singbox import (  # type: ignore[no-redef]
        ALLOWED_INTERNAL_V4_NETS,
        ALLOWED_INTERNAL_V6_NETS,
        DEFAULT_ALLOW_PRIVATE_CIDRS,
        IMDS_REJECT_CIDRS,
        TAILSCALE_CGNAT_NET,
        build_outbound,
        dns_inbound,
        dns_section,
        is_forbidden_direct_cidr,
        is_internal_direct_cidr,
        tun_inbound,
    )
else:
    from .protocols import ProxyConfig, _extract_ws_early_data, normalize_hop_interval, normalize_hy2_ports, parse_mbps_value
    from .singbox import (
        ALLOWED_INTERNAL_V4_NETS,
        ALLOWED_INTERNAL_V6_NETS,
        DEFAULT_ALLOW_PRIVATE_CIDRS,
        IMDS_REJECT_CIDRS,
        TAILSCALE_CGNAT_NET,
        build_outbound,
        dns_inbound,
        dns_section,
        is_forbidden_direct_cidr,
        is_internal_direct_cidr,
        tun_inbound,
    )

try:
    import yaml
except ImportError:  # pragma: no cover - optional dependency
    yaml = None

if yaml is not None:

    class _MihomoSafeLoader(yaml.SafeLoader):
        """YAML 1.2-style SafeLoader avoiding YAML 1.1 octal/underscore int and yes/no bool coercions."""

    _MihomoSafeLoader.yaml_implicit_resolvers = {
        key: [
            (tag, pattern)
            for tag, pattern in resolvers
            if tag not in {"tag:yaml.org,2002:int", "tag:yaml.org,2002:bool", "tag:yaml.org,2002:float"}
        ]
        for key, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
    }
    _MihomoSafeLoader.add_implicit_resolver(
        "tag:yaml.org,2002:bool",
        re.compile(r"^(?:true|True|TRUE|false|False|FALSE)$"),
        list("tTfF"),
    )
    _MihomoSafeLoader.add_implicit_resolver(
        "tag:yaml.org,2002:int",
        re.compile(r"^-?(?:0|[1-9][0-9]*)$"),
        list("-0123456789"),
    )
    _MihomoSafeLoader.add_implicit_resolver(
        "tag:yaml.org,2002:float",
        re.compile(r"^-?(?:0|[1-9][0-9]*)\.[0-9]+(?:[eE][-+]?[0-9]+)?$"),
        list("-0123456789"),
    )
else:  # pragma: no cover - optional dependency
    _MihomoSafeLoader = None


DEFAULT_POLICY = "Claude-专用链路"
DEFAULT_LAN_CIDRS = list(DEFAULT_ALLOW_PRIVATE_CIDRS)
DEFAULT_INTERNAL_CIDRS = [
    "127.0.0.0/8",
    *DEFAULT_LAN_CIDRS,
]
DEFAULT_INTERNAL_DOMAINS = [
    "localhost",
]


def load_yaml(path: Path) -> dict[str, Any]:
    if yaml is None or _MihomoSafeLoader is None:
        return load_mihomo_subset(path)
    with path.open("r", encoding="utf-8") as fh:
        data = yaml.load(fh, Loader=_MihomoSafeLoader)
    if not isinstance(data, dict):
        raise SystemExit(f"{path} is not a YAML mapping")
    return data


def strip_inline_comment(raw: str) -> str:
    in_quote: str | None = None
    escaped = False
    for idx, ch in enumerate(raw):
        if escaped:
            escaped = False
            continue
        if in_quote:
            if ch == "\\" and in_quote == '"':
                escaped = True
            elif ch == "'" and in_quote == "'" and idx + 1 < len(raw) and raw[idx + 1] == "'":
                escaped = True
            elif ch == in_quote:
                in_quote = None
            continue
        if ch in {"'", '"'} and (idx == 0 or raw[idx - 1] in {" ", "\t", ":", ",", "[", "{", "-"}):
            in_quote = ch
        elif ch == "#" and (idx == 0 or raw[idx - 1].isspace()):
            return raw[:idx].rstrip()
    return raw.rstrip()


def split_flow_items(raw: str) -> list[str]:
    items: list[str] = []
    buf: list[str] = []
    in_quote: str | None = None
    depth = 0
    escaped = False
    for idx, ch in enumerate(raw):
        if escaped:
            buf.append(ch)
            escaped = False
            continue
        if in_quote:
            buf.append(ch)
            if ch == "\\" and in_quote == '"':
                escaped = True
            elif ch == "'" and in_quote == "'" and idx + 1 < len(raw) and raw[idx + 1] == "'":
                escaped = True
            elif ch == in_quote:
                in_quote = None
            continue
        prev = raw[idx - 1] if idx > 0 else ""
        if ch in {"'", '"'} and (idx == 0 or prev in {" ", "\t", ":", ",", "[", "{"}):
            in_quote = ch
            buf.append(ch)
        elif ch in {"[", "{"}:
            depth += 1
            buf.append(ch)
        elif ch in {"]", "}"}:
            depth = max(0, depth - 1)
            buf.append(ch)
        elif ch == "," and depth == 0:
            items.append("".join(buf).strip())
            buf = []
        else:
            buf.append(ch)
    tail = "".join(buf).strip()
    if tail:
        items.append(tail)
    return items


def _split_mapping_kv(raw: str) -> tuple[str, str] | None:
    """Split a YAML `key: value` pair on the first unquoted colon, unquoting quoted keys."""
    in_quote: str | None = None
    escaped = False
    key_quoted_closed = False
    for idx, ch in enumerate(raw):
        if escaped:
            escaped = False
            continue
        if in_quote:
            if ch == "\\" and in_quote == '"':
                escaped = True
            elif ch == "'" and in_quote == "'" and idx + 1 < len(raw) and raw[idx + 1] == "'":
                escaped = True
            elif ch == in_quote:
                in_quote = None
                key_quoted_closed = True
            continue
        if key_quoted_closed:
            if ch.isspace():
                continue
            if ch == ":":
                raw_key = raw[:idx].strip()
                raw_val = raw[idx + 1:].strip()
                key = str(parse_scalar(raw_key)).strip()
                return key, raw_val
            key_quoted_closed = False
        if ch in {"'", '"'} and idx == 0:
            in_quote = ch
        elif ch == ":" and (idx + 1 == len(raw) or raw[idx + 1].isspace()):
            raw_key = raw[:idx].strip()
            raw_val = raw[idx + 1:].strip()
            key = str(parse_scalar(raw_key)).strip()
            return key, raw_val
    return None


def parse_scalar(raw: str) -> Any:
    value = strip_inline_comment(raw).strip()
    if not value:
        return ""
    if value.startswith("[") and value.endswith("]"):
        inner = value[1:-1].strip()
        return [parse_scalar(item) for item in split_flow_items(inner)] if inner else []
    if value.startswith("{") and value.endswith("}"):
        inner = value[1:-1].strip()
        result: dict[str, Any] = {}
        if inner:
            for pair in split_flow_items(inner):
                kv = _split_mapping_kv(pair)
                if kv is not None:
                    result[kv[0]] = parse_scalar(kv[1])
                elif ":" in pair:
                    k, v = pair.split(":", 1)
                    result[str(parse_scalar(k)).strip()] = parse_scalar(v)
        return result
    if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
        return value[1:-1].replace("''", "'")
    if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        inner = value[1:-1]
        escapes = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "/": "/"}
        out: list[str] = []
        idx = 0
        while idx < len(inner):
            ch = inner[idx]
            if ch == "\\" and idx + 1 < len(inner):
                nxt = inner[idx + 1]
                out.append(escapes.get(nxt, nxt))
                idx += 2
                continue
            out.append(ch)
            idx += 1
        return "".join(out)
    lowered = value.lower()
    if lowered in {"null", "~"}:
        return None
    if lowered == "true":
        return True
    if lowered == "false":
        return False
    if re.fullmatch(r"-?(?:0|[1-9][0-9]*)", value):
        return int(value)
    return value


def _parse_bool(raw: Any, *, default: bool = False) -> bool:
    if raw is None:
        return default
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, (int, float)):
        return bool(raw)
    if isinstance(raw, str):
        val = raw.strip().lower()
        if val in {"true", "1", "yes", "on"}:
            return True
        if val in {"false", "0", "no", "off", "", "null", "~"}:
            return False
    return bool(raw)


def load_mihomo_subset(path: Path) -> dict[str, Any]:
    """Parse the Mihomo subset needed by this converter without PyYAML."""
    data: dict[str, Any] = {"proxies": [], "proxy-groups": [], "rules": []}
    section = ""
    current: dict[str, Any] | None = None
    item_indent = -1
    nested_stack: list[tuple[int, dict[str, Any], str]] = []

    for raw_line in path.read_text(encoding="utf-8").splitlines():
        cleaned = strip_inline_comment(raw_line)
        stripped = cleaned.strip()
        if not stripped:
            continue
        indent = len(cleaned) - len(cleaned.lstrip(" "))

        if indent == 0 and not stripped.startswith("-"):
            key = stripped.split(":", 1)[0].strip()
            section = key if key in data else ""
            current = None
            item_indent = -1
            nested_stack = []
            continue

        if section in {"proxies", "proxy-groups"}:
            is_top_item = stripped.startswith("-") and (item_indent == -1 or indent <= item_indent)
            if is_top_item:
                item_indent = indent
                after_dash = stripped[1:].strip()
                nested_stack = []
                if after_dash.startswith("{") and after_dash.endswith("}"):
                    parsed_obj = parse_scalar(after_dash)
                    if isinstance(parsed_obj, dict):
                        current = parsed_obj
                        data[section].append(current)
                    continue
                current = {}
                data[section].append(current)
                if not after_dash:
                    continue
                kv = _split_mapping_kv(after_dash)
                if kv is None:
                    continue
                key, value = kv
                if not value:
                    nested_stack = [(indent + 2, current, key)]
                else:
                    current[key] = parse_scalar(value)
                continue

            if current is None:
                continue

            if stripped.startswith("-"):
                # Standard YAML allows sequence items (`- item`) at the same indent as their parent key.
                while nested_stack and indent < nested_stack[-1][0]:
                    nested_stack.pop()
                val = parse_scalar(stripped[1:].strip())
                if nested_stack:
                    _, parent_dict, pending_key = nested_stack[-1]
                    if pending_key:
                        if not isinstance(parent_dict.get(pending_key), list):
                            parent_dict[pending_key] = []
                        parent_dict[pending_key].append(val)
                continue

            while nested_stack and indent <= nested_stack[-1][0]:
                nested_stack.pop()

            kv = _split_mapping_kv(stripped)
            if kv is None:
                continue
            key, value = kv

            target_dict = current
            if nested_stack:
                top_indent, parent_dict, pending_key = nested_stack[-1]
                if indent > top_indent and pending_key:
                    existing = parent_dict.get(pending_key)
                    if not isinstance(existing, dict):
                        existing = {}
                        parent_dict[pending_key] = existing
                    target_dict = existing

            if not value:
                nested_stack.append((indent, target_dict, key))
            else:
                target_dict[key] = parse_scalar(value)
            continue

        if section == "rules" and stripped.startswith("- "):
            rule_val = parse_scalar(stripped[2:].strip())
            if isinstance(rule_val, str) and rule_val:
                data["rules"].append(rule_val)

    if not data["proxies"] or not data["proxy-groups"]:
        raise SystemExit(f"{path} could not be parsed as a Mihomo proxy config")
    return data


def by_name(items: list[dict[str, Any]], section: str) -> dict[str, dict[str, Any]]:
    result: dict[str, dict[str, Any]] = {}
    for item in items or []:
        if not isinstance(item, dict):
            continue
        name = str(item.get("name", "")).strip()
        if not name:
            continue
        if name in result:
            raise SystemExit(f"duplicate {section} name: {name}")
        result[name] = item
    return result


def _transport_extra(proxy: dict[str, Any]) -> dict[str, Any]:
    network = str(proxy.get("network", "tcp") or "tcp").strip().lower()
    if not network or network in {"tcp", "raw", "none"}:
        return {}
    extra: dict[str, Any] = {"transport": "http" if network == "h2" else network}
    if network == "h2" and isinstance(proxy.get("h2-opts"), dict):
        opts = proxy["h2-opts"]
        if opts.get("host"):
            host = opts["host"]
            extra["hosts"] = [str(x) for x in host] if isinstance(host, list) else [str(host)]
        if opts.get("path"):
            extra["path"] = str(opts["path"])
    elif network == "ws" and isinstance(proxy.get("ws-opts"), dict):
        opts = proxy["ws-opts"]
        path_ed = 0
        if opts.get("path"):
            raw_ws_path = str(opts["path"])
            clean_ws_path, path_ed = _extract_ws_early_data(raw_ws_path)
            extra["path"] = clean_ws_path
        if isinstance(opts.get("headers"), dict) and opts["headers"]:
            extra["headers"] = opts["headers"]
        raw_ed = opts.get("max-early-data")
        ed_val = 0
        if raw_ed is not None and str(raw_ed).strip():
            try:
                ed_val = int(raw_ed)
            except (TypeError, ValueError):
                ed_val = 0
        if ed_val <= 0 and path_ed > 0:
            ed_val = path_ed
        if ed_val > 0:
            extra["max_early_data"] = ed_val
            if opts.get("early-data-header-name"):
                extra["early_data_header_name"] = str(opts["early-data-header-name"]).strip()
    elif network == "grpc" and isinstance(proxy.get("grpc-opts"), dict):
        opts = proxy["grpc-opts"]
        if opts.get("grpc-service-name"):
            extra["service_name"] = str(opts["grpc-service-name"])
    elif network == "http" and isinstance(proxy.get("http-opts"), dict):
        opts = proxy["http-opts"]
        if opts.get("path"):
            path_val = opts["path"]
            extra["path"] = str(path_val[0]) if isinstance(path_val, list) and path_val else str(path_val)
        if isinstance(opts.get("headers"), dict) and opts["headers"]:
            extra["headers"] = opts["headers"]
    return extra


def _opt_str(value: Any, default: str = "") -> str:
    if value is None:
        return default
    return str(value)


def proxy_to_outbound(proxy: dict[str, Any]) -> dict[str, Any]:
    typ = _opt_str(proxy.get("type")).lower()
    tag = _opt_str(proxy.get("name")).strip()
    server = _opt_str(proxy.get("server")).strip()
    if server.startswith("[") and server.endswith("]"):
        server = server[1:-1].strip()
    raw_port = proxy.get("port")
    if isinstance(raw_port, bool):
        raise SystemExit(f"proxy {tag or '<unnamed>'} has invalid port: {raw_port!r}")
    try:
        port = int(raw_port) if raw_port is not None and str(raw_port).strip() != "" else 0
    except (TypeError, ValueError) as exc:
        raise SystemExit(f"proxy {tag or '<unnamed>'} has invalid port: {raw_port!r}") from exc
    detour = _opt_str(proxy.get("dialer-proxy")).strip() or None
    raw_ports = _opt_str(proxy.get("ports") if proxy.get("ports") is not None else proxy.get("mport")).strip()
    server_ports: list[str] = []
    if typ in {"hysteria2", "hy2"} and raw_ports:
        port, server_ports = normalize_hy2_ports(str(port) if port > 0 else "", raw_ports)

    if not tag:
        raise SystemExit("proxy without name")
    if not server or not (1 <= port <= 65535):
        raise SystemExit(f"proxy {tag} has invalid server/port")

    extra = _transport_extra(proxy)
    if _parse_bool(proxy.get("skip-cert-verify"), default=False):
        extra["insecure"] = True
    raw_alpn = proxy.get("alpn")
    if isinstance(raw_alpn, list):
        alpn_items = [_opt_str(item).strip() for item in raw_alpn if item is not None and _opt_str(item).strip()]
        if alpn_items:
            extra["alpn"] = alpn_items
    elif isinstance(raw_alpn, str) and raw_alpn.strip():
        extra["alpn"] = [part.strip() for part in raw_alpn.split(",") if part.strip()]
    if typ in {"hysteria2", "hy2"}:
        if server_ports:
            extra["server_ports"] = server_ports
        hop_interval = normalize_hop_interval(proxy.get("hop-interval") or proxy.get("hop_interval"))
        if hop_interval:
            extra["hop_interval"] = hop_interval
        obfs = str(proxy.get("obfs") or "").strip().lower()
        if obfs and obfs != "none":
            if obfs != "salamander":
                raise SystemExit(f"unsupported hysteria2 obfs for {tag}: {obfs}")
            obfs_pw = str(proxy.get("obfs-password") or proxy.get("obfs_password") or "")
            if not obfs_pw:
                raise SystemExit(f"hysteria2 salamander obfs requires obfs-password for {tag}")
            extra["obfs"] = obfs
            extra["obfs_password"] = obfs_pw
        up_mbps = parse_mbps_value(proxy.get("up"))
        down_mbps = parse_mbps_value(proxy.get("down"))
        if up_mbps > 0:
            extra["up_mbps"] = up_mbps
        if down_mbps > 0:
            extra["down_mbps"] = down_mbps
        raw_pin = proxy.get("fingerprint") or proxy.get("pin-sha256") or proxy.get("pin_sha256")
        if raw_pin:
            pin_val = str(raw_pin).replace(":", "").replace("-", "").strip().lower()
            if pin_val:
                extra["pin_sha256"] = pin_val
    fp = proxy.get("client-fingerprint")
    if fp:
        extra["fp"] = str(fp)
    reality_opts = proxy.get("reality-opts")
    if isinstance(reality_opts, dict) and reality_opts:
        extra["security"] = "reality"
        if reality_opts.get("public-key"):
            extra["pbk"] = str(reality_opts["public-key"])
        if reality_opts.get("short-id") is not None and str(reality_opts.get("short-id")).strip() != "":
            extra["sid"] = str(reality_opts["short-id"])
    if proxy.get("flow"):
        extra["flow"] = str(proxy["flow"])

    sni = str(proxy.get("sni") or proxy.get("servername") or server)
    type_map = {
        "trojan": "trojan",
        "hysteria2": "hysteria2",
        "hy2": "hysteria2",
        "ss": "shadowsocks",
        "shadowsocks": "shadowsocks",
        "vmess": "vmess",
        "vless": "vless",
        "socks": "socks5",
        "socks5": "socks5",
        "http": "http",
        "https": "http",
    }
    mapped = type_map.get(typ)
    if not mapped:
        raise SystemExit(f"unsupported proxy type for {tag}: {typ}")

    if mapped == "shadowsocks":
        raw_plugin = _opt_str(proxy.get("plugin")).strip()
        if raw_plugin:
            plugin_lower = raw_plugin.lower()
            plugin_map = {
                "obfs": "obfs-local",
                "obfs-local": "obfs-local",
                "v2ray-plugin": "v2ray-plugin",
            }
            mapped_plugin = plugin_map.get(plugin_lower)
            if not mapped_plugin:
                raise SystemExit(f"unsupported shadowsocks plugin for {tag}: {raw_plugin}")
            extra["plugin"] = mapped_plugin
            raw_plugin_opts = proxy.get("plugin-opts") if proxy.get("plugin-opts") is not None else proxy.get("plugin_opts")
            if isinstance(raw_plugin_opts, dict):
                opt_parts: list[str] = []
                for ok, ov in raw_plugin_opts.items():
                    if ov is None or ov is False:
                        continue
                    ks = str(ok).strip()
                    if not ks:
                        continue
                    if mapped_plugin == "obfs-local":
                        if ks == "mode":
                            ks = "obfs"
                        elif ks == "host":
                            ks = "obfs-host"
                    if ov is True:
                        opt_parts.append(ks)
                    elif not isinstance(ov, (dict, list)):
                        val_s = str(ov).strip()
                        if val_s:
                            opt_parts.append(f"{ks}={val_s}")
                if opt_parts:
                    extra["plugin_opts"] = ";".join(opt_parts)
            elif isinstance(raw_plugin_opts, str) and raw_plugin_opts.strip():
                extra["plugin_opts"] = raw_plugin_opts.strip()

    tls_enabled = (
        typ in {"trojan", "https", "hysteria2", "hy2"}
        or _parse_bool(proxy.get("tls"), default=False)
        or (typ == "vless" and bool(reality_opts))
    )
    if mapped == "socks5" and _parse_bool(proxy.get("tls"), default=False):
        raise SystemExit(
            f"proxy {tag}: socks5 with tls: true is not supported by sing-box (refusing plaintext downgrade)"
        )
    password = _opt_str(proxy.get("password"))
    if typ in {"hysteria2", "hy2"} and not password:
        raw_auth = proxy.get("auth-str") if proxy.get("auth-str") is not None else proxy.get("auth")
        password = _opt_str(raw_auth)
    raw_alter_id = proxy.get("alterId") if proxy.get("alterId") is not None else proxy.get("alter-id")
    alter_id = int(raw_alter_id) if raw_alter_id is not None and str(raw_alter_id).strip() else 0
    raw_sec = proxy.get("cipher") if proxy.get("cipher") is not None else proxy.get("security")
    raw_method = proxy.get("cipher") if proxy.get("cipher") is not None else proxy.get("method")
    if _parse_bool(proxy.get("tfo"), default=False):
        extra["tfo"] = True
    cfg = ProxyConfig(
        type=mapped,
        server=server,
        port=port,
        username=_opt_str(proxy.get("username")),
        password=password,
        uuid=_opt_str(proxy.get("uuid")),
        alter_id=alter_id,
        security=_opt_str(raw_sec).strip() or "auto",
        method=_opt_str(raw_method).strip(),
        tls=tls_enabled,
        sni=sni if tls_enabled else "",
        extra=extra,
    )
    return build_outbound(cfg, tag=tag, detour=detour)


_SINGBOX_DEFAULT_URLTEST_INTERVAL_SECONDS = 180.0
_SINGBOX_DEFAULT_IDLE_TIMEOUT_SECONDS = 1800.0
_DYNAMIC_GROUP_TYPES = frozenset({"url-test", "fallback", "load-balance"})
_APPROXIMATED_DYNAMIC_GROUP_TYPES = frozenset({"fallback", "load-balance"})


def _describe_group_approximation(group: dict[str, Any]) -> dict[str, str] | None:
    tag = _opt_str(group.get("name")).strip()
    gtype = _opt_str(group.get("type")).strip().lower()
    if gtype not in _APPROXIMATED_DYNAMIC_GROUP_TYPES:
        return None
    if gtype == "fallback":
        note = "sing-box has no native fallback outbound; approximated with urltest (selects fastest healthy member)"
    else:
        note = "sing-box has no native load-balance outbound; approximated with urltest (selects fastest healthy member)"
    return {
        "name": tag,
        "mihomo_type": gtype,
        "singbox_type": "urltest",
        "note": note,
    }


_DURATION_TOKEN_RE = re.compile(r"(\d+(?:\.\d+)?)(ns|us|µs|ms|s|m|h)")
_COMPOUND_DURATION_RE = re.compile(r"(?:\d+(?:\.\d+)?(?:ns|us|µs|ms|s|m|h))+")
_DURATION_UNIT_SECONDS: dict[str, float] = {
    "ns": 1e-9,
    "us": 1e-6,
    "µs": 1e-6,
    "ms": 1e-3,
    "s": 1.0,
    "m": 60.0,
    "h": 3600.0,
}


def _normalize_urltest_interval(raw: Any) -> str | None:
    if raw is None or isinstance(raw, bool):
        return None
    if isinstance(raw, (int, float)):
        if isinstance(raw, float) and not math.isfinite(raw):
            return None
        secs = int(raw)
        return f"{secs}s" if secs > 0 else None
    text = str(raw).strip()
    if not text:
        return None
    if text.isdigit():
        secs = int(text)
        return f"{secs}s" if secs > 0 else None
    if _COMPOUND_DURATION_RE.fullmatch(text):
        secs = _duration_to_seconds(text)
        return text if secs is not None and math.isfinite(secs) and secs > 0 else None
    return None


def _duration_to_seconds(text: str) -> float | None:
    stripped = text.strip()
    if not _COMPOUND_DURATION_RE.fullmatch(stripped):
        return None
    total = 0.0
    for m in _DURATION_TOKEN_RE.finditer(stripped):
        val = float(m.group(1))
        if not math.isfinite(val):
            return None
        total += val * _DURATION_UNIT_SECONDS[m.group(2)]
    return total if math.isfinite(total) else None


def group_to_outbound(group: dict[str, Any], reachable: set[str]) -> dict[str, Any]:
    tag = _opt_str(group.get("name")).strip()
    members = [_opt_str(x) for x in (group.get("proxies") or []) if x is not None and _opt_str(x) in reachable]
    if not tag or not members:
        raise SystemExit(f"group {tag or '<unnamed>'} has no reachable proxy members")
    group_type = _opt_str(group.get("type")).strip().lower()
    if group_type in _DYNAMIC_GROUP_TYPES:
        out: dict[str, Any] = {
            "type": "urltest",
            "tag": tag,
            "outbounds": members,
        }
        url = _opt_str(group.get("url")).strip()
        if url:
            out["url"] = url
        interval = _normalize_urltest_interval(group.get("interval"))
        interval_secs = _duration_to_seconds(interval) if interval else None
        if interval:
            out["interval"] = interval
        raw_idle = group.get("idle-timeout")
        if raw_idle is None:
            raw_idle = group.get("idle_timeout")
        idle_timeout = _normalize_urltest_interval(raw_idle)
        idle_secs = _duration_to_seconds(idle_timeout) if idle_timeout else None
        effective_interval_secs = (
            interval_secs if interval_secs is not None else _SINGBOX_DEFAULT_URLTEST_INTERVAL_SECONDS
        )
        if idle_secs is not None:
            if idle_secs < effective_interval_secs:
                # sing-box 1.12 defaults urltest interval to 3m and rejects interval > idle_timeout.
                out["idle_timeout"] = (
                    f"{int(math.ceil(max(effective_interval_secs * 2.0, _SINGBOX_DEFAULT_IDLE_TIMEOUT_SECONDS)))}s"
                )
            else:
                out["idle_timeout"] = idle_timeout
        elif interval_secs is not None and interval_secs > _SINGBOX_DEFAULT_IDLE_TIMEOUT_SECONDS:
            # sing-box 1.12 defaults idle_timeout to 30m and rejects interval > idle_timeout.
            out["idle_timeout"] = f"{int(math.ceil(interval_secs * 2.0))}s"
        raw_tol = group.get("tolerance")
        if raw_tol is not None and not isinstance(raw_tol, bool):
            if isinstance(raw_tol, float) and not math.isfinite(raw_tol):
                tol = None
            else:
                try:
                    tol = int(raw_tol)
                except (TypeError, ValueError, OverflowError):
                    tol = None
            if tol is not None:
                if tol > 65535:
                    raise SystemExit(
                        f"group {tag} has tolerance {tol} exceeding sing-box uint16 limit (0..65535)"
                    )
                if tol >= 0:
                    out["tolerance"] = tol
        return out
    return {
        "type": "selector",
        "tag": tag,
        "outbounds": members,
        "default": members[0],
    }


def group_to_selector(group: dict[str, Any], reachable: set[str]) -> dict[str, Any]:
    return group_to_outbound(group, reachable)


def collect_reachable(
    tag: str,
    proxies: dict[str, dict[str, Any]],
    groups: dict[str, dict[str, Any]],
    seen: set[str] | None = None,
    visiting: set[str] | None = None,
) -> list[str]:
    seen = seen if seen is not None else set()
    visiting = visiting if visiting is not None else set()
    if tag in visiting:
        raise SystemExit(f"cyclic dialer-proxy/group chain detected at: {tag}")
    if tag in seen:
        return []
    if tag in {"DIRECT", "REJECT"}:
        raise SystemExit(f"policy chain contains bypass target: {tag}")
    visiting.add(tag)
    seen.add(tag)

    ordered = [tag]
    if tag in groups:
        for member in groups[tag].get("proxies") or []:
            member_tag = str(member)
            if member_tag in {"DIRECT", "REJECT"}:
                continue
            ordered.extend(collect_reachable(member_tag, proxies, groups, seen, visiting))
    elif tag in proxies:
        detour = proxies[tag].get("dialer-proxy")
        if detour:
            ordered.extend(collect_reachable(str(detour), proxies, groups, seen, visiting))
    else:
        raise SystemExit(f"policy/proxy referenced but not found: {tag}")
    visiting.discard(tag)
    return ordered


def _collect_first_hops(
    tag: str,
    proxies: dict[str, dict[str, Any]],
    groups: dict[str, dict[str, Any]],
    visiting: set[str] | None = None,
    memo: dict[str, set[str]] | None = None,
) -> set[str]:
    if memo is None:
        memo = {}
    if tag in memo:
        return memo[tag]
    visiting = visiting if visiting is not None else set()
    if tag in visiting:
        return set()
    visiting.add(tag)
    hops: set[str] = set()
    if tag in groups:
        for member in groups[tag].get("proxies") or []:
            mtag = str(member)
            if mtag in {"DIRECT", "REJECT"}:
                continue
            hops.update(_collect_first_hops(mtag, proxies, groups, visiting, memo))
    elif tag in proxies:
        detour = proxies[tag].get("dialer-proxy")
        if detour:
            hops.update(_collect_first_hops(str(detour), proxies, groups, visiting, memo))
        else:
            hops.add(tag)
    else:
        hops.add(tag)
    visiting.discard(tag)
    memo[tag] = hops
    return hops


def describe_chain(
    policy: str,
    proxies: dict[str, dict[str, Any]],
    groups: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    selected = policy
    seen_groups: set[str] = set()
    while selected in groups and selected not in seen_groups:
        seen_groups.add(selected)
        grp = groups[selected]
        members = [str(x) for x in (grp.get("proxies") or []) if str(x) not in {"DIRECT", "REJECT"}]
        gtype = _opt_str(grp.get("type")).strip().lower() or "select"
        if gtype in _DYNAMIC_GROUP_TYPES and len(members) > 1:
            hops = _collect_first_hops(selected, proxies, groups)
            dyn_label = f"dynamic({selected})"
            first_hop = next(iter(hops)) if len(hops) == 1 else dyn_label
            logical_path = [first_hop, dyn_label] if first_hop != dyn_label else [dyn_label]
            return {
                "selected_outbound": selected,
                "dynamic_selection": True,
                "selection_mode": gtype,
                "candidate_outbounds": members,
                "dial_first_hop": first_hop,
                "exit_outbound": dyn_label,
                "logical_path": logical_path,
            }
        if not members:
            break
        selected = members[0]

    detours: list[str] = []
    cursor = selected
    seen: set[str] = set()
    dynamic_selection = False
    selection_mode: str | None = None
    candidate_outbounds: list[str] | None = None
    dial_first_hop: str | None = None

    while cursor not in seen:
        seen.add(cursor)
        if cursor not in proxies:
            break
        detour = proxies[cursor].get("dialer-proxy")
        if not detour:
            break
        nxt = str(detour)
        if nxt in groups:
            grp_cursor = nxt
            resolved_proxy: str | None = None
            while grp_cursor in groups and grp_cursor not in seen:
                seen.add(grp_cursor)
                grp = groups[grp_cursor]
                members = [str(x) for x in (grp.get("proxies") or []) if str(x) not in {"DIRECT", "REJECT"}]
                gtype = _opt_str(grp.get("type")).strip().lower() or "select"
                if gtype in _DYNAMIC_GROUP_TYPES and len(members) > 1:
                    hops = _collect_first_hops(grp_cursor, proxies, groups)
                    dyn_label = f"dynamic({grp_cursor})"
                    detours.append(dyn_label)
                    first_hop = next(iter(hops)) if len(hops) == 1 else dyn_label
                    if first_hop != dyn_label:
                        detours.append(first_hop)
                    dynamic_selection = True
                    selection_mode = gtype
                    candidate_outbounds = members
                    dial_first_hop = first_hop
                    resolved_proxy = None
                    break
                if not members:
                    detours.append(grp_cursor)
                    resolved_proxy = None
                    break
                grp_cursor = members[0]
            else:
                if grp_cursor not in seen:
                    resolved_proxy = grp_cursor
            if resolved_proxy is None:
                break
            detours.append(resolved_proxy)
            cursor = resolved_proxy
        else:
            detours.append(nxt)
            cursor = nxt

    result: dict[str, Any] = {
        "selected_outbound": selected,
        "dynamic_selection": dynamic_selection,
        "dial_first_hop": dial_first_hop if dial_first_hop is not None else (detours[-1] if detours else selected),
        "exit_outbound": selected,
        "logical_path": list(reversed(detours)) + [selected],
    }
    if dynamic_selection:
        if selection_mode:
            result["selection_mode"] = selection_mode
        if candidate_outbounds is not None:
            result["candidate_outbounds"] = candidate_outbounds
    return result


def _parse_rule_details(line: str) -> tuple[str, str, str, bool, list[str]] | None:
    raw = line.strip()
    if not raw or raw.startswith("#"):
        return None
    parts = [part.strip() for part in raw.split(",")]
    has_src = False
    while len(parts) > 3 and parts[-1].lower() in {"no-resolve", "src"}:
        if parts.pop().lower() == "src":
            has_src = True
    if len(parts) < 2:
        return None
    kind = parts[0].upper()
    # Detect malformed/unknown trailing flags after a REJECT/REJECT-DROP target (e.g.
    # trailing comma `IP-CIDR,203.0.113.0/24,REJECT,` or `...,REJECT,unknown-flag`) so
    # fail-closed REJECT enforcement cannot be bypassed by misclassifying it as ignored_other.
    if len(parts) > 3 and parts[-1].upper() not in REJECT_TARGETS and parts[2].upper() in REJECT_TARGETS:
        return kind, parts[1], parts[2], has_src, parts[3:]
    target = parts[-1]
    value = ",".join(parts[1:-1]).strip() if len(parts) >= 3 else ""
    return kind, value, target, has_src, []


def parse_rule_parts(line: str) -> tuple[str, str, str] | None:
    details = _parse_rule_details(line)
    if not details:
        return None
    kind, value, target, _, _ = details
    return kind, value, target


REJECT_TARGETS: frozenset[str] = frozenset({"REJECT", "REJECT-DROP"})


def _apply_rule_matcher(rule: dict[str, Any], kind: str, value: str, *, has_src: bool = False) -> bool:
    if not value:
        return False
    if has_src and kind not in {"IP-CIDR", "IP-CIDR6"}:
        return False
    if kind == "DOMAIN":
        rule["domain"] = [value]
    elif kind == "DOMAIN-SUFFIX":
        suffix = value.lstrip(".")
        if not suffix:
            return False
        rule["domain_suffix"] = [suffix]
    elif kind == "DOMAIN-KEYWORD":
        rule["domain_keyword"] = [value]
    elif kind == "DOMAIN-REGEX":
        rule["domain_regex"] = [value]
    elif kind in {"IP-CIDR", "IP-CIDR6"}:
        if "/" not in value:
            return False
        try:
            net = ipaddress.ip_network(value, strict=False)
        except ValueError:
            return False
        expected_ver = 4 if kind == "IP-CIDR" else 6
        if net.version != expected_ver:
            return False
        rule["source_ip_cidr" if has_src else "ip_cidr"] = [str(net)]
    else:
        return False
    return True


def convert_rule(line: str, policy: str) -> dict[str, Any] | None:
    parsed = _parse_rule_details(line)
    if not parsed:
        return None
    kind, value, target, has_src, extra_opts = parsed
    if extra_opts:
        return None
    target_upper = target.upper()
    if target == policy:
        rule: dict[str, Any] = {"outbound": policy}
    elif target_upper in REJECT_TARGETS:
        rule = {"action": "reject"}
        if target_upper == "REJECT-DROP":
            rule["method"] = "drop"
    else:
        return None
    if not _apply_rule_matcher(rule, kind, value, has_src=has_src):
        return None
    return rule


def _rule_precedes_internal_direct(
    rule: dict[str, Any],
    internal_nets: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
) -> bool:
    if "source_ip_cidr" in rule:
        return True
    if "ip_cidr" in rule:
        for cidr in rule["ip_cidr"]:
            try:
                net = ipaddress.ip_network(cidr, strict=False)
            except ValueError:
                continue
            allowed_nets = ALLOWED_INTERNAL_V4_NETS if net.version == 4 else ALLOWED_INTERNAL_V6_NETS
            if any(net.overlaps(an) for an in allowed_nets) or any(net.overlaps(inet) for inet in internal_nets):
                return True
    return False


def build_config(
    data: dict[str, Any],
    *,
    policy: str,
    dns_server: str,
    tun_address: str,
    tun_mtu: int,
    internal_cidrs: list[str],
    internal_domains: list[str],
    direct_domain_keywords: list[str],
    direct_dns_server: str,
    gateway_listen_ip: str = "",
    lan_subnet: str = "",
    allow_drop_reject_rules: bool = False,
) -> tuple[dict[str, Any], dict[str, Any]]:
    proxies = by_name(data.get("proxies") or [], "proxy")
    groups = by_name(data.get("proxy-groups") or [], "proxy group")
    reachable_chain = collect_reachable(policy, proxies, groups)
    chain_description = describe_chain(policy, proxies, groups)
    reachable = set(reachable_chain)

    outbounds: list[dict[str, Any]] = []
    approximated_groups: list[dict[str, str]] = []
    for tag in reachable_chain:
        if tag in groups:
            outbounds.append(group_to_outbound(groups[tag], reachable))
            approx = _describe_group_approximation(groups[tag])
            if approx is not None:
                approximated_groups.append(approx)
        elif tag in proxies:
            outbounds.append(proxy_to_outbound(proxies[tag]))
    outbounds.append({"type": "direct", "tag": "internal-direct"})

    rules: list[dict[str, Any]] = []
    converted_policy = 0
    converted_reject = 0
    ignored_direct = 0
    ignored_reject = 0
    ignored_other = 0
    unsupported_reject_rules: list[str] = []
    for raw_rule in data.get("rules") or []:
        text = str(raw_rule).strip()
        parsed_rule = _parse_rule_details(text)
        if not parsed_rule:
            continue
        _, _, target, _, _ = parsed_rule
        target_upper = target.upper()
        if target == policy:
            rule = convert_rule(text, policy)
            if rule:
                rules.append(rule)
                converted_policy += 1
        elif target_upper in REJECT_TARGETS:
            rule = convert_rule(text, policy)
            if rule:
                rules.append(rule)
                converted_reject += 1
            elif allow_drop_reject_rules:
                ignored_reject += 1
                unsupported_reject_rules.append(text)
            else:
                raise ValueError(
                    f"Unsupported Mihomo {target_upper} rule cannot be preserved accurately in sing-box: {text!r}. "
                    "Use valid DOMAIN/DOMAIN-SUFFIX/DOMAIN-KEYWORD/DOMAIN-REGEX/IP-CIDR/IP-CIDR6 rules, "
                    "or pass --allow-drop-reject-rules to explicitly opt into dropping unsupported reject rules."
                )
        elif target_upper == "DIRECT":
            ignored_direct += 1
        else:
            ignored_other += 1

    internal_nets: list[ipaddress.IPv4Network | ipaddress.IPv6Network] = []
    for cidr in internal_cidrs:
        try:
            internal_nets.append(ipaddress.ip_network(cidr, strict=False))
        except ValueError:
            pass

    pre_internal_rules: list[dict[str, Any]] = []
    post_private_rules: list[dict[str, Any]] = []
    for rule in rules:
        if _rule_precedes_internal_direct(rule, internal_nets):
            pre_internal_rules.append(rule)
        else:
            post_private_rules.append(rule)

    internal_rules: list[dict[str, Any]] = [
        {"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"},
    ]
    internal_rules.extend(pre_internal_rules)
    if internal_cidrs:
        internal_rules.append({"ip_cidr": internal_cidrs, "outbound": "internal-direct"})
    # Internal domains are resolved via direct-dns (dns.rules), while private-IP routing
    # stays strictly bound to approved internal_cidrs so spoofed TLS SNI / HTTP Host headers
    # cannot bypass ip_is_private: reject for unapproved RFC1918/CGNAT destinations.
    internal_rules.append({"ip_is_private": True, "action": "reject"})
    domain_keys = ("domain", "domain_suffix", "domain_keyword", "domain_regex")
    has_domain_route_rules = bool(direct_domain_keywords) or any(
        any(k in r for k in domain_keys) for r in rules
    )
    if has_domain_route_rules:
        internal_rules.append({"network": "tcp", "action": "sniff", "sniffer": ["http", "tls"], "timeout": "100ms"})
    internal_rules.extend(post_private_rules)
    if direct_domain_keywords:
        internal_rules.append({"domain_keyword": direct_domain_keywords, "outbound": "internal-direct"})

    inbounds = [tun_inbound(tun_address, tun_mtu, lan_subnet=lan_subnet)]
    pre_rules: list[dict[str, Any]] = []
    if gateway_listen_ip:
        inbounds.append(dns_inbound(gateway_listen_ip))
        pre_rules.append({"inbound": "dns-in", "action": "hijack-dns"})
    pre_rules.extend([
        {"network": "udp", "port": [443, 3478, 3479, 5349, 19302], "action": "reject"},
        {"network": "udp", "action": "sniff", "sniffer": ["dns"], "timeout": "50ms"},
        {"network": "tcp", "port": 53, "action": "sniff", "sniffer": ["dns"], "timeout": "50ms"},
        {"protocol": "dns", "action": "hijack-dns"},
    ])

    dns_cfg = dns_section(
        dns_server,
        direct_dns_server,
        direct_domain_keywords,
        final_policy=policy,
        internal_domains=internal_domains,
    )
    mihomo_dns_rules: list[dict[str, Any]] = []
    for r in rules:
        dom_match = {k: r[k] for k in domain_keys if k in r}
        if not dom_match:
            continue
        if r.get("action") == "reject":
            dr: dict[str, Any] = {**dom_match, "action": "reject"}
            if "method" in r:
                dr["method"] = r["method"]
            mihomo_dns_rules.append(dr)
        elif r.get("outbound") == policy:
            mihomo_dns_rules.append({**dom_match, "server": "remote-dns"})
    if mihomo_dns_rules:
        existing_dns_rules = list(dns_cfg.get("rules") or [])
        kw_dns_idx = next(
            (i for i, dr in enumerate(existing_dns_rules) if dr.get("server") == "direct-dns" and "domain_keyword" in dr),
            len(existing_dns_rules),
        )
        dns_cfg["rules"] = existing_dns_rules[:kw_dns_idx] + mihomo_dns_rules + existing_dns_rules[kw_dns_idx:]

    config = {
        "log": {"level": "warn", "timestamp": True},
        "dns": dns_cfg,
        "inbounds": inbounds,
        "outbounds": outbounds,
        "route": {
            "rules": pre_rules + internal_rules,
            "final": policy,
            "auto_detect_interface": True,
            "default_domain_resolver": "direct-dns",
        },
    }
    summary = {
        "policy": policy,
        "reachable_chain": reachable_chain,
        "dynamic_selection": bool(chain_description.get("dynamic_selection", False)),
        "approximated_groups": approximated_groups,
        "dial_first_hop": chain_description["dial_first_hop"],
        "exit_outbound": chain_description["exit_outbound"],
        "logical_path": chain_description["logical_path"],
        "converted_policy_rules": converted_policy,
        "converted_reject_rules": converted_reject,
        "ignored_direct_rules": ignored_direct,
        "ignored_reject_rules": ignored_reject,
        "unsupported_reject_rules": unsupported_reject_rules,
        "ignored_other_rules": ignored_other,
        "internal_direct_cidrs": internal_cidrs,
        "internal_direct_domains": internal_domains,
        "direct_domain_keywords": direct_domain_keywords,
        "direct_dns_server": direct_dns_server,
        "route_final": policy,
        "inbound": "tun0",
    }
    return config, summary


def verify_no_bypass(config: dict[str, Any], summary: dict[str, Any]) -> None:
    policy = summary["policy"]
    if config.get("route", {}).get("final") != policy:
        raise SystemExit("route.final is not the chain policy")

    if int(summary.get("ignored_reject_rules") or 0) > 0:
        raise SystemExit(
            f"mihomo REJECT policy degraded ({summary['ignored_reject_rules']} reject rule(s) dropped)"
        )

    expected_reject = int(summary.get("converted_reject_rules") or 0)
    actual_user_reject = 0
    imds_set = set(IMDS_REJECT_CIDRS)
    seen_direct_cidrs: list[ipaddress.IPv4Network | ipaddress.IPv6Network] = []
    seen_direct_keywords: list[str] = []
    for rule in config.get("route", {}).get("rules", []):
        if rule.get("action") == "reject":
            is_builtin = (
                rule.get("ip_is_private") is True
                or (isinstance(rule.get("ip_cidr"), list) and set(rule["ip_cidr"]) == imds_set)
                or rule.get("network") == "udp"
            )
            if not is_builtin:
                actual_user_reject += 1
                if "ip_cidr" in rule and seen_direct_cidrs:
                    for raw_cidr in rule["ip_cidr"]:
                        try:
                            rnet = ipaddress.ip_network(raw_cidr, strict=False)
                        except ValueError:
                            continue
                        if any(rnet.overlaps(dnet) for dnet in seen_direct_cidrs):
                            raise SystemExit(f"mihomo REJECT ip_cidr rule is shadowed by earlier internal-direct rule: {rule}")
                if "source_ip_cidr" in rule and seen_direct_cidrs:
                    raise SystemExit(f"mihomo REJECT source_ip_cidr rule is shadowed by earlier internal-direct rule: {rule}")
                if any(k in rule for k in ("domain", "domain_suffix", "domain_keyword", "domain_regex")) and seen_direct_keywords:
                    raise SystemExit(f"mihomo REJECT domain rule is shadowed by earlier direct domain_keyword rule: {rule}")
            continue
        outbound = rule.get("outbound")
        if outbound is None or outbound == policy:
            continue
        if outbound == "internal-direct":
            if rule.get("ip_is_private") is True:
                raise SystemExit(f"internal-direct rule must not bypass ip_is_private via domain/sniff: {rule}")
            if not any(key in rule for key in ("ip_cidr", "domain_keyword")):
                raise SystemExit(f"internal-direct rule is too broad: {rule}")
            if "ip_cidr" in rule:
                raw_list = rule["ip_cidr"] if isinstance(rule["ip_cidr"], list) else [rule["ip_cidr"]]
                for raw_cidr in raw_list:
                    try:
                        seen_direct_cidrs.append(ipaddress.ip_network(raw_cidr, strict=False))
                    except ValueError:
                        pass
            if "domain_keyword" in rule:
                kw_list = rule["domain_keyword"] if isinstance(rule["domain_keyword"], list) else [rule["domain_keyword"]]
                seen_direct_keywords.extend(str(k) for k in kw_list if str(k))
            continue
        raise SystemExit(f"route rule bypasses chain policy: {outbound}")

    if actual_user_reject < expected_reject:
        raise SystemExit(
            f"missing converted REJECT rules in route.rules (expected {expected_reject}, found {actual_user_reject})"
        )

    outbounds = {item.get("tag"): item for item in config.get("outbounds", [])}
    for tag in summary["reachable_chain"]:
        if tag not in outbounds:
            raise SystemExit(f"missing outbound in chain: {tag}")

    if not any(item.get("detour") for item in config.get("outbounds", [])):
        raise SystemExit("no dialer-proxy/detour chain was generated")

    for item in config.get("outbounds", []):
        if item.get("type") == "direct" and item.get("tag") != "internal-direct":
            raise SystemExit(f"unexpected direct outbound tag: {item.get('tag')}")


def split_csv(values: list[str]) -> list[str]:
    result: list[str] = []
    for value in values:
        for item in value.split(","):
            item = item.strip()
            if item:
                result.append(item)
    return result


def validate_internal_cidrs(cidrs: list[str]) -> None:
    for cidr in cidrs:
        try:
            network = ipaddress.ip_network(cidr, strict=False)
        except ValueError as exc:
            raise SystemExit(f"invalid internal CIDR: {cidr}") from exc
        if is_forbidden_direct_cidr(network):
            raise SystemExit(f"refusing forbidden link-local/wildcard direct CIDR: {cidr}")
        if not is_internal_direct_cidr(network):
            raise SystemExit(f"refusing non-internal direct CIDR: {cidr}")


def validate_internal_domains(domains: list[str]) -> None:
    for domain in domains:
        normalized = domain.rstrip(".").lower()
        allowed = (
            normalized == "localhost"
            or normalized == "host.docker.internal"
            or "." not in normalized
            or normalized.endswith(".localhost")
            or normalized.endswith(".local")
            or normalized.endswith(".internal")
            or normalized.endswith(".docker.internal")
        )
        if not allowed:
            raise SystemExit(f"refusing non-internal direct domain: {domain}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="Mihomo YAML input")
    parser.add_argument("-o", "--output", type=Path, help="sing-box JSON output")
    parser.add_argument("--policy", default=DEFAULT_POLICY, help="Mihomo policy/group to use as route.final")
    parser.add_argument("--dns-server", default="https://1.1.1.1/dns-query")
    parser.add_argument("--direct-dns-server", default="127.0.0.11", help="DNS server used for direct domain keywords")
    parser.add_argument(
        "--direct-domain-keyword",
        action="append",
        default=[],
        help="Domain keyword allowed to use internal-direct, with DNS resolved through direct DNS.",
    )
    parser.add_argument("--tun-address", default="198.18.0.1/30")
    parser.add_argument("--tun-mtu", type=int, default=9000)
    parser.add_argument("--gateway-listen-ip", default="", help="Optional LAN gateway IP for port-53 DNS inbound")
    parser.add_argument("--lan-subnet", default="", help="Optional isolated LAN CIDR excluded from tun0")
    parser.add_argument(
        "--internal-cidr",
        action="append",
        default=[],
        help="CIDR allowed to use internal-direct.",
    )
    parser.add_argument(
        "--internal-domain",
        action="append",
        default=[],
        help="Exact domain allowed to use internal-direct.",
    )
    parser.add_argument(
        "--no-default-lan",
        action="store_true",
        help="do not include default RFC1918 + Tailscale LAN CIDRs (keep loopback/localhost defaults)",
    )
    parser.add_argument(
        "--no-default-internal",
        action="store_true",
        help="do not include the default internal allowlist",
    )
    parser.add_argument(
        "--allow-drop-reject-rules",
        action="store_true",
        help="allow dropping unsupported Mihomo REJECT/REJECT-DROP rules instead of failing closed",
    )
    parser.add_argument("--summary", action="store_true", help="print a redacted summary to stderr")
    parser.add_argument("--verify-no-bypass", action="store_true")
    args = parser.parse_args()

    data = load_yaml(args.input)
    internal_cidrs = split_csv(args.internal_cidr)
    internal_domains = split_csv(args.internal_domain)
    direct_domain_keywords = split_csv(args.direct_domain_keyword)
    direct_dns_server = args.direct_dns_server.strip() or "127.0.0.11"
    if not args.no_default_internal:
        base_cidrs = ["127.0.0.0/8"] if args.no_default_lan else list(DEFAULT_INTERNAL_CIDRS)
        internal_cidrs = base_cidrs + internal_cidrs
        internal_domains = DEFAULT_INTERNAL_DOMAINS + internal_domains
    validate_internal_cidrs(internal_cidrs)
    deduped_cidrs: list[str] = []
    seen_cidrs: set[str] = set()
    for cidr in internal_cidrs:
        norm = str(ipaddress.ip_network(cidr, strict=False))
        if norm not in seen_cidrs:
            seen_cidrs.add(norm)
            deduped_cidrs.append(norm)
    internal_cidrs = deduped_cidrs
    validate_internal_domains(internal_domains)
    try:
        config, summary = build_config(
            data,
            policy=args.policy,
            dns_server=args.dns_server,
            tun_address=args.tun_address,
            tun_mtu=args.tun_mtu,
            internal_cidrs=internal_cidrs,
            internal_domains=internal_domains,
            direct_domain_keywords=direct_domain_keywords,
            direct_dns_server=direct_dns_server,
            gateway_listen_ip=args.gateway_listen_ip.strip(),
            lan_subnet=args.lan_subnet.strip(),
            allow_drop_reject_rules=args.allow_drop_reject_rules,
        )
    except ValueError as exc:
        raise SystemExit(str(exc)) from exc
    if args.verify_no_bypass:
        verify_no_bypass(config, summary)

    rendered = json.dumps(config, ensure_ascii=False, indent=2)
    if args.output:
        args.output.write_text(rendered + "\n", encoding="utf-8")
    else:
        print(rendered)

    if args.summary:
        print(json.dumps(summary, ensure_ascii=False, indent=2), file=sys.stderr)
    else:
        for item in summary.get("approximated_groups") or []:
            print(
                f"Warning: Mihomo group '{item['name']}' (type={item['mihomo_type']}) "
                f"approximated as sing-box {item['singbox_type']}: {item['note']}",
                file=sys.stderr,
            )
        for dropped in summary.get("unsupported_reject_rules") or []:
            print(
                f"Warning: dropped unsupported Mihomo REJECT rule (--allow-drop-reject-rules): {dropped}",
                file=sys.stderr,
            )


if __name__ == "__main__":
    main()
