from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "docker"))

from lib import mihomo as mcs  # noqa: E402


SAMPLE_YAML = """\
proxies:
  - name: jump
    type: http
    server: jump.example.com
    port: 443 # tls port
    tls: true
    skip-cert-verify: false # must stay False
  - name: exit-vless
    type: vless
    server: exit.example.com
    port: 443
    uuid: 00000000-0000-0000-0000-000000000000
    dialer-proxy: jump
    tls: true
    servername: www.example.com
    network: ws
    ws-opts:
      path: /vless
      headers:
        Host: ws.example.com
    reality-opts:
      public-key: PUB123
      short-id: abcd
  - {name: exit-h2, type: vmess, server: h2.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, tls: true, network: h2, dialer-proxy: jump}
  - name: exit-hy2
    type: hysteria2
    server: hy2.example.com
    ports: 20000-30000
    hop-interval: 25
    password: hy2-password
    up: "100 Mbps"
    down: "200 Mbps"
    obfs: salamander
    obfs-password: hy2-obfs-secret
    sni: sni.hy2.example.com
    skip-cert-verify: true
    alpn:
      - h3
    dialer-proxy: jump

proxy-groups:
  - name: Claude-专用链路
    type: select
    proxies: [exit-vless, exit-h2, exit-hy2]

rules:
  - 'IP-CIDR,198.51.100.0/24,Claude-专用链路,no-resolve'
  - GEOIP,US,Claude-专用链路
  - GEOSITE,anthropic,Claude-专用链路
  - DOMAIN-SUFFIX,anthropic.com,Claude-专用链路
  - MATCH,Claude-专用链路
"""


class MihomoConverterTests(unittest.TestCase):
    def test_subset_parser_handles_inline_comments_nested_dicts_and_flow_syntax(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "chain.yaml"
            p.write_text(SAMPLE_YAML, encoding="utf-8")
            data = mcs.load_mihomo_subset(p)

        proxies = {item["name"]: item for item in data["proxies"]}
        self.assertEqual(proxies["jump"]["port"], 443)
        self.assertIs(proxies["jump"]["skip-cert-verify"], False)
        self.assertEqual(proxies["exit-vless"]["ws-opts"]["path"], "/vless")
        self.assertEqual(proxies["exit-vless"]["ws-opts"]["headers"]["Host"], "ws.example.com")
        self.assertEqual(proxies["exit-vless"]["reality-opts"]["public-key"], "PUB123")
        self.assertEqual(proxies["exit-h2"]["type"], "vmess")
        self.assertEqual(proxies["exit-hy2"]["type"], "hysteria2")
        self.assertEqual(proxies["exit-hy2"]["alpn"], ["h3"])
        self.assertEqual(data["proxy-groups"][0]["proxies"], ["exit-vless", "exit-h2", "exit-hy2"])

    def test_build_config_singbox_1_12_compliance(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "chain.yaml"
            p.write_text(SAMPLE_YAML, encoding="utf-8")
            data = mcs.load_mihomo_subset(p)

        cfg, summary = mcs.build_config(
            data,
            policy="Claude-专用链路",
            dns_server="https://dns.google/dns-query",
            tun_address="172.19.0.1/30",
            tun_mtu=9000,
            internal_cidrs=list(mcs.DEFAULT_INTERNAL_CIDRS),
            internal_domains=list(mcs.DEFAULT_INTERNAL_DOMAINS),
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        mcs.verify_no_bypass(cfg, summary)

        dns_tags = [s["tag"] for s in cfg["dns"]["servers"]]
        self.assertIn("direct-dns", dns_tags)
        remote_dns = next(s for s in cfg["dns"]["servers"] if s["tag"] == "remote-dns")
        self.assertEqual(remote_dns["domain_resolver"], "direct-dns")
        self.assertEqual(cfg["route"]["default_domain_resolver"], "direct-dns")
        self.assertTrue(any(r.get("domain") == mcs.DEFAULT_INTERNAL_DOMAINS and r.get("server") == "direct-dns" for r in cfg["dns"]["rules"]))

        outbounds = {o["tag"]: o for o in cfg["outbounds"]}
        self.assertTrue(outbounds["jump"]["tls"]["enabled"])
        self.assertNotIn("insecure", outbounds["jump"]["tls"])
        self.assertEqual(outbounds["jump"]["domain_resolver"], "direct-dns")
        self.assertEqual(outbounds["exit-vless"]["type"], "vless")
        self.assertEqual(outbounds["exit-vless"]["tls"]["reality"]["public_key"], "PUB123")
        self.assertEqual(outbounds["exit-vless"]["transport"], {"type": "ws", "path": "/vless", "headers": {"Host": "ws.example.com"}})
        self.assertEqual(outbounds["exit-h2"]["transport"]["type"], "http")
        self.assertEqual(outbounds["exit-hy2"]["type"], "hysteria2")
        self.assertEqual(outbounds["exit-hy2"]["server_ports"], ["20000:30000"])
        self.assertNotIn("server_port", outbounds["exit-hy2"])
        self.assertEqual(outbounds["exit-hy2"]["hop_interval"], "25s")
        self.assertEqual(outbounds["exit-hy2"]["obfs"], {"type": "salamander", "password": "hy2-obfs-secret"})
        self.assertEqual((outbounds["exit-hy2"]["up_mbps"], outbounds["exit-hy2"]["down_mbps"]), (100, 200))
        self.assertEqual(outbounds["exit-hy2"]["tls"]["alpn"], ["h3"])
        self.assertTrue(outbounds["exit-hy2"]["tls"]["insecure"])

        route_rules = cfg["route"]["rules"]
        self.assertFalse(any("geoip" in r or "geosite" in r for r in route_rules))
        self.assertNotIn("169.254.0.0/16", mcs.DEFAULT_INTERNAL_CIDRS)
        self.assertNotIn("host.docker.internal", mcs.DEFAULT_INTERNAL_DOMAINS)
        self.assertIn({"ip_is_private": True, "action": "reject"}, route_rules)
        self.assertTrue(any(r.get("ip_cidr") == ["198.51.100.0/24"] and r.get("outbound") == "Claude-专用链路" for r in route_rules))

    def test_cli_direct_invocation_and_direct_dns_default(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            in_yaml = Path(td) / "chain.yaml"
            out_json = Path(td) / "sing-box.json"
            in_yaml.write_text(SAMPLE_YAML, encoding="utf-8")
            subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "docker/lib/mihomo.py"),
                    str(in_yaml),
                    "--direct-domain-keyword",
                    "timeresearch",
                    "--gateway-listen-ip",
                    "192.168.188.2",
                    "--lan-subnet",
                    "192.168.188.0/24",
                    "--verify-no-bypass",
                    "-o",
                    str(out_json),
                ],
                check=True,
            )
            cfg = json.loads(out_json.read_text(encoding="utf-8"))
        direct = next(item for item in cfg["dns"]["servers"] if item["tag"] == "direct-dns")
        self.assertEqual((direct["type"], direct["server"]), ("udp", "127.0.0.11"))
        self.assertTrue(any(r.get("domain_keyword") == ["timeresearch"] for r in cfg["dns"]["rules"]))
        tun = next(ib for ib in cfg["inbounds"] if ib["type"] == "tun")
        self.assertEqual(tun["route_exclude_address"], ["192.168.188.0/24"])
        dns_in = next(ib for ib in cfg["inbounds"] if ib["tag"] == "dns-in")
        self.assertEqual((dns_in["listen"], dns_in["listen_port"]), ("192.168.188.2", 53))


if __name__ == "__main__":
    unittest.main()
