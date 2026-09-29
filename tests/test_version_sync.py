from __future__ import annotations

import json
import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class VersionSyncTests(unittest.TestCase):
    def test_release_versions_match(self) -> None:
        utils = (ROOT / "src/utils.sh").read_text(encoding="utf-8")
        match = re.search(r'^CAC_VERSION="([^"]+)"', utils, re.MULTILINE)
        self.assertIsNotNone(match)
        version = match.group(1)
        package = json.loads((ROOT / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(package["version"], version)
        compose = (ROOT / "docker/docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/claude-docker:v{version}", compose)
        workflow = (ROOT / ".github/workflows/docker.yml").read_text(encoding="utf-8")
        self.assertIn("IMAGE: ghcr.io/zmk112/claude-docker", workflow)

    def test_package_only_lists_existing_files(self) -> None:
        package = json.loads((ROOT / "package.json").read_text(encoding="utf-8"))
        missing = [item for item in package["files"] if not (ROOT / item).exists()]
        self.assertEqual(missing, [])
        self.assertTrue({"cac", "build.sh", "docker", "src"}.issubset(package["files"]))

    def test_source_release_contains_cli_runtime_modules(self) -> None:
        self.assertTrue((ROOT / "docker/lib/dotenv.py").is_file())
        self.assertTrue((ROOT / "docker/lib/network.py").is_file())


if __name__ == "__main__":
    unittest.main()
