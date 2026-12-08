from __future__ import annotations

import json
import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / "src/fingerprint-hook.js"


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


if __name__ == "__main__":
    unittest.main()
