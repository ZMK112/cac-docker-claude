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
from lib.singbox import DNS_SNIFF_RULES, DOMAIN_SNIFF_RULE  # noqa: E402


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

    def test_subset_parser_handles_zero_indent_sequences_and_quoted_escapes(self) -> None:
        zero_indent_yaml = """\
proxies:
  - name: jump
    type: socks5
    server: 198.51.100.10
    port: 1080
    password: "p\\"a\\\\ss"
    username: 'o''ne'
  - name: exit
    type: http
    server: 198.51.100.20
    port: 443
    dialer-proxy: jump
proxy-groups:
  - name: Claude-专用链路
    type: select
    proxies:
    - exit
rules:
  - MATCH,Claude-专用链路
"""
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "zero.yaml"
            p.write_text(zero_indent_yaml, encoding="utf-8")
            data = mcs.load_mihomo_subset(p)
        proxies = {item["name"]: item for item in data["proxies"]}
        self.assertEqual(proxies["jump"]["password"], 'p"a\\ss')
        self.assertEqual(proxies["jump"]["username"], "o'ne")
        self.assertEqual(data["proxy-groups"][0]["proxies"], ["exit"])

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
        for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"):
            self.assertIn(cidr, mcs.DEFAULT_INTERNAL_CIDRS)
        self.assertNotIn("169.254.0.0/16", mcs.DEFAULT_INTERNAL_CIDRS)
        self.assertNotIn("host.docker.internal", mcs.DEFAULT_INTERNAL_DOMAINS)
        self.assertIn({"ip_is_private": True, "action": "reject"}, route_rules)
        # localhost must NOT appear in gateway route.rules (would let Host: localhost bypass proxy to public IPs).
        self.assertFalse(any("localhost" in (r.get("domain") or []) for r in route_rules))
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
        direct_cidr_rules = [r for r in cfg["route"]["rules"] if r.get("outbound") == "internal-direct" and "ip_cidr" in r]
        self.assertEqual(len(direct_cidr_rules), 1)
        for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"):
            self.assertIn(cidr, direct_cidr_rules[0]["ip_cidr"])

    def test_no_default_lan_and_tailscale_cgnat_validation(self) -> None:
        mcs.validate_internal_cidrs(["100.64.0.0/10", "100.100.100.100/32", "192.168.31.173/32"])
        for bad_cidr in ("8.8.8.8/32", "169.254.0.0/16", "169.254.169.254/32", "0.0.0.0/0"):
            with self.assertRaises(SystemExit):
                mcs.validate_internal_cidrs([bad_cidr])

        with tempfile.TemporaryDirectory() as td:
            in_yaml = Path(td) / "chain.yaml"
            out_json = Path(td) / "sing-box.json"
            in_yaml.write_text(SAMPLE_YAML, encoding="utf-8")
            subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "docker/lib/mihomo.py"),
                    str(in_yaml),
                    "--no-default-lan",
                    "--internal-cidr",
                    "192.168.31.173/32",
                    "--verify-no-bypass",
                    "-o",
                    str(out_json),
                ],
                check=True,
            )
            cfg = json.loads(out_json.read_text(encoding="utf-8"))
        direct_cidr_rule = next(r for r in cfg["route"]["rules"] if r.get("outbound") == "internal-direct" and "ip_cidr" in r)
        self.assertEqual(direct_cidr_rule["ip_cidr"], ["127.0.0.0/8", "192.168.31.173/32"])

    def test_cmd_docker_mihomo_render_honors_allow_lan_cidrs(self) -> None:
        import base64

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            yaml_path = td_path / "chain.yaml"
            yaml_path.write_text(SAMPLE_YAML, encoding="utf-8")
            docker_dir = td_path / "docker"
            (docker_dir / "lib").mkdir(parents=True)
            for name in ("dotenv.py", "mihomo.py", "protocols.py", "singbox.py", "__init__.py"):
                (docker_dir / "lib" / name).write_text((ROOT / "docker/lib" / name).read_text(encoding="utf-8"), encoding="utf-8")
            env_file = docker_dir / ".env"

            def render_via_shell(env_lines: str) -> dict:
                env_file.write_text(env_lines, encoding="utf-8")
                script = f"""
set -euo pipefail
unset CAC_ALLOW_LAN_CIDRS CAC_PROXY_CHAIN_INTERNAL_CIDRS
source '{ROOT}/src/utils.sh'
source '{ROOT}/src/cmd_docker_common.sh'
source '{ROOT}/src/cmd_docker_env.sh'
source '{ROOT}/src/cmd_docker.sh'
_dk_env_file='{env_file}'
_docker_dir() {{ printf '%s\\n' '{docker_dir}'; }}
_dk_render_mihomo_chain_b64 '{yaml_path}' ''
"""
                out = subprocess.check_output(["bash", "-c", script], text=True).strip()
                b64 = out.split("\t", 1)[0]
                return json.loads(base64.b64decode(b64).decode("utf-8"))

            cfg_default = render_via_shell("CAC_PROXY_CONFIG_KIND=mihomo-chain\n")
            rule_default = next(r for r in cfg_default["route"]["rules"] if r.get("outbound") == "internal-direct" and "ip_cidr" in r)
            for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"):
                self.assertIn(cidr, rule_default["ip_cidr"])

            cfg_custom = render_via_shell("CAC_PROXY_CONFIG_KIND=mihomo-chain\nCAC_ALLOW_LAN_CIDRS=192.168.31.173/32\n")
            rule_custom = next(r for r in cfg_custom["route"]["rules"] if r.get("outbound") == "internal-direct" and "ip_cidr" in r)
            self.assertIn("192.168.31.173/32", rule_custom["ip_cidr"])
            self.assertNotIn("10.0.0.0/8", rule_custom["ip_cidr"])

            cfg_empty = render_via_shell('CAC_PROXY_CONFIG_KIND=mihomo-chain\nCAC_ALLOW_LAN_CIDRS=""\n')
            rule_empty = next(r for r in cfg_empty["route"]["rules"] if r.get("outbound") == "internal-direct" and "ip_cidr" in r)
            self.assertNotIn("192.168.0.0/16", rule_empty["ip_cidr"])
            self.assertNotIn("100.64.0.0/10", rule_empty["ip_cidr"])

    def test_net_entrypoint_patch_defaults_and_deduplicates_lan_cidrs(self) -> None:
        import os
        import re

        net_ep = (ROOT / "docker/net-entrypoint.sh").read_text(encoding="utf-8")
        m = re.search(r"^patch_gateway_singbox_config\(\) \{.*?^\}", net_ep, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(m)
        fn_src = m.group(0)

        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            base_cfg = {
                "inbounds": [{"type": "tun", "tag": "tun-in"}],
                "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                "route": {
                    "rules": [
                        {"action": "sniff"},
                        {"protocol": "dns", "action": "hijack-dns"},
                        {"domain": ["localhost"], "outbound": "internal-direct"},
                        {"ip_cidr": ["127.0.0.0/8", "169.254.0.0/16", "169.254.169.254/32"], "outbound": "internal-direct"},
                        {"domain_keyword": ["timeresearch"], "outbound": "internal-direct"},
                    ]
                },
            }
            cfg_path.write_text(json.dumps(base_cfg), encoding="utf-8")
            env = os.environ.copy()
            env["PYTHONPATH"] = str(ROOT / "docker")
            for key in ("CAC_ALLOW_LAN_CIDRS", "CAC_ENABLE_DIND", "CAC_DIND_IP", "CAC_DIND_GATEWAY_IP", "CAC_DIND_LAN_SUBNET"):
                env.pop(key, None)
            script = f"""
set -euo pipefail
CAC_GATEWAY_IP=192.168.188.2
CAC_LAN_SUBNET=192.168.188.0/24
{fn_src}
patch_gateway_singbox_config '{cfg_path}'
"""
            subprocess.run(["bash", "-c", script], env=env, check=True)
            patched = json.loads(cfg_path.read_text(encoding="utf-8"))
            rules = patched["route"]["rules"]
            allow_idx = rules.index({"ip_cidr": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"], "outbound": "internal-direct"})
            reject_idx = rules.index({"ip_is_private": True, "action": "reject"})
            kw_idx = rules.index({"domain_keyword": ["timeresearch"], "outbound": "internal-direct"})
            self.assertLess(allow_idx, reject_idx)
            self.assertLess(reject_idx, kw_idx)
            # Metadata CIDRs and unscoped localhost route bypass must be stripped from direct allow rules
            # (and 169.254.0.0/16 must only appear in an explicit reject rule before allow rules).
            self.assertFalse(any(
                r.get("outbound") in {"direct", "internal-direct"} and "169.254.0.0/16" in (r.get("ip_cidr") or [])
                for r in rules
            ))
            self.assertFalse(any(
                r.get("outbound") in {"direct", "internal-direct"} and "169.254.169.254/32" in (r.get("ip_cidr") or [])
                for r in rules
            ))
            self.assertTrue(any(
                r.get("action") == "reject" and "169.254.0.0/16" in (r.get("ip_cidr") or [])
                for r in rules[:allow_idx]
            ))
            self.assertFalse(any("localhost" in (r.get("domain") or []) for r in rules))
            # Running patch a second time must not duplicate allow rules.
            subprocess.run(["bash", "-c", script], env=env, check=True)
            patched2 = json.loads(cfg_path.read_text(encoding="utf-8"))
            self.assertEqual(patched2["route"]["rules"].count({"ip_cidr": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"], "outbound": "internal-direct"}), 1)
            # Compose default sentinel __CAC_UNSET__ must behave identically to unset (preserving safe baked-in CIDRs like 127.0.0.0/8).
            cfg_path.write_text(json.dumps(base_cfg), encoding="utf-8")
            env_sentinel = dict(env, CAC_ALLOW_LAN_CIDRS="__CAC_UNSET__")
            subprocess.run(["bash", "-c", script], env=env_sentinel, check=True)
            patched_sentinel = json.loads(cfg_path.read_text(encoding="utf-8"))
            self.assertTrue(any("127.0.0.0/8" in (r.get("ip_cidr") or []) for r in patched_sentinel["route"]["rules"]))
            self.assertFalse(any(
                r.get("outbound") in {"direct", "internal-direct"} and "169.254.0.0/16" in (r.get("ip_cidr") or [])
                for r in patched_sentinel["route"]["rules"]
            ))
            self.assertIn(
                {"ip_cidr": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"], "outbound": "internal-direct"},
                patched_sentinel["route"]["rules"],
            )

            # Explicit empty CAC_ALLOW_LAN_CIDRS="" must revoke previously baked-in direct ip_cidr rules.
            env_empty = dict(env, CAC_ALLOW_LAN_CIDRS="")
            subprocess.run(["bash", "-c", script], env=env_empty, check=True)
            patched_empty = json.loads(cfg_path.read_text(encoding="utf-8"))
            self.assertFalse(any("ip_cidr" in r and r.get("outbound") == "internal-direct" for r in patched_empty["route"]["rules"]))

    def test_mihomo_hysteria2_fingerprint_maps_to_pin_sha256_not_utls(self) -> None:
        import os

        hy2_proxy = {
            "name": "hy2-pinned",
            "type": "hysteria2",
            "server": "198.51.100.77",
            "port": 443,
            "password": "secret",
            "sni": "hy2.example.com",
            "fingerprint": "AA:BB:CC:DD:EE:FF",
        }
        old_opt_out = os.environ.pop("CAC_ALLOW_UNVERIFIED_HY2_PIN", None)
        try:
            with self.assertRaises(ValueError) as ctx:
                mcs.proxy_to_outbound(hy2_proxy)
            self.assertIn("pinSHA256", str(ctx.exception))

            os.environ["CAC_ALLOW_UNVERIFIED_HY2_PIN"] = "1"
            out = mcs.proxy_to_outbound(hy2_proxy)
            self.assertNotIn("utls", out.get("tls", {}))
        finally:
            if old_opt_out is None:
                os.environ.pop("CAC_ALLOW_UNVERIFIED_HY2_PIN", None)
            else:
                os.environ["CAC_ALLOW_UNVERIFIED_HY2_PIN"] = old_opt_out

    def test_mihomo_strict_booleans_null_cyclic_detour_and_socks_tls(self) -> None:
        # Fallback YAML parser handles null/~ and strict bool parsing prevents insecure: true on "false"/null.
        self.assertIsNone(mcs.parse_scalar("null"))
        self.assertIsNone(mcs.parse_scalar("~"))
        out_false = mcs.proxy_to_outbound(
            {
                "name": "tr-safe",
                "type": "trojan",
                "server": "198.51.100.8",
                "port": 443,
                "password": "pw",
                "skip-cert-verify": "false",
            }
        )
        self.assertNotIn("insecure", out_false.get("tls", {}))
        out_null = mcs.proxy_to_outbound(
            {
                "name": "tr-null",
                "type": "trojan",
                "server": "198.51.100.8",
                "port": 443,
                "password": "pw",
                "skip-cert-verify": None,
            }
        )
        self.assertNotIn("insecure", out_null.get("tls", {}))

        # socks5 with tls: true must refuse silent plaintext downgrade.
        with self.assertRaises(SystemExit):
            mcs.proxy_to_outbound(
                {
                    "name": "s5-tls",
                    "type": "socks5",
                    "server": "198.51.100.8",
                    "port": 1080,
                    "tls": True,
                }
            )

        # Cyclic dialer-proxy chain must fail explicitly.
        proxies = {
            "a": {"name": "a", "type": "socks5", "server": "198.51.100.1", "port": 1080, "dialer-proxy": "b"},
            "b": {"name": "b", "type": "socks5", "server": "198.51.100.2", "port": 1080, "dialer-proxy": "a"},
        }
        with self.assertRaises(SystemExit):
            mcs.collect_reachable("a", proxies, {})

        # patch_gateway_config auto-adds missing direct outbound, updates direct-dns, and blocks Alibaba IMDS.
        from docker.lib.singbox import patch_gateway_config

        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "sb.json"
            cfg_path.write_text(
                json.dumps(
                    {
                        "dns": {"servers": [{"type": "udp", "tag": "direct-dns", "server": "127.0.0.11", "server_port": 53}]},
                        "inbounds": [{"type": "tun", "tag": "tun-in"}],
                        "outbounds": [{"type": "socks", "tag": "proxy", "server": "198.51.100.9", "server_port": 1080}],
                        "route": {"rules": [{"action": "sniff"}]},
                    }
                ),
                encoding="utf-8",
            )
            patch_gateway_config(
                str(cfg_path),
                gateway_ip="192.168.188.2",
                lan_subnet="192.168.188.0/24",
                direct_dns_server="9.9.9.9",
            )
            patched = json.loads(cfg_path.read_text(encoding="utf-8"))
            self.assertTrue(any(o.get("type") == "direct" and o.get("tag") == "direct" for o in patched["outbounds"]))
            direct_dns = next(s for s in patched["dns"]["servers"] if s.get("tag") == "direct-dns")
            self.assertEqual(direct_dns["server"], "9.9.9.9")
            rules = patched["route"]["rules"]
            imds_idx = next(
                i for i, r in enumerate(rules)
                if r.get("action") == "reject"
                and isinstance(r.get("ip_cidr"), list)
                and "100.100.100.200/32" in r["ip_cidr"]
                and "169.254.0.0/16" in r["ip_cidr"]
            )
            allow_idx = rules.index({"ip_cidr": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"], "outbound": "direct"})
            self.assertLess(imds_idx, allow_idx)

    def test_fallback_scalar_preserves_leading_zeros_underscores_and_http_headers(self) -> None:
        from docker.lib.mihomo import parse_scalar, proxy_to_outbound

        # Leading zeros and numeric underscores must remain strings (Reality short-id / passwords).
        self.assertEqual(parse_scalar("01234567"), "01234567")
        self.assertEqual(parse_scalar("1234_5678"), "1234_5678")
        self.assertEqual(parse_scalar("443"), 443)
        self.assertEqual(parse_scalar("0"), 0)

        # Mihomo http-opts.headers list values must not serialize as Python "['...']" strings.
        out = proxy_to_outbound(
            {
                "name": "http-node",
                "type": "vmess",
                "server": "198.51.100.8",
                "port": 80,
                "uuid": "11111111-1111-1111-1111-111111111111",
                "cipher": "auto",
                "network": "http",
                "http-opts": {
                    "path": ["/stream"],
                    "headers": {"Host": ["cdn.example.com"], "X-Multi": ["a", "b"]},
                },
            }
        )
        headers = out["transport"]["headers"]
        self.assertEqual(headers["Host"], "cdn.example.com")
        self.assertEqual(headers["X-Multi"], ["a", "b"])

    def test_mihomo_null_fields_never_stringify_to_none(self) -> None:
        # Null username/password on socks5 must not emit literal "None".
        s5 = mcs.proxy_to_outbound(
            {
                "name": "s5-null",
                "type": "socks5",
                "server": "198.51.100.5",
                "port": 1080,
                "username": None,
                "password": None,
            }
        )
        self.assertNotIn("username", s5)
        self.assertNotIn("password", s5)

        # Hysteria2 password: null must fall back to auth-str.
        hy2 = mcs.proxy_to_outbound(
            {
                "name": "hy2-null-pw",
                "type": "hysteria2",
                "server": "198.51.100.5",
                "port": 443,
                "password": None,
                "auth-str": "real-secret",
            }
        )
        self.assertEqual(hy2["password"], "real-secret")

        # Shadowsocks cipher: null must fall back to method.
        ss = mcs.proxy_to_outbound(
            {
                "name": "ss-null-cipher",
                "type": "ss",
                "server": "198.51.100.5",
                "port": 8388,
                "cipher": None,
                "method": "aes-256-gcm",
                "password": "pw",
            }
        )
        self.assertEqual(ss["method"], "aes-256-gcm")

        # server: null must fail validation instead of becoming "None".
        with self.assertRaises(SystemExit):
            mcs.proxy_to_outbound({"name": "bad-srv", "type": "socks5", "server": None, "port": 1080})

    def test_load_yaml_preserves_leading_zeros_underscores_and_yaml11_keywords(self) -> None:
        from docker.lib.mihomo import load_yaml, proxy_to_outbound

        with tempfile.TemporaryDirectory() as td:
            yaml_path = Path(td) / "reality.yaml"
            yaml_path.write_text(
                """proxies:
  - name: reality-node
    type: vless
    server: 198.51.100.10
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
    tls: true
    servername: example.com
    reality-opts:
      public-key: PUBKEY
      short-id: 01234567
  - name: reality-zero
    type: vless
    server: 198.51.100.11
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
    tls: true
    servername: example.com
    reality-opts:
      public-key: PUBKEY
      short-id: 00
  - name: socks-creds
    type: socks5
    server: 198.51.100.12
    port: 1080
    username: no
    password: 1234_5678
""",
                encoding="utf-8",
            )
            doc = load_yaml(yaml_path)
            r1 = proxy_to_outbound(doc["proxies"][0])
            r2 = proxy_to_outbound(doc["proxies"][1])
            s5 = proxy_to_outbound(doc["proxies"][2])
            self.assertEqual(r1["tls"]["reality"]["short_id"], "01234567")
            self.assertEqual(r2["tls"]["reality"]["short_id"], "00")
            self.assertEqual(s5["username"], "no")
            self.assertEqual(s5["password"], "1234_5678")

    def test_round2_fallback_apostrophes_quoted_keys_null_proxies_and_port_bounds(self) -> None:
        from docker.lib.mihomo import (
            collect_reachable,
            describe_chain,
            load_mihomo_subset,
            proxy_to_outbound,
            split_flow_items,
            strip_inline_comment,
        )

        # Item 26a: mid-word apostrophes do not enter quote mode
        self.assertEqual(strip_inline_comment("name: Boris's Relay # inline comment"), "name: Boris's Relay")
        self.assertEqual(strip_inline_comment("name: 'It''s #1' # comment"), "name: 'It''s #1'")
        self.assertEqual(split_flow_items("Boris's Relay, \"US #1\", 'JP''s Node'"), ["Boris's Relay", '"US #1"', "'JP''s Node'"])

        # Item 26b: quoted block-mapping keys in fallback parser
        with tempfile.TemporaryDirectory() as td:
            yaml_path = Path(td) / "quoted.yaml"
            yaml_path.write_text(
                """proxies:
  - 'name': Boris's Relay # comment
    "type": socks5
    'server': "[2001:db8::9]"
    "port": 1080
proxy-groups:
  - "name": PROXY
    'type': select
    proxies: [Boris's Relay]
""",
                encoding="utf-8",
            )
            doc = load_mihomo_subset(yaml_path)
            self.assertEqual(doc["proxies"][0]["name"], "Boris's Relay")
            self.assertEqual(doc["proxies"][0]["server"], "[2001:db8::9]")
            self.assertEqual(doc["proxy-groups"][0]["proxies"], ["Boris's Relay"])

        # Item 26c: proxies: null in proxy-groups does not crash collect_reachable/describe_chain
        groups = {"EMPTY": {"name": "EMPTY", "type": "select", "proxies": None}}
        self.assertEqual(collect_reachable("EMPTY", {}, groups), ["EMPTY"])
        self.assertEqual(describe_chain("EMPTY", {}, groups)["selected_outbound"], "EMPTY")

        # Item 26d: bracketed IPv6 server stripping & port range validation (1..65535)
        out = proxy_to_outbound({"name": "v6", "type": "socks5", "server": "[2001:db8::9]", "port": 1080})
        self.assertEqual(out["server"], "2001:db8::9")
        for bad_port in (0, -1, 65536, "notaport"):
            with self.assertRaises(SystemExit):
                proxy_to_outbound({"name": "bad", "type": "socks5", "server": "198.51.100.1", "port": bad_port})

    def test_round3_json_flow_bool_port_ss_plugin_raw_network_and_imds(self) -> None:
        from docker.lib.mihomo import (
            build_config,
            parse_scalar,
            proxy_to_outbound,
            validate_internal_cidrs,
        )
        from docker.lib.singbox import IMDS_REJECT_CIDRS

        # Item 1: JSON-style flow mappings without space after colon following quoted key
        parsed_json = parse_scalar('{"name":"HK: 01","type":"ss","server":"1.2.3.4","port":443,"cipher":"aes-128-gcm","password":"pw"}')
        self.assertEqual(parsed_json["name"], "HK: 01")
        self.assertEqual(parsed_json["type"], "ss")
        self.assertEqual(parsed_json["port"], 443)
        self.assertEqual(parse_scalar('{"a:b":"c"}'), {"a:b": "c"})
        ob_json = proxy_to_outbound(parsed_json)
        self.assertEqual(ob_json["tag"], "HK: 01")

        # Item 32: boolean port: true must be rejected instead of coerced to 1
        with self.assertRaises(SystemExit):
            proxy_to_outbound({"name": "boolport", "type": "ss", "server": "1.2.3.4", "port": True, "cipher": "aes-128-gcm", "password": "pw"})

        # Item 8: network: raw / none omits transport
        ob_raw = proxy_to_outbound({
            "name": "vless-raw", "type": "vless", "server": "1.2.3.4", "port": 443,
            "uuid": "11111111-1111-1111-1111-111111111111", "tls": True, "network": "raw",
        })
        self.assertNotIn("transport", ob_raw)

        # Item 24: Shadowsocks plugin & plugin-opts preserved; unknown plugin rejected
        ob_ss = proxy_to_outbound({
            "name": "ss-obfs", "type": "ss", "server": "1.2.3.4", "port": 443,
            "cipher": "aes-128-gcm", "password": "pw",
            "plugin": "obfs", "plugin-opts": {"mode": "tls", "host": "example.com"},
        })
        self.assertEqual(ob_ss["plugin"], "obfs-local")
        self.assertEqual(ob_ss["plugin_opts"], "obfs=tls;obfs-host=example.com")
        ob_v2 = proxy_to_outbound({
            "name": "ss-v2", "type": "ss", "server": "1.2.3.4", "port": 443,
            "cipher": "aes-128-gcm", "password": "pw",
            "plugin": "v2ray-plugin", "plugin-opts": {"mode": "websocket", "tls": True, "host": "cdn.example.com", "path": "/ws"},
        })
        self.assertEqual(ob_v2["plugin"], "v2ray-plugin")
        self.assertEqual(ob_v2["plugin_opts"], "mode=websocket;tls;host=cdn.example.com;path=/ws")
        with self.assertRaises(SystemExit):
            proxy_to_outbound({
                "name": "ss-bad", "type": "ss", "server": "1.2.3.4", "port": 443,
                "cipher": "aes-128-gcm", "password": "pw", "plugin": "shadow-tls",
            })

        # Item 7 + Finding #3: unified IMDS reject precedes internal-direct CIDR rule,
        # and internal_domains stay in dns.rules only (never an ip_is_private SNI-bypass route rule).
        mcfg, _ = build_config(
            {"proxies": [{"name": "p1", "type": "ss", "server": "1.2.3.4", "port": 443, "cipher": "aes-128-gcm", "password": "pw"}]},
            policy="p1", dns_server="https://1.1.1.1/dns-query", tun_address="172.19.0.1/30", tun_mtu=1400,
            internal_cidrs=["10.0.0.0/8"], internal_domains=["corp.local"],
            direct_domain_keywords=[], direct_dns_server="1.1.1.1",
        )
        rules = mcfg["route"]["rules"]
        imds_idx = rules.index({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
        cidr_idx = rules.index({"ip_cidr": ["10.0.0.0/8"], "outbound": "internal-direct"})
        self.assertLess(imds_idx, cidr_idx)
        self.assertFalse(any(r.get("outbound") == "internal-direct" and r.get("ip_is_private") is True for r in rules))
        for dns_rule in DNS_SNIFF_RULES:
            self.assertIn(dns_rule, rules)
        self.assertNotIn(DOMAIN_SNIFF_RULE, rules)
        self.assertEqual(mcfg["dns"].get("cache_capacity"), 4096)
        self.assertIn({"domain": ["corp.local"], "server": "direct-dns"}, mcfg["dns"]["rules"])

        # Outbound TFO, connect_timeout, and WebSocket early-data passthrough from Mihomo proxy dicts.
        ob_tfo = proxy_to_outbound({
            "name": "vless-ed", "type": "vless", "server": "198.51.100.3", "port": 443,
            "uuid": "00000000-0000-0000-0000-000000000000", "tls": True, "tfo": True,
            "network": "ws",
            "ws-opts": {"path": "/ws", "max-early-data": 2048, "early-data-header-name": "Sec-WebSocket-Protocol"},
        })
        self.assertEqual(ob_tfo.get("connect_timeout"), "5s")
        self.assertTrue(ob_tfo.get("tcp_fast_open"))
        self.assertEqual(ob_tfo["transport"].get("max_early_data"), 2048)
        self.assertEqual(ob_tfo["transport"].get("early_data_header_name"), "Sec-WebSocket-Protocol")

        # Item 22: IPv4-mapped IPv6 metadata CIDR rejected by validate_internal_cidrs
        with self.assertRaises(SystemExit):
            validate_internal_cidrs(["::ffff:169.254.169.254/128"])

    def test_urltest_fallback_groups_and_warn_log_level(self) -> None:
        doc = {
            "proxies": [
                {"name": "jump", "type": "socks5", "server": "198.51.100.1", "port": 1080},
                {"name": "n1", "type": "ss", "server": "198.51.100.2", "port": 443, "cipher": "aes-128-gcm", "password": "pw", "dialer-proxy": "jump"},
                {"name": "n2", "type": "ss", "server": "198.51.100.3", "port": 443, "cipher": "aes-128-gcm", "password": "pw", "dialer-proxy": "jump"},
            ],
            "proxy-groups": [
                {
                    "name": "AutoFast",
                    "type": "url-test",
                    "proxies": ["n1", "n2"],
                    "url": "https://www.gstatic.com/generate_204",
                    "interval": 300,
                    "tolerance": 75,
                },
                {
                    "name": "AutoFallback",
                    "type": "fallback",
                    "proxies": ["n1", "n2"],
                    "interval": "5m",
                },
                {
                    "name": "ManualSelect",
                    "type": "select",
                    "proxies": ["AutoFast", "AutoFallback"],
                },
            ],
            "rules": ["MATCH,ManualSelect"],
        }
        cfg, summary_sel = mcs.build_config(
            doc,
            policy="ManualSelect",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=[],
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        self.assertEqual(cfg["log"]["level"], "warn")
        self.assertEqual(
            [(a["name"], a["mihomo_type"], a["singbox_type"]) for a in summary_sel["approximated_groups"]],
            [("AutoFallback", "fallback", "urltest")],
        )
        obs = {o["tag"]: o for o in cfg["outbounds"]}
        self.assertEqual(obs["ManualSelect"]["type"], "selector")
        self.assertEqual(obs["ManualSelect"]["default"], "AutoFast")
        self.assertEqual(obs["AutoFast"]["type"], "urltest")
        self.assertEqual(obs["AutoFast"]["outbounds"], ["n1", "n2"])
        self.assertEqual(obs["AutoFast"]["url"], "https://www.gstatic.com/generate_204")
        self.assertEqual(obs["AutoFast"]["interval"], "300s")
        self.assertEqual(obs["AutoFast"]["tolerance"], 75)
        self.assertNotIn("default", obs["AutoFast"])
        self.assertEqual(obs["AutoFallback"]["type"], "urltest")
        self.assertEqual(obs["AutoFallback"]["interval"], "5m")
        self.assertNotIn("default", obs["AutoFallback"])
        self.assertNotIn("idle_timeout", obs["AutoFast"])

        # Summary reports dynamic selection instead of falsely pinning first member as static exit.
        _, summary_dyn = mcs.build_config(
            doc,
            policy="AutoFast",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=[],
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        self.assertTrue(summary_dyn["dynamic_selection"])
        self.assertEqual(summary_dyn["dial_first_hop"], "jump")
        self.assertEqual(summary_dyn["exit_outbound"], "dynamic(AutoFast)")
        self.assertEqual(summary_dyn["logical_path"], ["jump", "dynamic(AutoFast)"])

        # Long interval (> 30m default idle_timeout) emits a compatible idle_timeout >= interval.
        doc_long = {
            "proxies": [
                {"name": "n1", "type": "ss", "server": "198.51.100.2", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
                {"name": "n2", "type": "ss", "server": "198.51.100.3", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
            ],
            "proxy-groups": [
                {"name": "SlowAuto", "type": "url-test", "proxies": ["n1", "n2"], "interval": 3600},
            ],
            "rules": ["MATCH,SlowAuto"],
        }
        cfg_long, summary_long = mcs.build_config(
            doc_long,
            policy="SlowAuto",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=[],
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        slow_ob = next(o for o in cfg_long["outbounds"] if o["tag"] == "SlowAuto")
        self.assertEqual(slow_ob["interval"], "3600s")
        self.assertEqual(slow_ob["idle_timeout"], "7200s")
        self.assertTrue(summary_long["dynamic_selection"])
        self.assertEqual(summary_long["dial_first_hop"], "dynamic(SlowAuto)")
        self.assertEqual(summary_long["exit_outbound"], "dynamic(SlowAuto)")

        # idle-timeout smaller than sing-box default interval (3m) when interval is omitted must be raised.
        doc_short_idle = {
            "proxies": [
                {"name": "n1", "type": "ss", "server": "198.51.100.2", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
                {"name": "n2", "type": "ss", "server": "198.51.100.3", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
            ],
            "proxy-groups": [
                {"name": "ShortIdle", "type": "url-test", "proxies": ["n1", "n2"], "idle-timeout": 60},
                {"name": "ValidIdle", "type": "url-test", "proxies": ["n1", "n2"], "idle-timeout": 600},
                {"name": "RootSel", "type": "select", "proxies": ["ShortIdle", "ValidIdle"]},
            ],
            "rules": ["MATCH,RootSel"],
        }
        cfg_idle, _ = mcs.build_config(
            doc_short_idle,
            policy="RootSel",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=[],
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        idle_obs = {o["tag"]: o for o in cfg_idle["outbounds"]}
        self.assertNotIn("interval", idle_obs["ShortIdle"])
        self.assertEqual(idle_obs["ShortIdle"]["idle_timeout"], "1800s")
        self.assertEqual(idle_obs["ValidIdle"]["idle_timeout"], "600s")

        # Shared diamond DAG of 30 nested dynamic groups must stay linear (O(V+E), never 2^30).
        dag_proxies = [
            {"name": "jump", "type": "ss", "server": "198.51.100.1", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
            {"name": "leaf1", "type": "ss", "server": "198.51.100.2", "port": 443, "cipher": "aes-128-gcm", "password": "pw", "dialer-proxy": "jump"},
            {"name": "leaf2", "type": "ss", "server": "198.51.100.3", "port": 443, "cipher": "aes-128-gcm", "password": "pw", "dialer-proxy": "jump"},
        ]
        dag_groups = []
        prev = ["leaf1", "leaf2"]
        for lvl in range(30):
            cur = [f"G{lvl}a", f"G{lvl}b"]
            for name in cur:
                dag_groups.append({"name": name, "type": "url-test", "proxies": list(prev)})
            prev = cur
        dag_groups.append({"name": "DagRoot", "type": "url-test", "proxies": list(prev)})
        _, dag_summary = mcs.build_config(
            {"proxies": dag_proxies, "proxy-groups": dag_groups, "rules": ["MATCH,DagRoot"]},
            policy="DagRoot",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=[],
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        self.assertTrue(dag_summary["dynamic_selection"])
        self.assertEqual(dag_summary["dial_first_hop"], "jump")
        self.assertEqual(dag_summary["logical_path"], ["jump", "dynamic(DagRoot)"])

        # Fixed exit proxy using a dynamic url-test group as dialer-proxy reports dynamic_selection=True
        # while retaining the fixed exit outbound.
        doc_detour_dyn = {
            "proxies": [
                {"name": "front1", "type": "ss", "server": "198.51.100.11", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
                {"name": "front2", "type": "ss", "server": "198.51.100.12", "port": 443, "cipher": "aes-128-gcm", "password": "pw"},
                {"name": "fixed-exit", "type": "socks5", "server": "198.51.100.99", "port": 1080, "dialer-proxy": "FrontAuto"},
            ],
            "proxy-groups": [
                {"name": "FrontAuto", "type": "url-test", "proxies": ["front1", "front2"], "tolerance": 65535},
                {"name": "ChainPolicy", "type": "select", "proxies": ["fixed-exit"]},
            ],
            "rules": ["MATCH,ChainPolicy"],
        }
        cfg_detour_dyn, summary_detour_dyn = mcs.build_config(
            doc_detour_dyn,
            policy="ChainPolicy",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=[],
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        front_ob = next(o for o in cfg_detour_dyn["outbounds"] if o["tag"] == "FrontAuto")
        self.assertEqual(front_ob["tolerance"], 65535)
        self.assertTrue(summary_detour_dyn["dynamic_selection"])
        self.assertEqual(summary_detour_dyn["exit_outbound"], "fixed-exit")
        self.assertEqual(summary_detour_dyn["dial_first_hop"], "dynamic(FrontAuto)")
        self.assertEqual(summary_detour_dyn["logical_path"], ["dynamic(FrontAuto)", "fixed-exit"])

        # Tolerance > uint16 max (65535) must fail cleanly instead of emitting undecodable sing-box JSON.
        with self.assertRaises(SystemExit) as tol_ctx:
            mcs.group_to_outbound(
                {"name": "BadTol", "type": "url-test", "proxies": ["front1", "front2"], "tolerance": 65536},
                {"front1", "front2"},
            )
        self.assertIn("65535", str(tol_ctx.exception))

        # Compound Go/Mihomo durations (1m30s, 1h30m) and non-finite YAML floats (.inf/.nan) are handled safely.
        compound_ob = mcs.group_to_outbound(
            {
                "name": "CompoundDur",
                "type": "url-test",
                "proxies": ["front1", "front2"],
                "interval": "45m",
                "idle-timeout": "1h30m",
                "tolerance": float("nan"),
            },
            {"front1", "front2"},
        )
        self.assertEqual(compound_ob["interval"], "45m")
        self.assertEqual(compound_ob["idle_timeout"], "1h30m")
        self.assertNotIn("tolerance", compound_ob)
        self.assertIsNone(mcs._normalize_urltest_interval(float("inf")))
        self.assertIsNone(mcs._normalize_urltest_interval(float("nan")))
        self.assertEqual(mcs._normalize_urltest_interval("1m30s"), "1m30s")

    def test_reject_rules_preserved_in_order_and_unsupported_reject_fails_closed(self) -> None:
        reject_yaml = """\
proxies:
  - name: jump
    type: socks5
    server: 198.51.100.10
    port: 1080
  - name: exit
    type: socks5
    server: 198.51.100.20
    port: 1080
    dialer-proxy: jump
proxy-groups:
  - name: Chain
    type: select
    proxies: [exit]
rules:
  - DOMAIN,allow.blocked.example,Chain
  - DOMAIN-SUFFIX,blocked.example,REJECT
  - DOMAIN-KEYWORD,tracker,REJECT-DROP
  - DOMAIN-REGEX,^ads\\..*\\.example$,REJECT
  - IP-CIDR,203.0.113.0/24,REJECT,no-resolve
  - MATCH,Chain
"""
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "reject.yaml"
            p.write_text(reject_yaml, encoding="utf-8")
            data = mcs.load_mihomo_subset(p)

        cfg, summary = mcs.build_config(
            data,
            policy="Chain",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=list(mcs.DEFAULT_INTERNAL_CIDRS),
            internal_domains=list(mcs.DEFAULT_INTERNAL_DOMAINS),
            direct_domain_keywords=[],
            direct_dns_server="127.0.0.11",
        )
        mcs.verify_no_bypass(cfg, summary)
        self.assertEqual(summary["converted_policy_rules"], 1)
        self.assertEqual(summary["converted_reject_rules"], 4)
        self.assertEqual(summary["ignored_reject_rules"], 0)
        rules = cfg["route"]["rules"]
        allow_idx = rules.index({"outbound": "Chain", "domain": ["allow.blocked.example"]})
        rej_suffix_idx = rules.index({"action": "reject", "domain_suffix": ["blocked.example"]})
        rej_drop_idx = rules.index({"action": "reject", "method": "drop", "domain_keyword": ["tracker"]})
        rej_regex_idx = rules.index({"action": "reject", "domain_regex": [r"^ads\..*\.example$"]})
        rej_cidr_idx = rules.index({"action": "reject", "ip_cidr": ["203.0.113.0/24"]})
        self.assertTrue(allow_idx < rej_suffix_idx < rej_drop_idx < rej_regex_idx < rej_cidr_idx)

        # Unsupported REJECT rule fails closed by default; opt-in records drop and verify_no_bypass still flags it.
        bad_reject_yaml = reject_yaml + "  - RULE-SET,ads-list,REJECT\n"
        with tempfile.TemporaryDirectory() as td:
            p_bad = Path(td) / "bad-reject.yaml"
            p_bad.write_text(bad_reject_yaml, encoding="utf-8")
            bad_data = mcs.load_mihomo_subset(p_bad)
            with self.assertRaises(ValueError):
                mcs.build_config(
                    bad_data,
                    policy="Chain",
                    dns_server="https://1.1.1.1/dns-query",
                    tun_address="198.18.0.1/30",
                    tun_mtu=9000,
                    internal_cidrs=[],
                    internal_domains=[],
                    direct_domain_keywords=[],
                    direct_dns_server="127.0.0.11",
                )
            cfg_opt, summary_opt = mcs.build_config(
                bad_data,
                policy="Chain",
                dns_server="https://1.1.1.1/dns-query",
                tun_address="198.18.0.1/30",
                tun_mtu=9000,
                internal_cidrs=[],
                internal_domains=[],
                direct_domain_keywords=[],
                direct_dns_server="127.0.0.11",
                allow_drop_reject_rules=True,
            )
            self.assertEqual(summary_opt["ignored_reject_rules"], 1)
            with self.assertRaises(SystemExit):
                mcs.verify_no_bypass(cfg_opt, summary_opt)

        # Subagent audit regressions:
        # 1) `,src` emits source_ip_cidr (not destination ip_cidr); `DOMAIN,REJECT,src` preserves target='src';
        #    invalid IP-CIDR, bare IP, dot-only DOMAIN-SUFFIX, trailing comma/unknown flag on REJECT all fail closed.
        src_and_shadow_yaml = """\
proxies:
  - name: jump
    type: socks5
    server: 198.51.100.10
    port: 1080
  - name: exit
    type: socks5
    server: 198.51.100.20
    port: 1080
    dialer-proxy: jump
proxy-groups:
  - name: Chain
    type: select
    proxies: [exit]
rules:
  - IP-CIDR,192.168.188.10/32,REJECT,no-resolve,src
  - IP-CIDR,192.168.1.50/32,REJECT
  - DOMAIN-SUFFIX,ads.akamai-access.com,REJECT-DROP
  - DOMAIN,REJECT,src
  - MATCH,Chain
"""
        with tempfile.TemporaryDirectory() as td:
            p_src = Path(td) / "src-shadow.yaml"
            p_src.write_text(src_and_shadow_yaml, encoding="utf-8")
            src_data = mcs.load_mihomo_subset(p_src)
        cfg_src, sum_src = mcs.build_config(
            src_data,
            policy="Chain",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=list(mcs.DEFAULT_INTERNAL_CIDRS),
            internal_domains=list(mcs.DEFAULT_INTERNAL_DOMAINS),
            direct_domain_keywords=["akamai-access.com"],
            direct_dns_server="127.0.0.11",
        )
        mcs.verify_no_bypass(cfg_src, sum_src)
        self.assertEqual(sum_src["converted_reject_rules"], 3)
        self.assertEqual(sum_src["ignored_other_rules"], 1)  # DOMAIN,REJECT,src -> target='src'
        rr = cfg_src["route"]["rules"]
        src_rej_i = rr.index({"action": "reject", "source_ip_cidr": ["192.168.188.10/32"]})
        lan_rej_i = rr.index({"action": "reject", "ip_cidr": ["192.168.1.50/32"]})
        lan_dir_i = next(i for i, r in enumerate(rr) if r.get("outbound") == "internal-direct" and "ip_cidr" in r)
        dom_rej_i = rr.index({"action": "reject", "method": "drop", "domain_suffix": ["ads.akamai-access.com"]})
        kw_dir_i = rr.index({"domain_keyword": ["akamai-access.com"], "outbound": "internal-direct"})
        self.assertLess(src_rej_i, lan_dir_i)
        self.assertLess(lan_rej_i, lan_dir_i)
        self.assertLess(dom_rej_i, kw_dir_i)
        # DNS rule rejects ads.akamai-access.com BEFORE domain_keyword -> direct-dns.
        dr = cfg_src["dns"]["rules"]
        dns_rej_i = dr.index({"domain_suffix": ["ads.akamai-access.com"], "action": "reject", "method": "drop"})
        dns_kw_i = dr.index({"domain_keyword": ["akamai-access.com"], "server": "direct-dns"})
        self.assertLess(dns_rej_i, dns_kw_i)

        # verify_no_bypass must flag a manually shadowed REJECT rule.
        shadowed_cfg = json.loads(json.dumps(cfg_src))
        shadowed_cfg["route"]["rules"].append({"action": "reject", "ip_cidr": ["192.168.1.51/32"]})
        with self.assertRaises(SystemExit):
            mcs.verify_no_bypass(shadowed_cfg, sum_src)

        for bad_rule in (
            "IP-CIDR,not-a-cidr,REJECT",
            "IP-CIDR,203.0.113.1,REJECT",
            "IP-CIDR6,192.168.1.0/24,REJECT",
            "IP-CIDR,203.0.113.0/24,extra,REJECT",
            "IP-CIDR,203.0.113.0/24,REJECT,",
            "IP-CIDR,203.0.113.0/24,REJECT,unknown-flag",
            "DOMAIN-SUFFIX,.,REJECT",
            "DOMAIN,evil.example,REJECT,src",
        ):
            bad_d = json.loads(json.dumps(src_data))
            bad_d["rules"] = [bad_rule, "MATCH,Chain"]
            with self.assertRaises(ValueError, msg=f"expected fail-closed for {bad_rule}"):
                mcs.build_config(
                    bad_d,
                    policy="Chain",
                    dns_server="https://1.1.1.1/dns-query",
                    tun_address="198.18.0.1/30",
                    tun_mtu=9000,
                    internal_cidrs=[],
                    internal_domains=[],
                    direct_domain_keywords=[],
                    direct_dns_server="127.0.0.11",
                )


        # Policy-pinned domains MUST emit remote-dns rules ahead of direct-dns keywords
        # even when the Mihomo YAML has zero domain REJECT rules (Finding #6).
        pol_only_data = json.loads(json.dumps(src_data))
        pol_only_data["rules"] = [
            "DOMAIN-SUFFIX,secret.corp.example,Chain",
            "MATCH,Chain",
        ]
        cfg_pol, sum_pol = mcs.build_config(
            pol_only_data,
            policy="Chain",
            dns_server="https://1.1.1.1/dns-query",
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
            internal_cidrs=[],
            internal_domains=["corp.local"],
            direct_domain_keywords=["corp.example"],
            direct_dns_server="127.0.0.11",
        )
        mcs.verify_no_bypass(cfg_pol, sum_pol)
        pol_dr = cfg_pol["dns"]["rules"]
        pol_remote_i = pol_dr.index({"domain_suffix": ["secret.corp.example"], "server": "remote-dns"})
        pol_direct_i = pol_dr.index({"domain_keyword": ["corp.example"], "server": "direct-dns"})
        self.assertLess(pol_remote_i, pol_direct_i)
        # verify_no_bypass must reject any sniff-spoofable ip_is_private -> internal-direct rule.
        bad_dom_priv = json.loads(json.dumps(cfg_pol))
        bad_dom_priv["route"]["rules"].insert(
            0, {"domain": ["corp.local"], "ip_is_private": True, "outbound": "internal-direct"}
        )
        with self.assertRaises(SystemExit):
            mcs.verify_no_bypass(bad_dom_priv, sum_pol)


if __name__ == "__main__":
    unittest.main()
