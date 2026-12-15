from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / "src/fingerprint-hook.js"
ENTRYPOINT = ROOT / "docker/entrypoint.sh"


class FingerprintHookTests(unittest.TestCase):
    def _run_node(self, script: str) -> str:
        env = os.environ.copy()
        env.update(
            {
                "NODE_OPTIONS": f"--require {HOOK}",
                "CAC_OS_PRETTY_NAME": "Debian GNU/Linux 12 (bookworm)",
                "CAC_LINUX_DISTRO_ID": "debian",
                "CAC_LINUX_DISTRO_VERSION": "12",
                "CAC_MACHINE_ID": "0123456789abcdef0123456789abcdef",
            }
        )
        return subprocess.check_output(["node", "-e", script], env=env, text=True).strip()

    def test_stat_throw_if_no_entry_and_missing_readfile(self) -> None:
        out = self._run_node(
            """
            const fs = require('fs');
            const res = {
              statUndef: fs.statSync('/.dockerenv', { throwIfNoEntry: false }) === undefined,
              lstatUndef: fs.lstatSync('/run/.containerenv', { throwIfNoEntry: false }) === undefined,
              normExists: fs.existsSync('//.dockerenv'),
              readMissingCode: (() => { try { fs.readFileSync('/.dockerenv'); return 'ok'; } catch (e) { return e.code; } })(),
            };
            console.log(JSON.stringify(res));
            """
        )
        data = json.loads(out)
        self.assertTrue(data["statUndef"])
        self.assertTrue(data["lstatUndef"])
        self.assertFalse(data["normExists"])
        self.assertEqual(data["readMissingCode"], "ENOENT")

    def test_encoding_and_path_canonicalization(self) -> None:
        out = self._run_node(
            """
            const fs = require('fs');
            const utf8 = fs.readFileSync('/etc/../etc/os-release', 'utf8');
            const b64 = fs.readFileSync('//etc/os-release', 'base64');
            const buf = fs.readFileSync('/etc/os-release', { encoding: 'buffer' });
            console.log(JSON.stringify({
              hasId: utf8.includes('ID=debian'),
              b64Matches: Buffer.from(b64, 'base64').toString('utf8') === utf8,
              isBuffer: Buffer.isBuffer(buf),
            }));
            """
        )
        data = json.loads(out)
        self.assertTrue(data["hasId"])
        self.assertTrue(data["b64Matches"])
        self.assertTrue(data["isBuffer"])

    def test_relative_paths_pid_proc_readdir_open_stat_size_and_mac(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "NODE_OPTIONS": f"--require {HOOK}",
                "CAC_OS_PRETTY_NAME": 'Debian GNU/Linux 12 "bookworm"',
                "CAC_LINUX_DISTRO_ID": "debian",
                "CAC_LINUX_DISTRO_VERSION": "12",
                "CAC_CGROUP_TEXT": "0::/",
                "CAC_MOUNTINFO_TEXT": "24 23 0:1 / / rw,relatime - ext4 /dev/root rw",
                "CAC_MAC": "d8:bb:c1:11:22:33",
            }
        )
        script = r"""
        const fs = require('fs');
        const os = require('os');
        process.chdir('/');
        const pidCgroup = fs.readFileSync(`/proc/${process.pid}/cgroup`, 'utf8').trim();
        const pidMountinfo = fs.readFileSync(`/proc/${process.pid}/mountinfo`, 'utf8').trim();
        const relDockerenvExists = fs.existsSync('.dockerenv');
        const rootEntries = fs.readdirSync('/');
        const osRel = fs.readFileSync('/etc/os-release', 'utf8');
        const osRelStat = fs.statSync('/etc/os-release');
        const openCode = (() => { try { fs.openSync('/.dockerenv', 'r'); return 'ok'; } catch (e) { return e.code; } })();
        const ifaces = os.networkInterfaces();
        const firstNonLo = Object.values(ifaces).flat().find(x => x.mac && x.mac !== '00:00:00:00:00:00');
        console.log(JSON.stringify({
          pidCgroup,
          pidMountinfo,
          relDockerenvExists,
          hasDockerenvEntry: rootEntries.includes('.dockerenv'),
          osRelSizeMatches: osRelStat.size === Buffer.byteLength(osRel, 'utf8'),
          osRelEscaped: osRel.includes('\\"bookworm\\"'),
          openCode,
          firstMac: firstNonLo ? firstNonLo.mac : null,
        }));
        """
        out = subprocess.check_output(["node", "-e", script], env=env, text=True).strip()
        data = json.loads(out)
        self.assertEqual(data["pidCgroup"], "0::/")
        self.assertEqual(data["pidMountinfo"], "24 23 0:1 / / rw,relatime - ext4 /dev/root rw")
        self.assertFalse(data["relDockerenvExists"])
        self.assertFalse(data["hasDockerenvEntry"])
        self.assertTrue(data["osRelSizeMatches"])
        self.assertTrue(data["osRelEscaped"])
        self.assertEqual(data["openCode"], "ENOENT")
        if data["firstMac"] is not None:
            self.assertEqual(data["firstMac"], "d8:bb:c1:11:22:33")

    def test_cat_shim_os_release_matches_node_hook(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cac_dir = Path(tmp) / ".cac"
            subprocess.run(
                [
                    "bash",
                    "-euo",
                    "pipefail",
                    "-c",
                    'source "$1" --source-only; CAC_DIR="$2"; write_runtime_shims',
                    "_",
                    str(ENTRYPOINT),
                    str(cac_dir),
                ],
                check=True,
            )
            cat_shim = cac_dir / "shim-bin" / "cat"
            self.assertTrue(cat_shim.is_file())

            personas = [
                {
                    "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                    "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                    "CAC_LINUX_DISTRO_ID": "ubuntu",
                    "CAC_LINUX_DISTRO_VERSION": "24.04",
                    "expected_name": 'NAME="Ubuntu"',
                },
                {
                    "CAC_OS_PRETTY_NAME": "Debian GNU/Linux 12 (bookworm)",
                    "CAC_OS_VERSION": "Debian GNU/Linux 12 (bookworm)",
                    "CAC_LINUX_DISTRO_ID": "debian",
                    "CAC_LINUX_DISTRO_VERSION": "12",
                    "expected_name": 'NAME="Debian GNU/Linux"',
                },
            ]
            for persona in personas:
                env = os.environ.copy()
                env.update(
                    {
                        "NODE_OPTIONS": f"--require {HOOK}",
                        "CAC_OS_PRETTY_NAME": persona["CAC_OS_PRETTY_NAME"],
                        "CAC_OS_VERSION": persona["CAC_OS_VERSION"],
                        "CAC_LINUX_DISTRO_ID": persona["CAC_LINUX_DISTRO_ID"],
                        "CAC_LINUX_DISTRO_VERSION": persona["CAC_LINUX_DISTRO_VERSION"],
                    }
                )
                shim_out = subprocess.check_output([str(cat_shim), "/etc/os-release"], env=env, text=True)
                node_out = subprocess.check_output(
                    ["node", "-e", "process.stdout.write(require('fs').readFileSync('/etc/os-release','utf8'))"],
                    env=env,
                    text=True,
                )
                self.assertEqual(shim_out, node_out)
                self.assertIn(persona["expected_name"], shim_out)

    def test_node_os_version_matches_uname_v_and_proc_version(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cac_dir = Path(tmp) / ".cac"
            subprocess.run(
                [
                    "bash",
                    "-euo",
                    "pipefail",
                    "-c",
                    'source "$1" --source-only; CAC_DIR="$2"; write_runtime_shims',
                    "_",
                    str(ENTRYPOINT),
                    str(cac_dir),
                ],
                check=True,
            )
            uname_shim = cac_dir / "shim-bin" / "uname"
            self.assertTrue(uname_shim.is_file())

            cases = [
                # Default container persona: CAC_OS_VERSION is distro string, CAC_PROC_VERSION holds kernel version.
                (
                    {
                        "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                        "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                        "CAC_PROC_VERSION": "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC",
                    },
                    "#1 SMP PREEMPT_DYNAMIC",
                ),
                # Custom /proc/version kernel build string must propagate identically to both uname -v and os.version().
                (
                    {
                        "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                        "CAC_PROC_VERSION": "Linux version 6.8.0-45-generic (buildd@lcy02) #45-Ubuntu SMP PREEMPT_DYNAMIC",
                    },
                    "#45-Ubuntu SMP PREEMPT_DYNAMIC",
                ),
                # Explicit CAC_KERNEL_VERSION takes precedence in both uname -v and os.version().
                (
                    {
                        "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                        "CAC_KERNEL_VERSION": "#99 SMP PREEMPT_DYNAMIC",
                        "CAC_PROC_VERSION": "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC",
                    },
                    "#99 SMP PREEMPT_DYNAMIC",
                ),
                # Even without CAC_PROC_VERSION, distro CAC_OS_VERSION must NOT leak into Linux os.version().
                (
                    {
                        "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                        "CAC_OS_RELEASE": "6.6.31-boris",
                    },
                    "#1 SMP PREEMPT_DYNAMIC",
                ),
            ]

            for overrides, expected in cases:
                env = {
                    "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
                    "NODE_OPTIONS": f"--require {HOOK}",
                }
                env.update(overrides)
                shim_v = subprocess.check_output([str(uname_shim), "-v"], env=env, text=True).strip()
                node_v = subprocess.check_output(
                    ["node", "-e", "process.stdout.write(require('os').version())"],
                    env=env,
                    text=True,
                ).strip()
                self.assertEqual(shim_v, expected)
                self.assertEqual(node_v, expected)
                self.assertEqual(node_v, shim_v)


if __name__ == "__main__":
    unittest.main()
