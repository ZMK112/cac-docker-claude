from __future__ import annotations

import os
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
        self.assertIn(f"CAC_DOCKER_IMAGE_TAG:-v{version}", utils)
        compose = (ROOT / "docker/docker-compose.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude:v{version}", compose)
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-net:v{version}", compose)
        dind_compose = (ROOT / "docker/docker-compose.dind.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-dind-client:v{version}", dind_compose)
        dind_priv = (ROOT / "docker/docker-compose.dind-privileged.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-dind:v{version}", dind_priv)
        dind_rootless = (ROOT / "docker/docker-compose.dind-rootless.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-dind-rootless:v{version}", dind_rootless)
        dind_client_df = (ROOT / "docker/Dockerfile.cac-dind").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude:v{version}", dind_client_df)
        cpp_df = (ROOT / "docker/Dockerfile.cpp").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude:v{version}", cpp_df)
        cpp_compose = (ROOT / "docker/docker-compose.cpp.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-cpp:v{version}", cpp_compose)
        cpp_dind_compose = (ROOT / "docker/docker-compose.cpp-dind.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-cpp-dind-client:v{version}", cpp_dind_compose)
        cpp_build = (ROOT / "docker/docker-compose.cpp.build.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude:v{version}", cpp_build)
        cpp_dind_build = (ROOT / "docker/docker-compose.cpp-dind.build.yml").read_text(encoding="utf-8")
        self.assertIn(f"ghcr.io/zmk112/cac-docker-claude-cpp:v{version}", cpp_dind_build)
        self.assertIn("platform: ${CAC_DOCKER_PLATFORM:-linux/amd64}", compose)
        self.assertIn("internal: true", compose)
        workflow = (ROOT / ".github/workflows/docker.yml").read_text(encoding="utf-8")
        self.assertIn("MAIN_IMAGE: ghcr.io/zmk112/cac-docker-claude", workflow)
        self.assertIn("CPP_IMAGE: ghcr.io/zmk112/cac-docker-claude-cpp", workflow)
        self.assertIn("CPP_DIND_CLIENT_IMAGE: ghcr.io/zmk112/cac-docker-claude-cpp-dind-client", workflow)
        self.assertIn("NET_IMAGE: ghcr.io/zmk112/cac-docker-claude-net", workflow)
        self.assertIn("platforms: linux/amd64,linux/arm64", workflow)
        stable_installer = (ROOT / "scripts/install-stable.sh").read_text(encoding="utf-8")
        self.assertIn('DEFAULT_REPO="ZMK112/cac-docker-claude"', stable_installer)
        cmd_self = (ROOT / "src/cmd_self.sh").read_text(encoding="utf-8")
        self.assertIn("ZMK112/cac-docker-claude", cmd_self)

    def test_thin_launcher_and_runtime_modules_exist(self) -> None:
        launcher = ROOT / "cac"
        self.assertTrue(launcher.is_file())
        self.assertTrue(os.access(launcher, os.X_OK))
        for rel in (
            "docker/Dockerfile",
            "docker/Dockerfile.cpp",
            "docker/Dockerfile.net",
            "docker/Dockerfile.dind",
            "docker/Dockerfile.cac-dind",
            "docker/entrypoint.sh",
            "docker/net-entrypoint.sh",
            "docker/dind-entrypoint.sh",
            "docker/cac-check",
            "docker/cac-cpp-check",
            "docker/docker-compose.cpp.yml",
            "docker/docker-compose.cpp.build.yml",
            "docker/docker-compose.cpp-dind.yml",
            "docker/docker-compose.cpp-dind.build.yml",
            "docker/docker-compose.dind.yml",
            "docker/docker-compose.dind-privileged.yml",
            "docker/docker-compose.dind-rootless.yml",
            "docker/docker-compose.dind.build.yml",
            "docker/lib/dotenv.py",
            "docker/lib/protocols.py",
            "docker/lib/singbox.py",
            "docker/lib/config.py",
            "docker/lib/mihomo.py",
            "src/fingerprint-hook.js",
            "src/cmd_docker_clip.sh",
            "src/cmd_docker_dind.sh",
            "src/cmd_docker_cpp.sh",
            "cac-clip/go.mod",
            "cac-ebpf/go.mod",
            "cac-ebpf/seccomp-sockmap.json",
            "cac-ebpf/internal/relay/bpf_bpfel.o",
        ):
            self.assertTrue((ROOT / rel).is_file(), f"missing {rel}")


if __name__ == "__main__":
    unittest.main()
