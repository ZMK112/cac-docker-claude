from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "docker"))


def extract_bash_function(path: Path, name: str) -> str:
    text = path.read_text(encoding="utf-8")
    match = re.search(rf"^{name}\(\) \{{.*?^\}}", text, re.MULTILINE | re.DOTALL)
    if not match:
        raise AssertionError(f"function {name} not found in {path}")
    return match.group(0)


class DinDIsolationTests(unittest.TestCase):
    def test_singbox_config_adds_dind_lan_only_when_enabled(self) -> None:
        base_env = os.environ.copy()
        base_env.update(
            {
                "PYTHONPATH": str(ROOT / "docker"),
                "PROXY_URI": "socks5://198.51.100.20:1080",
                "CAC_GATEWAY_IP": "192.168.188.2",
                "CAC_LAN_SUBNET": "192.168.188.0/24",
                "CAC_ALLOW_LAN_CIDRS": "",
            }
        )

        env_off = dict(base_env, CAC_ENABLE_DIND="0", CAC_DIND_GATEWAY_IP="192.168.189.2", CAC_DIND_LAN_SUBNET="192.168.189.0/24", CAC_DIND_IP="192.168.189.20")
        cfg_off = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env_off, text=True))
        self.assertFalse(any(ib.get("tag") == "dns-in-dind" for ib in cfg_off["inbounds"]))
        tun_off = next(ib for ib in cfg_off["inbounds"] if ib["type"] == "tun")
        self.assertEqual(tun_off["route_exclude_address"], ["192.168.188.0/24"])

        env_on = dict(base_env, CAC_ENABLE_DIND="1", CAC_DIND_GATEWAY_IP="192.168.189.2", CAC_DIND_LAN_SUBNET="192.168.189.0/24", CAC_DIND_IP="192.168.189.20")
        cfg_on = json.loads(subprocess.check_output([sys.executable, "-m", "lib"], env=env_on, text=True))
        tun_on = next(ib for ib in cfg_on["inbounds"] if ib["type"] == "tun")
        self.assertEqual(tun_on["route_exclude_address"], ["192.168.188.0/24", "192.168.189.0/24"])
        dns_dind = next(ib for ib in cfg_on["inbounds"] if ib["tag"] == "dns-in-dind")
        self.assertEqual((dns_dind["listen"], dns_dind["listen_port"]), ("192.168.189.2", 53))
        self.assertEqual(cfg_on["route"]["rules"][0], {"inbound": ["dns-in", "dns-in-dind"], "action": "hijack-dns"})
        # Even when CAC_ALLOW_LAN_CIDRS="", dind IP is L3-routable via net gateway while private LANs stay rejected.
        rules_on = cfg_on["route"]["rules"]
        allow_idx = rules_on.index({"ip_cidr": ["192.168.189.20/32"], "outbound": "direct"})
        reject_idx = rules_on.index({"ip_is_private": True, "action": "reject"})
        self.assertLess(allow_idx, reject_idx)

    def test_net_entrypoint_patch_handles_dind_lan(self) -> None:
        fn_src = extract_bash_function(ROOT / "docker/net-entrypoint.sh", "patch_gateway_singbox_config")
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "config.json"
            base_cfg = {
                "inbounds": [{"type": "tun", "tag": "tun-in"}],
                "outbounds": [{"type": "direct", "tag": "internal-direct"}],
                "route": {
                    "rules": [
                        {"action": "sniff"},
                        {"protocol": "dns", "action": "hijack-dns"},
                        {"ip_is_private": True, "action": "reject"},
                    ]
                },
            }
            cfg_path.write_text(json.dumps(base_cfg), encoding="utf-8")
            env = os.environ.copy()
            env["CAC_ALLOW_LAN_CIDRS"] = ""
            script = f"""
set -euo pipefail
CAC_GATEWAY_IP=192.168.188.2
CAC_LAN_SUBNET=192.168.188.0/24
CAC_ENABLE_DIND=1
CAC_DIND_GATEWAY_IP=192.168.189.2
CAC_DIND_LAN_SUBNET=192.168.189.0/24
CAC_DIND_IP=192.168.189.20
{fn_src}
patch_gateway_singbox_config '{cfg_path}'
"""
            subprocess.run(["bash", "-c", script], env=env, check=True)
            patched = json.loads(cfg_path.read_text(encoding="utf-8"))
        tun = next(ib for ib in patched["inbounds"] if ib["type"] == "tun")
        self.assertEqual(tun["route_exclude_address"], ["192.168.188.0/24", "192.168.189.0/24"])
        self.assertTrue(any(ib.get("tag") == "dns-in-dind" and ib.get("listen") == "192.168.189.2" for ib in patched["inbounds"]))
        rules = patched["route"]["rules"]
        self.assertIn({"inbound": "dns-in-dind", "action": "hijack-dns"}, rules)
        allow_idx = rules.index({"ip_cidr": ["192.168.189.20/32"], "outbound": "internal-direct"})
        reject_idx = rules.index({"ip_is_private": True, "action": "reject"})
        self.assertLess(allow_idx, reject_idx)

    def test_compose_files_and_linux_privileged_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            docker_dir = td_path / "docker"
            docker_dir.mkdir()
            for fname in (
                "docker-compose.yml",
                "docker-compose.build.yml",
                "docker-compose.dind.yml",
                "docker-compose.dind-privileged.yml",
                "docker-compose.dind-rootless.yml",
                "docker-compose.dind.build.yml",
            ):
                (docker_dir / fname).write_text("# test\n", encoding="utf-8")

            script = f"""
set -euo pipefail
source '{ROOT}/src/utils.sh'
source '{ROOT}/src/cmd_docker_common.sh'
source '{ROOT}/src/cmd_docker_env.sh'
source '{ROOT}/src/cmd_docker_runtime.sh'
source '{ROOT}/src/cmd_docker_dind.sh'
_docker_dir() {{ printf '%s\\n' '{docker_dir}'; }}
_dk_should_build_local() {{ return 0; }}
_dk_mounts_compose_file() {{ printf '%s\\n' '{td_path}/missing-mounts.yml'; }}
_dk_compose_base=(-f '{docker_dir}/docker-compose.yml')
_dk_build_file='docker-compose.build.yml'
_dk_env_file='{docker_dir}/.env'

# 1) Default (unset): enabled by default; macOS -> privileged, native Linux -> rootless.
unset CAC_ENABLE_DIND CAC_DIND_MODE
_cac_host_os() {{ printf 'macos\\n'; }}
_dk_compose_files
printf 'DEFAULT_MACOS:%s\\n' "${{_dk_compose_files_result[*]}}"
_cac_host_os() {{ printf 'linux\\n'; }}
_dk_compose_files
printf 'DEFAULT_LINUX:%s\\n' "${{_dk_compose_files_result[*]}}"

# 2) Explicitly disabled: zero DinD compose files.
CAC_ENABLE_DIND=0 _dk_compose_files
printf 'OFF:%s\\n' "${{_dk_compose_files_result[*]}}"

# 2) Enabled privileged: includes dind.yml, dind-privileged.yml, dind.build.yml (no rootless).
CAC_ENABLE_DIND=1 CAC_DIND_MODE=privileged _dk_compose_files
printf 'PRIV:%s\\n' "${{_dk_compose_files_result[*]}}"

# 3) Enabled rootless: includes dind.yml, dind-rootless.yml, dind.build.yml (no privileged).
CAC_ENABLE_DIND=1 CAC_DIND_MODE=rootless _dk_compose_files
printf 'ROOTLESS:%s\\n' "${{_dk_compose_files_result[*]}}"

# 4) Linux privileged guard refuses without explicit opt-in, allows rootless and explicit opt-in.
_cac_host_os() {{ printf 'linux\\n'; }}
if CAC_DIND_ALLOW_LINUX_PRIVILEGED=0 _dk_dind_assert_mode_allowed privileged >/dev/null 2>&1; then
  echo "FAIL: linux privileged unexpectedly allowed" >&2
  exit 1
fi
CAC_DIND_ALLOW_LINUX_PRIVILEGED=0 _dk_dind_assert_mode_allowed rootless
CAC_DIND_ALLOW_LINUX_PRIVILEGED=1 _dk_dind_assert_mode_allowed privileged

_cac_host_os() {{ printf 'macos\\n'; }}
CAC_DIND_ALLOW_LINUX_PRIVILEGED=0 _dk_dind_assert_mode_allowed privileged
"""
            out = subprocess.check_output(["bash", "-c", script], text=True)
        lines = dict(line.split(":", 1) for line in out.strip().splitlines())
        self.assertIn("docker-compose.dind.yml", lines["DEFAULT_MACOS"])
        self.assertIn("docker-compose.dind-privileged.yml", lines["DEFAULT_MACOS"])
        self.assertNotIn("docker-compose.dind-rootless.yml", lines["DEFAULT_MACOS"])
        self.assertIn("docker-compose.dind.yml", lines["DEFAULT_LINUX"])
        self.assertIn("docker-compose.dind-rootless.yml", lines["DEFAULT_LINUX"])
        self.assertNotIn("docker-compose.dind-privileged.yml", lines["DEFAULT_LINUX"])
        self.assertNotIn("docker-compose.dind", lines["OFF"])
        self.assertIn("docker-compose.dind.yml", lines["PRIV"])
        self.assertIn("docker-compose.dind-privileged.yml", lines["PRIV"])
        self.assertNotIn("docker-compose.dind-rootless.yml", lines["PRIV"])
        self.assertIn("docker-compose.dind.build.yml", lines["PRIV"])
        self.assertIn("docker-compose.dind-rootless.yml", lines["ROOTLESS"])
        self.assertNotIn("docker-compose.dind-privileged.yml", lines["ROOTLESS"])

    def test_sensitive_workspace_warning(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td)
            (ws / "docker" / ".secrets").mkdir(parents=True)
            script = f"""
set -euo pipefail
source '{ROOT}/src/utils.sh'
source '{ROOT}/src/cmd_docker_common.sh'
source '{ROOT}/src/cmd_docker_dind.sh'
_dk_dind_warn_sensitive_workspace '{ws}'
"""
            res = subprocess.run(["bash", "-c", script], text=True, capture_output=True, check=True)
            combined = res.stdout + res.stderr
            self.assertIn("docker/.secrets", combined)

    def test_host_inspect_audit_detects_good_and_bad_configurations(self) -> None:
        good_dind = json.dumps(
            [
                {
                    "State": {"Status": "running", "Health": {"Status": "healthy"}},
                    "HostConfig": {"Privileged": True},
                    "NetworkSettings": {"Networks": {"docker_cac_dind_lan": {}}},
                    "Mounts": [
                        {"Type": "bind", "Source": "/Users/dev/proj", "Destination": "/workspace", "RW": True},
                        {"Type": "volume", "Source": "/var/lib/docker/volumes/sock", "Destination": "/run/cac-dind", "RW": True},
                        {"Type": "volume", "Source": "/var/lib/docker/volumes/data", "Destination": "/var/lib/docker", "RW": True},
                    ],
                }
            ]
        )
        good_main = json.dumps(
            [
                {
                    "Mounts": [
                        {"Type": "bind", "Source": "/Users/dev/proj", "Destination": "/workspace", "RW": True},
                        {"Type": "volume", "Source": "/var/lib/docker/volumes/sock", "Destination": "/run/cac-dind", "RW": True},
                    ]
                }
            ]
        )
        bad_net_dind = json.dumps(
            [
                {
                    "State": {"Status": "running"},
                    "HostConfig": {"Privileged": True},
                    "NetworkSettings": {"Networks": {"docker_cac_dind_lan": {}, "docker_cac_lan": {}}},
                    "Mounts": [],
                }
            ]
        )
        bad_sock_main = json.dumps(
            [
                {
                    "Mounts": [
                        {"Type": "bind", "Source": "/var/run/docker.sock", "Destination": "/var/run/docker.sock", "RW": True},
                    ]
                }
            ]
        )

        def run_audit(dind_json: str, main_json: str, mode: str = "privileged") -> subprocess.CompletedProcess[str]:
            script = f"""
set -euo pipefail
source '{ROOT}/src/utils.sh'
source '{ROOT}/src/cmd_docker_common.sh'
source '{ROOT}/src/cmd_docker_env.sh'
source '{ROOT}/src/cmd_docker_dind.sh'
_dk_env_file='/nonexistent/.env'
_dk_host_docker() {{
  if [[ "$1" == "inspect" && "$2" == "boris-dind" ]]; then
    printf '%s\\n' "$TEST_DIND_JSON"
  elif [[ "$1" == "inspect" && "$2" == "boris-main" ]]; then
    printf '%s\\n' "$TEST_MAIN_JSON"
  fi
}}
CAC_DIND_MODE='{mode}' CAC_DIND_WORKSPACE_RO=0 _dk_dind_host_inspect_check
"""
            env = os.environ.copy()
            env["TEST_DIND_JSON"] = dind_json
            env["TEST_MAIN_JSON"] = main_json
            return subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)

        ok_res = run_audit(good_dind, good_main, "privileged")
        self.assertEqual(ok_res.returncode, 0, ok_res.stdout + ok_res.stderr)
        self.assertIn("OK:dind running", ok_res.stdout)

        bad_priv_rootless = run_audit(good_dind, good_main, "rootless")
        self.assertNotEqual(bad_priv_rootless.returncode, 0)
        self.assertIn("privileged=true", bad_priv_rootless.stdout)

        bad_net = run_audit(bad_net_dind, good_main, "privileged")
        self.assertNotEqual(bad_net.returncode, 0)
        self.assertIn("unexpected networks", bad_net.stdout)

        bad_main = run_audit(good_dind, bad_sock_main, "privileged")
        self.assertNotEqual(bad_main.returncode, 0)
        self.assertIn("host docker.sock mounted", bad_main.stdout)

    def test_cac_check_dind_function(self) -> None:
        fn_src = extract_bash_function(ROOT / "docker/cac-check", "check_dind")
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            sock_path = td_path / "docker.sock"
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(1)
            bin_dir = td_path / "bin"
            bin_dir.mkdir()
            stub = bin_dir / "docker"
            stub.write_text(
                """#!/usr/bin/env bash
if [[ "$1" == "version" ]]; then
  echo "27.5.1"
elif [[ "$1" == "compose" ]]; then
  echo "2.32.4"
elif [[ "$1" == "ps" ]]; then
  printf '%s\\n' "${FAKE_PS_NAMES:-app-db}"
fi
""",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            try:
                def run_check(extra_env: dict[str, str]) -> subprocess.CompletedProcess[str]:
                    env = os.environ.copy()
                    env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
                    env["CAC_DIND_SOCK_PATH"] = str(sock_path)
                    env["CAC_CHECK_HOST_DOCKER_SOCK"] = str(td_path / "absent-host.sock")
                    env["DOCKER_HOST"] = f"unix://{sock_path}"
                    env.update(extra_env)
                    script = f"set -uo pipefail\n{fn_src}\ncheck_dind\n"
                    return subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)

                ok = run_check({})
                self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
                self.assertIn("server=27.5.1", ok.stdout)
                self.assertIn("compose=2.32.4", ok.stdout)

                leaked = run_check({"FAKE_PS_NAMES": "boris-net\napp-db"})
                self.assertNotEqual(leaked.returncode, 0)
                self.assertIn("boris-net", leaked.stdout)

                host_sock = td_path / "exposed-host.sock"
                host_sock.write_text("", encoding="utf-8")
                exposed = run_check({"CAC_CHECK_HOST_DOCKER_SOCK": str(host_sock)})
                self.assertNotEqual(exposed.returncode, 0)
                self.assertIn("host docker socket exposed", exposed.stdout)
            finally:
                srv.close()

    def test_static_security_invariants(self) -> None:
        base_df = (ROOT / "docker/Dockerfile").read_text(encoding="utf-8")
        self.assertNotIn("docker.io", base_df)
        self.assertNotIn("docker-cli", base_df)

        dind_compose = (ROOT / "docker/docker-compose.dind.yml").read_text(encoding="utf-8")
        self.assertIn("unix:///run/cac-dind/docker.sock", dind_compose)
        self.assertIn("cac_dind_lan", dind_compose)
        self.assertNotIn("privileged: true", dind_compose)
        self.assertNotIn(":/home", dind_compose)
        self.assertNotIn(":/root", dind_compose)
        self.assertNotIn("/var/run/docker.sock", dind_compose)

        rootless_compose = (ROOT / "docker/docker-compose.dind-rootless.yml").read_text(encoding="utf-8")
        self.assertNotIn("privileged: true", rootless_compose)
        self.assertIn("cac_dind_rootless_data:/home/rootless/.local/share/docker", rootless_compose)

        priv_compose = (ROOT / "docker/docker-compose.dind-privileged.yml").read_text(encoding="utf-8")
        self.assertIn("privileged: true", priv_compose)
        self.assertIn("cac_dind_data:/var/lib/docker", priv_compose)

    def test_fail_closed_invariants(self) -> None:
        # 1) cac_dind_lan must be internal: true and enable_ipv6: false; dind must depend on healthy net.
        dind_compose = (ROOT / "docker/docker-compose.dind.yml").read_text(encoding="utf-8")
        self.assertIn("internal: true", dind_compose)
        self.assertIn("enable_ipv6: false", dind_compose)
        self.assertIn("condition: service_healthy", dind_compose)
        self.assertNotIn("cac_wan", dind_compose)

        # 2) dind-entrypoint.sh must set default route via gateway, block bridge .1 IP (unreachable),
        # disable IPv6, and disable TCP TLS listener.
        dind_ep = (ROOT / "docker/dind-entrypoint.sh").read_text(encoding="utf-8")
        self.assertIn('export DOCKER_TLS_CERTDIR=""', dind_ep)
        self.assertIn('ip -4 route replace default via "$CAC_DIND_GATEWAY_IP"', dind_ep)
        self.assertIn('ip -4 route replace unreachable "${bridge_ip}/32"', dind_ep)
        self.assertIn('"ipv6": false', dind_ep)
        self.assertIn("dockerd-entrypoint.sh \\\n    dockerd \\", dind_ep)

        # 3) Gateway kill-switch forward chain must drop all non-tun0 forwarding (fail-closed for both cac & dind).
        net_ep = (ROOT / "docker/net-entrypoint.sh").read_text(encoding="utf-8")
        m = re.search(r"table inet cac_killswitch \{.*?\n\}", net_ep, re.DOTALL)
        self.assertIsNotNone(m)
        ks_block = m.group(0)
        self.assertIn("policy drop;", ks_block)
        self.assertIn('iifname "tun0" accept', ks_block)
        self.assertIn('oifname "tun0" accept', ks_block)
        self.assertNotIn("cac_dind_lan", ks_block)
        self.assertNotIn("192.168.", ks_block)


if __name__ == "__main__":
    unittest.main()
