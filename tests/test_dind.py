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
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    out: list[str] = []
    in_fn = False
    heredoc_end: str | None = None
    for line in lines:
        if not in_fn:
            if line.startswith(f"{name}() {{"):
                in_fn = True
                out.append(line)
            continue
        out.append(line)
        if heredoc_end is not None:
            if line.strip() == heredoc_end:
                heredoc_end = None
            continue
        m = re.search(r"<<-?\s*['\"]?([A-Za-z0-9_]+)['\"]?", line)
        if m:
            heredoc_end = m.group(1)
            continue
        if line == "}\n" or line == "}":
            return "".join(out)
    raise AssertionError(f"function {name} not found in {path}")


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
            env["PYTHONPATH"] = str(ROOT / "docker")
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
mkdir -p '{td_path}/fake-proc-ipv6'
export CAC_HOST_IPV6_PROC_DIR='{td_path}/fake-proc-ipv6'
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

        # Docker CLI outputs "[]" to stdout when a container does not exist; must report missing cleanly without IndexError.
        missing_dind = run_audit("[]", "[]", "rootless")
        self.assertNotEqual(missing_dind.returncode, 0)
        self.assertNotIn("IndexError", missing_dind.stdout + missing_dind.stderr)
        self.assertIn("is not created", missing_dind.stdout + missing_dind.stderr)

        missing_main = run_audit(good_dind, "[]", "privileged")
        self.assertNotEqual(missing_main.returncode, 0)
        self.assertNotIn("IndexError", missing_main.stdout + missing_main.stderr)
        self.assertIn("main container inspect returned empty result", missing_main.stdout)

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
        self.assertNotIn("dockerd", base_df)
        self.assertIn("COPY --chmod=0755 --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker", base_df)

        dind_compose = (ROOT / "docker/docker-compose.dind.yml").read_text(encoding="utf-8")
        self.assertIn("unix:///run/cac-dind/docker.sock", dind_compose)
        self.assertIn("cac_dind_lan", dind_compose)
        self.assertNotIn("privileged: true", dind_compose)
        self.assertNotIn(":/home", dind_compose)
        self.assertNotIn(":/root", dind_compose)
        self.assertNotIn("/var/run/docker.sock", dind_compose)

        rootless_compose = (ROOT / "docker/docker-compose.dind-rootless.yml").read_text(encoding="utf-8")
        self.assertNotIn("privileged: true", rootless_compose)
        self.assertIn("systempaths=unconfined", rootless_compose)
        self.assertIn("/dev/net/tun:/dev/net/tun", rootless_compose)
        self.assertIn("cac_dind_rootless_data:/home/rootless/.local/share/docker", rootless_compose)
        self.assertIn("cac_dind_rootless_meta:/var/lib/cac-dind-mig", rootless_compose)
        self.assertIn("CAC_DIND_MODE: rootless", rootless_compose)
        self.assertIn('net.ipv4.ip_unprivileged_port_start: "0"', rootless_compose)
        self.assertIn("id -u rootless", rootless_compose)
        self.assertIn("CAC_DIND_HEALTH_START_PERIOD", rootless_compose)
        self.assertIn("CAC_DIND_HEALTH_RETRIES", rootless_compose)

        self.assertIn("CAC_DIND_SOCK_UID:", dind_compose)
        self.assertIn("CAC_DIND_LOG_MAX_SIZE:", dind_compose)
        self.assertIn("CAC_DIND_LOG_MAX_FILE:", dind_compose)
        self.assertIn("driver: json-file", dind_compose)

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
        # Rootless DinD must reset HOME/USER/XDG_RUNTIME_DIR, align UID & primary GID with CAC_DIND_SOCK_UID/GID,
        # keep umask 022 (never 007), configure json-file log rotation, pass --group="" to dockerd,
        # use 2750 socket dir, and never recursively chown all of .local.
        self.assertIn("HOME=/home/rootless", dind_ep)
        self.assertIn('rootless:x:${CAC_DIND_SOCK_UID}:${CAC_DIND_SOCK_GID}:', dind_ep)
        self.assertIn('umask 022', dind_ep)
        self.assertNotIn('umask 007', dind_ep)
        self.assertIn('-mindepth 1 -xdev -user "$_from_uid"', dind_ep)
        self.assertIn('-perm -4000 -o -perm -2000 -o -perm -1000', dind_ep)
        self.assertIn('.cac-mig.state', dind_ep)
        self.assertIn('.cac-mig-modes.journal', dind_ep)
        self.assertIn('chmod "$_orig_mode" "$_orig_path"', dind_ep)
        self.assertIn('.cac-mig-caps.journal', dind_ep)
        self.assertIn('base64 -d', dind_ep)
        self.assertIn('getcap -n {} +', dind_ep)
        self.assertIn('setcap -n "$_rid" "$_spec" "$_path"', dind_ep)
        self.assertIn("awk '/^[0-9]+[kmgKMG]?$/ && /[1-9]/", dind_ep)
        self.assertIn("awk '/^[0-9]+$/ && ($0 + 0) >= 1", dind_ep)
        self.assertIn('-exec chown -h "$_to_uid" {} +', dind_ep)
        self.assertIn('-mindepth 1 -xdev -group "$_from_gid"', dind_ep)
        self.assertIn('-exec chgrp -h "$_to_gid" {} +', dind_ep)
        # Privileged mode must NOT validate CAC_DIND_SOCK_UID / CAC_DIND_SOCK_GID (< 100000); 1..99999 cap appears only inside rootless branch.
        rootless_branch_idx = dind_ep.index('if [ "$CAC_DIND_MODE" = "rootless" ]; then')
        self.assertGreater(dind_ep.index('invalid CAC_DIND_SOCK_UID'), rootless_branch_idx)
        self.assertGreater(dind_ep.index('expected 1-99999 in rootless mode'), rootless_branch_idx)
        self.assertNotIn('expected 1-99999)"', dind_ep[:rootless_branch_idx])
        self.assertIn('"log-driver": "json-file"', dind_ep)
        self.assertIn('--group=""', dind_ep)
        self.assertIn("chmod 2750 \"$CAC_DIND_SOCK_DIR\"", dind_ep)
        self.assertNotIn("chmod 2770", dind_ep)
        self.assertNotIn("chown -R 1000:1000 /home/rootless/.config /home/rootless/.local", dind_ep)
        self.assertNotIn('chown -R 1000:"${CAC_DIND_SOCK_GID}" /home/rootless/.config /home/rootless/.local', dind_ep)
        self.assertIn("apparmor_restrict_unprivileged_userns", dind_ep)
        self.assertIn("su-exec rootless unshare --user --map-root-user --pid --fork --mount-proc true", dind_ep)
        self.assertIn("/etc/sysctl.d/99-cac-userns.conf", dind_ep)
        dind_df = (ROOT / "docker/Dockerfile.dind").read_text(encoding="utf-8")
        self.assertIn("util-linux-misc", dind_df)
        self.assertIn("libcap-getcap", dind_df)
        self.assertIn("libcap-setcap", dind_df)

        # 3) Gateway kill-switch forward chain must drop all non-tun0 WAN forwarding and strictly guard SSH input.
        net_ep = (ROOT / "docker/net-entrypoint.sh").read_text(encoding="utf-8")
        m = re.search(r"table inet cac_killswitch \{.*?\n\}", net_ep, re.DOTALL)
        self.assertIsNotNone(m)
        ks_block = m.group(0)
        self.assertIn("chain input {", ks_block)
        self.assertIn("chain forward {", ks_block)
        self.assertIn("policy drop;", ks_block)
        self.assertIn('iifname "tun0" accept', ks_block)
        self.assertIn('oifname "tun0" accept', ks_block)
        self.assertNotIn("cac_wan", ks_block)
        self.assertNotIn("192.168.", ks_block)

    def test_install_killswitch_enables_oneway_dind_forward_and_blocks_internal_ssh(self) -> None:
        fn_iface = extract_bash_function(ROOT / "docker/net-entrypoint.sh", "iface_for_ip")
        fn = extract_bash_function(ROOT / "docker/net-entrypoint.sh", "install_killswitch")
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mock_bin = tmp_path / "bin"
            mock_bin.mkdir()
            nft_capture = tmp_path / "nft.rules"

            ip_bin = mock_bin / "ip"
            ip_bin.write_text(
                "#!/usr/bin/env bash\n"
                "echo '2: eth0    inet 192.168.188.2/24 brd 192.168.188.255 scope global eth0'\n"
                "echo '3: eth1    inet 172.20.0.2/16 brd 172.20.255.255 scope global eth1'\n"
                "echo '4: eth2    inet 192.168.189.2/24 brd 192.168.189.255 scope global eth2'\n",
                encoding="utf-8",
            )
            ip_bin.chmod(0o755)

            nft_bin = mock_bin / "nft"
            nft_bin.write_text(
                f"#!/usr/bin/env bash\n"
                f"if [[ \"$1\" == \"-f\" && \"$2\" == \"-\" ]]; then\n"
                f"  cat > '{nft_capture}'\n"
                f"fi\n"
                f"exit 0\n",
                encoding="utf-8",
            )
            nft_bin.chmod(0o755)

            base_env = os.environ.copy()
            base_env["PATH"] = f"{mock_bin}:{base_env.get('PATH', '')}"

            def run_case(extra_env: dict[str, str]) -> str:
                nft_capture.unlink(missing_ok=True)
                env = dict(base_env, **extra_env)
                script = f"""
set -euo pipefail
CAC_ENABLE_DIND="${{CAC_ENABLE_DIND:-0}}"
CAC_ENABLE_SSH="${{CAC_ENABLE_SSH:-1}}"
CAC_SSH_CONTAINER_PORT="${{CAC_SSH_CONTAINER_PORT:-22}}"
CAC_GATEWAY_IP="${{CAC_GATEWAY_IP:-192.168.188.2}}"
CAC_MAIN_IP="${{CAC_MAIN_IP:-192.168.188.10}}"
CAC_DIND_GATEWAY_IP="${{CAC_DIND_GATEWAY_IP:-192.168.189.2}}"
CAC_DIND_LAN_SUBNET="${{CAC_DIND_LAN_SUBNET:-192.168.189.0/24}}"
CAC_DIND_IP="${{CAC_DIND_IP:-192.168.189.20}}"
{fn_iface}
{fn}
install_killswitch
"""
                subprocess.run(["bash", "-c", script], check=True, env=env, capture_output=True, text=True)
                return nft_capture.read_text(encoding="utf-8")

            # Case 1: DinD disabled -> zero inter-LAN forward rules; LAN SSH input blocked; WAN eth1 untouched.
            rules_off = run_case({"CAC_ENABLE_DIND": "0", "CAC_ENABLE_SSH": "1"})
            self.assertIn('iifname "eth0" tcp dport 22 drop', rules_off)
            self.assertNotIn('iifname "eth2"', rules_off)
            self.assertNotIn("192.168.189.20", rules_off)
            self.assertNotIn("eth1", rules_off)

            # Case 2: DinD enabled -> one-way stateful cac -> dind forward allowed; both LAN and DinD blocked from gw :22; WAN eth1 never allowed in forward.
            rules_on = run_case({"CAC_ENABLE_DIND": "1", "CAC_ENABLE_SSH": "1"})
            self.assertIn('iifname "eth0" oifname "eth2" ip saddr 192.168.188.10 ip daddr 192.168.189.20 accept', rules_on)
            self.assertIn(
                'iifname "eth2" oifname "eth0" ip saddr 192.168.189.20 ip daddr 192.168.188.10 ct state established,related accept',
                rules_on,
            )
            self.assertIn('iifname "eth0" tcp dport 22 drop', rules_on)
            self.assertIn('iifname "eth2" tcp dport 22 drop', rules_on)
            self.assertNotIn("eth1", rules_on)

    def test_linux_apparmor_userns_preflight_and_apply(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            sysctl_one = td_path / "sysctl_1"
            sysctl_one.write_text("1\n", encoding="utf-8")
            sysctl_zero = td_path / "sysctl_0"
            sysctl_zero.write_text("0\n", encoding="utf-8")
            sysctl_mut = td_path / "sysctl_mut"
            sysctl_mut.write_text("1\n", encoding="utf-8")
            conf_file = td_path / "99-cac-userns.conf"
            mock_bin = td_path / "bin"
            mock_bin.mkdir()

            # Stub sudo/sysctl so _dk_linux_apparmor_userns_apply_sysctl can be exercised safely without root.
            sudo_bin = mock_bin / "sudo"
            sudo_bin.write_text("#!/usr/bin/env bash\nexec \"$@\"\n", encoding="utf-8")
            sudo_bin.chmod(0o755)
            sysctl_bin = mock_bin / "sysctl"
            sysctl_bin.write_text(
                f"#!/usr/bin/env bash\n"
                f"if [[ \"$1\" == \"-p\" && \"$2\" == '{conf_file}' ]] && grep -q 'kernel.apparmor_restrict_unprivileged_userns = 0' '{conf_file}'; then\n"
                f"  printf '0\\n' > '{sysctl_mut}'\n"
                f"  exit 0\n"
                f"fi\n"
                f"exit 1\n",
                encoding="utf-8",
            )
            sysctl_bin.chmod(0o755)
            docker_bin = mock_bin / "docker"
            docker_bin.write_text("#!/usr/bin/env bash\nprintf 'DOCKER_CALLED:%s\\n' \"$*\"\n", encoding="utf-8")
            docker_bin.chmod(0o755)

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
            ws_dir = td_path / "project"
            ws_dir.mkdir()
            data_dir = td_path / "data"
            data_dir.mkdir()

            script = f"""
set -euo pipefail
export PATH='{mock_bin}':"$PATH"
source '{ROOT}/src/utils.sh'
source '{ROOT}/src/cmd_docker_common.sh'
source '{ROOT}/src/cmd_docker_env.sh'
source '{ROOT}/src/cmd_docker_runtime.sh'
source '{ROOT}/src/cmd_docker_dind.sh'
_docker_dir() {{ printf '%s\\n' '{docker_dir}'; }}
mkdir -p '{td_path}/fake-proc-ipv6'
export CAC_HOST_IPV6_PROC_DIR='{td_path}/fake-proc-ipv6'
_dk_env_file='{docker_dir}/.env'
_dk_compose_base=(-f '{docker_dir}/docker-compose.yml')
_dk_build_file='docker-compose.build.yml'
_dk_mounts_refresh_compose() {{ return 0; }}
_dk_sync_secret_files() {{ return 0; }}
_dk_mounts_compose_file() {{ printf '%s\\n' '{td_path}/missing-mounts.yml'; }}
_dk_should_build_local() {{ return 1; }}
_dk_workspace_host_abs() {{ printf '%s\\n' '{ws_dir}'; }}
_dk_data_dir_abs() {{ printf '%s\\n' '{data_dir}'; }}
_dk_docker_platform() {{ printf 'linux/amd64\\n'; }}
_dk_assert_safe_data_dir_path() {{ return 0; }}
_dk_assert_safe_host_mount_path() {{ return 0; }}

# 1) Restricted Linux rootless -> fail-fast with remediation hints.
_cac_host_os() {{ printf 'linux\\n'; }}
if out="$(CAC_NONINTERACTIVE=1 CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_one}' _dk_dind_preflight_rootless_host rootless 2>&1)"; then
  echo "FAIL: expected rootless preflight failure when sysctl=1" >&2
  exit 1
fi
grep -q '99-cac-userns.conf' <<<"$out"
grep -q 'sudo sysctl -p' <<<"$out"
grep -q -- '--mode privileged --allow-linux-privileged' <<<"$out"
grep -q 'cac docker dind off' <<<"$out"

# 2) Escape hatch, privileged mode, sysctl=0, missing sysctl, and macOS all pass.
CAC_SKIP_USERNS_PREFLIGHT=1 CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_one}' _dk_dind_preflight_rootless_host rootless
CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_one}' _dk_dind_preflight_rootless_host privileged
CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_zero}' _dk_dind_preflight_rootless_host rootless
CAC_APPARMOR_USERNS_SYSCTL_PATH='{td_path}/missing-sysctl' _dk_dind_preflight_rootless_host rootless
_cac_host_os() {{ printf 'macos\\n'; }}
CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_one}' _dk_dind_preflight_rootless_host rootless

# 3) _dk_compose up fails fast before invoking docker; net-only skip bypasses preflight.
_cac_host_os() {{ printf 'linux\\n'; }}
if comp_out="$(CAC_NONINTERACTIVE=1 CAC_ENABLE_DIND=1 CAC_DIND_MODE=rootless CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_one}' _dk_compose up -d 2>&1)"; then
  echo "FAIL: expected _dk_compose up to fail fast when sysctl=1" >&2
  exit 1
fi
if grep -q 'DOCKER_CALLED:' <<<"$comp_out"; then
  echo "FAIL: docker compose should not be invoked after preflight failure" >&2
  exit 1
fi
skip_out="$(CAC_NONINTERACTIVE=1 CAC_ENABLE_DIND=1 CAC_DIND_MODE=rootless CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_one}' _dk_skip_dind_host_preflight=1 _dk_compose up -d --no-deps net 2>&1)"
grep -q 'DOCKER_CALLED:compose' <<<"$skip_out"

# 4) Apply helper writes conf, runs sysctl -p, and confirms restriction cleared.
CAC_APPARMOR_USERNS_CONF_PATH='{conf_file}' CAC_APPARMOR_USERNS_SYSCTL_PATH='{sysctl_mut}' _dk_linux_apparmor_userns_apply_sysctl
grep -q '^kernel.apparmor_restrict_unprivileged_userns = 0$' '{conf_file}'
[[ "$(cat '{sysctl_mut}')" == "0" ]]
"""
            res = subprocess.run(["bash", "-c", script], text=True, capture_output=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_rootless_migration_tx_journal_discards_orphan_and_scanning_journals(self) -> None:
        dind_ep = (ROOT / "docker/dind-entrypoint.sh").read_text(encoding="utf-8")
        self.assertIn("PHASE=scanning", dind_ep)
        self.assertIn("PHASE=migrating", dind_ep)
        self.assertIn("# TX_ID=", dind_ep)
        self.assertIn("modes journal transaction mismatch", dind_ep)

        # Extract migrate_rootless_data_dir and verify trusted state boundary, relative-path confinement,
        # orphan/scanning journal cleanup, and fail-closed rejection of symlink/traversal/invalid journals.
        m = re.search(r"migrate_rootless_data_dir\(\) \{.*?\n\}", dind_ep, re.DOTALL)
        self.assertIsNotNone(m)
        fn_src = m.group(0)
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            mig_dir = td_path / "data"
            mig_dir.mkdir()
            state_dir = td_path / "mig-state"
            state_dir.mkdir()
            state_dir.chmod(0o700)
            outside_file = td_path / "outside-target"
            outside_file.write_text("do-not-chmod\n", encoding="utf-8")
            outside_file.chmod(0o600)
            special = mig_dir / "sticky-dir"
            special.mkdir()
            special.chmod(0o1755)
            # Pre-seed an orphan stale modes journal inside state_dir pointing to a bogus path (no .cac-mig.state).
            (state_dir / ".cac-mig-modes.journal").write_text("# TX_ID=orphan-old\n4755 L2JvZ3Vz\n", encoding="utf-8")
            # Also plant a forged .cac-mig.state inside rootless-writable mig_dir; it MUST be ignored.
            (mig_dir / ".cac-mig.state").write_text(
                "PHASE=migrating\nTX_ID=forged\nFROM_UID=1000\nFROM_GID=1000\nTO_UID=1001\nTO_GID=1001\n",
                encoding="utf-8",
            )
            stub_bin = td_path / "bin"
            stub_bin.mkdir()
            for tool_name in ("chown", "chgrp"):
                stub = stub_bin / tool_name
                stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                stub.chmod(0o755)
            (stub_bin / "getcap").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (stub_bin / "getcap").chmod(0o755)
            (stub_bin / "setcap").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (stub_bin / "setcap").chmod(0o755)

            # 1) Fresh run ignores/wipes orphan journal, scans real sticky-dir, completes & cleans state_dir files.
            sh_script = f"""
set -eu
export PATH="{stub_bin}:$PATH"
export CAC_DIND_MIG_STATE_DIR="{state_dir}"
{fn_src}
migrate_rootless_data_dir "{mig_dir}" 1000 1000 1001 1001 "fresh"
"""
            res = subprocess.run(["sh", "-c", sh_script], text=True, capture_output=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertFalse((state_dir / ".cac-mig.state").exists())
            self.assertFalse((state_dir / ".cac-mig-modes.journal").exists())
            self.assertEqual(special.stat().st_mode & 0o7777, 0o1755)

            # 2) State dir placed inside mig_dir (rootless-writable data volume) must fail closed.
            bad_state_loc = f"""
set -eu
export PATH="{stub_bin}:$PATH"
export CAC_DIND_MIG_STATE_DIR="{mig_dir}/nested-state"
{fn_src}
migrate_rootless_data_dir "{mig_dir}" 1000 1000 1001 1001 "fresh"
"""
            res_loc = subprocess.run(["sh", "-c", bad_state_loc], text=True, capture_output=True)
            self.assertNotEqual(res_loc.returncode, 0)
            self.assertIn("outside rootless data volume", res_loc.stderr)

            # 3) Resume with missing TX_ID or mismatched TX_ID in modes journal must fail closed.
            (state_dir / ".cac-mig-modes.journal").write_text("# TX_ID=wrong-tx\n", encoding="utf-8")
            (state_dir / ".cac-mig-caps.journal").write_text("# TX_ID=expected-tx\n", encoding="utf-8")
            for tx_arg, want_msg in (("", "missing or invalid TX_ID"), ("expected-tx", "transaction mismatch")):
                bad_resume = f"""
set -eu
export PATH="{stub_bin}:$PATH"
export CAC_DIND_MIG_STATE_DIR="{state_dir}"
{fn_src}
migrate_rootless_data_dir "{mig_dir}" 1000 1000 1001 1001 "resume" "{tx_arg}"
"""
                res_bad = subprocess.run(["sh", "-c", bad_resume], text=True, capture_output=True)
                self.assertNotEqual(res_bad.returncode, 0)
                self.assertIn(want_msg, res_bad.stderr)

            import base64

            # 4) Resume with absolute path, traversal (..), symlink escape, invalid mode, or unsafe cap spec must fail closed.
            symlink_escape = mig_dir / "esc-link"
            symlink_escape.symlink_to(outside_file)
            for label, mode_str, rel_target in (
                ("abs-path", "4755", str(outside_file)),
                ("dotdot", "4755", "../outside-target"),
                ("symlink", "4755", "esc-link"),
                ("bad-mode", "0777", "sticky-dir"),
            ):
                b64_target = base64.b64encode(rel_target.encode("utf-8")).decode("ascii")
                (state_dir / ".cac-mig-modes.journal").write_text(
                    f"# TX_ID=sec-tx\n{mode_str} {b64_target}\n", encoding="utf-8"
                )
                (state_dir / ".cac-mig-caps.journal").write_text("# TX_ID=sec-tx\n", encoding="utf-8")
                sec_cmd = f"""
set -eu
export PATH="{stub_bin}:$PATH"
export CAC_DIND_MIG_STATE_DIR="{state_dir}"
{fn_src}
migrate_rootless_data_dir "{mig_dir}" 1000 1000 1001 1001 "resume" "sec-tx"
"""
                sec_res = subprocess.run(["sh", "-c", sec_cmd], text=True, capture_output=True)
                self.assertNotEqual(sec_res.returncode, 0, f"{label} unexpectedly succeeded")
                self.assertEqual(outside_file.stat().st_mode & 0o7777, 0o600)

            bad_cap_spec = base64.b64encode(b"-r cap_sys_admin+ep").decode("ascii")
            good_rel = base64.b64encode(b"sticky-dir").decode("ascii")
            (state_dir / ".cac-mig-modes.journal").write_text("# TX_ID=cap-tx\n", encoding="utf-8")
            (state_dir / ".cac-mig-caps.journal").write_text(
                f"# TX_ID=cap-tx\n0 {bad_cap_spec} {good_rel}\n", encoding="utf-8"
            )
            cap_res = subprocess.run(
                ["sh", "-c", f'set -eu\nexport PATH="{stub_bin}:$PATH"\nexport CAC_DIND_MIG_STATE_DIR="{state_dir}"\n{fn_src}\nmigrate_rootless_data_dir "{mig_dir}" 1000 1000 1001 1001 "resume" "cap-tx"\n'],
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(cap_res.returncode, 0)
            self.assertIn("invalid capability spec", cap_res.stderr)

            # 5) Resume with a vanished RELATIVE path on the LAST line of modes journal must NOT abort under set -eu.
            missing_b64 = base64.b64encode(b"vanished-file").decode("ascii")
            (state_dir / ".cac-mig-modes.journal").write_text(f"# TX_ID=vanish-tx\n4755 {missing_b64}\n", encoding="utf-8")
            (state_dir / ".cac-mig-caps.journal").write_text("# TX_ID=vanish-tx\n", encoding="utf-8")
            (state_dir / ".cac-mig.state").write_text(
                "PHASE=migrating\nTX_ID=vanish-tx\nFROM_UID=1000\nFROM_GID=1000\nTO_UID=1001\nTO_GID=1001\n",
                encoding="utf-8",
            )
            ok_vanish = f"""
set -eu
export PATH="{stub_bin}:$PATH"
export CAC_DIND_MIG_STATE_DIR="{state_dir}"
{fn_src}
migrate_rootless_data_dir "{mig_dir}" 1000 1000 1001 1001 "resume" "vanish-tx"
"""
            res_vanish = subprocess.run(["sh", "-c", ok_vanish], text=True, capture_output=True)
            self.assertEqual(res_vanish.returncode, 0, res_vanish.stdout + res_vanish.stderr)
            self.assertFalse((state_dir / ".cac-mig.state").exists())


if __name__ == "__main__":
    unittest.main()
