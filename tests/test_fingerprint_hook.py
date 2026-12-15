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


if __name__ == "__main__":
    unittest.main()
