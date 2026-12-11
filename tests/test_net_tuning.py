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
    text = path.read_text(encoding="utf-8")
    match = re.search(rf"^{re.escape(name)}\(\) \{{.*?^\}}", text, re.MULTILINE | re.DOTALL)
    if not match:
        raise AssertionError(f"function {name} not found in {path}")
    return match.group(0)


class NetTuningAndQoSTests(unittest.TestCase):
    def test_compose_defaults_include_gomemlimit_and_qos_without_privilege_regression(self) -> None:
        compose = (ROOT / "docker/docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn("GOMEMLIMIT: ${CAC_NET_GOMEMLIMIT:-384MiB}", compose)
        self.assertIn("CAC_NET_QOS: ${CAC_NET_QOS:-auto}", compose)
        self.assertIn("CAC_DIND_EGRESS_RATE: ${CAC_DIND_EGRESS_RATE:-}", compose)
        self.assertNotIn("privileged: true", compose)

        tuning = (ROOT / "docker/docker-compose.net-tuning.yml").read_text(encoding="utf-8")
        for key in (
            "net.ipv4.tcp_fastopen",
            "net.ipv4.tcp_mtu_probing",
            "net.ipv4.tcp_keepalive_time",
            "net.ipv4.tcp_keepalive_intvl",
            "net.ipv4.tcp_keepalive_probes",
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

            # 3) Explicit DinD egress rate: tbf + child fq_codel on eth2.
            res, calls = run_case({"CAC_NET_QOS": "auto", "CAC_DIND_EGRESS_RATE": "50Mbit"})
            self.assertEqual(
                calls,
                [
                    "qdisc replace dev eth0 root fq_codel",
                    "qdisc replace dev eth2 root handle 1: tbf rate 50mbit burst 256kbit latency 50ms",
                    "qdisc replace dev eth2 parent 1:1 handle 10: fq_codel",
                ],
            )
            self.assertIn("eth2:tbf(50mbit)+fq_codel", res.stdout)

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


if __name__ == "__main__":
    unittest.main()
