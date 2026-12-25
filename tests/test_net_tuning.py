from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def _extract_shell_func(path: Path, name: str) -> str:
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    start_idx = None
    header = f"{name}() {{"
    for i, line in enumerate(lines):
        if line.rstrip("\r\n") == header:
            start_idx = i
            break
    if start_idx is None:
        raise AssertionError(f"function {name} not found in {path}")
    in_heredoc: str | None = None
    out: list[str] = []
    for line in lines[start_idx:]:
        out.append(line)
        stripped = line.rstrip("\r\n")
        if in_heredoc is not None:
            if stripped == in_heredoc:
                in_heredoc = None
            continue
        m = re.search(r"<<-?\s*['\"]?([A-Za-z0-9_]+)['\"]?", stripped)
        if m:
            in_heredoc = m.group(1)
            continue
        if stripped == "}":
            return "".join(out)
    raise AssertionError(f"closing brace for {name} not found in {path}")


class NetTuningAndQoSTests(unittest.TestCase):
    def test_compose_defaults_include_gomemlimit_and_qos_without_privilege_regression(self) -> None:
        compose = (ROOT / "docker/docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("GOMEMLIMIT: ${CAC_NET_GOMEMLIMIT:-300MiB}", compose)
        self.assertIn("CAC_NET_TUNING: ${CAC_NET_TUNING:-1}", compose)
        self.assertIn("CAC_NET_QOS: ${CAC_NET_QOS:-auto}", compose)
        self.assertIn("CAC_DIND_EGRESS_RATE: ${CAC_DIND_EGRESS_RATE:-}", compose)
        self.assertIn("CAC_DIND_EGRESS_BURST: ${CAC_DIND_EGRESS_BURST:-1mbit}", compose)
        self.assertNotIn("privileged: true", compose)

        tuning = (ROOT / "docker/docker-compose.net-tuning.yml").read_text(encoding="utf-8")
        for key in (
            "net.ipv4.tcp_fastopen",
            "net.ipv4.tcp_mtu_probing",
            "net.ipv4.tcp_keepalive_time",
            "net.ipv4.tcp_keepalive_intvl",
            "net.ipv4.tcp_keepalive_probes",
            "net.ipv4.tcp_slow_start_after_idle",
            "net.ipv4.tcp_tw_reuse",
        ):
            self.assertIn(key, tuning)
        self.assertNotIn("tcp_congestion_control", tuning)

        bbr = (ROOT / "docker/docker-compose.net-tuning-bbr.yml").read_text(encoding="utf-8")
        self.assertIn('net.ipv4.tcp_congestion_control: "bbr"', bbr)

    def test_compose_files_loader_selects_net_tuning_and_bbr_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            docker_dir = tmp_path / "docker"
            docker_dir.mkdir()
            for name in (
                "docker-compose.yml",
                "docker-compose.net-tuning.yml",
                "docker-compose.net-tuning-bbr.yml",
            ):
                (docker_dir / name).write_text("services: {}\n", encoding="utf-8")

            cc_no_bbr = tmp_path / "cc_no_bbr"
            cc_no_bbr.write_text("reno cubic\n", encoding="utf-8")
            cc_with_bbr = tmp_path / "cc_with_bbr"
            cc_with_bbr.write_text("reno cubic bbr\n", encoding="utf-8")

            script = f"""
set -euo pipefail
source '{ROOT}/src/utils.sh'
source '{ROOT}/src/cmd_docker_common.sh'
source '{ROOT}/src/cmd_docker_env.sh'
source '{ROOT}/src/cmd_docker_runtime.sh'
_docker_dir() {{ printf '%s\\n' '{docker_dir}'; }}
mkdir -p '{tmp_path}/fake-proc-ipv6'
export CAC_HOST_IPV6_PROC_DIR='{tmp_path}/fake-proc-ipv6'
_dk_should_build_local() {{ return 1; }}
_dk_mounts_compose_file() {{ printf '%s\\n' '{tmp_path}/missing-mounts.yml'; }}
_dk_compose_base=(-f '{docker_dir}/docker-compose.yml')
_dk_env_file='{tmp_path}/missing.env'

emit() {{
  local label="$1"
  _dk_compose_files
  printf '%s=%s\\n' "$label" "${{_dk_compose_files_result[*]}}"
}}

CAC_NET_TUNING=0 CAC_NET_TUNING_BBR=auto CAC_HOST_TCP_CC_FILE='{cc_with_bbr}' emit OFF
CAC_NET_TUNING=1 CAC_NET_TUNING_BBR=auto CAC_HOST_TCP_CC_FILE='{cc_no_bbr}' emit AUTO_NO_BBR
CAC_NET_TUNING=1 CAC_NET_TUNING_BBR=auto CAC_HOST_TCP_CC_FILE='{cc_with_bbr}' emit AUTO_WITH_BBR
CAC_NET_TUNING=1 CAC_NET_TUNING_BBR=1 CAC_HOST_TCP_CC_FILE='{cc_no_bbr}' emit FORCE_BBR
CAC_NET_TUNING=1 CAC_NET_TUNING_BBR=0 CAC_HOST_TCP_CC_FILE='{cc_with_bbr}' emit BBR_OFF
"""
            res = subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True)
            lines = dict(line.split("=", 1) for line in res.stdout.strip().splitlines())

            self.assertNotIn("docker-compose.net-tuning", lines["OFF"])
            self.assertIn("docker-compose.net-tuning.yml", lines["AUTO_NO_BBR"])
            self.assertNotIn("docker-compose.net-tuning-bbr.yml", lines["AUTO_NO_BBR"])
            self.assertIn("docker-compose.net-tuning.yml", lines["AUTO_WITH_BBR"])
            self.assertIn("docker-compose.net-tuning-bbr.yml", lines["AUTO_WITH_BBR"])
            self.assertIn("docker-compose.net-tuning-bbr.yml", lines["FORCE_BBR"])
            self.assertIn("docker-compose.net-tuning.yml", lines["BBR_OFF"])
            self.assertNotIn("docker-compose.net-tuning-bbr.yml", lines["BBR_OFF"])

    def test_apply_net_tuning_reports_applied_and_readonly_truthfully(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_helper = _extract_shell_func(ep, "apply_or_verify_sysctl")
        fn_tuning = _extract_shell_func(ep, "apply_net_tuning")

        with tempfile.TemporaryDirectory() as tmp:
            proc_root = Path(tmp) / "proc_sys"
            ipv4 = proc_root / "net/ipv4"
            ipv4.mkdir(parents=True)

            # Simulate read-only /proc/sys where tcp_fastopen was pre-applied via Compose sysctls,
            # tcp_mtu_probing still differs, and kernel only exposes "reno cubic".
            files = {
                "tcp_fastopen": "3\n",
                "tcp_mtu_probing": "0\n",
                "tcp_keepalive_time": "600\n",
                "tcp_keepalive_intvl": "30\n",
                "tcp_keepalive_probes": "5\n",
                "tcp_available_congestion_control": "reno cubic\n",
                "tcp_congestion_control": "cubic\n",
            }
            for name, content in files.items():
                p = ipv4 / name
                p.write_text(content, encoding="utf-8")
                p.chmod(stat.S_IRUSR | stat.S_IRGRP | stat.S_IROTH)

            script = f"""
set -euo pipefail
CAC_PROC_SYS_ROOT='{proc_root}'
CAC_NET_TUNING=1
CAC_NET_TUNING_BBR=auto
CAC_TCP_FASTOPEN=3
CAC_TCP_MTU_PROBING=1
CAC_TCP_KEEPALIVE_TIME=600
CAC_TCP_KEEPALIVE_INTVL=30
CAC_TCP_KEEPALIVE_PROBES=5
{fn_helper}
{fn_tuning}
apply_net_tuning
"""
            res = subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True)
            self.assertIn("Gateway TCP tuning active:", res.stdout)
            self.assertIn("net.ipv4.tcp_fastopen=3", res.stdout)
            self.assertIn("Gateway TCP BBR skipped (mode=auto): kernel exposes 'reno cubic'", res.stdout)
            self.assertIn("Warning: gateway TCP tuning skipped on read-only /proc/sys:", res.stderr)
            self.assertIn("net.ipv4.tcp_mtu_probing=1(actual=0)", res.stderr)

            # Restore write perms before temp dir cleanup.
            for name in files:
                (ipv4 / name).chmod(stat.S_IRUSR | stat.S_IWUSR)

    def test_apply_net_qos_handles_wan_dind_shaping_validation_and_fallback(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_iface = _extract_shell_func(ep, "iface_for_ip")
        fn_qos = _extract_shell_func(ep, "apply_net_qos")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mock_bin = tmp_path / "bin"
            mock_bin.mkdir()
            tc_log = tmp_path / "tc.log"

            # Mock `ip` to map 192.168.189.2 -> eth2
            ip_bin = mock_bin / "ip"
            ip_bin.write_text(
                "#!/usr/bin/env bash\n"
                "echo '2: eth0    inet 172.20.0.2/16 brd 172.20.255.255 scope global eth0'\n"
                "echo '3: eth1    inet 192.168.188.2/24 brd 192.168.188.255 scope global eth1'\n"
                "echo '4: eth2    inet 192.168.189.2/24 brd 192.168.189.255 scope global eth2'\n",
                encoding="utf-8",
            )
            ip_bin.chmod(0o755)

            # Mock `tc` that logs invocations and supports optional failure modes via MOCK_TC_FAIL
            tc_bin = mock_bin / "tc"
            tc_bin.write_text(
                f"#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$*\" >> '{tc_log}'\n"
                f"if [[ \"${{MOCK_TC_FAIL:-}}\" == \"all\" ]]; then exit 2; fi\n"
                f"if [[ \"${{MOCK_TC_FAIL:-}}\" == \"tbf\" && \"$*\" == *\" tbf \"* ]]; then exit 2; fi\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            tc_bin.chmod(0o755)

            env = os.environ.copy()
            env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"

            def run_case(extra_env: dict[str, str]) -> tuple[subprocess.CompletedProcess[str], list[str]]:
                tc_log.unlink(missing_ok=True)
                case_env = env.copy()
                case_env.update(extra_env)
                script = f"""
set -euo pipefail
_WAN_ROUTE_SPECS=('eth0|172.20.0.2|100')
CAC_ENABLE_DIND="${{CAC_ENABLE_DIND:-1}}"
CAC_DIND_GATEWAY_IP="${{CAC_DIND_GATEWAY_IP:-192.168.189.2}}"
{fn_iface}
{fn_qos}
apply_net_qos
"""
                res = subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True, env=case_env)
                calls = tc_log.read_text(encoding="utf-8").splitlines() if tc_log.exists() else []
                return res, calls

            # 1) Disabled: zero tc calls.
            res, calls = run_case({"CAC_NET_QOS": "0", "CAC_DIND_EGRESS_RATE": "50mbit"})
            self.assertEqual(calls, [])

            # 2) Auto without DinD rate cap: fq_codel on WAN + DinD iface.
            res, calls = run_case({"CAC_NET_QOS": "auto", "CAC_DIND_EGRESS_RATE": ""})
            self.assertEqual(
                calls,
                [
                    "qdisc replace dev eth0 root fq_codel",
                    "qdisc replace dev eth2 root fq_codel",
                ],
            )
            self.assertIn("Gateway QoS active: eth0:fq_codel eth2:fq_codel", res.stdout)

            # 3) Explicit DinD egress rate: tbf (1mbit default burst) + child fq_codel with derived packet limit on eth2.
            res, calls = run_case({"CAC_NET_QOS": "auto", "CAC_DIND_EGRESS_RATE": "50Mbit"})
            self.assertEqual(
                calls,
                [
                    "qdisc replace dev eth0 root fq_codel",
                    "qdisc replace dev eth2 root handle 1: tbf rate 50mbit burst 1mbit latency 50ms",
                    "qdisc replace dev eth2 parent 1:1 handle 10: fq_codel limit 209",
                ],
            )
            self.assertIn("eth2:tbf(50mbit)+fq_codel(limit=209)", res.stdout)

            # 4) Invalid DinD rate is rejected safely and falls back to fq_codel only.
            res, calls = run_case({"CAC_NET_QOS": "auto", "CAC_DIND_EGRESS_RATE": "50mbit;id"})
            self.assertIn("ignoring invalid CAC_DIND_EGRESS_RATE", res.stderr)
            self.assertEqual(
                calls,
                [
                    "qdisc replace dev eth0 root fq_codel",
                    "qdisc replace dev eth2 root fq_codel",
                ],
            )

            # 5) Kernel missing tbf falls back cleanly to fq_codel on DinD iface.
            res, calls = run_case({"CAC_NET_QOS": "auto", "CAC_DIND_EGRESS_RATE": "50mbit", "MOCK_TC_FAIL": "tbf"})
            self.assertIn("tbf qdisc unavailable", res.stderr)
            self.assertIn("eth2:fq_codel", res.stdout)

            # 6) Kernel missing all qdisc modules skips gracefully without failing startup.
            res, calls = run_case({"CAC_NET_QOS": "auto", "CAC_DIND_EGRESS_RATE": "", "MOCK_TC_FAIL": "all"})
            self.assertIn("Gateway QoS skipped on eth0 eth2", res.stdout)

            # 7) When BBR is active on the gateway, WAN prefers `fq` pacing qdisc.
            bbr_proc = tmp_path / "bbr_proc"
            (bbr_proc / "net/ipv4").mkdir(parents=True)
            (bbr_proc / "net/ipv4/tcp_congestion_control").write_text("bbr\n", encoding="utf-8")
            res, calls = run_case({
                "CAC_NET_QOS": "auto",
                "CAC_DIND_EGRESS_RATE": "",
                "CAC_PROC_SYS_ROOT": str(bbr_proc),
            })
            self.assertEqual(
                calls,
                [
                    "qdisc replace dev eth0 root fq",
                    "qdisc replace dev eth2 root fq_codel",
                ],
            )
            self.assertIn("Gateway QoS active: eth0:fq eth2:fq_codel", res.stdout)

            # 8) When CAC_GATEWAY_IP is set, fq_codel is also applied to the workstation LAN iface (eth1).
            res, calls = run_case({
                "CAC_NET_QOS": "auto",
                "CAC_DIND_EGRESS_RATE": "",
                "CAC_GATEWAY_IP": "192.168.188.2",
            })
            self.assertEqual(
                calls,
                [
                    "qdisc replace dev eth0 root fq_codel",
                    "qdisc replace dev eth1 root fq_codel",
                    "qdisc replace dev eth2 root fq_codel",
                ],
            )
            self.assertIn("Gateway QoS active: eth0:fq_codel eth1:fq_codel eth2:fq_codel", res.stdout)

    def test_install_ssh_bypass_routes_scopes_port_22_to_gateway_wan_ips_only(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_ssh = _extract_shell_func(ep, "install_ssh_bypass_routes")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mock_bin = tmp_path / "bin"
            mock_bin.mkdir()
            nft_log = tmp_path / "nft.log"
            nft_stdin = tmp_path / "nft.stdin"
            ip_log = tmp_path / "ip.log"

            nft_bin = mock_bin / "nft"
            nft_bin.write_text(
                f"#!/usr/bin/env bash\n"
                f"if [[ \"$1\" == \"list\" && \"$2\" == \"table\" && \"$3\" == \"inet\" && \"$4\" == \"sing-box\" ]]; then\n"
                f"  printf 'table inet sing-box {{\\n  chain prerouting {{\\n  }}\\n  chain output {{\\n  }}\\n}}\\n'\n"
                f"  exit 0\n"
                f"fi\n"
                f"if [[ \"$1\" == \"-f\" && \"$2\" == \"-\" ]]; then\n"
                f"  cat >> '{nft_stdin}'\n"
                f"  exit 0\n"
                f"fi\n"
                f"printf '%s\\n' \"$*\" >> '{nft_log}'\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            nft_bin.chmod(0o755)

            ip_bin = mock_bin / "ip"
            ip_bin.write_text(
                f"#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$*\" >> '{ip_log}'\n"
                f"if [[ \"${{MOCK_IP_FAIL_SPORT:-0}}\" == \"1\" && \"$*\" == *\" sport \"* ]]; then exit 2; fi\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            ip_bin.chmod(0o755)

            env = os.environ.copy()
            env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"

            script = f"""
set -euo pipefail
CAC_ENABLE_SSH=1
CAC_SSH_CONTAINER_PORT=22
CAC_LAN_SUBNET=192.168.188.0/24
CAC_ENABLE_DIND=1
CAC_DIND_LAN_SUBNET=192.168.189.0/24
_WAN_ROUTE_SPECS=('eth1|172.20.0.2|100' 'eth2|10.10.0.2|101')
{fn_ssh}
install_ssh_bypass_routes
"""
            # 1) Normal path (ip rule sport supported)
            subprocess.run(["bash", "-c", script], check=True, env=env)
            nft_calls = nft_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("insert rule inet sing-box prerouting ip daddr 172.20.0.2 tcp dport 22 accept", nft_calls)
            self.assertIn("insert rule inet sing-box prerouting ip daddr 10.10.0.2 tcp dport 22 accept", nft_calls)
            self.assertIn("insert rule inet sing-box output ip saddr 172.20.0.2 tcp sport 22 accept", nft_calls)
            self.assertIn("insert rule inet sing-box output ip saddr 10.10.0.2 tcp sport 22 accept", nft_calls)
            # Must NEVER insert unscoped tcp dport/sport rules that swallow outbound port 22 from cac/dind.
            self.assertNotIn("insert rule inet sing-box prerouting tcp dport 22 accept", nft_calls)
            self.assertNotIn("insert rule inet sing-box output tcp sport 22 accept", nft_calls)

            # 2) Fallback path (ip rule sport unsupported -> inet cac_ssh_bypass nft table)
            nft_log.unlink(missing_ok=True)
            nft_stdin.unlink(missing_ok=True)
            env_fallback = env.copy()
            env_fallback["MOCK_IP_FAIL_SPORT"] = "1"
            subprocess.run(["bash", "-c", script], check=True, env=env_fallback)
            fallback_nft = nft_stdin.read_text(encoding="utf-8")
            self.assertIn("ip saddr 172.20.0.2 tcp sport 22 meta mark set 0x1022", fallback_nft)
            self.assertIn("ip saddr 10.10.0.2 tcp sport 22 meta mark set 0x1022", fallback_nft)
            self.assertNotIn("\n    tcp sport 22 meta mark set 0x1022", fallback_nft)

    def test_compute_tun_dns_handles_upper_30_and_31_peer_addresses(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_dns = _extract_shell_func(ep, "compute_tun_dns")
        for cidr, want in (
            ("172.19.0.1/30", "172.19.0.2"),
            ("172.19.0.2/30", "172.19.0.1"),
            ("172.19.0.0/31", "172.19.0.1"),
            ("172.19.0.1/31", "172.19.0.0"),
        ):
            res = subprocess.run(
                ["bash", "-c", f"set -euo pipefail\nTUN_ADDRESS='{cidr}'\n{fn_dns}\ncompute_tun_dns\n"],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.stdout.strip(), want, f"TUN_ADDRESS={cidr}")

    def test_net_healthcheck_uses_unified_status_json_contract(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mock_bin = tmp_path / "bin"
            mock_bin.mkdir()
            nft_log = tmp_path / "nft.calls"
            (mock_bin / "nft").write_text(
                "#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$*\" >> {str(nft_log)!r}\n"
                "if [[ \"$1 $2\" == \"list ruleset\" ]]; then\n"
                "  cat <<'NFT'\n"
                "table inet cac_killswitch {\n"
                "  chain forward { type filter hook forward priority filter; policy drop; }\n"
                "  chain input { type filter hook input priority filter; policy accept; }\n"
                "}\n"
                "table ip6 cac_block_v6 {\n"
                "  chain output { type filter hook output priority filter; policy drop; }\n"
                "}\n"
                "NFT\n"
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            (mock_bin / "nft").chmod(0o755)
            (mock_bin / "ip").write_text(
                "#!/usr/bin/env bash\n"
                "[[ \"$*\" == *\"tun0\"* ]] && exit 0\n"
                "exit 1\n",
                encoding="utf-8",
            )
            (mock_bin / "ip").chmod(0o755)

            ready_file = tmp_path / "ready"
            status_file = tmp_path / "status.json"
            ready_file.write_text("99999\n", encoding="utf-8")

            env = os.environ.copy()
            env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"
            env["CAC_NET_READY_FILE"] = str(ready_file)
            env["CAC_NET_STATUS_FILE"] = str(status_file)
            env["CAC_NET_TEST_INSTANCE_ID"] = "99999"

            # 1) Non-tun0 backend (e.g. cac-ebpf with tun_dev="") passes healthcheck without tun0/sing-box.
            status_file.write_text(
                f'{{"schema_version":1,"instance_id":"99999","ready":true,"configured_mode":"cac-ebpf",'
                f'"effective_mode":"cac-ebpf","backend":"cac-ebpf","backend_pid":{os.getpid()},'
                f'"tun_dev":"","ssh_enabled":false,"ssh_pid":0,"ipv6_blocked":true}}\n',
                encoding="utf-8",
            )
            res_ebpf = subprocess.run(["bash", str(ep), "--healthcheck"], env=env, capture_output=True, text=True)
            self.assertEqual(res_ebpf.returncode, 0, res_ebpf.stderr)
            # Single deduplicated nft invocation per healthcheck (was 3 separate nft forks).
            self.assertEqual(nft_log.read_text(encoding="utf-8").splitlines(), ["list ruleset"])

            # 1b) Missing forward chain, input chain, or ip6 block table must fail closed.
            for bad_label, ruleset_body in (
                ("missing_forward", "table inet cac_killswitch {\n  chain input { }\n}\ntable ip6 cac_block_v6 {\n}\n"),
                ("missing_input", "table inet cac_killswitch {\n  chain forward { }\n}\ntable ip6 cac_block_v6 {\n}\n"),
                ("missing_ipv6", "table inet cac_killswitch {\n  chain forward { }\n  chain input { }\n}\n"),
            ):
                bad_bin = tmp_path / f"bin-{bad_label}"
                bad_bin.mkdir()
                (bad_bin / "nft").write_text(
                    "#!/usr/bin/env bash\n"
                    f"printf '%s' {ruleset_body!r}\n",
                    encoding="utf-8",
                )
                (bad_bin / "nft").chmod(0o755)
                bad_env = env.copy()
                bad_env["PATH"] = f"{bad_bin}:{env['PATH']}"
                res_missing = subprocess.run(["bash", str(ep), "--healthcheck"], env=bad_env, capture_output=True, text=True)
                self.assertNotEqual(res_missing.returncode, 0, f"expected healthcheck failure for {bad_label}")

            # 2) Stale instance_id fails healthcheck.
            env_stale = env.copy()
            env_stale["CAC_NET_TEST_INSTANCE_ID"] = "11111"
            res_stale = subprocess.run(["bash", str(ep), "--healthcheck"], env=env_stale, capture_output=True, text=True)
            self.assertNotEqual(res_stale.returncode, 0)

            # 3) ssh-only mode (backend="none") passes without backend_pid, tun0, OR python3.
            status_file.write_text(
                '{"schema_version":1,"instance_id":"99999","ready":true,"configured_mode":"ssh-only",'
                '"effective_mode":"ssh-only","backend":"none","backend_pid":0,"tun_dev":"",'
                '"ssh_enabled":false,"ssh_pid":0,"ipv6_blocked":false}\n',
                encoding="utf-8",
            )
            # Poison python3 in PATH to prove healthcheck executes with 0 Python spawns.
            (mock_bin / "python3").write_text("#!/usr/bin/env bash\necho 'python3 must not be called' >&2; exit 99\n", encoding="utf-8")
            (mock_bin / "python3").chmod(0o755)
            res_ssh_only = subprocess.run(["bash", str(ep), "--healthcheck"], env=env, capture_output=True, text=True)
            self.assertEqual(res_ssh_only.returncode, 0, res_ssh_only.stderr)

            # 4) Malformed JSON or missing required fields must fail closed (still with 0 Python spawns).
            for label, bad_payload in (
                ("truncated_garbage", '{"instance_id":"99999","ready":trueBROKEN\n'),
                ("missing_fields", '{"instance_id":"99999","ready":true}\n'),
                ("invalid_backend", '{"instance_id":"99999","ready":true,"backend":"bogus","backend_pid":0,"tun_dev":"","ssh_enabled":false,"ssh_pid":0,"ipv6_blocked":false}\n'),
            ):
                status_file.write_text(bad_payload, encoding="utf-8")
                res_bad = subprocess.run(["bash", str(ep), "--healthcheck"], env=env, capture_output=True, text=True)
                self.assertNotEqual(res_bad.returncode, 0, f"expected malformed/incomplete status ({label}) to fail healthcheck")

    def test_iface_for_ip_rejects_default_wan_local_and_tun0(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_src = _extract_shell_func(ep, "iface_for_ip")

        cases = [
            ("onlink_lan", "192.168.188.2 dev eth1 src 192.168.188.254 uid 0\n", "eth1"),
            ("default_wan_via", "192.168.188.2 via 172.18.0.1 dev eth0 src 172.18.0.2 uid 0\n", ""),
            ("local_loopback", "local 192.168.188.254 dev lo table local src 192.168.188.254\n", ""),
            ("tun0_route", "192.168.188.2 dev tun0 src 172.19.0.1 uid 0\n", ""),
        ]
        for name, mock_out, expected in cases:
            with self.subTest(case=name):
                script = (
                    "set -euo pipefail\n"
                    f"ip() {{ if [[ \"$*\" == *\"route get\"* ]]; then printf '%s' {mock_out!r}; fi; }}\n"
                    f"{fn_src}\n"
                    "iface_for_ip 192.168.188.254 192.168.188.2\n"
                )
                res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=True)
                self.assertEqual(res.stdout.strip(), expected)

    def test_auto_redirect_false_skips_singbox_table_spin(self) -> None:
        text = (ROOT / "docker/net-entrypoint.sh").read_text(encoding="utf-8")
        # Item 24: The 160-iteration nft wait loop must be gated behind _sb_auto_redirect == "1".
        self.assertIn('if [[ "$_sb_auto_redirect" == "1" ]]; then', text)
        gate_idx = text.index('if [[ "$_sb_auto_redirect" == "1" ]]; then')
        loop_idx = text.index("for _ in $(seq 1 160); do", gate_idx)
        self.assertLess(loop_idx - gate_idx, 300)

        # Verify python3 auto_redirect extraction returns 0 when auto_redirect is false, skipping nft wait.
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / "sing-box.json"
            cfg.write_text('{"inbounds":[{"type":"tun","auto_redirect":false}]}\n', encoding="utf-8")
            script = (
                "set -euo pipefail\n"
                f"cfg={str(cfg)!r}\n"
                "_sb_auto_redirect=\"$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); "
                "print(1 if any(isinstance(i,dict) and i.get(\"auto_redirect\") is True for i in (d.get(\"inbounds\") or [])) else 0)' "
                "\"$cfg\" 2>/dev/null || echo 1)\"\n"
                "nft_called=0\n"
                "nft() { nft_called=1; return 1; }\n"
                "if [[ \"$_sb_auto_redirect\" == \"1\" ]]; then\n"
                "  nft list table inet sing-box || true\n"
                "fi\n"
                "echo \"auto_redirect=$_sb_auto_redirect nft_called=$nft_called\"\n"
            )
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=True)
            self.assertEqual(res.stdout.strip(), "auto_redirect=0 nft_called=0")

    def test_tun_overlap_detection_and_ipv6_kernel_disabled_healthcheck(self) -> None:
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_overlap = _extract_shell_func(ep, "validate_tun_address_no_overlap")
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            cfg_collide = td_path / "collide.json"
            cfg_collide.write_text(
                '{"inbounds":[{"type":"tun","address":["172.19.0.1/30"]}]}\n',
                encoding="utf-8",
            )
            cfg_ok = td_path / "ok.json"
            cfg_ok.write_text(
                '{"inbounds":[{"type":"tun","address":["198.18.0.1/30"]}]}\n',
                encoding="utf-8",
            )
            mock_ifaces = (
                "2: eth0    inet 172.19.0.2/16 brd 172.19.255.255 scope global eth0\\n"
                "3: eth1    inet 192.168.188.2/24 brd 192.168.188.255 scope global eth1\\n"
            )
            bad = subprocess.run(
                [
                    "bash",
                    "-c",
                    f"set -euo pipefail\nip() {{ printf '{mock_ifaces}'; }}\n{fn_overlap}\nvalidate_tun_address_no_overlap '{cfg_collide}'\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("overlaps gateway interface eth0", bad.stderr)
            self.assertIn("198.18.0.1/30", bad.stderr)

            good = subprocess.run(
                [
                    "bash",
                    "-c",
                    f"set -euo pipefail\nip() {{ printf '{mock_ifaces}'; }}\n{fn_overlap}\nvalidate_tun_address_no_overlap '{cfg_ok}'\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(good.returncode, 0, good.stderr)

            # Baked b64 overlap instructs re-importing Mihomo YAML / regenerating CAC_SINGBOX_CONFIG_B64
            # even after _NET_SINGBOX_B64 has been cleared before calling validate_tun_address_no_overlap.
            bad_b64 = subprocess.run(
                [
                    "bash",
                    "-c",
                    f"set -euo pipefail\n_NET_SINGBOX_B64=''\nip() {{ printf '{mock_ifaces}'; }}\n{fn_overlap}\nvalidate_tun_address_no_overlap '{cfg_collide}' 1\n",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_b64.returncode, 0)
            self.assertIn("CAC_SINGBOX_CONFIG_B64", bad_b64.stderr)
            self.assertIn("cac docker net proxy", bad_b64.stderr)
            ep_text = ep.read_text(encoding="utf-8")
            self.assertIn('_config_from_b64=1', ep_text)
            self.assertIn('validate_tun_address_no_overlap /etc/sing-box/config.json "$_config_from_b64"', ep_text)

            # Healthcheck with ipv6_kernel_disabled=true succeeds even when table ip6 cac_block_v6 is absent.
            mock_bin = td_path / "bin"
            mock_bin.mkdir()
            nft_log = td_path / "nft.calls"
            (mock_bin / "nft").write_text(
                "#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$*\" >> {str(nft_log)!r}\n"
                "if [[ \"$1 $2\" == \"list ruleset\" ]]; then\n"
                "  cat <<'NFT'\n"
                "table inet cac_killswitch {\n"
                "  chain forward { type filter hook forward priority filter; policy drop; }\n"
                "  chain input { type filter hook input priority filter; policy accept; }\n"
                "}\n"
                "NFT\n"
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            (mock_bin / "nft").chmod(0o755)
            ready_file = td_path / "ready"
            status_file = td_path / "status.json"
            ready_file.write_text("77777\n", encoding="utf-8")
            status_file.write_text(
                '{"schema_version":1,"instance_id":"77777","ready":true,"configured_mode":"ssh-only",'
                '"effective_mode":"ssh-only","backend":"none","backend_pid":0,"tun_dev":"",'
                '"ssh_enabled":false,"ssh_pid":0,"ipv6_blocked":true,"ipv6_kernel_disabled":true}\n',
                encoding="utf-8",
            )
            env = os.environ.copy()
            env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"
            env["CAC_NET_READY_FILE"] = str(ready_file)
            env["CAC_NET_STATUS_FILE"] = str(status_file)
            env["CAC_NET_TEST_INSTANCE_ID"] = "77777"
            res_hc = subprocess.run(["bash", str(ep), "--healthcheck"], env=env, capture_output=True, text=True)
            self.assertEqual(res_hc.returncode, 0, res_hc.stderr)
            self.assertEqual(nft_log.read_text(encoding="utf-8").splitlines(), ["list ruleset"])

    def test_restore_pre_tun_resolv_conf_handles_custom_b64_and_changed_tun_subnet(self) -> None:
        import base64
        ep = ROOT / "docker/net-entrypoint.sh"
        fn_valid = _extract_shell_func(ep, "_net_valid_ipv4")
        fn_dns = _extract_shell_func(ep, "compute_tun_dns")
        fn_b64 = _extract_shell_func(ep, "extract_b64_tun_v4_cidr")
        fn_restore = _extract_shell_func(ep, "restore_pre_tun_resolv_conf")

        b64_custom = base64.b64encode(
            b'{"inbounds":[{"type":"tun","address":["172.19.0.1/30"]}]}'
        ).decode("ascii")

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            resolv = td_path / "resolv.conf"
            orig_ns = td_path / "orig-nameserver"
            tun_ns = td_path / "tun-nameserver"
            resolv.write_text("nameserver 127.0.0.11\noptions ndots:0\n", encoding="utf-8")

            script = f"""
set -euo pipefail
CAC_NET_RESOLV_CONF='{resolv}'
CAC_NET_ORIG_NS_FILE='{orig_ns}'
CAC_NET_TUN_NS_FILE='{tun_ns}'
{fn_valid}
{fn_dns}
{fn_b64}
{fn_restore}
# First boot with custom b64 TUN 172.19.0.1/30 while env TUN_ADDRESS is 198.18.0.1/30
b64_cidr="$(extract_b64_tun_v4_cidr <<<'{b64_custom}')"
[[ "$b64_cidr" == "172.19.0.1/30" ]]
tun1="$(compute_tun_dns "$b64_cidr")"
[[ "$tun1" == "172.19.0.2" ]]
restore_pre_tun_resolv_conf "$tun1"
[[ "$(cat "$CAC_NET_ORIG_NS_FILE")" == "127.0.0.11" ]]
printf '%s\\n' "$tun1" > "$CAC_NET_TUN_NS_FILE"
printf 'nameserver %s\\noptions ndots:0\\n' "$tun1" > "$CAC_NET_RESOLV_CONF"

# Second in-place boot switching to new TUN 198.18.0.1/30 must NOT mistake 172.19.0.2 for upstream DNS!
tun2="$(compute_tun_dns '198.18.0.1/30')"
[[ "$tun2" == "198.18.0.2" ]]
restore_pre_tun_resolv_conf "$tun2"
[[ "$(cat "$CAC_NET_ORIG_NS_FILE")" == "127.0.0.11" ]]
grep -q '^nameserver 127\\.0\\.0\\.11$' "$CAC_NET_RESOLV_CONF"
"""
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_resolv_conf_timeout_and_dns_status_fields_compatibility(self) -> None:
        # 1) All three container entrypoints write timeout:2 attempts:2 to eliminate 5s glibc retry stalls.
        for rel in (
            "docker/entrypoint.d/20_runtime_env.sh",
            "docker/dind-entrypoint.sh",
            "docker/net-entrypoint.sh",
        ):
            text = (ROOT / rel).read_text(encoding="utf-8")
            self.assertIn("options ndots:0 timeout:2 attempts:2", text, rel)

        # 2) docker-compose.yml passes CAC_PROXY_DNS_MODE and leaves DNS_SERVER / CAC_OUTBOUND_CONNECT_TIMEOUT
        #    empty-defaulted so config.py distinguishes unset defaults from explicit overrides.
        compose = (ROOT / "docker/docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("CAC_PROXY_DNS_MODE: ${CAC_PROXY_DNS_MODE:-auto}", compose)
        self.assertIn("DNS_SERVER: ${DNS_SERVER:-}", compose)
        self.assertIn("CAC_OUTBOUND_CONNECT_TIMEOUT: ${CAC_OUTBOUND_CONNECT_TIMEOUT:-}", compose)

        # 3) net-entrypoint.sh --healthcheck accepts status.json containing the new DNS & FakeIP scalar fields
        #    with zero python3 invocations.
        ep = ROOT / "docker/net-entrypoint.sh"
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            mock_bin = td_path / "bin"
            mock_bin.mkdir()
            (mock_bin / "nft").write_text(
                "#!/usr/bin/env bash\n"
                "cat <<'NFT'\n"
                "table inet cac_killswitch {\n"
                "  chain forward { type filter hook forward priority filter; policy drop; }\n"
                "  chain input { type filter hook input priority filter; policy accept; }\n"
                "}\n"
                "NFT\n",
                encoding="utf-8",
            )
            (mock_bin / "nft").chmod(0o755)
            (mock_bin / "python3").write_text("#!/usr/bin/env bash\nexit 99\n", encoding="utf-8")
            (mock_bin / "python3").chmod(0o755)
            ready_file = td_path / "ready"
            status_file = td_path / "status.json"
            ready_file.write_text("88888\n", encoding="utf-8")
            status_file.write_text(
                '{"backend":"none","backend_pid":0,"configured_mode":"ssh-only",'
                '"direct_dns_fakeip":true,"direct_dns_fakeip_detail":"198.18.0.5 returned",'
                '"direct_dns_server":"127.0.0.11","effective_mode":"ssh-only","fallback_reason":"",'
                '"instance_id":"88888","ipv6_blocked":false,"ipv6_kernel_disabled":false,'
                '"killswitch_active":true,"ready":true,"remote_dns_configured_mode":"auto",'
                '"remote_dns_fallback_reason":"","remote_dns_mode":"hijack",'
                '"remote_dns_probe_ms":"2.1","remote_dns_server":"tcp://1.1.1.1:53",'
                '"schema_version":1,"ssh_enabled":false,"ssh_pid":0,"tun_dev":"","updated_at":1}\n',
                encoding="utf-8",
            )
            env = os.environ.copy()
            env["PATH"] = f"{mock_bin}:{env.get('PATH', '')}"
            env["CAC_NET_READY_FILE"] = str(ready_file)
            env["CAC_NET_STATUS_FILE"] = str(status_file)
            env["CAC_NET_TEST_INSTANCE_ID"] = "88888"
            res = subprocess.run(["bash", str(ep), "--healthcheck"], env=env, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)


if __name__ == "__main__":
    unittest.main()
