from __future__ import annotations

import base64
import json
import os
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "docker"))

from lib import config as cc_config  # noqa: E402
from lib.dns_probe import (  # noqa: E402
    DEFAULT_HIJACK_DNS_SERVER,
    DEFAULT_REMOTE_DNS_SERVER,
    build_dns_a_query,
    is_fakeip_v4,
    is_local_or_lan_proxy_host,
    is_local_smart_proxy_candidate,
    is_valid_public_ipv4,
    parse_dns_a_response,
    probe_direct_dns_fakeip,
    probe_proxy_dns_hijack,
)
from lib.protocols import parse  # noqa: E402
from lib.singbox import (  # noqa: E402
    DOMAIN_SNIFF_RULE,
    IMDS_REJECT_CIDRS,
    build_outbound,
    render,
)


def _build_dns_a_reply(query: bytes, answer_ips: list[str], *, rcode: int = 0) -> bytes:
    txid = struct.unpack("!H", query[:2])[0]
    # Locate end of question section
    offset = 12
    while offset < len(query) and query[offset] != 0:
        offset += 1 + query[offset]
    q_end = offset + 1 + 4
    question = query[12:q_end]
    flags = 0x8180 | (rcode & 0x0F)
    header = struct.pack("!HHHHHH", txid, flags, 1, len(answer_ips), 0, 0)
    answers = bytearray()
    for ip in answer_ips:
        # Pointer to offset 12 (0xC00C), TYPE=A (1), CLASS=IN (1), TTL=120, RDLENGTH=4
        answers.extend(struct.pack("!HHHIH", 0xC00C, 1, 1, 120, 4))
        answers.extend(socket.inet_aton(ip))
    return header + question + bytes(answers)


class _MockProxyDnsServer:
    """In-process mock SOCKS5 or HTTP CONNECT proxy answering TCP:53 queries."""

    def __init__(
        self,
        *,
        mode: str = "socks5",
        answer_ips: list[str] | None = None,
        rcode: int = 0,
        reject_connect: bool = False,
        delay_s: float = 0.0,
        second_delay_s: float | None = None,
        require_auth: tuple[str, str] | None = None,
    ) -> None:
        self.mode = mode
        self.answer_ips = answer_ips if answer_ips is not None else ["1.1.1.1"]
        self.rcode = rcode
        self.reject_connect = reject_connect
        self.delay_s = delay_s
        self.second_delay_s = second_delay_s
        self.require_auth = require_auth
        self.connect_targets: list[tuple[str, int]] = []
        self.query_count = 0
        self._stop = threading.Event()
        self._srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._srv.bind(("127.0.0.1", 0))
        self.port = self._srv.getsockname()[1]
        self._srv.listen(16)
        self._srv.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._stop.set()
        try:
            self._srv.close()
        except OSError:
            pass
        self._thread.join(timeout=2)

    def _recv_exact(self, conn: socket.socket, n: int) -> bytes:
        buf = bytearray()
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                raise EOFError
            buf.extend(chunk)
        return bytes(buf)

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(2.0)
            if self.mode == "socks5":
                if not self._handle_socks5(conn):
                    return
            else:
                if not self._handle_http(conn):
                    return
            # Serve one DNS-over-TCP message
            len_b = self._recv_exact(conn, 2)
            msg_len = struct.unpack("!H", len_b)[0]
            query = self._recv_exact(conn, msg_len)
            self.query_count += 1
            wait = self.second_delay_s if (self.query_count >= 2 and self.second_delay_s is not None) else self.delay_s
            if wait > 0:
                time.sleep(wait)
            reply = _build_dns_a_reply(query, self.answer_ips, rcode=self.rcode)
            conn.sendall(struct.pack("!H", len(reply)) + reply)
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def _handle_socks5(self, conn: socket.socket) -> bool:
        ver, nmethods = self._recv_exact(conn, 2)
        if ver != 0x05:
            return False
        methods = self._recv_exact(conn, nmethods)
        if self.require_auth:
            if 0x02 not in methods:
                conn.sendall(b"\x05\xff")
                return False
            conn.sendall(b"\x05\x02")
            _av, ulen = self._recv_exact(conn, 2)
            user = self._recv_exact(conn, ulen).decode("utf-8")
            plen = self._recv_exact(conn, 1)[0]
            pw = self._recv_exact(conn, plen).decode("utf-8")
            if (user, pw) != self.require_auth:
                conn.sendall(b"\x01\x01")
                return False
            conn.sendall(b"\x01\x00")
        else:
            conn.sendall(b"\x05\x00")

        _v, cmd, _rsv, atyp = self._recv_exact(conn, 4)
        if cmd != 0x01 or atyp != 0x01:
            conn.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
            return False
        dst_ip = socket.inet_ntoa(self._recv_exact(conn, 4))
        dst_port = struct.unpack("!H", self._recv_exact(conn, 2))[0]
        self.connect_targets.append((dst_ip, dst_port))
        if self.reject_connect:
            conn.sendall(b"\x05\x02\x00\x01\x00\x00\x00\x00\x00\x00")
            return False
        conn.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01" + struct.pack("!H", self.port))
        return True

    def _handle_http(self, conn: socket.socket) -> bool:
        buf = bytearray()
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                return False
            buf.extend(chunk)
        lines = bytes(buf).decode("iso-8859-1").split("\r\n")
        req_parts = lines[0].split()
        if len(req_parts) < 2 or req_parts[0].upper() != "CONNECT":
            conn.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            return False
        host, port_s = req_parts[1].rsplit(":", 1)
        self.connect_targets.append((host, int(port_s)))
        if self.require_auth:
            want = "Basic " + base64.b64encode(
                f"{self.require_auth[0]}:{self.require_auth[1]}".encode("utf-8")
            ).decode("ascii")
            hdrs = {
                line.split(":", 1)[0].strip().lower(): line.split(":", 1)[1].strip()
                for line in lines[1:]
                if ":" in line
            }
            if hdrs.get("proxy-authorization") != want:
                conn.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
                return False
        if self.reject_connect:
            conn.sendall(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            return False
        conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        return True


class _MockUdpDnsServer:
    """In-process mock UDP DNS server for FakeIP detection tests."""

    def __init__(self, answer_ips: list[str]) -> None:
        self.answer_ips = answer_ips
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._sock.bind(("127.0.0.1", 0))
        self.port = self._sock.getsockname()[1]
        self._sock.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2)

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                data, addr = self._sock.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                reply = _build_dns_a_reply(data, self.answer_ips)
                self._sock.sendto(reply, addr)
            except Exception:
                pass


class DnsOptimizationAndFakeIPTests(unittest.TestCase):
    def test_classification_fakeip_public_and_local_smart_proxy_candidates(self) -> None:
        # FakeIP range 198.18.0.0/15
        self.assertTrue(is_fakeip_v4("198.18.0.1"))
        self.assertTrue(is_fakeip_v4("198.18.0.42"))
        self.assertTrue(is_fakeip_v4("198.19.255.254"))
        self.assertFalse(is_fakeip_v4("198.17.255.255"))
        self.assertFalse(is_fakeip_v4("198.20.0.1"))
        self.assertFalse(is_fakeip_v4("1.1.1.1"))

        # Valid global public IPv4 excludes FakeIP, RFC1918, CGNAT, link-local, loopback
        self.assertTrue(is_valid_public_ipv4("1.1.1.1"))
        self.assertTrue(is_valid_public_ipv4("93.184.215.14"))
        for non_public in (
            "198.18.0.42",
            "198.19.1.1",
            "10.0.0.1",
            "172.16.0.1",
            "192.168.1.1",
            "127.0.0.1",
            "169.254.169.254",
            "100.64.0.1",
            "100.100.100.200",
            "0.0.0.0",
        ):
            self.assertFalse(is_valid_public_ipv4(non_public), non_public)

        # Local/LAN smart proxy host classification
        for ok_uri in (
            "socks5://host.docker.internal:17891",
            "socks5h://127.0.0.1:7890",
            "http://192.168.1.10:7890",
            "http://10.0.0.5:8080",
            "socks5://172.17.0.1:1080",
            "socks5://100.64.0.10:1080",
        ):
            self.assertTrue(is_local_smart_proxy_candidate(parse(ok_uri)), ok_uri)

        for non_candidate in (
            "socks5://198.51.100.20:1080",
            "http://proxy.example.com:8080",
            "https://127.0.0.1:8443",
            "socks5://169.254.169.254:1080",
            "socks5://100.100.100.200:1080",
            "vless://11111111-1111-1111-1111-111111111111@127.0.0.1:443?security=none",
            "trojan://pass@192.168.1.2:443",
        ):
            self.assertFalse(is_local_smart_proxy_candidate(parse(non_candidate)), non_candidate)

        self.assertFalse(is_local_or_lan_proxy_host("169.254.1.1"))
        self.assertFalse(is_local_or_lan_proxy_host("100.100.100.200"))

    def test_dns_wire_codec_roundtrip_and_txid_validation(self) -> None:
        txid, query = build_dns_a_query("one.one.one.one", txid=0x1234)
        self.assertEqual(txid, 0x1234)
        reply = _build_dns_a_reply(query, ["1.1.1.1", "1.0.0.1"])
        rcode, ips = parse_dns_a_response(reply, 0x1234)
        self.assertEqual(rcode, 0)
        self.assertEqual(ips, ["1.1.1.1", "1.0.0.1"])
        with self.assertRaises(ValueError):
            parse_dns_a_response(reply, 0x9999)

    def test_socks5_and_http_proxy_hijack_probes_and_fallbacks(self) -> None:
        # 1) Fast local SOCKS5 smart proxy with RFC 1929 auth succeeds in auto mode.
        srv = _MockProxyDnsServer(mode="socks5", answer_ips=["1.1.1.1"], require_auth=("alice", "s3cr3t"))
        try:
            proxy = parse(f"socks5://alice:s3cr3t@127.0.0.1:{srv.port}")
            res = probe_proxy_dns_hijack(proxy, mode="auto", auto_max_rtt_ms=100.0)
            self.assertTrue(res["ok"], res)
            self.assertFalse(res["fakeip"])
            self.assertEqual(srv.connect_targets, [("1.1.1.1", 53), ("1.1.1.1", 53)])
        finally:
            srv.close()

        # 2) Fast local HTTP CONNECT smart proxy with Basic auth succeeds in auto mode.
        srv_http = _MockProxyDnsServer(mode="http", answer_ips=["1.1.1.1"], require_auth=("bob", "pw123"))
        try:
            proxy = parse(f"http://bob:pw123@127.0.0.1:{srv_http.port}")
            res = probe_proxy_dns_hijack(proxy, mode="auto", auto_max_rtt_ms=100.0)
            self.assertTrue(res["ok"], res)
            self.assertEqual(srv_http.connect_targets, [("1.1.1.1", 53), ("1.1.1.1", 53)])
        finally:
            srv_http.close()

        # 3) Upstream port 53 returning FakeIP (198.18.0.42) is rejected in BOTH auto and hijack modes!
        srv_fake = _MockProxyDnsServer(mode="socks5", answer_ips=["198.18.0.42"])
        try:
            proxy = parse(f"socks5://127.0.0.1:{srv_fake.port}")
            for mode in ("auto", "hijack"):
                res = probe_proxy_dns_hijack(proxy, mode=mode)
                self.assertFalse(res["ok"], mode)
                self.assertTrue(res["fakeip"], mode)
                self.assertIn("FakeIP", res["reason"])
                self.assertIn("198.18.0.42", res["reason"])
        finally:
            srv_fake.close()

        # 4) High 2nd-query RTT (dumb proxy tunneling TCP:53 over WAN): auto falls back, hijack accepts.
        srv_slow = _MockProxyDnsServer(mode="socks5", answer_ips=["1.1.1.1"], delay_s=0.0, second_delay_s=0.04)
        try:
            proxy = parse(f"socks5://127.0.0.1:{srv_slow.port}")
            res_auto = probe_proxy_dns_hijack(proxy, mode="auto", auto_max_rtt_ms=15.0)
            self.assertFalse(res_auto["ok"], res_auto)
            self.assertIn("no local DNS hijack/cache detected", res_auto["reason"])

            res_hijack = probe_proxy_dns_hijack(proxy, mode="hijack")
            self.assertTrue(res_hijack["ok"], res_hijack)
        finally:
            srv_slow.close()

        # 5) Proxy blocking port 53 (SOCKS5 REP=0x02 or HTTP 403) falls back cleanly to DoH.
        for pmode in ("socks5", "http"):
            srv_blk = _MockProxyDnsServer(mode=pmode, reject_connect=True)
            try:
                proxy = parse(f"{pmode}://127.0.0.1:{srv_blk.port}")
                res = probe_proxy_dns_hijack(proxy, mode="auto")
                self.assertFalse(res["ok"])
                self.assertIn("probe failed", res["reason"])
            finally:
                srv_blk.close()

    def test_resolve_remote_dns_modes_precedence_and_outbound_timeout(self) -> None:
        srv = _MockProxyDnsServer(mode="socks5", answer_ips=["1.1.1.1"])
        try:
            local_proxy = parse(f"socks5://127.0.0.1:{srv.port}")
            # auto with empty or built-in default DNS_SERVER activates tcp://1.1.1.1:53
            for cfg_dns in ("", DEFAULT_REMOTE_DNS_SERVER):
                eff_dns, meta = cc_config.resolve_remote_dns(
                    local_proxy,
                    configured_dns=cfg_dns,
                    mode="auto",
                    probe_enabled=True,
                    auto_max_rtt_ms=100.0,
                )
                self.assertEqual(eff_dns, DEFAULT_HIJACK_DNS_SERVER)
                self.assertEqual(meta["remote_dns_mode"], "hijack")
                self.assertEqual(meta["remote_dns_fallback_reason"], "")

            # auto respects custom DNS_SERVER verbatim (zero probe)
            eff_custom, meta_custom = cc_config.resolve_remote_dns(
                local_proxy,
                configured_dns="https://dns.google/dns-query",
                mode="auto",
                probe_enabled=True,
            )
            self.assertEqual(eff_custom, "https://dns.google/dns-query")
            self.assertEqual(meta_custom["remote_dns_mode"], "custom")

            # doh forces DoH even on working local smart proxy
            eff_doh, meta_doh = cc_config.resolve_remote_dns(
                local_proxy,
                configured_dns="",
                mode="doh",
                probe_enabled=True,
            )
            self.assertEqual(eff_doh, DEFAULT_REMOTE_DNS_SERVER)
            self.assertEqual(meta_doh["remote_dns_mode"], "doh")

            # invalid mode raises ValueError
            with self.assertRaises(ValueError):
                cc_config.resolve_remote_dns(local_proxy, mode="invalid-mode")
        finally:
            srv.close()

        # Remote proxy in auto mode never probes and uses DoH + 5s connect_timeout;
        # local proxy uses tighter 2s connect_timeout when env override is unset.
        old_ct = os.environ.pop("CAC_OUTBOUND_CONNECT_TIMEOUT", None)
        try:
            remote_proxy = parse("socks5://198.51.100.20:1080")
            eff_rem, meta_rem = cc_config.resolve_remote_dns(
                remote_proxy, configured_dns="", mode="auto", probe_enabled=True
            )
            self.assertEqual(eff_rem, DEFAULT_REMOTE_DNS_SERVER)
            self.assertEqual(meta_rem["remote_dns_mode"], "doh")
            self.assertEqual(build_outbound(remote_proxy)["connect_timeout"], "5s")
            self.assertEqual(build_outbound(parse("socks5://host.docker.internal:17891"))["connect_timeout"], "2s")
            self.assertEqual(build_outbound(parse("http://192.168.1.50:7890"))["connect_timeout"], "2s")

            os.environ["CAC_OUTBOUND_CONNECT_TIMEOUT"] = "7s"
            self.assertEqual(build_outbound(parse("socks5://host.docker.internal:17891"))["connect_timeout"], "7s")
        finally:
            if old_ct is not None:
                os.environ["CAC_OUTBOUND_CONNECT_TIMEOUT"] = old_ct
            else:
                os.environ.pop("CAC_OUTBOUND_CONNECT_TIMEOUT", None)

    def test_orbstack_resolved_host_docker_internal_keeps_2s_connect_timeout(self) -> None:
        from unittest import mock
        import io
        from lib import mihomo as cc_mihomo
        from lib.singbox import patch_gateway_config

        old_ct = os.environ.pop("CAC_OUTBOUND_CONNECT_TIMEOUT", None)
        try:
            # 1) build_outbound() and render() honor raw_server/raw_proxy_server even when
            #    host.docker.internal resolves to OrbStack's 0.250.250.254 (outside RFC1918).
            orb_proxy = parse("socks5h://host.docker.internal:17891")
            orb_proxy.server = "0.250.250.254"
            self.assertEqual(
                build_outbound(orb_proxy, raw_server="host.docker.internal")["connect_timeout"],
                "2s",
            )
            rendered = render(
                orb_proxy,
                dns_server=DEFAULT_HIJACK_DNS_SERVER,
                direct_dns_server="127.0.0.11",
                direct_domain_keywords=[],
                tun_address="198.18.0.1/30",
                tun_mtu=9000,
                raw_proxy_server="host.docker.internal",
            )
            proxy_out = next(o for o in rendered["outbounds"] if o.get("tag") == "proxy")
            self.assertEqual(proxy_out["server"], "0.250.250.254")
            self.assertEqual(proxy_out["connect_timeout"], "2s")

            # 2) Detoured chain hops never inherit local 2s timeout even if server looks local.
            self.assertEqual(
                build_outbound(parse("socks5://127.0.0.1:1080"), detour="upstream")["connect_timeout"],
                "5s",
            )

            # 3) config.main() forwards raw_server through render_json() when resolve_local_proxy_host
            #    rewrites host.docker.internal -> 0.250.250.254.
            buf = io.StringIO()
            fake_env = {
                "PROXY_URI": "socks5h://host.docker.internal:17891",
                "CAC_PROXY_DNS_MODE": "auto",
                "CAC_PROXY_DNS_PROBE": "0",
            }
            with (
                mock.patch.dict(os.environ, fake_env, clear=True),
                mock.patch.object(cc_config, "resolve_local_proxy_host", return_value="0.250.250.254"),
                mock.patch("sys.stdout", buf),
            ):
                cc_config.main()
            cfg = json.loads(buf.getvalue())
            cli_out = next(o for o in cfg["outbounds"] if o.get("tag") == "proxy")
            self.assertEqual(cli_out["server"], "0.250.250.254")
            self.assertEqual(cli_out["connect_timeout"], "2s")

            # 4) Mihomo-chain path sets 2s for a local entry hop at host render time and keeps 2s
            #    after container-side patch_gateway_config resolves host.docker.internal -> 0.250.250.254.
            mihomo_out = cc_mihomo.proxy_to_outbound({
                "name": "local-smart",
                "type": "socks5",
                "server": "host.docker.internal",
                "port": 17891,
            })
            self.assertEqual(mihomo_out["connect_timeout"], "2s")
            with tempfile.TemporaryDirectory() as td:
                cfg_path = Path(td) / "mihomo.json"
                cfg_path.write_text(json.dumps({
                    "dns": {"servers": [{"tag": "remote-dns", "type": "https", "server": "1.1.1.1", "detour": "local-smart"}]},
                    "inbounds": [{"type": "tun", "tag": "tun-in", "interface_name": "tun0", "address": ["198.18.0.1/30"], "mtu": 9000}],
                    "outbounds": [mihomo_out, {"type": "direct", "tag": "internal-direct"}],
                    "route": {"rules": [], "final": "local-smart"},
                }), encoding="utf-8")
                with mock.patch("lib.singbox._resolve_etc_hosts_server", return_value="0.250.250.254"):
                    patch_gateway_config(
                        str(cfg_path),
                        gateway_ip="192.168.188.2",
                        lan_subnet="192.168.188.0/24",
                    )
                patched = json.loads(cfg_path.read_text(encoding="utf-8"))
                patched_out = next(o for o in patched["outbounds"] if o.get("tag") == "local-smart")
                self.assertEqual(patched_out["server"], "0.250.250.254")
                self.assertEqual(patched_out["connect_timeout"], "2s")
        finally:
            if old_ct is not None:
                os.environ["CAC_OUTBOUND_CONNECT_TIMEOUT"] = old_ct
            else:
                os.environ.pop("CAC_OUTBOUND_CONNECT_TIMEOUT", None)

    def test_direct_dns_fakeip_detection_udp_and_domain_bootstrap(self) -> None:
        fake_udp = _MockUdpDnsServer(["198.18.0.77"])
        clean_udp = _MockUdpDnsServer(["93.184.215.14"])
        try:
            res_fake = probe_direct_dns_fakeip(f"udp://127.0.0.1:{fake_udp.port}", timeout=0.5)
            self.assertTrue(res_fake["checked"])
            self.assertTrue(res_fake["fakeip"])
            self.assertFalse(res_fake["bootstrap_fakeip"])
            self.assertIn("198.18.0.77", res_fake["reason"])

            res_clean = probe_direct_dns_fakeip(f"udp://127.0.0.1:{clean_udp.port}", timeout=0.5)
            self.assertTrue(res_clean["checked"])
            self.assertFalse(res_clean["fakeip"])

            # IP-literal encrypted DoH skips probing and is always FakeIP-safe.
            res_doh_ip = probe_direct_dns_fakeip("https://223.5.5.5/dns-query", bootstrap_dns_server=f"udp://127.0.0.1:{fake_udp.port}")
            self.assertFalse(res_doh_ip["checked"])
            self.assertFalse(res_doh_ip["fakeip"])

            # Domain-based DoH detects when bootstrap DNS returns FakeIP!
            res_doh_dom = probe_direct_dns_fakeip(
                "https://dns.alidns.com/dns-query",
                bootstrap_dns_server=f"udp://127.0.0.1:{fake_udp.port}",
                timeout=0.5,
            )
            self.assertTrue(res_doh_dom["checked"])
            self.assertTrue(res_doh_dom["fakeip"])
            self.assertTrue(res_doh_dom["bootstrap_fakeip"])
            self.assertIn("IP-literal DoH", res_doh_dom["reason"])
        finally:
            fake_udp.close()
            clean_udp.close()

    def test_config_cli_e2e_hijack_fakeip_warning_and_security_invariants(self) -> None:
        proxy_srv = _MockProxyDnsServer(mode="socks5", answer_ips=["1.1.1.1"], require_auth=("u1", "SUPER_SECRET_PW"))
        fake_direct_dns = _MockUdpDnsServer(["198.18.0.99"])
        try:
            with tempfile.TemporaryDirectory() as td:
                meta_path = Path(td) / "dns-meta.json"
                env = os.environ.copy()
                env.update({
                    "PYTHONPATH": str(ROOT / "docker"),
                    "PROXY_URI": f"socks5://u1:SUPER_SECRET_PW@127.0.0.1:{proxy_srv.port}",
                    "DNS_SERVER": DEFAULT_REMOTE_DNS_SERVER,
                    "CAC_PROXY_DNS_MODE": "auto",
                    "CAC_PROXY_DNS_PROBE": "1",
                    "CAC_PROXY_DNS_AUTO_MAX_RTT_MS": "100",
                    "CAC_DNS_META_OUT": str(meta_path),
                    "CAC_DIRECT_DOMAIN_KEYWORDS": "corp.example",
                    "CAC_DIRECT_DNS_SERVER": f"udp://127.0.0.1:{fake_direct_dns.port}",
                    "CAC_GATEWAY_IP": "192.168.188.2",
                    "CAC_LAN_SUBNET": "192.168.188.0/24",
                })
                proc = subprocess.run(
                    [sys.executable, "-m", "lib"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                cfg = json.loads(proc.stdout)
                meta = json.loads(meta_path.read_text(encoding="utf-8"))

                # Credentials never leak into stderr or metadata JSON.
                self.assertNotIn("SUPER_SECRET_PW", proc.stderr)
                self.assertNotIn("SUPER_SECRET_PW", meta_path.read_text(encoding="utf-8"))

                # Remote DNS switched to tcp://1.1.1.1:53 WITH strict detour="proxy" and dns.final="remote-dns".
                remote = next(s for s in cfg["dns"]["servers"] if s["tag"] == "remote-dns")
                self.assertEqual(remote["type"], "tcp")
                self.assertEqual(remote["server"], "1.1.1.1")
                self.assertEqual(remote["server_port"], 53)
                self.assertEqual(remote["detour"], "proxy")
                self.assertEqual(cfg["dns"]["final"], "remote-dns")

                # Security red lines: IMDS & ip_is_private: reject stay ahead of domain sniff / direct keywords.
                rules = cfg["route"]["rules"]
                imds_idx = rules.index({"ip_cidr": list(IMDS_REJECT_CIDRS), "action": "reject"})
                priv_idx = rules.index({"ip_is_private": True, "action": "reject"})
                sniff_idx = rules.index(DOMAIN_SNIFF_RULE)
                kw_idx = rules.index({"domain_keyword": ["corp.example"], "outbound": "direct"})
                self.assertLess(imds_idx, priv_idx)
                self.assertLess(priv_idx, sniff_idx)
                self.assertLess(sniff_idx, kw_idx)

                # Metadata & stderr captured both hijack selection and direct-dns FakeIP warning.
                self.assertEqual(meta["remote_dns_mode"], "hijack")
                self.assertEqual(meta["remote_dns_server"], "tcp://1.1.1.1:53")
                self.assertTrue(meta["direct_dns_fakeip"])
                self.assertIn("198.18.0.99", meta["direct_dns_fakeip_detail"])
                self.assertIn("cac docker direct dns https://223.5.5.5/dns-query", proc.stderr)

                # Switching direct-dns to IP-literal DoH clears FakeIP while keeping dns.final=remote-dns.
                env_clean = dict(env, CAC_DIRECT_DNS_SERVER="https://223.5.5.5/dns-query")
                proc2 = subprocess.run(
                    [sys.executable, "-m", "lib"],
                    env=env_clean,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                cfg2 = json.loads(proc2.stdout)
                meta2 = json.loads(meta_path.read_text(encoding="utf-8"))
                self.assertFalse(meta2["direct_dns_fakeip"])
                self.assertEqual(cfg2["dns"]["final"], "remote-dns")
                direct_srv = next(s for s in cfg2["dns"]["servers"] if s["tag"] == "direct-dns")
                self.assertEqual((direct_srv["type"], direct_srv["server"], direct_srv["path"]), ("https", "223.5.5.5", "/dns-query"))
                self.assertEqual(cfg2["dns"]["rules"], [{"domain_keyword": ["corp.example"], "server": "direct-dns"}])
        finally:
            proxy_srv.close()
            fake_direct_dns.close()

    def test_empty_direct_keywords_never_enables_domain_sniff_or_override(self) -> None:
        cfg = render(
            parse("socks5://host.docker.internal:17891"),
            dns_server="tcp://1.1.1.1:53",
            direct_dns_server="127.0.0.11",
            direct_domain_keywords=[],
            tun_address="198.18.0.1/30",
            tun_mtu=9000,
        )
        rules = cfg["route"]["rules"]
        self.assertNotIn(DOMAIN_SNIFF_RULE, rules)
        self.assertFalse(any("override_destination" in r for r in rules))
        remote = next(s for s in cfg["dns"]["servers"] if s["tag"] == "remote-dns")
        self.assertEqual(remote["detour"], "proxy")


if __name__ == "__main__":
    unittest.main()
