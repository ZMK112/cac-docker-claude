import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]


class ReleasePrivacyTests(unittest.TestCase):
    def test_local_config_and_nested_archive(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            config = home / ".cac"
            config.mkdir()
            assets = home / "assets"
            assets.mkdir()
            marker = "private-fixture.invalid"
            (config / "lan-ssh-repo").write_text("ssh://git@" + marker + "/org/mirror.git\n")
            (config / "release-private-values").write_text("blocked-sample-value\n")
            for name, value, ok in [
                ("README", "gitea.example.org", True),
                ("README", marker, False),
                ("README", "blocked-sample-value", False),
                ("docker/.env", "", False),
            ]:
                with zipfile.ZipFile(assets / "source.zip", "w") as z:
                    z.writestr("source/" + name, value)
                res = subprocess.run([sys.executable, str(ROOT / "scripts/check-release-privacy.py"), str(assets)],
                                     env=dict(os.environ, HOME=temp), capture_output=True, text=True)
                self.assertEqual(res.returncode == 0, ok, res.stderr)
                if value:
                    self.assertNotIn(value, res.stdout + res.stderr)
