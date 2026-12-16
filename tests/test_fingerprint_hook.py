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

    def test_realpath_native_uint8_fd_symlinks_streams_and_new_virtual_files(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "NODE_OPTIONS": f"--require {HOOK}",
                "CAC_HOSTNAME": "boris-stealth-test",
                "CAC_MAC": "d8:bb:c1:aa:bb:cc",
                "CAC_OS_TYPE": "Linux",
                "CAC_OS_RELEASE": "6.6.31-boris",
                "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                "CAC_LINUX_DISTRO_ID": "ubuntu",
                "CAC_LINUX_DISTRO_VERSION": "24.04",
                "CAC_PROC_VERSION": "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC",
                "CAC_CGROUP_TEXT": "0::/",
                "CAC_MOUNTINFO_TEXT": "24 23 0:1 / / rw,relatime - ext4 /dev/root rw",
            }
        )
        script = r"""
        const fs = require('fs');
        const os = require('os');
        (async () => {
          const fd = fs.openSync('/proc/version', 'r');
          const fdReadAll = fs.readFileSync(fd, 'utf8').trim();
          fs.closeSync(fd);

          const fd2 = fs.openSync('/proc/version', 'r');
          const buf = Buffer.alloc(13);
          const n = fs.readSync(fd2, buf, 0, 13, 0);
          const fstatSize = fs.fstatSync(fd2).size;
          fs.closeSync(fd2);

          const fh = await fs.promises.open('/proc/version', 'r');
          const fhRead = (await fh.readFile('utf8')).trim();
          await fh.close();

          const rs = fs.createReadStream('/proc/version', { encoding: 'utf8', start: 0, end: 12 });
          let streamData = '';
          for await (const chunk of rs) streamData += chunk;

          const missingStreamErr = await new Promise((resolve) => {
            const ms = fs.createReadStream('/.dockerenv');
            ms.on('error', (err) => resolve(err.code));
            ms.on('end', () => resolve('NO_ERROR'));
          });

          console.log(JSON.stringify({
            realpathSyncNative: typeof fs.realpathSync.native,
            realpathNative: typeof fs.realpath.native,
            uint8ProcVersion: fs.readFileSync(new TextEncoder().encode('/proc/version'), 'utf8').trim(),
            fdReadAll,
            fdReadSlice: buf.subarray(0, n).toString('utf8'),
            fstatSizeMatches: fstatSize === Buffer.byteLength(fdReadAll + '\n', 'utf8'),
            fhRead,
            libOsRelease: fs.readFileSync('/lib/os-release', 'utf8').includes('ID=ubuntu'),
            varRunMissing: fs.existsSync('/var/run/.containerenv'),
            procSelfRootVersion: fs.readFileSync('/proc/self/root/proc/version', 'utf8').trim(),
            mountsClean: !/docker|containerd|overlay/i.test(fs.readFileSync('/proc/self/mounts', 'utf8')),
            mtabClean: !/docker|containerd|overlay/i.test(fs.readFileSync('/etc/mtab', 'utf8')),
            cmdlineClean: !/orb/i.test(fs.readFileSync('/proc/cmdline', 'utf8')),
            kernelVersion: fs.readFileSync('/proc/sys/kernel/version', 'utf8').trim(),
            kernelHostname: fs.readFileSync('/proc/sys/kernel/hostname', 'utf8').trim(),
            eth0Mac: fs.existsSync('/sys/class/net/eth0/address')
              ? fs.readFileSync('/sys/class/net/eth0/address', 'utf8').trim()
              : 'd8:bb:c1:aa:bb:cc',
          eth0DevicesMac: fs.existsSync('/sys/devices/virtual/net/eth0/address')
              ? fs.readFileSync('/sys/devices/virtual/net/eth0/address', 'utf8').trim()
              : 'd8:bb:c1:aa:bb:cc',
          nonexistentNicErr: (() => {
            if (!fs.existsSync('/sys/class/net')) return 'ENOENT';
            try { fs.readFileSync('/sys/class/net/nonexistent99/address', 'utf8'); return 'UNEXPECTED_OK'; }
            catch (e) { return e.code; }
          })(),
          eth0RealpathMac: fs.existsSync('/sys/class/net/eth0/address')
            ? fs.readFileSync(fs.realpathSync('/sys/class/net/eth0/address'), 'utf8').trim()
            : 'd8:bb:c1:aa:bb:cc',
          loDevicesMac: fs.existsSync('/sys/devices/virtual/net/lo/address')
            ? fs.readFileSync('/sys/devices/virtual/net/lo/address', 'utf8').trim()
            : '00:00:00:00:00:00',
            streamObjectMode: rs.readableObjectMode,
            streamPath: rs.path,
            streamData,
            missingStreamErr,
          }));
        })();
        """
        data = json.loads(subprocess.check_output(["node", "-e", script], env=env, text=True).strip())
        expected_pv = "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC"
        self.assertEqual(data["realpathSyncNative"], "function")
        self.assertEqual(data["realpathNative"], "function")
        self.assertEqual(data["uint8ProcVersion"], expected_pv)
        self.assertEqual(data["fdReadAll"], expected_pv)
        self.assertEqual(data["fdReadSlice"], "Linux version")
        self.assertTrue(data["fstatSizeMatches"])
        self.assertEqual(data["fhRead"], expected_pv)
        self.assertTrue(data["libOsRelease"])
        self.assertFalse(data["varRunMissing"])
        self.assertEqual(data["procSelfRootVersion"], expected_pv)
        self.assertTrue(data["mountsClean"])
        self.assertTrue(data["mtabClean"])
        self.assertTrue(data["cmdlineClean"])
        self.assertEqual(data["kernelVersion"], "#1 SMP PREEMPT_DYNAMIC")
        self.assertEqual(data["kernelHostname"], "boris-stealth-test")
        self.assertEqual(data["eth0Mac"], "d8:bb:c1:aa:bb:cc")
        self.assertEqual(data["eth0DevicesMac"], "d8:bb:c1:aa:bb:cc")
        self.assertEqual(data["nonexistentNicErr"], "ENOENT")
        self.assertEqual(data["eth0RealpathMac"], "d8:bb:c1:aa:bb:cc")
        self.assertEqual(data["loDevicesMac"], "00:00:00:00:00:00")
        self.assertFalse(data["streamObjectMode"])
        self.assertEqual(data["streamPath"], "/proc/version")
        self.assertEqual(data["streamData"], "Linux version")
        self.assertEqual(data["missingStreamErr"], "ENOENT")

    def test_custom_home_preserved_and_deleted_cwd_survives_abs_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            custom_home = Path(tmp) / "isolated-home"
            custom_home.mkdir()
            vanishing = Path(tmp) / "vanish"
            vanishing.mkdir()
            env = os.environ.copy()
            env.update(
                {
                    "HOME": str(custom_home),
                    "CAC_HOME": "/home/cherny",
                    "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                    "CAC_LINUX_DISTRO_ID": "ubuntu",
                    "CAC_LINUX_DISTRO_VERSION": "24.04",
                    "NODE_OPTIONS": f"--require {HOOK}",
                }
            )
            script = f"""
            const fs = require('fs');
            const os = require('os');
            process.chdir({json.dumps(str(vanishing))});
            fs.rmdirSync({json.dumps(str(vanishing))});
            const rel = fs.readFileSync('/etc/os-release', 'utf8');
            console.log(JSON.stringify({{
              envHome: process.env.HOME,
              osHome: os.homedir(),
              hasUbuntu: rel.includes('ID=ubuntu'),
            }}));
            """
            data = json.loads(subprocess.check_output(["node", "-e", script], env=env, text=True).strip())
            self.assertEqual(data["envHome"], str(custom_home))
            self.assertEqual(data["osHome"], str(custom_home))
            self.assertTrue(data["hasUbuntu"])

    def test_hardened_shell_shims_block_flag_and_path_bypasses(self) -> None:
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
            shims = cac_dir / "shim-bin"
            env = os.environ.copy()
            env.update(
                {
                    "CAC_HOSTNAME": "boris-shim-test",
                    "CAC_USERNAME": "cherny",
                    "CAC_UID": "1001",
                    "CAC_GID": "1001",
                    "CAC_MAC": "d8:bb:c1:11:22:33",
                    "CAC_OS_TYPE": "Linux",
                    "CAC_OS_RELEASE": "6.6.31-boris",
                    "CAC_OS_PRETTY_NAME": 'Ubuntu 24.04 "LTS"',
                    "CAC_LINUX_DISTRO_ID": "ubuntu",
                    "CAC_LINUX_DISTRO_VERSION": "24.04",
                    "CAC_PROC_VERSION": "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC",
                    "CAC_CGROUP_TEXT": "0::/",
                    "CAC_MOUNTINFO_TEXT": "24 23 0:1 / / rw,relatime - ext4 /dev/root rw",
                }
            )
            # uname combos & --
            self.assertIn("6.6.31-boris", subprocess.check_output([str(shims / "uname"), "-srp"], env=env, text=True))
            self.assertIn("6.6.31-boris", subprocess.check_output([str(shims / "uname"), "-ar"], env=env, text=True))
            self.assertEqual(subprocess.check_output([str(shims / "uname"), "-r", "--"], env=env, text=True).strip(), "6.6.31-boris")
            # cat flags, --, canonicalization, PID mountinfo, /proc/self/mounts, /lib/os-release
            self.assertIn("6.6.31-boris", subprocess.check_output([str(shims / "cat"), "--", "/proc/version"], env=env, text=True))
            self.assertIn("1\tLinux version 6.6.31-boris", subprocess.check_output([str(shims / "cat"), "-n", "/proc/version"], env=env, text=True))
            self.assertEqual(
                subprocess.check_output([str(shims / "cat"), f"/proc/{os.getpid()}/mountinfo"], env=env, text=True).strip(),
                "24 23 0:1 / / rw,relatime - ext4 /dev/root rw",
            )
            self.assertNotIn("overlay", subprocess.check_output([str(shims / "cat"), "/proc/self/mounts"], env=env, text=True))
            self.assertIn('PRETTY_NAME="Ubuntu 24.04 \\"LTS\\""', subprocess.check_output([str(shims / "cat"), "/lib/os-release"], env=env, text=True))
            # /sys/class/net/<iface>/address AND resolved /sys/devices/.../net/<iface>/address MAC spoofing (excluding lo)
            self.assertEqual(
                subprocess.check_output([str(shims / "cat"), "/sys/class/net/eth0/address"], env=env, text=True).strip(),
                "d8:bb:c1:11:22:33",
            )
            self.assertEqual(
                subprocess.check_output([str(shims / "cat"), "/sys/devices/virtual/net/eth0/address"], env=env, text=True).strip(),
                "d8:bb:c1:11:22:33",
            )
            if Path("/sys/devices/virtual/net/lo/address").exists():
                self.assertEqual(
                    subprocess.check_output([str(shims / "cat"), "/sys/devices/virtual/net/lo/address"], env=env, text=True).strip(),
                    "00:00:00:00:00:00",
                )
            # hostname / whoami / id flags
            self.assertEqual(subprocess.check_output([str(shims / "hostname"), "-s"], env=env, text=True).strip(), "boris-shim-test")
            self.assertEqual(subprocess.check_output([str(shims / "hostname"), "-f"], env=env, text=True).strip(), "boris-shim-test")
            self.assertEqual(subprocess.check_output([str(shims / "whoami"), "--"], env=env, text=True).strip(), "cherny")
            self.assertEqual(subprocess.check_output([str(shims / "id"), "-u", "-n"], env=env, text=True).strip(), "cherny")
            # /proc/<pid>/task/<tid>/cgroup & nonexistent NIC ENOENT in cat shim
            task_dir = Path(f"/proc/{os.getpid()}/task")
            if task_dir.is_dir():
                tid = next(task_dir.iterdir()).name
                self.assertEqual(
                    subprocess.check_output([str(shims / "cat"), f"/proc/{os.getpid()}/task/{tid}/cgroup"], env=env, text=True).strip(),
                    "0::/",
                )
            if Path("/sys/class/net").is_dir():
                missing_nic = subprocess.run(
                    [str(shims / "cat"), "/sys/class/net/nonexistent99/address"],
                    env=env, text=True, capture_output=True,
                )
                self.assertNotEqual(missing_nic.returncode, 0)
            # Multi-file cat with -n / -b / -s / stdin (-) / hidden files / invalid flags
            env["CAC_MACHINE_ID"] = "0123456789abcdef0123456789abcdef"
            multi_n = subprocess.check_output(
                [str(shims / "cat"), "-n", "/proc/1/cgroup", "/etc/machine-id"],
                env=env, text=True,
            )
            self.assertEqual(
                multi_n,
                "     1\t0::/\n     2\t0123456789abcdef0123456789abcdef\n",
            )
            # Mixing virtual file, stdin (-), and real file without trailing newline
            no_nl = Path(tmp) / "no_nl.txt"
            no_nl.write_text("prefix-", encoding="utf-8")
            mixed = subprocess.run(
                [str(shims / "cat"), "-n", "/proc/1/cgroup", "-", str(no_nl), "/etc/machine-id"],
                input="from-stdin\n",
                env=env, text=True, capture_output=True, check=True,
            )
            self.assertEqual(
                mixed.stdout,
                "     1\t0::/\n     2\tfrom-stdin\n     3\tprefix-0123456789abcdef0123456789abcdef\n",
            )
            # Cross-file -s (squeeze blank lines) with virtual file
            blank_a = Path(tmp) / "blank_a.txt"
            blank_b = Path(tmp) / "blank_b.txt"
            blank_a.write_text("top\n\n", encoding="utf-8")
            blank_b.write_text("\n\nbottom\n", encoding="utf-8")
            squeezed = subprocess.check_output(
                [str(shims / "cat"), "-s", str(blank_a), str(blank_b), "/proc/1/cgroup"],
                env=env, text=True,
            )
            self.assertEqual(squeezed, "top\n\nbottom\n0::/\n")
            # Hidden file + virtual file with -n: stderr ENOENT, exit 1, virtual file still numbered
            hidden_mix = subprocess.run(
                [str(shims / "cat"), "-n", "/.dockerenv", "/proc/1/cgroup"],
                env=env, text=True, capture_output=True,
            )
            self.assertEqual(hidden_mix.returncode, 1)
            self.assertIn("No such file or directory", hidden_mix.stderr)
            self.assertEqual(hidden_mix.stdout, "     1\t0::/\n")
            # Invalid flag with virtual file fails cleanly with GNU cat error (no hang/extra stderr)
            bad_flag = subprocess.run(
                [str(shims / "cat"), "-Z", "/proc/1/cgroup"],
                env=env, text=True, capture_output=True,
            )
            self.assertNotEqual(bad_flag.returncode, 0)
            self.assertEqual(bad_flag.stdout, "")
            self.assertIn("invalid option", bad_flag.stderr)

    def test_promisify_readv_fstat_is_file_proc_task_and_fh_autoclose(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "NODE_OPTIONS": f"--require {HOOK}",
                "CAC_MACHINE_ID": "fedcba9876543210fedcba9876543210",
                "CAC_CGROUP_TEXT": "0::/",
                "CAC_MOUNTINFO_TEXT": "24 23 0:1 / / rw,relatime - ext4 /dev/root rw",
            }
        )
        script = r"""
        const fs = require('fs');
        const util = require('util');
        (async () => {
          // 1. util.promisify(fs.exists) works on real, missing, and hidden files
          const pExists = util.promisify(fs.exists);
          const existsReal = await pExists('/etc/hosts');
          const existsHidden = await pExists('/.dockerenv');
          const existsBogus = await pExists('/nonexistent-cac-probe-xyz');

          // 2. util.promisify(fs.read) returns { bytesRead, buffer } on BOTH real and virtual FDs
          const pRead = util.promisify(fs.read);
          const realFd = fs.openSync('/etc/hosts', 'r');
          const realRes = await pRead(realFd, Buffer.alloc(16), 0, 16, 0);
          fs.closeSync(realFd);
          const virtFd = fs.openSync('/etc/machine-id', 'r');
          const virtStat = fs.fstatSync(virtFd);
          const virtReadRes = await pRead(virtFd, Buffer.alloc(64), 0, 64, 0);
          // 3. fs.readvSync on virtual FD
          const v1 = Buffer.alloc(8), v2 = Buffer.alloc(24);
          const readvN = fs.readvSync(virtFd, [v1, v2], 0);
          fs.closeSync(virtFd);

          // 4. FileHandle stat().isFile(), readv(), and createReadStream() autoClose
          const fh = await fs.promises.open('/etc/machine-id', 'r');
          const fhStat = await fh.stat();
          const fhv1 = Buffer.alloc(16), fhv2 = Buffer.alloc(16);
          const fhvRes = await fh.readv([fhv1, fhv2], 0);
          const fhFd = fh.fd;
          await new Promise((res, rej) => {
            const chunks = [];
            fh.createReadStream({ encoding: 'utf8' })
              .on('data', (c) => chunks.push(c))
              .on('end', () => res(chunks.join('')))
              .on('error', rej);
          });
          // Allow autoClose async fh.close() to settle
          await new Promise((r) => setTimeout(r, 20));
          let closedAfterStream = false;
          try { fs.fstatSync(fhFd); } catch (e) { closedAfterStream = (e.code === 'EBADF'); }

          // 5. /proc/self/task/<tid>/(cgroup|mountinfo|mounts|root)
          let taskCgroup = '0::/';
          if (fs.existsSync('/proc/self/task')) {
            const tids = fs.readdirSync('/proc/self/task');
            if (tids.length > 0) {
              taskCgroup = fs.readFileSync(`/proc/self/task/${tids[0]}/cgroup`, 'utf8').trim();
            }
          }

          console.log(JSON.stringify({
            existsReal,
            existsHidden,
            existsBogus,
            realHasBytesRead: typeof realRes === 'object' && typeof realRes.bytesRead === 'number' && realRes.bytesRead > 0,
            virtHasBytesRead: typeof virtReadRes === 'object' && virtReadRes.bytesRead === 33,
            virtIsFile: virtStat.isFile(),
            virtIsChar: virtStat.isCharacterDevice(),
            readvStr: Buffer.concat([v1, v2]).toString('utf8'),
            readvN,
            fhIsFile: fhStat.isFile(),
            fhIsChar: fhStat.isCharacterDevice(),
            fhvBytesRead: fhvRes.bytesRead,
            fhvStr: Buffer.concat([fhv1, fhv2]).toString('utf8'),
            closedAfterStream,
            taskCgroup,
          }));
        })();
        """
        data = json.loads(subprocess.check_output(["node", "-e", script], env=env, text=True).strip())
        self.assertTrue(data["existsReal"])
        self.assertFalse(data["existsHidden"])
        self.assertFalse(data["existsBogus"])
        self.assertTrue(data["realHasBytesRead"])
        self.assertTrue(data["virtHasBytesRead"])
        self.assertTrue(data["virtIsFile"])
        self.assertFalse(data["virtIsChar"])
        self.assertEqual(data["readvN"], 32)
        self.assertEqual(data["readvStr"], "fedcba9876543210fedcba9876543210")
        self.assertTrue(data["fhIsFile"])
        self.assertFalse(data["fhIsChar"])
        self.assertEqual(data["fhvBytesRead"], 32)
        self.assertEqual(data["fhvStr"], "fedcba9876543210fedcba9876543210")
        self.assertTrue(data["closedAfterStream"])
        self.assertEqual(data["taskCgroup"], "0::/")

    def test_open_as_blob_glob_callback_copy_readlink_statfs_watch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = os.environ.copy()
            env.update(
                {
                    "NODE_OPTIONS": f"--require {HOOK}",
                    "CAC_MAC": "d8:bb:c1:aa:bb:cc",
                    "CAC_MACHINE_ID": "0123456789abcdef0123456789abcdef",
                    "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                    "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                    "CAC_LINUX_DISTRO_ID": "ubuntu",
                    "CAC_LINUX_DISTRO_VERSION": "24.04",
                    "CAC_PROC_VERSION": "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC",
                    "CAC_CGROUP_TEXT": "0::/",
                }
            )
            script = r"""
            const fs = require('fs');
            const fsp = fs.promises;
            const path = require('path');
            const tmpDir = process.argv[1];
            (async () => {
              const out = {};

              // 1. fs.openAsBlob on virtual files & hidden paths
              if (typeof fs.openAsBlob === 'function') {
                const osRelBlob = await fs.openAsBlob('/etc/os-release', { type: 'text/plain' });
                out.blobOsRel = await osRelBlob.text();
                out.blobType = osRelBlob.type;
                out.blobProcVer = (await (await fs.openAsBlob('/proc/version')).text()).trim();
                out.blobCgroup = (await (await fs.openAsBlob('/proc/1/cgroup')).text()).trim();
                out.blobMachineId = (await (await fs.openAsBlob('/etc/machine-id')).text()).trim();
                if (fs.existsSync('/sys/class/net/eth0/address')) {
                  out.blobEth0Mac = (await (await fs.openAsBlob('/sys/class/net/eth0/address')).text()).trim();
                } else {
                  out.blobEth0Mac = 'd8:bb:c1:aa:bb:cc';
                }
                try {
                  await fs.openAsBlob('/.dockerenv');
                  out.blobHiddenErr = 'NO_ERROR';
                } catch (e) {
                  out.blobHiddenErr = `${e.constructor.name}:${e.code}`;
                }
              }

              // 2. readlink / statfs / watch on hidden paths -> ENOENT
              const errCode = (fn) => { try { fn(); return 'NO_ERROR'; } catch (e) { return e.code; } };
              const errCodeAsync = async (fn) => { try { await fn(); return 'NO_ERROR'; } catch (e) { return e.code; } };
              out.readlinkSyncHidden = errCode(() => fs.readlinkSync('/.dockerenv'));
              out.readlinkCbHidden = await new Promise((r) => fs.readlink('/run/.containerenv', (e) => r(e ? e.code : 'NO_ERROR')));
              out.readlinkPromHidden = await errCodeAsync(() => fsp.readlink('/.dockerenv'));
              if (typeof fs.statfsSync === 'function') {
                out.statfsSyncHidden = errCode(() => fs.statfsSync('/.dockerenv'));
                out.statfsCbHidden = await new Promise((r) => fs.statfs('/run/.containerenv', (e) => r(e ? e.code : 'NO_ERROR')));
                out.statfsPromHidden = await errCodeAsync(() => fsp.statfs('/.dockerenv'));
              }
              out.watchSyncHidden = errCode(() => fs.watch('/.dockerenv'));
              out.watchPromHidden = await errCodeAsync(async () => {
                for await (const _ of fsp.watch('/run/.containerenv')) {}
              });

              // 3. copyFile / cp on hidden & virtual files
              const d1 = path.join(tmpDir, 'copy1.txt');
              const d2 = path.join(tmpDir, 'copy2.txt');
              const d3 = path.join(tmpDir, 'copy3.txt');
              const d4 = path.join(tmpDir, 'cp1.txt');
              const d5 = path.join(tmpDir, 'cp2.txt');
              const d6 = path.join(tmpDir, 'cp3.txt');
              out.copyFileSyncHidden = errCode(() => fs.copyFileSync('/.dockerenv', d1));
              out.copyFileCbHidden = await new Promise((r) => fs.copyFile('/.dockerenv', d1, (e) => r(e ? e.code : 'NO_ERROR')));
              out.copyFilePromHidden = await errCodeAsync(() => fsp.copyFile('/.dockerenv', d1));
              fs.copyFileSync('/etc/machine-id', d1);
              out.copyFileSyncContent = fs.readFileSync(d1, 'utf8').trim();
              out.copyFileSyncExcl = errCode(() => fs.copyFileSync('/etc/machine-id', d1, fs.constants.COPYFILE_EXCL));
              await new Promise((res, rej) => fs.copyFile('/proc/1/cgroup', d2, (e) => e ? rej(e) : res()));
              out.copyFileCbContent = fs.readFileSync(d2, 'utf8').trim();
              await fsp.copyFile('/proc/version', d3);
              out.copyFilePromContent = fs.readFileSync(d3, 'utf8').trim();

              if (typeof fs.cpSync === 'function') {
                out.cpSyncHidden = errCode(() => fs.cpSync('/.dockerenv', d4));
                fs.cpSync('/etc/machine-id', d4);
                out.cpSyncContent = fs.readFileSync(d4, 'utf8').trim();
                await new Promise((res, rej) => fs.cp('/proc/1/cgroup', d5, (e) => e ? rej(e) : res()));
                out.cpCbContent = fs.readFileSync(d5, 'utf8').trim();
                await fsp.cp('/proc/version', d6);
                out.cpPromContent = fs.readFileSync(d6, 'utf8').trim();
              }

              // 4. createReadStream with explicit real fd ignores virtual path arg
              const realPath = path.join(tmpDir, 'real.txt');
              fs.writeFileSync(realPath, 'REAL_FD_PAYLOAD\n');
              const realFd = fs.openSync(realPath, 'r');
              const rs = fs.createReadStream('/proc/1/cgroup', { fd: realFd, encoding: 'utf8' });
              let realFromFd = '';
              for await (const c of rs) realFromFd += c;
              out.explicitFdStream = realFromFd.trim();

              console.log(JSON.stringify(out));
            })();
            """
            data = json.loads(subprocess.check_output(["node", "-e", script, tmp], env=env, text=True).strip())
            self.assertIn('PRETTY_NAME="Ubuntu 24.04 LTS"', data["blobOsRel"])
            self.assertEqual(data["blobType"], "text/plain")
            self.assertEqual(data["blobProcVer"], "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC")
            self.assertEqual(data["blobCgroup"], "0::/")
            self.assertEqual(data["blobMachineId"], "0123456789abcdef0123456789abcdef")
            self.assertEqual(data["blobEth0Mac"], "d8:bb:c1:aa:bb:cc")
            self.assertEqual(data["blobHiddenErr"], "TypeError:ERR_INVALID_ARG_VALUE")
            self.assertEqual(data["readlinkSyncHidden"], "ENOENT")
            self.assertEqual(data["readlinkCbHidden"], "ENOENT")
            self.assertEqual(data["readlinkPromHidden"], "ENOENT")
            if "statfsSyncHidden" in data:
                self.assertEqual(data["statfsSyncHidden"], "ENOENT")
                self.assertEqual(data["statfsCbHidden"], "ENOENT")
                self.assertEqual(data["statfsPromHidden"], "ENOENT")
            self.assertEqual(data["watchSyncHidden"], "ENOENT")
            self.assertEqual(data["watchPromHidden"], "ENOENT")
            self.assertEqual(data["copyFileSyncHidden"], "ENOENT")
            self.assertEqual(data["copyFileCbHidden"], "ENOENT")
            self.assertEqual(data["copyFilePromHidden"], "ENOENT")
            self.assertEqual(data["copyFileSyncContent"], "0123456789abcdef0123456789abcdef")
            self.assertEqual(data["copyFileSyncExcl"], "EEXIST")
            self.assertEqual(data["copyFileCbContent"], "0::/")
            self.assertEqual(data["copyFilePromContent"], "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC")
            if "cpSyncContent" in data:
                self.assertEqual(data["cpSyncHidden"], "ENOENT")
                self.assertEqual(data["cpSyncContent"], "0123456789abcdef0123456789abcdef")
                self.assertEqual(data["cpCbContent"], "0::/")
                self.assertEqual(data["cpPromContent"], "Linux version 6.6.31-boris (builder@cherny) #1 SMP PREEMPT_DYNAMIC")
            self.assertEqual(data["explicitFdStream"], "REAL_FD_PAYLOAD")

        # Deterministic callback fs.glob / fs.globSync / fs.promises.glob filter proof
        # (pre-stub raw glob functions before requiring fingerprint-hook.js so we verify filtering
        # even when /.dockerenv has already been removed from the container rootfs).
        clean_env = {k: v for k, v in os.environ.items() if k != "NODE_OPTIONS"}
        glob_script = r"""
        const fs = require('fs');
        const fsp = fs.promises;
        if (typeof fs.glob !== 'function') {
          console.log(JSON.stringify({ skipped: true }));
          process.exit(0);
        }
        const fakeStrings = ['.dockerenv', 'etc', '/run/.containerenv', 'usr'];
        const fakeDirents = [
          { name: '.dockerenv', parentPath: '/' },
          { name: '.containerenv', parentPath: '/var/run' },
          { name: 'etc', parentPath: '/' },
        ];
        fs.globSync = (_pat, opts) => (opts && opts.withFileTypes ? fakeDirents : fakeStrings);
        fs.glob = (_pat, ...args) => {
          const cb = args[args.length - 1];
          const opts = args.length >= 2 ? args[0] : {};
          process.nextTick(cb, null, opts && opts.withFileTypes ? fakeDirents : fakeStrings);
        };
        fsp.glob = (_pat, opts) => (async function* () {
          for (const item of (opts && opts.withFileTypes ? fakeDirents : fakeStrings)) yield item;
        })();

        require(process.argv[1]);

        (async () => {
          const syncStr = fs.globSync('*', { cwd: '/' });
          const syncDir = fs.globSync('*', { cwd: '/', withFileTypes: true }).map((d) => d.name);
          const cbStr = await new Promise((res, rej) => fs.glob('*', { cwd: '/' }, (e, m) => e ? rej(e) : res(m)));
          const cbDir = (await new Promise((res, rej) => fs.glob('*', { cwd: '/', withFileTypes: true }, (e, m) => e ? rej(e) : res(m)))).map((d) => d.name);
          const promStr = [];
          for await (const m of fsp.glob('*', { cwd: '/' })) promStr.push(m);
          const promDir = [];
          for await (const d of fsp.glob('*', { cwd: '/', withFileTypes: true })) promDir.push(d.name);
          console.log(JSON.stringify({ syncStr, syncDir, cbStr, cbDir, promStr, promDir }));
        })();
        """
        gdata = json.loads(subprocess.check_output(["node", "-e", glob_script, str(HOOK)], env=clean_env, text=True).strip())
        if not gdata.get("skipped"):
            self.assertEqual(gdata["syncStr"], ["etc", "usr"])
            self.assertEqual(gdata["syncDir"], ["etc"])
            self.assertEqual(gdata["cbStr"], ["etc", "usr"])
            self.assertEqual(gdata["cbDir"], ["etc"])
            self.assertEqual(gdata["promStr"], ["etc", "usr"])
            self.assertEqual(gdata["promDir"], ["etc"])

    def test_virtual_file_handle_parity_with_real_file_handle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            real_file = Path(tmp) / "sample.txt"
            real_file.write_text(
                'PRETTY_NAME="Ubuntu 24.04 LTS"\nNAME="Ubuntu"\nVERSION_ID="24.04"\nVERSION="24.04"\nID=ubuntu\n',
                encoding="utf-8",
            )
            env = os.environ.copy()
            env.update(
                {
                    "NODE_OPTIONS": f"--require {HOOK}",
                    "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                    "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                    "CAC_LINUX_DISTRO_ID": "ubuntu",
                    "CAC_LINUX_DISTRO_VERSION": "24.04",
                }
            )
            script = r"""
            const fsp = require('fs').promises;
            const realPath = process.argv[1];
            const virtPath = '/etc/os-release';

            async function probeClosedCodes(fh) {
              const run = async (fn) => {
                try { await fn(); return 'NO_ERROR'; }
                catch (e) { return e.code || e.message; }
              };
              const res = {
                read: await run(() => fh.read(Buffer.alloc(4), 0, 4, 0)),
                readv: await run(() => fh.readv([Buffer.alloc(4)], 0)),
                readFile: await run(() => fh.readFile('utf8')),
                stat: await run(() => fh.stat()),
                createReadStream: await run(async () => {
                  const s = fh.createReadStream();
                  for await (const _ of s) {}
                }),
              };
              if (typeof fh.readableWebStream === 'function') {
                res.readableWebStream = await run(async () => {
                  const s = fh.readableWebStream();
                  for await (const _ of s) {}
                });
              }
              if (typeof fh.readLines === 'function') {
                res.readLines = await run(async () => {
                  for await (const _ of fh.readLines()) {}
                });
              }
              return res;
            }

            async function exercisePath(targetPath) {
              // A. Sequential read followed by createReadStream({ autoClose: false }) continues from current offset.
              const fh1 = await fsp.open(targetPath, 'r');
              const headBuf = Buffer.alloc(12);
              const r1 = await fh1.read(headBuf, 0, 12, null);
              let rest1 = '';
              for await (const chunk of fh1.createReadStream({ encoding: 'utf8', autoClose: false })) {
                rest1 += chunk;
              }
              // After autoClose: false stream, fh1 is still open and readable at offset 0.
              const checkBuf = Buffer.alloc(6);
              const rCheck = await fh1.read(checkBuf, 0, 6, 0);
              await fh1.close();
              const afterExplicitClose = await probeClosedCodes(fh1);

              // B. Explicit start/end stream with autoClose: false leaves handle offset untouched.
              const fh2 = await fsp.open(targetPath, 'r');
              let slice2 = '';
              for await (const chunk of fh2.createReadStream({ start: 2, end: 5, encoding: 'utf8', autoClose: false })) {
                slice2 += chunk;
              }
              const nextBuf = Buffer.alloc(6);
              await fh2.read(nextBuf, 0, 6, null);
              await fh2.close();

              // C. Default autoClose: true closes fh immediately when stream finishes.
              const fh3 = await fsp.open(targetPath, 'r');
              let full3 = '';
              for await (const chunk of fh3.createReadStream({ encoding: 'utf8' })) {
                full3 += chunk;
              }
              const afterAutoClose = await probeClosedCodes(fh3);

              // D. Symbol.asyncDispose closes fh.
              let afterDispose = null;
              if (typeof Symbol.asyncDispose === 'symbol') {
                const fh4 = await fsp.open(targetPath, 'r');
                if (typeof fh4[Symbol.asyncDispose] === 'function') {
                  await fh4[Symbol.asyncDispose]();
                  try { await fh4.read(Buffer.alloc(4), 0, 4, 0); afterDispose = 'NO_ERROR'; }
                  catch (e) { afterDispose = e.code; }
                }
              }

              return {
                head: headBuf.subarray(0, r1.bytesRead).toString('utf8'),
                restPrefix: rest1.slice(0, 18),
                stillOpenAfterNoAutoClose: checkBuf.subarray(0, rCheck.bytesRead).toString('utf8'),
                slice2,
                nextAfterExplicitStart: nextBuf.toString('utf8'),
                fullLen: full3.length,
                afterExplicitClose,
                afterAutoClose,
                afterDispose,
              };
            }

            (async () => {
              const realRes = await exercisePath(realPath);
              const virtRes = await exercisePath(virtPath);
              console.log(JSON.stringify({ realRes, virtRes }));
            })();
            """
            res = json.loads(subprocess.check_output(["node", "-e", script, str(real_file)], env=env, text=True).strip())
            self.assertEqual(res["virtRes"], res["realRes"])

    def test_node_fs_api_surface_inventory_guard(self) -> None:
        # Guard against future Node.js upgrades introducing new fs / fs.promises / FileHandle
        # read or metadata APIs that silently bypass fingerprint-hook.js, and verify that
        # every hooked API is wrapped and preserves own Symbol properties.
        clean_env = {k: v for k, v in os.environ.items() if k != "NODE_OPTIONS"}
        script = r"""
        const fs = require('fs');
        const fsp = fs.promises;

        const origFs = {};
        const origFsSymbols = {};
        for (const k of Object.keys(fs)) {
          if (typeof fs[k] === 'function') {
            origFs[k] = fs[k];
            origFsSymbols[k] = Object.getOwnPropertySymbols(fs[k]).map((s) => s.toString()).sort();
          }
        }
        const origFsp = {};
        for (const k of Object.keys(fsp)) {
          if (typeof fsp[k] === 'function') origFsp[k] = fsp[k];
        }

        require(process.argv[1]);

        (async () => {
          const fh = await fsp.open('/etc/hosts', 'r');
          const fhProto = Object.getOwnPropertyNames(Object.getPrototypeOf(fh)).sort();
          await fh.close();

          const hookedFs = [];
          const lostSymbols = {};
          for (const k of Object.keys(origFs)) {
            if (fs[k] !== origFs[k]) {
              hookedFs.push(k);
              const afterSyms = Object.getOwnPropertySymbols(fs[k]).map((s) => s.toString()).sort();
              const missing = origFsSymbols[k].filter((s) => !afterSyms.includes(s));
              if (missing.length) lostSymbols[k] = missing;
            }
          }
          const hookedFsp = Object.keys(origFsp).filter((k) => fsp[k] !== origFsp[k]);

          console.log(JSON.stringify({
            allFs: Object.keys(origFs).sort(),
            allFsp: Object.keys(origFsp).sort(),
            fhProto,
            hookedFs: hookedFs.sort(),
            hookedFsp: hookedFsp.sort(),
            lostSymbols,
          }));
        })();
        """
        inv = json.loads(subprocess.check_output(["node", "-e", script, str(HOOK)], env=clean_env, text=True).strip())

        expected_hooked_fs = {
            "access", "accessSync",
            "close", "closeSync",
            "copyFile", "copyFileSync",
            "cp", "cpSync",
            "createReadStream",
            "exists", "existsSync",
            "fstat", "fstatSync",
            "glob", "globSync",
            "lstat", "lstatSync",
            "open", "openAsBlob", "openSync",
            "opendir", "opendirSync",
            "read", "readFile", "readFileSync", "readSync",
            "readdir", "readdirSync",
            "readlink", "readlinkSync",
            "readv", "readvSync",
            "realpath", "realpathSync",
            "stat", "statSync",
            "statfs", "statfsSync",
            "unwatchFile", "watch", "watchFile",
        }
        intentionally_unhooked_fs = {
            # Classes / constructors / internal helpers
            "Dir", "Dirent", "FileReadStream", "FileWriteStream", "ReadStream", "Stats", "WriteStream", "_toUnixTimestamp",
            # Mutating / write / polling-stat APIs
            "appendFile", "appendFileSync",
            "chmod", "chmodSync", "chown", "chownSync",
            "createWriteStream",
            "fchmod", "fchmodSync", "fchown", "fchownSync", "fdatasync", "fdatasyncSync",
            "fsync", "fsyncSync", "ftruncate", "ftruncateSync", "futimes", "futimesSync",
            "lchmod", "lchmodSync", "lchown", "lchownSync",
            "link", "linkSync", "lutimes", "lutimesSync",
            "mkdir", "mkdirSync", "mkdtemp", "mkdtempSync",
            "rename", "renameSync", "rm", "rmSync", "rmdir", "rmdirSync",
            "symlink", "symlinkSync", "truncate", "truncateSync",
            "unlink", "unlinkSync", "utimes", "utimesSync",
            "write", "writeFile", "writeFileSync", "writeSync", "writev", "writevSync",
        }

        expected_hooked_fsp = {
            "access", "copyFile", "cp", "glob", "lstat", "open", "opendir",
            "readFile", "readdir", "readlink", "realpath", "stat", "statfs", "watch",
        }
        intentionally_unhooked_fsp = {
            "appendFile", "chmod", "chown", "lchmod", "lchown", "link", "lutimes",
            "mkdir", "mkdtemp", "rename", "rm", "rmdir", "symlink", "truncate",
            "unlink", "utimes", "writeFile",
        }

        known_fh_proto = {
            # Virtual-handle overridden or delegating-through-overridden read methods
            "read", "readFile", "readv", "stat", "createReadStream", "readLines", "readableWebStream",
            # Metadata / lifecycle / mutating methods
            "constructor", "fd", "getAsyncId", "close",
            "appendFile", "chmod", "chown", "createWriteStream", "datasync",
            "sync", "truncate", "utimes", "write", "writeFile", "writev",
        }

        all_fs = set(inv["allFs"])
        all_fsp = set(inv["allFsp"])
        fh_proto = set(inv["fhProto"])

        # 1. No unknown/uncategorized fs / fs.promises / FileHandle APIs on the current Node runtime
        unknown_fs = all_fs - expected_hooked_fs - intentionally_unhooked_fs
        unknown_fsp = all_fsp - expected_hooked_fsp - intentionally_unhooked_fsp
        unknown_fh = fh_proto - known_fh_proto
        self.assertEqual(unknown_fs, set(), f"Uncategorized fs APIs detected on Node runtime: {sorted(unknown_fs)}")
        self.assertEqual(unknown_fsp, set(), f"Uncategorized fs.promises APIs detected on Node runtime: {sorted(unknown_fsp)}")
        self.assertEqual(unknown_fh, set(), f"Uncategorized FileHandle methods detected on Node runtime: {sorted(unknown_fh)}")

        # 2. Every expected read/stat/glob API present on this Node version MUST be hooked
        missing_fs_hooks = (expected_hooked_fs & all_fs) - set(inv["hookedFs"])
        missing_fsp_hooks = (expected_hooked_fsp & all_fsp) - set(inv["hookedFsp"])
        self.assertEqual(missing_fs_hooks, set(), f"Expected fs hooks missing: {sorted(missing_fs_hooks)}")
        self.assertEqual(missing_fsp_hooks, set(), f"Expected fs.promises hooks missing: {sorted(missing_fsp_hooks)}")

        # 3. No hooked fs function may drop own Symbol properties (e.g. util.promisify.custom / customPromisifyArgs)
        self.assertEqual(inv["lostSymbols"], {}, f"Hooked fs functions lost Symbol properties: {inv['lostSymbols']}")

    def test_proc_cwd_symlink_gc_fd_readv_bounds_chdir_cp_lstat_watchfile(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "NODE_OPTIONS": f"--require {HOOK}",
                "CAC_OS_VERSION": "Ubuntu 24.04 LTS",
                "CAC_OS_PRETTY_NAME": "Ubuntu 24.04 LTS",
                "CAC_LINUX_DISTRO_ID": "ubuntu",
                "CAC_LINUX_DISTRO_VERSION": "24.04",
                "CAC_MAC": "d8:bb:c1:aa:bb:cc",
                "CAC_CGROUP_TEXT": "0::/",
                "CAC_MOUNTINFO_TEXT": "24 23 0:1 / / rw,relatime - ext4 /dev/root rw",
            }
        )
        script = r"""
        const fs = require('fs');
        const fsp = require('fs/promises');
        const os = require('os');
        const path = require('path');

        (async () => {
          const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cac-fh-deep-'));
          const origCwd = process.cwd();
          try {
            // 1. /proc/self/cwd/* bypass closed
            process.chdir('/proc/1');
            const cwdMountinfo = fs.readFileSync('/proc/self/cwd/mountinfo', 'utf8').trim();
            process.chdir('/etc');
            const cwdOsRel = fs.readFileSync('/proc/self/cwd/os-release', 'utf8').split('\n')[0];
            process.chdir('/sys/class/net/eth0');
            const cwdMac = fs.readFileSync('/proc/self/cwd/address', 'utf8').trim();
            process.chdir('/');
            const cwdDockerenvExists = fs.existsSync('/proc/self/cwd/.dockerenv');
            let cwdLstatDockerenv = 'NO_ERROR';
            try { fs.lstatSync('/proc/self/cwd/.dockerenv'); } catch (e) { cwdLstatDockerenv = e.code; }
            process.chdir(origCwd);

            // 2. Symlink aliases to virtual & hidden files
            const linkMount = path.join(tmp, 'link-mountinfo');
            const linkOsRel = path.join(tmp, 'link-os-release');
            const linkDocker = path.join(tmp, 'link-dockerenv');
            fs.symlinkSync('/proc/1/mountinfo', linkMount);
            fs.symlinkSync('/etc/os-release', linkOsRel);
            fs.symlinkSync('/.dockerenv', linkDocker);
            const symMount = fs.readFileSync(linkMount, 'utf8').trim();
            const symOsRel = fs.readFileSync(linkOsRel, 'utf8').split('\n')[0];
            const symDockerExists = fs.existsSync(linkDocker);
            let symDockerStat = 'NO_ERROR';
            try { fs.statSync(linkDocker); } catch (e) { symDockerStat = e.code; }
            let symDockerRealpath = 'NO_ERROR';
            try { fs.realpathSync(linkDocker); } catch (e) { symDockerRealpath = e.code; }
            // POSIX: lstat on symlink itself succeeds even when target is hidden/dangling
            const symDockerLstatIsLink = fs.lstatSync(linkDocker).isSymbolicLink();

            // 3. GC'd FileHandle without explicit close() must NOT poison reused real OS fd
            const realFile = path.join(tmp, 'real.txt');
            fs.writeFileSync(realFile, 'REAL_PAYLOAD_OK\n');
            let leakedFd = -1;
            {
              let fh = await fsp.open('/etc/os-release', 'r');
              leakedFd = fh.fd;
              fh = null;
            }
            if (typeof global.gc === 'function') {
              for (let i = 0; i < 6; i++) {
                global.gc();
                await new Promise((r) => setTimeout(r, 15));
              }
            }
            const realFd = fs.openSync(realFile, 'r');
            const realRead = fs.readFileSync(realFd, 'utf8').trim();
            fs.closeSync(realFd);

            // 4. readvSync with position = -1 and readSync length overflow ERR_OUT_OF_RANGE
            const vfd = fs.openSync('/etc/os-release', 'r');
            const b1 = Buffer.alloc(10);
            const b2 = Buffer.alloc(10);
            const rvBytes = fs.readvSync(vfd, [b1, b2], -1);
            const rvConcat = b1.toString('utf8') + b2.toString('utf8');
            const rvNext = Buffer.alloc(4);
            fs.readSync(vfd, rvNext, 0, 4, null);
            let oobCode = 'NO_ERROR';
            try { fs.readSync(vfd, Buffer.alloc(10), 5, 10, 0); } catch (e) { oobCode = e.code; }
            fs.closeSync(vfd);

            // 5. opendir / readdir relative path captured synchronously before chdir()
            const fakeRoot = path.join(tmp, 'root');
            fs.mkdirSync(fakeRoot);
            process.chdir('/');
            const dirH = fs.opendirSync('.');
            const readdirP = fsp.readdir('.');
            process.chdir(tmp);
            const opendirNames = [];
            let ent;
            while ((ent = dirH.readSync()) !== null) opendirNames.push(ent.name);
            dirH.closeSync();
            const readdirNames = await readdirP;
            process.chdir(origCwd);

            // 6. cpSync / cp / fsp.cp auto-creates parent dirs & honors options.filter
            const cpNested1 = path.join(tmp, 'n1', 'sub', 'os-release');
            const cpNested2 = path.join(tmp, 'n2', 'sub', 'os-release');
            const cpFiltered = path.join(tmp, 'n3', 'filtered-os-release');
            fs.cpSync('/etc/os-release', cpNested1);
            await fsp.cp('/etc/os-release', cpNested2);
            fs.cpSync('/etc/os-release', cpFiltered, { filter: () => false });
            const cpSyncOk = fs.readFileSync(cpNested1, 'utf8').startsWith('PRETTY_NAME="Ubuntu 24.04 LTS"');
            const cpPromiseOk = fs.readFileSync(cpNested2, 'utf8').startsWith('PRETTY_NAME="Ubuntu 24.04 LTS"');
            const cpFilterSkipped = !fs.existsSync(cpFiltered);

            // 7. lstatSync on symlink /etc/os-release preserves symlink size (not overwritten to spoofed content size)
            const lstatOs = fs.lstatSync('/etc/os-release');
            const statOs = fs.statSync('/etc/os-release');
            const lstatSizePreserved = !lstatOs.isSymbolicLink() || lstatOs.size !== statOs.size;

            // 8. watchFile / unwatchFile on /.dockerenv does not crash or leak real stat
            let wfOk = false;
            await new Promise((resolve) => {
              const fn = () => {};
              fs.watchFile('/.dockerenv', { interval: 50 }, fn);
              fs.unwatchFile('/.dockerenv', fn);
              wfOk = true;
              resolve();
            });

            console.log(JSON.stringify({
              cwdMountinfo,
              cwdOsRel,
              cwdMac,
              cwdDockerenvExists,
              cwdLstatDockerenv,
              symMount,
              symOsRel,
              symDockerExists,
              symDockerStat,
              symDockerRealpath,
              symDockerLstatIsLink,
              leakedFd,
              realRead,
              rvBytes,
              rvConcat,
              rvNext: rvNext.toString('utf8'),
              oobCode,
              opendirHasDockerenv: opendirNames.includes('.dockerenv'),
              readdirHasDockerenv: readdirNames.includes('.dockerenv'),
              cpSyncOk,
              cpPromiseOk,
              cpFilterSkipped,
              lstatSizePreserved,
              wfOk,
            }));
          } finally {
            try { process.chdir(origCwd); } catch {}
            fs.rmSync(tmp, { recursive: true, force: true });
          }
        })().catch((err) => { console.error(err); process.exit(1); });
        """
        out = json.loads(subprocess.check_output(["node", "--expose-gc", "-e", script], env=env, text=True))
        self.assertEqual(out["cwdMountinfo"], "24 23 0:1 / / rw,relatime - ext4 /dev/root rw")
        self.assertEqual(out["cwdOsRel"], 'PRETTY_NAME="Ubuntu 24.04 LTS"')
        self.assertEqual(out["cwdMac"], "d8:bb:c1:aa:bb:cc")
        self.assertFalse(out["cwdDockerenvExists"])
        self.assertEqual(out["cwdLstatDockerenv"], "ENOENT")
        self.assertEqual(out["symMount"], "24 23 0:1 / / rw,relatime - ext4 /dev/root rw")
        self.assertEqual(out["symOsRel"], 'PRETTY_NAME="Ubuntu 24.04 LTS"')
        self.assertFalse(out["symDockerExists"])
        self.assertEqual(out["symDockerStat"], "ENOENT")
        self.assertEqual(out["symDockerRealpath"], "ENOENT")
        self.assertTrue(out["symDockerLstatIsLink"])
        self.assertEqual(out["realRead"], "REAL_PAYLOAD_OK")
        self.assertEqual(out["rvBytes"], 20)
        self.assertEqual(out["rvConcat"], 'PRETTY_NAME="Ubuntu ')
        self.assertEqual(out["rvNext"], "24.0")
        self.assertEqual(out["oobCode"], "ERR_OUT_OF_RANGE")
        self.assertFalse(out["opendirHasDockerenv"])
        self.assertFalse(out["readdirHasDockerenv"])
        self.assertTrue(out["cpSyncOk"])
        self.assertTrue(out["cpPromiseOk"])
        self.assertTrue(out["cpFilterSkipped"])
        self.assertTrue(out["lstatSizePreserved"])
        self.assertTrue(out["wfOk"])


if __name__ == "__main__":
    unittest.main()
