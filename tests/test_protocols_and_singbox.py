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
from lib.protocols import parse  # noqa: E402
from lib.singbox import (  # noqa: E402
    DNS_SNIFF_RULES,
    DOMAIN_SNIFF_RULE,
    UDP_QUIC_STUN_REJECT_RULE,
    render,
)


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

    def test_hysteria2_and_hy2_variants(self) -> None:
        uri = (
            "hysteria2://00000000-0000-0000-0000-000000000000@198.51.100.49:33335"
            "?alpn=h3&insecure=1&allowInsecure=1"
            "&pinSHA256=AA:BB:CC:DD:EE:FF:00:11#hy2-sample"
        )
        proxy = parse(uri)
        self.assertEqual(proxy.type, "hysteria2")
        self.assertEqual(proxy.server, "198.51.100.49")
        self.assertEqual(proxy.port, 33335)
        self.assertEqual(proxy.password, "00000000-0000-0000-0000-000000000000")
        self.assertEqual(proxy.extra.get("pin_sha256"), "aabbccddeeff0011")
        # pinSHA256 must fail closed by default (refusing silent downgrade to insecure: true).
        with self.assertRaises(ValueError):
            render(
                proxy,
                dns_server="https://1.1.1.1/dns-query",
                direct_dns_server="127.0.0.11",
                direct_domain_keywords=[],
                tun_address="172.19.0.1/30",
                tun_mtu=9000,
            )

        # Explicit opt-out via CAC_ALLOW_UNVERIFIED_HY2_PIN=1 permits rendering with insecure: true.
        old_opt = os.environ.get("CAC_ALLOW_UNVERIFIED_HY2_PIN")
        os.environ["CAC_ALLOW_UNVERIFIED_HY2_PIN"] = "1"
        try:
            cfg = render(
                proxy,
                dns_server="https://1.1.1.1/dns-query",
                direct_dns_server="127.0.0.11",
                direct_domain_keywords=[],
                tun_address="172.19.0.1/30",
                tun_mtu=9000,
            )
        finally:
            if old_opt is None:
                os.environ.pop("CAC_ALLOW_UNVERIFIED_HY2_PIN", None)
            else:
                os.environ["CAC_ALLOW_UNVERIFIED_HY2_PIN"] = old_opt
        out = cfg["outbounds"][0]
        self.assertEqual(out["type"], "hysteria2")
        self.assertEqual(out["server"], "198.51.100.49")
        self.assertEqual(out["server_port"], 33335)
        self.assertNotIn("server_ports", out)
        self.assertEqual(out["password"], "00000000-0000-0000-0000-000000000000")
        self.assertEqual(
            out["tls"],
            {
                "enabled": True,
                "server_name": "198.51.100.49",
                "insecure": True,
                "alpn": ["h3"],
            },
        )

        # Non-IPv6 colon port range must not be mangled by rsplit.
        colon_range_proxy = parse("hy2://sec@hy2.example.com:20000:30000/?sni=hy2.example.com")
        self.assertEqual(colon_range_proxy.server, "hy2.example.com")
        self.assertEqual(colon_range_proxy.extra.get("server_ports"), ["20000:30000"])

        hop_uri = (
            "hy2://alice:pa%3Ass@hy2.example.com:443"
            "?sni=cdn.example.com&mport=20000-30000&hop_interval=30"
            "&obfs=salamander&obfs-password=obfs-secret&upmbps=100&downmbps=250&alpn=h3,h3-29"
        )
        hop_cfg = render(
            parse(hop_uri),
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        hop_out = hop_cfg["outbounds"][0]
        self.assertEqual(hop_out["type"], "hysteria2")
        self.assertEqual(hop_out["password"], "alice:pa:ss")
        self.assertNotIn("server_port", hop_out)
        self.assertEqual(hop_out["server_ports"], ["20000:30000"])
        self.assertEqual(hop_out["hop_interval"], "30s")
        self.assertEqual(hop_out["obfs"], {"type": "salamander", "password": "obfs-secret"})
        self.assertEqual((hop_out["up_mbps"], hop_out["down_mbps"]), (100, 250))
        self.assertEqual(hop_out["domain_resolver"], "direct-dns")
        self.assertEqual(hop_out["tls"]["server_name"], "cdn.example.com")
        self.assertEqual(hop_out["tls"]["alpn"], ["h3", "h3-29"])

        auth_ports_proxy = parse("hy2://sec@[2001:db8::2]:443,5000-6000/?sni=v6.example.com")
        self.assertEqual(auth_ports_proxy.server, "2001:db8::2")
        self.assertEqual(auth_ports_proxy.port, 443)
        self.assertEqual(auth_ports_proxy.extra.get("server_ports"), ["443:443", "5000:6000"])

        with self.assertRaises(ValueError):
            parse("hysteria2://sec@hy2.example.com:443?obfs=salamander")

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

    def test_forbidden_link_local_and_wildcard_direct_cidrs_rejected(self) -> None:
        proxy = parse("socks5://198.51.100.20:1080")
        for bad in ("169.254.0.0/16", "169.254.169.254/32", "0.0.0.0/0"):
            with self.assertRaises(ValueError):
                render(
                    proxy,
                    dns_server="https://1.1.1.1/dns-query",
                    direct_dns_server="127.0.0.11",
                    direct_domain_keywords=[],
                    tun_address="172.19.0.1/30",
                    tun_mtu=9000,
                    allow_private_cidrs=[bad],
                )

    def test_resolve_local_proxy_host_only_resolves_local_aliases(self) -> None:
        self.assertEqual(cc_config.resolve_local_proxy_host("localhost"), "127.0.0.1")
        self.assertEqual(cc_config.resolve_local_proxy_host("10.0.0.1"), "10.0.0.1")
        self.assertEqual(cc_config.resolve_local_proxy_host("proxy.example.com"), "proxy.example.com")

    def test_private_lan_and_tailscale_allowed_by_default_and_overridable(self) -> None:
        proxy = parse("socks5://198.51.100.20:1080")
        expected_defaults = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"]
        default_cfg = render(
            proxy,
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        default_rules = default_cfg["route"]["rules"]
        default_allow_idx = default_rules.index({"ip_cidr": expected_defaults, "outbound": "direct"})
        default_reject_idx = default_rules.index({"ip_is_private": True, "action": "reject"})
        self.assertLess(default_allow_idx, default_reject_idx)
        self.assertNotIn("169.254.0.0/16", expected_defaults)
        self.assertFalse(any(r.get("ip_is_private") is True and r.get("outbound") == "direct" for r in default_rules))

        locked_cfg = render(
            proxy,
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
            allow_private_cidrs=[],
        )
        locked_rules = locked_cfg["route"]["rules"]
        self.assertIn({"ip_is_private": True, "action": "reject"}, locked_rules)
        self.assertFalse(any("ip_cidr" in r and r.get("outbound") == "direct" for r in locked_rules))

        allow_cfg = render(
            proxy,
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
            allow_private_cidrs=["192.168.31.173/32"],
        )
        allow_rules = allow_cfg["route"]["rules"]
        allow_idx = allow_rules.index({"ip_cidr": ["192.168.31.173/32"], "outbound": "direct"})
        reject_idx = allow_rules.index({"ip_is_private": True, "action": "reject"})
        self.assertLess(allow_idx, reject_idx)

        # CLI honors unset CAC_ALLOW_LAN_CIDRS (defaults) and explicit empty CAC_ALLOW_LAN_CIDRS="" (block all).
        env_default = os.environ.copy()
        for key in ("CAC_ALLOW_LAN_CIDRS", "CAC_ENABLE_DIND", "CAC_DIND_IP", "CAC_DIND_GATEWAY_IP", "CAC_DIND_LAN_SUBNET"):
            env_default.pop(key, None)
        env_default.update({"PYTHONPATH": str(ROOT / "docker"), "PROXY_URI": "socks5://198.51.100.20:1080"})
        cli_default = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env_default, text=True))
        self.assertIn({"ip_cidr": expected_defaults, "outbound": "direct"}, cli_default["route"]["rules"])

        env_empty = dict(env_default, CAC_ALLOW_LAN_CIDRS="")
        cli_empty = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env_empty, text=True))
        self.assertFalse(any("ip_cidr" in r and r.get("outbound") == "direct" for r in cli_empty["route"]["rules"]))

        env_sentinel = dict(env_default, CAC_ALLOW_LAN_CIDRS="__CAC_UNSET__")
        cli_sentinel = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env_sentinel, text=True))
        self.assertIn({"ip_cidr": expected_defaults, "outbound": "direct"}, cli_sentinel["route"]["rules"])

    def test_port_bounds_and_redacted_parse_errors(self) -> None:
        for bad_uri in (
            "198.51.100.1:0",
            "198.51.100.1:70000",
            "socks5://198.51.100.1:0",
            "http://198.51.100.1:0",
            "vless://11111111-2222-3333-4444-555555555555@198.51.100.1:0",
            "trojan://pass@198.51.100.1:0",
        ):
            with self.assertRaises(ValueError, msg=f"expected port error for {bad_uri}"):
                parse(bad_uri)

        with self.assertRaises(ValueError) as compact_err:
            parse("198.51.100.1:1080:secretpass")
        self.assertNotIn("secretpass", str(compact_err.exception))

        with self.assertRaises(ValueError) as hy2_err:
            parse("hysteria2://supersecretpw@:443")
        self.assertNotIn("supersecretpw", str(hy2_err.exception))

    def test_ss_urlencoded_padding_empty_host_and_imds_protection(self) -> None:
        # SIP002 ss:// with URL-encoded base64 padding (%3D%3D)
        p = parse("ss://YWVzLTI1Ni1nY206cGFzcw%3D%3D@198.51.100.5:8388?plugin=obfs-local%3Bobfs%3Dhttp")
        self.assertEqual((p.method, p.password, p.server, p.port), ("aes-256-gcm", "pass", "198.51.100.5", 8388))
        self.assertEqual(p.extra.get("plugin"), "obfs-local")
        self.assertEqual(p.extra.get("plugin_opts"), "obfs=http")

        # Empty server hosts must be rejected across protocols.
        for bad in ("socks5://:1080", "http://:8080", "vless://uuid@:443", "trojan://pw@:443", ":1080"):
            with self.assertRaises(ValueError, msg=f"expected empty-host error for {bad}"):
                parse(bad)

        # Alibaba Cloud IMDS (100.100.100.200/32) must be rejected before 100.64.0.0/10 allow rule.
        cfg = render(
            parse("socks5://198.51.100.5:1080"),
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
        )
        rules = cfg["route"]["rules"]
        imds_idx = next(
            i for i, r in enumerate(rules)
            if r.get("action") == "reject"
            and isinstance(r.get("ip_cidr"), list)
            and "100.100.100.200/32" in r["ip_cidr"]
            and "169.254.0.0/16" in r["ip_cidr"]
        )
        allow_idx = rules.index({"ip_cidr": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"], "outbound": "direct"})
        self.assertLess(imds_idx, allow_idx)

    def test_socks_encoded_colon_vmess_null_and_gateway_dns_repatch(self) -> None:
        import base64
        import json
        import tempfile
        from unittest import mock
        from docker.lib import config as cfg_mod
        from docker.lib.singbox import patch_gateway_config

        # 1. socks:// with percent-encoded colon in username splits on ':' BEFORE unquoting.
        s = parse("socks://user%3A1:p%3A2@198.51.100.5:1080")
        self.assertEqual((s.username, s.password, s.server, s.port), ("user:1", "p:2", "198.51.100.5", 1080))

        # 2. vmess:// with aid: null does not crash; add: null raises ValueError (never "None").
        vm_ok = "vmess://" + base64.b64encode(json.dumps({
            "add": "198.51.100.9", "port": 443, "id": "11111111-1111-1111-1111-111111111111", "aid": None, "tls": None
        }).encode()).decode()
        p_ok = parse(vm_ok)
        self.assertEqual((p_ok.server, p_ok.port, p_ok.alter_id, p_ok.tls), ("198.51.100.9", 443, 0, False))

        vm_bad = "vmess://" + base64.b64encode(json.dumps({
            "add": None, "port": 443, "id": "11111111-1111-1111-1111-111111111111"
        }).encode()).decode()
        with self.assertRaises(ValueError):
            parse(vm_bad)

        # 3. patch_gateway_config updates stale dns-in / dns-in-dind listen IPs and strips dns-in-dind when DinD is off.
        with tempfile.TemporaryDirectory() as td:
            cfg_path = f"{td}/config.json"
            base_cfg = {
                "dns": {"servers": [{"tag": "direct-dns", "type": "udp", "server": "127.0.0.11"}]},
                "inbounds": [
                    {"type": "tun", "tag": "tun-in", "route_exclude_address": ["192.168.188.0/24"]},
                    {"type": "direct", "tag": "dns-in", "listen": "192.168.100.2", "listen_port": 53},
                    {"type": "direct", "tag": "dns-in-dind", "listen": "192.168.101.2", "listen_port": 53},
                ],
                "outbounds": [{"type": "direct", "tag": "direct"}],
                "route": {
                    "rules": [
                        {"inbound": "dns-in", "action": "hijack-dns"},
                        {"inbound": "dns-in-dind", "action": "hijack-dns"},
                    ]
                },
            }
            with open(cfg_path, "w", encoding="utf-8") as fh:
                json.dump(base_cfg, fh)

            patch_gateway_config(
                cfg_path,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                dind_enabled=True,
                dind_gateway_ip="192.168.189.2",
                dind_lan_subnet="192.168.189.0/24",
            )
            with open(cfg_path, "r", encoding="utf-8") as fh:
                updated = json.load(fh)
            inb_by_tag = {ib["tag"]: ib for ib in updated["inbounds"]}
            self.assertEqual(inb_by_tag["dns-in"]["listen"], "192.168.188.2")
            self.assertEqual(inb_by_tag["dns-in-dind"]["listen"], "192.168.189.2")

            # Disable DinD -> dns-in-dind inbound & rule must be stripped.
            patch_gateway_config(
                cfg_path,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                dind_enabled=False,
            )
            with open(cfg_path, "r", encoding="utf-8") as fh:
                no_dind = json.load(fh)
            self.assertFalse(any(ib.get("tag") == "dns-in-dind" for ib in no_dind["inbounds"]))
            self.assertFalse(any(r.get("inbound") == "dns-in-dind" for r in no_dind["route"]["rules"]))

            # 4. # cac-pinned-proxy lines in /etc/hosts are ignored so external proxy domains keep domain_resolver.
            fake_hosts = "127.0.0.1 localhost\n1.2.3.4 proxy.example.com # cac-pinned-proxy\n172.17.0.1 host.docker.internal\n"
            with mock.patch("builtins.open", mock.mock_open(read_data=fake_hosts)):
                self.assertFalse(cfg_mod._is_in_etc_hosts("proxy.example.com"))
                self.assertTrue(cfg_mod._is_in_etc_hosts("host.docker.internal"))

    def test_round2_compact_ipv6_vmess_dns_and_no_default_lan_preserve(self) -> None:
        import base64
        import json
        import tempfile
        from docker.lib.singbox import UNSET_ALLOW_LAN_SENTINEL, dns_server, patch_gateway_config

        # Item 25: compact IPv6 parsing and bare IPv6 rejection + vmess bracketed IPv6 & list alpn
        c6 = parse("[2001:db8::1]:1080")
        self.assertEqual((c6.server, c6.port, c6.username, c6.password), ("2001:db8::1", 1080, "", ""))
        c6_auth = parse("[2001:db8::1]:1080:alice:pa:ss")
        self.assertEqual((c6_auth.server, c6_auth.port, c6_auth.username, c6_auth.password), ("2001:db8::1", 1080, "alice", "pa:ss"))
        with self.assertRaises(ValueError):
            parse("2001:1080::1")

        vm_ipv6 = "vmess://" + base64.b64encode(json.dumps({
            "add": "[2001:db8::2]",
            "port": 443,
            "id": "11111111-1111-1111-1111-111111111111",
            "alpn": ["h2", "http/1.1"],
            "tls": "tls",
        }).encode()).decode()
        pv = parse(vm_ipv6)
        self.assertEqual(pv.server, "2001:db8::2")
        self.assertEqual(pv.extra["alpn"], ["h2", "http/1.1"])
        vm_bad_port = "vmess://" + base64.b64encode(json.dumps({
            "add": "198.51.100.1", "port": 70000, "id": "11111111-1111-1111-1111-111111111111"
        }).encode()).decode()
        with self.assertRaises(ValueError):
            parse(vm_bad_port)

        # Item 27: dns_server bare IPv6, empty host, and remote-dns 'local' rejection
        v6_dns = dns_server("remote-dns", "2606:4700:4700::1111", "proxy")
        self.assertEqual((v6_dns["type"], v6_dns["server"], v6_dns["server_port"], v6_dns["detour"]), ("udp", "2606:4700:4700::1111", 53, "proxy"))
        with self.assertRaises(ValueError):
            dns_server("remote-dns", "https:///dns-query", "proxy")
        with self.assertRaises(ValueError):
            dns_server("remote-dns", "local", "proxy")
        self.assertEqual(dns_server("direct-dns", "local", None), {"type": "local", "tag": "direct-dns"})

        # Item 14: patch_gateway_config must NOT fail-open re-insert RFC1918/CGNAT on --no-default-lan configs
        with tempfile.TemporaryDirectory() as td:
            cfg_path = f"{td}/mihomo-no-lan.json"
            no_lan_cfg = {
                "dns": {"servers": [{"tag": "direct-dns", "type": "udp", "server": "127.0.0.11"}]},
                "inbounds": [{"type": "tun", "tag": "tun-in"}],
                "outbounds": [{"type": "direct", "tag": "internal-direct"}, {"type": "socks", "tag": "PROXY", "server": "198.51.100.9", "server_port": 1080}],
                "route": {
                    "rules": [
                        {"action": "sniff"},
                        {"ip_cidr": ["127.0.0.0/8"], "outbound": "internal-direct"},
                        {"ip_is_private": True, "action": "reject"},
                    ],
                    "final": "PROXY",
                },
            }
            with open(cfg_path, "w", encoding="utf-8") as fh:
                json.dump(no_lan_cfg, fh)
            patch_gateway_config(
                cfg_path,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                allow_lan_cidrs_raw=UNSET_ALLOW_LAN_SENTINEL,
            )
            with open(cfg_path, "r", encoding="utf-8") as fh:
                patched = json.load(fh)
            direct_cidrs = [
                c
                for r in patched["route"]["rules"]
                if r.get("outbound") in {"direct", "internal-direct"} and "ip_cidr" in r
                for c in (r["ip_cidr"] if isinstance(r["ip_cidr"], list) else [r["ip_cidr"]])
            ]
            self.assertNotIn("10.0.0.0/8", direct_cidrs)
            self.assertNotIn("192.168.0.0/16", direct_cidrs)
            self.assertNotIn("100.64.0.0/10", direct_cidrs)

    def test_round3_local_dns_imds_xray_raw_vmess_tls_scoped_reject_and_v4mapped(self) -> None:
        import base64
        import ipaddress
        import json
        import tempfile
        from docker.lib.singbox import (
            IMDS_REJECT_CIDRS,
            UNSET_ALLOW_LAN_SENTINEL,
            build_outbound,
            is_forbidden_direct_cidr,
            patch_gateway_config,
        )

        # Item 8: Xray type=raw / type=none omit transport; unsupported transport raises ValueError
        for raw_uri in (
            "vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443?security=reality&sni=www.microsoft.com&pbk=TEST&type=raw",
            "vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443?security=tls&sni=example.com&type=none",
            "trojan://secret@1.2.3.4:443?sni=example.com&type=raw",
        ):
            ob = build_outbound(parse(raw_uri))
            self.assertNotIn("transport", ob, raw_uri)
        with self.assertRaises(ValueError):
            build_outbound(parse("vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443?security=tls&type=xhttp"))

        # Item 9: vmess JSON boolean "tls": true and string "true"/"1" enable TLS
        for raw_tls in (True, "true", "1", "tls"):
            vm_uri = "vmess://" + base64.b64encode(json.dumps({
                "add": "1.2.3.4", "port": 443, "id": "11111111-1111-1111-1111-111111111111", "net": "raw", "tls": raw_tls
            }).encode()).decode()
            parsed_vm = parse(vm_uri)
            self.assertTrue(parsed_vm.tls, f"tls={raw_tls!r}")
            self.assertNotIn("transport", build_outbound(parsed_vm))

        # Item 22: IPv4-mapped IPv6 metadata ranges are forbidden
        for cidr in ("::ffff:169.254.169.254/128", "::ffff:169.254.0.0/112", "::ffff:100.100.100.200/128"):
            self.assertTrue(is_forbidden_direct_cidr(ipaddress.ip_network(cidr, strict=False)), cidr)

        with tempfile.TemporaryDirectory() as td:
            # Item 6b: direct_dns_server="LOCAL" does not overwrite direct-dns with type="local",
            # and pre-existing non-direct-dns type="local" raises ValueError.
            p_dns = f"{td}/dns.json"
            with open(p_dns, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "direct-dns", "type": "udp", "server": "127.0.0.11"}, {"tag": "remote", "type": "https", "server": "1.1.1.1"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in"}],
                    "outbounds": [{"type": "direct", "tag": "direct"}],
                    "route": {"rules": [{"ip_is_private": True, "action": "reject"}]},
                }, fh)
            patch_gateway_config(p_dns, gateway_ip="192.168.188.2", lan_subnet="192.168.188.0/24", direct_dns_server=" LOCAL ")
            with open(p_dns, "r", encoding="utf-8") as fh:
                patched_dns = json.load(fh)
            direct_srv = next(s for s in patched_dns["dns"]["servers"] if s.get("tag") == "direct-dns")
            self.assertEqual(direct_srv["type"], "udp")

            p_bad_dns = f"{td}/bad_dns.json"
            with open(p_bad_dns, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "remote", "type": "local"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in"}],
                    "outbounds": [{"type": "direct", "tag": "direct"}],
                    "route": {"rules": []},
                }, fh)
            with self.assertRaises(ValueError):
                patch_gateway_config(p_bad_dns, gateway_ip="192.168.188.2", lan_subnet="192.168.188.0/24")

            # Item 19: scoped ip_is_private reject (with port) does NOT count as unconditional catch-all reject
            p_scoped = f"{td}/scoped.json"
            with open(p_scoped, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "remote", "type": "https", "server": "1.1.1.1"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in"}],
                    "outbounds": [{"type": "direct", "tag": "direct"}],
                    "route": {"rules": [{"ip_is_private": True, "port": 25, "action": "reject"}]},
                }, fh)
            patch_gateway_config(p_scoped, gateway_ip="192.168.188.2", lan_subnet="192.168.188.0/24", allow_lan_cidrs_raw=UNSET_ALLOW_LAN_SENTINEL)
            with open(p_scoped, "r", encoding="utf-8") as fh:
                patched_scoped = json.load(fh)
            self.assertIn({"ip_is_private": True, "action": "reject"}, patched_scoped["route"]["rules"])

            # Items 7 & 23 (and #3/#6): IMDS reject precedes all routing rules even when
            # allow_lan_cidrs_raw="", domain_suffix: ["localhost"] is stripped, AND legacy
            # sniff-spoofable domain + ip_is_private -> internal-direct rules are stripped.
            p_imds = f"{td}/imds.json"
            with open(p_imds, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "remote", "type": "https", "server": "1.1.1.1"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in"}],
                    "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                    "route": {
                        "rules": [
                            {"domain_suffix": ["localhost", "sub.localhost"], "outbound": "internal-direct"},
                            {"domain": ["corp.local"], "ip_is_private": True, "outbound": "internal-direct"},
                            {"ip_is_private": True, "action": "reject"},
                        ]
                    },
                }, fh)
            patch_gateway_config(p_imds, gateway_ip="192.168.188.2", lan_subnet="192.168.188.0/24", allow_lan_cidrs_raw="")
            with open(p_imds, "r", encoding="utf-8") as fh:
                patched_imds = json.load(fh)
            rules = patched_imds["route"]["rules"]
            self.assertFalse(any("domain_suffix" in r for r in rules))
            self.assertFalse(any(r.get("outbound") == "internal-direct" and r.get("ip_is_private") is True for r in rules))
            imds_idx = rules.index({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
            priv_idx = rules.index({"ip_is_private": True, "action": "reject"})
            self.assertLess(imds_idx, priv_idx)

    def test_default_tun_address_and_domain_direct_dns_bootstrap(self) -> None:
        import json
        import os
        import subprocess
        import sys
        import tempfile
        from pathlib import Path
        from docker.lib.singbox import patch_gateway_config

        root = Path(__file__).resolve().parents[1]
        # 1. Default TUN_ADDRESS in config.py uses RFC 2544 198.18.0.1/30 (never Docker bridge 172.19.0.1/30).
        env = os.environ.copy()
        env.pop("TUN_ADDRESS", None)
        env["PYTHONPATH"] = str(root / "docker")
        env["PROXY_URI"] = "socks5://198.51.100.20:1080"
        cfg_default = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env, text=True))
        tun_ib = next(ib for ib in cfg_default["inbounds"] if ib["type"] == "tun")
        self.assertEqual(tun_ib["address"], ["198.18.0.1/30"])
        self.assertFalse(any(s.get("tag") == "bootstrap-dns" for s in cfg_default["dns"]["servers"]))

        # 2. Domain-based CAC_DIRECT_DNS_SERVER adds IP bootstrap-dns and points direct-dns.domain_resolver to it.
        cfg_dom = render(
            parse("socks5://198.51.100.20:1080"),
            dns_server="https://1.1.1.1/dns-query",
            direct_dns_server="https://dns.alidns.com/dns-query",
            direct_domain_keywords=["internal.example"],
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            bootstrap_dns_server="127.0.0.11",
        )
        srv_by_tag = {s["tag"]: s for s in cfg_dom["dns"]["servers"]}
        self.assertIn("bootstrap-dns", srv_by_tag)
        self.assertEqual(srv_by_tag["bootstrap-dns"]["server"], "127.0.0.11")
        self.assertEqual(srv_by_tag["direct-dns"]["server"], "dns.alidns.com")
        self.assertEqual(srv_by_tag["direct-dns"]["domain_resolver"], "bootstrap-dns")

        # Non-IP bootstrap_dns_server is rejected.
        with self.assertRaises(ValueError):
            render(
                parse("socks5://198.51.100.20:1080"),
                dns_server="https://1.1.1.1/dns-query",
                direct_dns_server="https://dns.alidns.com/dns-query",
                direct_domain_keywords=[],
                tun_address="198.18.0.1/30",
                tun_mtu=9000,
                bootstrap_dns_server="dns.google",
            )

        # 3. patch_gateway_config also wires bootstrap-dns for domain-based direct-dns (Mihomo mode).
        with tempfile.TemporaryDirectory() as td:
            p = f"{td}/mihomo-dom-dns.json"
            with open(p, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "direct-dns", "type": "udp", "server": "127.0.0.11"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in"}],
                    "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                    "route": {"rules": [{"ip_is_private": True, "action": "reject"}]},
                }, fh)
            patch_gateway_config(
                p,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_dns_server="tls://dns.alidns.com",
                bootstrap_dns_server="127.0.0.11",
            )
            with open(p, "r", encoding="utf-8") as fh:
                patched = json.load(fh)
            psrv = {s["tag"]: s for s in patched["dns"]["servers"]}
            self.assertEqual(psrv["bootstrap-dns"]["server"], "127.0.0.11")
            self.assertEqual(psrv["direct-dns"]["type"], "tls")
            self.assertEqual(psrv["direct-dns"]["server"], "dns.alidns.com")
            self.assertEqual(psrv["direct-dns"]["domain_resolver"], "bootstrap-dns")

            # 4. patch_gateway_config preserves custom baked DoH direct-dns when direct_dns_server="",
            #    rewrites baked type="local" direct-dns to bootstrap_dns_server, and patches tun_address.
            p_baked = f"{td}/mihomo-baked-preserve.json"
            with open(p_baked, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "direct-dns", "type": "https", "server": "dns.alidns.com", "path": "/dns-query"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"]}],
                    "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                    "route": {"rules": [{"ip_is_private": True, "action": "reject"}]},
                }, fh)
            patch_gateway_config(
                p_baked,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_dns_server="",
                bootstrap_dns_server="127.0.0.11",
                tun_address="198.18.0.1/30",
            )
            with open(p_baked, "r", encoding="utf-8") as fh:
                patched_baked = json.load(fh)
            bsrv = {s["tag"]: s for s in patched_baked["dns"]["servers"]}
            self.assertEqual(bsrv["direct-dns"]["type"], "https")
            self.assertEqual(bsrv["direct-dns"]["server"], "dns.alidns.com")
            self.assertEqual(bsrv["direct-dns"]["domain_resolver"], "bootstrap-dns")
            self.assertEqual(bsrv["bootstrap-dns"]["server"], "127.0.0.11")
            tun_ib = next(ib for ib in patched_baked["inbounds"] if ib.get("type") == "tun")
            self.assertEqual(tun_ib["address"], ["198.18.0.1/30"])

            p_local = f"{td}/mihomo-baked-local.json"
            with open(p_local, "w", encoding="utf-8") as fh:
                json.dump({
                    "dns": {"servers": [{"tag": "direct-dns", "type": "local"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in"}],
                    "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                    "route": {"rules": [{"ip_is_private": True, "action": "reject"}]},
                }, fh)
            patch_gateway_config(
                p_local,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_dns_server="",
                bootstrap_dns_server="127.0.0.11",
            )
            with open(p_local, "r", encoding="utf-8") as fh:
                patched_local = json.load(fh)
            lsrv = {s["tag"]: s for s in patched_local["dns"]["servers"]}
            self.assertEqual(lsrv["direct-dns"]["type"], "udp")
            self.assertEqual(lsrv["direct-dns"]["server"], "127.0.0.11")

    def test_v0237_review_fixes_direct_keywords_sync_internal_cidrs_and_doh_query(self) -> None:
        import json
        import os
        import subprocess
        import sys
        import tempfile
        from pathlib import Path
        from docker.lib.singbox import (
            IMDS_REJECT_CIDRS,
            UNSET_DIRECT_KEYWORDS_SENTINEL,
            dns_server,
            patch_gateway_config,
        )

        # L-01: DoH query parameters / fragments must fail closed instead of being silently dropped.
        with self.assertRaises(ValueError):
            dns_server("remote-dns", "https://dns.example/query?id=team", "proxy")
        with self.assertRaises(ValueError):
            dns_server("remote-dns", "h3://dns.example/dns-query?token=abc", "proxy")
        with self.assertRaises(ValueError):
            dns_server("remote-dns", "https://dns.example/dns-query#frag", "proxy")
        ok_doh = dns_server("remote-dns", "https://dns.example/dns-query/team-id", "proxy")
        self.assertEqual(ok_doh["path"], "/dns-query/team-id")

        # M-05: URI mode and patch_gateway_config enforce identical internal-only CIDR rules (rejecting e.g. 10.0.0.0/7).
        proxy = parse("socks5://198.51.100.20:1080")
        for non_internal in ("10.0.0.0/7", "8.8.8.8/32", "0.0.0.0/8", "203.0.113.0/24"):
            with self.assertRaises(ValueError, msg=f"URI render must reject non-internal CIDR {non_internal}"):
                render(
                    proxy,
                    dns_server="https://1.1.1.1/dns-query",
                    direct_dns_server="127.0.0.11",
                    direct_domain_keywords=[],
                    tun_address="198.18.0.1/30",
                    tun_mtu=9000,
                    allow_private_cidrs=[non_internal],
                )

        # H-03 + M-05: patch_gateway_config syncs CAC_DIRECT_DOMAIN_KEYWORDS (revoking or replacing baked keywords)
        # and enforces internal-only CIDRs on explicit override while stripping baked non-internal CIDRs.
        with tempfile.TemporaryDirectory() as td:
            p_kw = f"{td}/mihomo-kw.json"
            baked = {
                "dns": {
                    "servers": [{"tag": "direct-dns", "type": "udp", "server": "127.0.0.11"}],
                    "rules": [
                        {"domain": ["localhost"], "server": "direct-dns"},
                        {"domain_keyword": ["old-corp", "stale-kw"], "server": "direct-dns"},
                    ],
                },
                "inbounds": [{"type": "tun", "tag": "tun-in"}],
                "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                "route": {
                    "rules": [
                        {"ip_cidr": ["10.0.0.0/7", "192.168.1.0/24"], "outbound": "internal-direct"},
                        {"ip_is_private": True, "action": "reject"},
                        {"domain_keyword": ["old-corp", "stale-kw"], "outbound": "internal-direct"},
                    ]
                },
            }
            with open(p_kw, "w", encoding="utf-8") as fh:
                json.dump(baked, fh)

            # Explicit non-internal CAC_ALLOW_LAN_CIDRS override fails closed.
            with self.assertRaises(ValueError):
                patch_gateway_config(
                    p_kw,
                    gateway_ip="192.168.188.2",
                    lan_subnet="192.168.188.0/24",
                    allow_lan_cidrs_raw="10.0.0.0/7",
                )

            # Explicit empty direct_domain_keywords_raw revokes all baked keywords from both dns.rules and route.rules
            # while non-override strips baked non-internal 10.0.0.0/7 and keeps 192.168.1.0/24.
            patch_gateway_config(
                p_kw,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw="",
            )
            with open(p_kw, "r", encoding="utf-8") as fh:
                revoked = json.load(fh)
            self.assertFalse(any("domain_keyword" in r for r in revoked["dns"].get("rules", [])))
            self.assertTrue(any(r.get("domain") == ["localhost"] for r in revoked["dns"].get("rules", [])))
            self.assertFalse(any("domain_keyword" in r for r in revoked["route"]["rules"]))
            direct_cidrs = [
                c
                for r in revoked["route"]["rules"]
                if r.get("outbound") == "internal-direct" and "ip_cidr" in r
                for c in r["ip_cidr"]
            ]
            self.assertNotIn("10.0.0.0/7", direct_cidrs)
            self.assertIn("192.168.1.0/24", direct_cidrs)

            # Replacing with a new keyword places it strictly AFTER ip_is_private: reject and updates dns.rules.
            patch_gateway_config(
                p_kw,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw="new-corp, new-corp ",
            )
            with open(p_kw, "r", encoding="utf-8") as fh:
                replaced = json.load(fh)
            self.assertTrue(
                any(r == {"domain_keyword": ["new-corp"], "server": "direct-dns"} for r in replaced["dns"]["rules"])
            )
            rrules = replaced["route"]["rules"]
            rej_i = rrules.index({"ip_is_private": True, "action": "reject"})
            kw_i = rrules.index({"domain_keyword": ["new-corp"], "outbound": "internal-direct"})
            self.assertLess(rej_i, kw_i)

            # Sentinel __CAC_UNSET__ preserves baked keywords in patch_gateway_config and resolves to defaults in config.py.
            patch_gateway_config(
                p_kw,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw=UNSET_DIRECT_KEYWORDS_SENTINEL,
            )
            with open(p_kw, "r", encoding="utf-8") as fh:
                preserved = json.load(fh)
            self.assertIn({"domain_keyword": ["new-corp"], "outbound": "internal-direct"}, preserved["route"]["rules"])

            # Subagent audit regressions:
            # 1) urlsplit preserves `;params` consistently on https:// and h3:// DoH URLs.
            https_semicolon = dns_server("remote-dns", "https://dns.example/dns-query;v=1", "proxy")
            h3_semicolon = dns_server("remote-dns", "h3://dns.example/dns-query;v=1", "proxy")
            self.assertEqual(https_semicolon["path"], "/dns-query;v=1")
            self.assertEqual(h3_semicolon["path"], "/dns-query;v=1")

            # 2) patch_gateway_config drops domain_keyword-only dns.rules even with non-matcher DNS options
            #    (e.g. strategy/timeout) and inserts direct keywords AFTER user action:reject rules.
            p_audit = f"{td}/mihomo-audit.json"
            with open(p_audit, "w", encoding="utf-8") as fh:
                json.dump(
                    {
                        "dns": {
                            "servers": [{"tag": "direct-dns", "type": "udp", "server": "127.0.0.11"}],
                            "rules": [
                                {"domain_keyword": ["old-corp"], "server": "direct-dns", "strategy": "ipv4_only"},
                            ],
                        },
                        "inbounds": [{"type": "tun", "tag": "tun-in"}],
                        "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                        "route": {
                            "rules": [
                                {"action": "sniff"},
                                {"protocol": "dns", "action": "hijack-dns"},
                                {"network": "udp", "port": [443], "action": "reject"},
                                {"source_ip_cidr": ["192.168.188.10/32"], "outbound": "Chain"},
                                {"ip_is_private": True, "action": "reject"},
                                {"domain_suffix": ["ads.new-corp.example"], "action": "reject"},
                                {"domain_suffix": ["private.new-corp.example"], "outbound": "Chain"},
                            ]
                        },
                    },
                    fh,
                )
            patch_gateway_config(
                p_audit,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw="",
            )
            with open(p_audit, "r", encoding="utf-8") as fh:
                audit_revoked = json.load(fh)
            self.assertEqual(audit_revoked["dns"].get("rules", []), [])
            # IMDS reject MUST precede pre_internal_rules (source_ip_cidr -> Chain).
            rev_rules = audit_revoked["route"]["rules"]
            imds_i = rev_rules.index({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
            src_i = rev_rules.index({"source_ip_cidr": ["192.168.188.10/32"], "outbound": "Chain"})
            self.assertLess(imds_i, src_i)

            patch_gateway_config(
                p_audit,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw="new-corp",
            )
            with open(p_audit, "r", encoding="utf-8") as fh:
                audit_added = json.load(fh)
            arules = audit_added["route"]["rules"]
            user_rej_i = arules.index({"domain_suffix": ["ads.new-corp.example"], "action": "reject"})
            pol_i = arules.index({"domain_suffix": ["private.new-corp.example"], "outbound": "Chain"})
            new_kw_i = arules.index({"domain_keyword": ["new-corp"], "outbound": "internal-direct"})
            imds_i2 = arules.index({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
            src_i2 = arules.index({"source_ip_cidr": ["192.168.188.10/32"], "outbound": "Chain"})
            self.assertLess(imds_i2, src_i2)
            self.assertLess(user_rej_i, new_kw_i)
            self.assertLess(pol_i, new_kw_i)

            # Default direct domain keywords are empty (zero unscoped SNI/Host spoofing bypass),
            # and sniffing is scoped to DNS-only until explicit domain rules are configured.
            root = Path(__file__).resolve().parents[1]
            env = os.environ.copy()
            env.update({
                "PYTHONPATH": str(root / "docker"),
                "PROXY_URI": "socks5://198.51.100.20:1080",
                "CAC_DIRECT_DOMAIN_KEYWORDS": UNSET_DIRECT_KEYWORDS_SENTINEL,
            })
            cli_cfg = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env, text=True))
            self.assertFalse(
                any("domain_keyword" in r for r in cli_cfg["route"]["rules"])
            )
            self.assertEqual(cli_cfg["dns"].get("cache_capacity"), 4096)
            self.assertEqual(cli_cfg["inbounds"][0].get("udp_timeout"), "60s")
            proxy_out = next(o for o in cli_cfg["outbounds"] if o.get("tag") == "proxy")
            self.assertEqual(proxy_out.get("connect_timeout"), "5s")
            for dns_rule in DNS_SNIFF_RULES:
                self.assertIn(dns_rule, cli_cfg["route"]["rules"])
            self.assertNotIn(DOMAIN_SNIFF_RULE, cli_cfg["route"]["rules"])
            quic_i = cli_cfg["route"]["rules"].index(UDP_QUIC_STUN_REJECT_RULE)
            dns_sniff_i = cli_cfg["route"]["rules"].index(DNS_SNIFF_RULES[0])
            self.assertLess(quic_i, dns_sniff_i)

            # Adding explicit keyword adds scoped HTTP/TLS domain sniff strictly AFTER ip_is_private: reject;
            # revoking tightens back to DNS-only sniff.
            p_uri_sniff = f"{td}/uri-sniff.json"
            with open(p_uri_sniff, "w", encoding="utf-8") as fh:
                json.dump(cli_cfg, fh)
            patch_gateway_config(
                p_uri_sniff,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw="corp.example",
            )
            with open(p_uri_sniff, "r", encoding="utf-8") as fh:
                sniff_on = json.load(fh)
            dns_in = next(i for i in sniff_on["inbounds"] if i.get("tag") == "dns-in")
            self.assertEqual(dns_in.get("udp_timeout"), "30s")
            on_rules = sniff_on["route"]["rules"]
            self.assertIn(DOMAIN_SNIFF_RULE, on_rules)
            priv_i = on_rules.index({"ip_is_private": True, "action": "reject"})
            dom_sniff_i = on_rules.index(DOMAIN_SNIFF_RULE)
            kw_i = on_rules.index({"domain_keyword": ["corp.example"], "outbound": "direct"})
            self.assertLess(priv_i, dom_sniff_i)
            self.assertLess(dom_sniff_i, kw_i)
            patch_gateway_config(
                p_uri_sniff,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_domain_keywords_raw="",
            )
            with open(p_uri_sniff, "r", encoding="utf-8") as fh:
                sniff_off = json.load(fh)
            for dns_rule in DNS_SNIFF_RULES:
                self.assertIn(dns_rule, sniff_off["route"]["rules"])
            self.assertNotIn(DOMAIN_SNIFF_RULE, sniff_off["route"]["rules"])
            self.assertFalse(any("domain_keyword" in r for r in sniff_off["route"]["rules"]))

            # WS ?ed=2048 early data extraction on VLESS/Trojan URI.
            ws_ed = parse("vless://11111111-1111-1111-1111-111111111111@198.51.100.20:443?type=ws&path=%2Fws%3Fed%3D2048&security=tls#n")
            ws_cfg = render(
                ws_ed,
                tun_address="198.18.0.1/30",
                tun_mtu=1400,
                dns_server="https://1.1.1.1/dns-query",
                direct_dns_server="1.1.1.1",
                direct_domain_keywords=[],
            )
            ws_out = next(o for o in ws_cfg["outbounds"] if o.get("tag") == "proxy")
            self.assertEqual(ws_out["transport"]["path"], "/ws")
            self.assertEqual(ws_out["transport"]["max_early_data"], 2048)
            self.assertEqual(ws_out["transport"]["early_data_header_name"], "Sec-WebSocket-Protocol")

            # M2: Cached/custom sing-box configs with domain / domain_suffix / domain_regex direct rules
            # positioned ahead of ip_is_private: reject must have all pure domain direct rules relocated
            # AFTER ip_is_private: reject while keeping approved ip_cidr direct rules BEFORE it.
            p_m2 = f"{td}/m2-domain-order.json"
            with open(p_m2, "w", encoding="utf-8") as fh:
                json.dump(
                    {
                        "inbounds": [{"type": "tun", "tag": "tun-in"}],
                        "outbounds": [{"type": "direct", "tag": "direct"}],
                        "route": {
                            "rules": [
                                {"action": "sniff"},
                                {"protocol": "dns", "action": "hijack-dns"},
                                {"domain": ["exact.corp.example"], "outbound": "direct"},
                                {"domain_suffix": ["corp.example"], "outbound": "direct"},
                                {"domain_regex": ["^int\\..*"], "outbound": "direct"},
                                {"ip_cidr": ["10.20.0.0/24"], "outbound": "direct"},
                                {"ip_is_private": True, "action": "reject"},
                            ]
                        },
                    },
                    fh,
                )
            patch_gateway_config(
                p_m2,
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
            )
            with open(p_m2, "r", encoding="utf-8") as fh:
                m2_patched = json.load(fh)
            m2_rules = m2_patched["route"]["rules"]
            m2_imds_i = m2_rules.index({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
            m2_cidr_i = m2_rules.index({"ip_cidr": ["10.20.0.0/24"], "outbound": "direct"})
            m2_rej_i = m2_rules.index({"ip_is_private": True, "action": "reject"})
            m2_dom_i = m2_rules.index({"domain": ["exact.corp.example"], "outbound": "direct"})
            m2_suf_i = m2_rules.index({"domain_suffix": ["corp.example"], "outbound": "direct"})
            m2_reg_i = m2_rules.index({"domain_regex": ["^int\\..*"], "outbound": "direct"})
            self.assertLess(m2_imds_i, m2_cidr_i)
            self.assertLess(m2_cidr_i, m2_rej_i)
            self.assertLess(m2_rej_i, m2_dom_i)
            self.assertLess(m2_rej_i, m2_suf_i)
            self.assertLess(m2_rej_i, m2_reg_i)

    def test_v0241_codex_review_fixes_compact_creds_ws_query_and_baked_domain_reject(self) -> None:
        import json
        import tempfile
        from docker.lib.mihomo import proxy_to_outbound
        from docker.lib.protocols import _extract_ws_early_data
        from docker.lib.singbox import DOMAIN_SNIFF_RULE, patch_gateway_config

        # P1 #1: Compact proxy with "://" inside password parses as compact SOCKS5 without leaking creds.
        cfg = parse("example.org:1080:alice:DEMO_SECRET://xyz")
        self.assertEqual(cfg.type, "socks5")
        self.assertEqual(cfg.server, "example.org")
        self.assertEqual(cfg.port, 1080)
        self.assertEqual(cfg.username, "alice")
        self.assertEqual(cfg.password, "DEMO_SECRET://xyz")

        # P3: Unrelated WS query without `ed` parameter is preserved verbatim; Mihomo ws-opts ?ed= extracts cleanly.
        self.assertEqual(_extract_ws_early_data("/ws?sig=A&&b="), ("/ws?sig=A&&b=", 0))
        self.assertEqual(_extract_ws_early_data("/ws?ed=2048"), ("/ws", 2048))
        mihomo_ws = proxy_to_outbound({
            "name": "ws-node",
            "type": "vless",
            "server": "198.51.100.10",
            "port": 443,
            "uuid": "11111111-2222-3333-4444-555555555555",
            "tls": True,
            "network": "ws",
            "ws-opts": {"path": "/ws?ed=2048"},
        })
        self.assertEqual(mihomo_ws["transport"]["path"], "/ws")
        self.assertEqual(mihomo_ws["transport"]["max_early_data"], 2048)

        # P1 #4: Baked config with custom port sniffer and pre-private domain REJECT rule
        # preserves the custom sniffer AND places DOMAIN_SNIFF_RULE before the domain REJECT rule.
        with tempfile.TemporaryDirectory() as td:
            p = f"{td}/baked-domain-reject.json"
            custom_sniff = {"action": "sniff", "sniffer": ["tls"], "network": "tcp", "port": 8443}
            domain_rej = {"domain": ["blocked.example.org"], "action": "reject"}
            with open(p, "w", encoding="utf-8") as fh:
                json.dump(
                    {
                        "inbounds": [{"type": "tun", "tag": "tun-in"}],
                        "outbounds": [{"type": "direct", "tag": "direct"}],
                        "route": {
                            "rules": [
                                {"protocol": "dns", "action": "hijack-dns"},
                                custom_sniff,
                                domain_rej,
                                {"ip_is_private": True, "action": "reject"},
                            ]
                        },
                    },
                    fh,
                )
            patch_gateway_config(p, gateway_ip="192.168.188.2", lan_subnet="192.168.188.0/24")
            with open(p, "r", encoding="utf-8") as fh:
                patched = json.load(fh)
            rules = patched["route"]["rules"]
            self.assertIn(custom_sniff, rules)
            self.assertLess(rules.index(DOMAIN_SNIFF_RULE), rules.index(domain_rej))


if __name__ == "__main__":
    unittest.main()
