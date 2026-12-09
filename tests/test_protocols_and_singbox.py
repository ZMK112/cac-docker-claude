from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "docker"))

from lib import config as cc_config  # noqa: E402
from lib import geo  # noqa: E402
from lib.protocols import parse  # noqa: E402
from lib.singbox import render  # noqa: E402


class ProtocolsAndSingboxTests(unittest.TestCase):
    def test_compact_password_with_colons(self) -> None:
        proxy = parse("1.2.3.4:1080:alice:pa:ss:word")
        self.assertEqual(proxy.type, "socks5")
        self.assertEqual(proxy.server, "1.2.3.4")
        self.assertEqual(proxy.port, 1080)
        self.assertEqual(proxy.username, "alice")
        self.assertEqual(proxy.password, "pa:ss:word")

    def test_socks_share_variants(self) -> None:
        unauth = parse("socks://1.2.3.4:1080/#tag")
        self.assertEqual((unauth.type, unauth.server, unauth.port, unauth.username), ("socks5", "1.2.3.4", 1080, ""))

        ipv6 = parse("socks://[::1]:1080")
        self.assertEqual((ipv6.server, ipv6.port), ("::1", 1080))

        b64_auth = base64.b64encode(b"user:sec:ret").decode()
        authed = parse(f"socks://{b64_auth}@proxy.example.com:1080/?foo=bar#node")
        self.assertEqual((authed.server, authed.port, authed.username, authed.password), ("proxy.example.com", 1080, "user", "sec:ret"))

    def test_shadowsocks_sip002_query_and_ipv6(self) -> None:
        userinfo = base64.urlsafe_b64encode(b"aes-256-gcm:p@ss").decode().rstrip("=")
        proxy = parse(f"ss://{userinfo}@[2001:db8::1]:8388/?plugin=v2ray-plugin#tag")
        self.assertEqual(proxy.type, "shadowsocks")
        self.assertEqual(proxy.server, "2001:db8::1")
        self.assertEqual(proxy.port, 8388)
        self.assertEqual(proxy.method, "aes-256-gcm")
        self.assertEqual(proxy.password, "p@ss")

    def test_vmess_ws_empty_aid_and_fragment(self) -> None:
        payload = {
            "add": "vmess.example.com",
            "port": "443",
            "id": "00000000-0000-0000-0000-000000000000",
            "aid": "",
            "scy": "",
            "net": "ws",
            "host": "cdn.example.com",
            "path": "/ws",
            "tls": "tls",
            "sni": "",
        }
        encoded = base64.b64encode(json.dumps(payload).encode()).decode()
        proxy = parse(f"vmess://{encoded}#label")
        self.assertEqual(proxy.alter_id, 0)
        self.assertEqual(proxy.sni, "cdn.example.com")
        cfg = render(
            proxy,
            dns_server="https://dns.google/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        out = cfg["outbounds"][0]
        self.assertEqual(out["transport"], {"type": "ws", "path": "/ws", "headers": {"Host": "cdn.example.com"}})
        remote_dns = next(s for s in cfg["dns"]["servers"] if s["tag"] == "remote-dns")
        self.assertEqual(remote_dns["domain_resolver"], "direct-dns")

    def test_vless_reality_and_grpc(self) -> None:
        uri = (
            "vless://00000000-0000-0000-0000-000000000000@node.example.com:443"
            "?security=reality&sni=www.microsoft.com&fp=chrome&pbk=PUBKEY123&sid=abcd&flow=xtls-rprx-vision"
        )
        proxy = parse(uri)
        cfg = render(
            proxy,
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        out = cfg["outbounds"][0]
        self.assertEqual(out["flow"], "xtls-rprx-vision")
        self.assertEqual(out["tls"]["reality"], {"enabled": True, "public_key": "PUBKEY123", "short_id": "abcd"})
        self.assertEqual(out["tls"]["utls"], {"enabled": True, "fingerprint": "chrome"})

        grpc_uri = (
            "vless://00000000-0000-0000-0000-000000000000@example.com:443"
            "?encryption=none&security=tls&type=grpc&host=edge.example.com"
            "&serviceName=grpc-service#tag"
        )
        grpc_cfg = render(
            parse(grpc_uri),
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=["timeresearch"],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        grpc_out = grpc_cfg["outbounds"][0]
        self.assertEqual(grpc_out["domain_resolver"], "direct-dns")
        self.assertEqual(grpc_out["tls"]["server_name"], "edge.example.com")
        self.assertEqual(grpc_out["transport"], {"type": "grpc", "service_name": "grpc-service"})
        direct = next(item for item in grpc_cfg["dns"]["servers"] if item["tag"] == "direct-dns")
        self.assertEqual((direct["type"], direct["server"]), ("udp", "127.0.0.11"))
        self.assertEqual(grpc_cfg["dns"]["rules"][0]["domain_keyword"], ["timeresearch"])
        self.assertTrue(
            any(r.get("domain_keyword") == ["timeresearch"] and r.get("outbound") == "direct" for r in grpc_cfg["route"]["rules"])
        )

    def test_trojan_colon_password_and_ws(self) -> None:
        uri = "trojan://pass:with:colon@t.example.com:443?type=ws&path=/tr&host=cdn.example.com&allowInsecure=1"
        proxy = parse(uri)
        self.assertEqual(proxy.password, "pass:with:colon")
        cfg = render(
            proxy,
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        out = cfg["outbounds"][0]
        self.assertTrue(out["tls"]["insecure"])
        self.assertEqual(out["transport"], {"type": "ws", "path": "/tr", "headers": {"Host": "cdn.example.com"}})

    def test_config_cli_honors_empty_direct_keywords_and_preserves_domain(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "PYTHONPATH": str(ROOT / "docker"),
                "PROXY_URI": "socks5://proxy.example.com:1080",
                "CAC_DIRECT_DOMAIN_KEYWORDS": "",
                "CAC_DIRECT_DNS_SERVER": "127.0.0.11",
                "CAC_GATEWAY_IP": "192.168.188.2",
                "CAC_LAN_SUBNET": "192.168.188.0/24",
            }
        )
        out_main = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env, text=True))
        self.assertEqual(out_main["outbounds"][0]["server"], "proxy.example.com")
        self.assertEqual(out_main["outbounds"][0]["domain_resolver"], "direct-dns")
        self.assertNotIn("rules", out_main["dns"])
        self.assertFalse(any("domain_keyword" in r for r in out_main["route"]["rules"]))
        tun = next(ib for ib in out_main["inbounds"] if ib["type"] == "tun")
        self.assertEqual(tun["route_exclude_address"], ["192.168.188.0/24"])
        dns_in = next(ib for ib in out_main["inbounds"] if ib["tag"] == "dns-in")
        self.assertEqual((dns_in["type"], dns_in["listen"], dns_in["listen_port"]), ("direct", "192.168.188.2", 53))
        self.assertEqual(out_main["route"]["rules"][0], {"inbound": "dns-in", "action": "hijack-dns"})

    def test_geo_sanitization_blocks_shell_injection(self) -> None:
        self.assertEqual(geo._sanitize_timezone("$(id > /tmp/pwn)"), geo.DEFAULT_TIMEZONE)
        self.assertEqual(geo._sanitize_timezone("Asia/Tokyo; rm -rf /"), geo.DEFAULT_TIMEZONE)
        self.assertEqual(geo._sanitize_timezone("../../etc/passwd"), geo.DEFAULT_TIMEZONE)
        self.assertEqual(geo._sanitize_timezone("Asia/Tokyo"), "Asia/Tokyo")
        self.assertEqual(geo.accept_language_for_locale("ja_JP.UTF-8"), "ja,en-US;q=0.9,en;q=0.8")

    def test_resolve_local_proxy_host_only_resolves_local_aliases(self) -> None:
        self.assertEqual(cc_config.resolve_local_proxy_host("localhost"), "127.0.0.1")
        self.assertEqual(cc_config.resolve_local_proxy_host("10.0.0.1"), "10.0.0.1")
        self.assertEqual(cc_config.resolve_local_proxy_host("proxy.example.com"), "proxy.example.com")


if __name__ == "__main__":
    unittest.main()
